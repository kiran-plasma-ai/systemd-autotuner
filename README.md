# systemd-autotuner

Rootless cgroup v2 tuning for a Linux workstation where one AMD GPU serves a
graphical desktop and local LLM agents at the same time.

Static user-systemd slices handle CPU, memory, and I/O priorities. An inotify
`.path` unit stops the LLM servers when the desktop user starts a game, then
restores only the services that were running before. Nothing runs as root,
and nothing polls: there is no resident watcher daemon. A dynamic
memory/CPU governor is intentionally absent — `MemoryHigh` already throttles
instead of killing, and the gaming guard covers the one conflict that cannot
be expressed statically (VRAM). See `DESIGN.md` for the measurements behind
that decision.

## What problem this solves

Running a 13 GiB Vulkan LLM server next to a desktop on a 16 GiB GPU causes
three concrete failures:

1. Desktop audio (PipeWire `SCHED_FIFO`) crackles when NVMe interrupts or
   CFS builds share the same physical cores.
2. Graphical apps land in `app.slice` with default weight 100, so batch
   builds or sibling slices can starve the compositor and browsers.
3. Starting a game while an LLM holds 12+ GiB of VRAM triggers GPU memory
   eviction stalls, unless something stops the LLM first.

Cross-UID `systemctl` calls and signals are blocked without root. A desktop
user (for example UID 1000) cannot stop a service owned by an agent user
(UID 1003). This setup coordinates the two users through systemd unit
properties and a shared flag file watched by inotify.

## Reference hardware

The shipped CPU masks target a 6-core / 12-thread AMD Zen 3 CPU and a
16 GiB Radeon RX 6800 XT on 31 GiB of RAM:

- CPUs 0-5 are physical cores; CPUs 6-11 are their SMT siblings (`N + 6`).
- Cores 4-5 stay exclusive to PipeWire and WirePlumber (`app-audio.slice`).
- Cores 0-3 and SMT 6-9 run the desktop, browsers, games, agent panes,
  and builds. Games keep `CPUWeight=900` and share core 0/6 with the GPU IRQ.
- Core 0 alone runs filesystem indexers and backup scanners
  (`maintenance.slice`), keeping their dentry/inode slab churn off the
  interactive cores.
- `ai.slice` holds the LLM server; `ai-media.slice` holds image/video
  generators so a large model load cannot OOM the LLM.

## Layout

| Path | Installed by | Purpose |
| --- | --- | --- |
| `units/desktop/` | Desktop user | IRQ-aligned slices, parent `app.slice` weights, gaming flag hooks |
| `units/agent/` | Agent user | LLM/media slices, CPU masks, `llm-gaming-guard.path` + oneshot handler |
| `examples/` | Optional | Sanitized RustingStrata, ComfyUI, and gamescope unit examples |
| `scripts/install.sh` | Both users | Rootless installer with backups, `--dry-run`, `--check`, and `--uninstall` |
| `scripts/verify-units.sh` | Either user | Strict `systemd-analyze verify` check that fails on hidden warnings |
| `scripts/status.sh` | Either user | Read-only snapshot: PSI, RAM/swap, VRAM, guard flag, slice limits and events |

## Install

Requirements: systemd 252+ (tested on 262), cgroup v2 with user delegation,
and `bash`. Both users must belong to a shared Unix group (the installer
uses group permissions on the flag directory, never world-writable files).

1. **As the desktop user**, check and install the desktop units:

   ```sh
   ./scripts/install.sh desktop --group sharedgroup --dry-run
   ./scripts/install.sh desktop --group sharedgroup
   ```

   Replace `sharedgroup` with a group both users belong to. This creates
   `~/.local/share/gaming-guard/` (mode 2775) and installs drop-ins for
   `gaming-start.target` and `gaming-stop.target`.

2. **As the agent user**, point the guard at the desktop user's flag file:

   ```sh
   DESKTOP_HOME=/path/to/desktop/home
   ./scripts/install.sh agent --flag-file "$DESKTOP_HOME/.local/share/gaming-guard/active" --dry-run
   ./scripts/install.sh agent --flag-file "$DESKTOP_HOME/.local/share/gaming-guard/active"
   ```

   The installer backs up overwritten files as `*.bak-autotuner`, reloads
   user systemd, and enables `llm-gaming-guard.path`. It never restarts a
   running LLM service.

3. **Move your LLM service into `ai.slice`:** set `Slice=ai.slice` in the
   service's `[Service]` section, along with `OOMScoreAdjust=500`,
   `LimitMEMLOCK=infinity`, and `LimitNOFILE=65536`. See
   `examples/rustingstrata-serve.service.example`. Restart the service at a
   convenient time.

## How gaming stops the LLMs

```mermaid
sequenceDiagram
    participant G as Desktop gaming-start.target
    participant N as gaming-llm-guard.service (desktop)
    participant P as llm-gaming-guard.path (agent)
    participant L as LLM services (agent)
    G->>N: start (Wants=)
    N->>N: write shared flag file
    P->>L: inotify wakes oneshot: stop active LLMs
    Note over L: Game finishes; gaming-stop.target starts
    N->>N: remove flag file (PartOf= / Conflicts=)
    P->>L: inotify wakes oneshot: restore saved LLMs
```

- On game start, the oneshot records which LLM/media services are active
  and stops them. Repeated flag writes during a game never overwrite that
  saved list.
- On game stop, the handler waits 4 seconds, checks that gaming has not
  resumed, and starts only the services it stopped.
- `PathChanged=` on the flag directory fires on both creation and deletion,
  so zero processes poll or sleep between games. If a game is already
  running when the agent user logs in, `PathExists=` catches up immediately.

## Verify

Run the strict unit check before copying or after editing:

```sh
./scripts/verify-units.sh
```

`systemd-analyze --user verify` exits 0 even when it prints
`Unknown key ... ignoring`. The script isolates `XDG_CONFIG_HOME` and fails
on any directive warning on stderr. It verifies every unit type shipped here
(slices, services, paths, targets, timers) and loads each `*.d/*.conf`
drop-in through a synthetic base unit, so a bad override is caught even when
its base unit (D-Bus, portals, a compositor) is not part of this repo.

After installing, check that the files on disk still match this repo:

```sh
./scripts/install.sh agent --check --flag-file "$FLAG_FILE"
./scripts/install.sh desktop --check
```

`--check` writes nothing and exits 1 when a unit is missing or differs, which
catches half-applied edits and hand-tuned copies that never made it back into
the repo.

Inspect live state without touching it:

```sh
./scripts/status.sh
```

It prints memory PSI, available RAM and swap, VRAM, whether the gaming flag
is set, and every top-level slice's weight, `MemoryHigh`/`MemoryMax`,
`swap.max`, and `memory.events` counters. Rising `high_events` with a
stable `oom_kill` is the expected throttle behavior; `oom_kill` growth is
the signal to adjust limits.

After installing, confirm the LLM moved into its slice:

```sh
PID=$(systemctl --user show your-llm.service -p MainPID --value)
cat /proc/$PID/cgroup
taskset -pc $PID
cat /proc/$PID/oom_score_adj
```

Expected: the cgroup ends in `ai.slice/your-llm.service`, the CPU list
matches `ai.slice`, and `oom_score_adj` reads `500`.

Check the guard without touching any service:

```sh
systemctl --user is-active llm-gaming-guard.path   # active
systemctl --user is-active llm-gaming-guard.service # inactive (static)
```

## Adapt to your hardware

- **CPU topology:** run `lscpu -e=CPU,CORE,SOCKET` to find physical cores
  and SMT siblings. Update `AllowedCPUs=` in the slice files. In systemd
  drop-ins, `AllowedCPUs=` is additive: reset it with an empty
  `AllowedCPUs=` line before assigning a new mask.
- **IRQ placement:** check `/proc/irq/*/smp_affinity_list` and
  `/proc/interrupts`. Steer storage IRQs off your audio cores if you hear
  dropouts under disk load (see `DESIGN.md`).
- **Memory limits:** `MemoryLow` only protects a slice when every ancestor
  grants it. The desktop drop-in sets `MemoryLow=8G` on `app.slice` to back
  the game and audio slices. Adjust `MemoryHigh` and `MemoryMax` to your RAM.

## Safety and uninstall

- No unit edits `/etc`, sysctls, or another user's live processes.
- Negative `OOMScoreAdjust=` needs `CAP_SYS_RESOURCE`; user systemd ignores
  it silently. These units use positive scores or omit the setting.
- There is no pressure governor and no autotuner daemon. The shipped
  behavior is fully static plus the inotify gaming guard; `DESIGN.md`
  explains why stepping `memory.high`, reclaim, or freeze was rejected.

To remove the gaming-guard glue, run `./scripts/install.sh <role> --uninstall`
as each user. Restore any `*.bak-autotuner` backups you want to keep, then
run `systemctl --user daemon-reload`.

See [DESIGN.md](DESIGN.md) for the rationale and the systemd 262 pitfalls
behind the unit layout.
