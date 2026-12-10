#!/usr/bin/env bash
# One-shot handler invoked by llm-gaming-guard.path (inotify via systemd).
# Runs only on flag create/delete events — zero resident daemon or polling.
# Stops UID 1003 LLM/GPU-media units while UID 1000's gaming-start.target
# flag exists, and restores only the units it stopped once the flag clears.
set -u

# Override LLM_GUARD_FLAG_FILE via a drop-in or scripts/install.sh agent.
FLAG_FILE=${LLM_GUARD_FLAG_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/gaming-guard/active}
STATE_FILE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/llm-gaming-guard.stopped"
DRY_RUN=${LLM_GUARD_DRY_RUN:-0}

# Add the service unit names for your local LLM and GPU-media workloads.
UNITS=(
    rustingstrata-iq2s.service
    rustingstrata-uncensored-abliterated.service
    rustingstrata-uncensored.service
    llama-server.service
    comfyui.service
)

ctl() {
    if [ "$DRY_RUN" = "1" ]; then
        printf 'DRY-RUN systemctl --user %s\n' "$*"
        return 0
    fi
    systemctl --user "$@"
}

if [ -e "$FLAG_FILE" ]; then
    # Repeated directory events during the same game must never overwrite
    # the original saved list of units that were active before gaming.
    if [ ! -e "$STATE_FILE" ]; then
        active=()
        for u in "${UNITS[@]}"; do
            if systemctl --user is-active --quiet "$u" 2>/dev/null; then
                active+=("$u")
            fi
        done
        if [ "${#active[@]}" -gt 0 ]; then
            printf '%s\n' "${active[@]}" > "$STATE_FILE.tmp"
            mv -f "$STATE_FILE.tmp" "$STATE_FILE"
            printf 'gaming-start flag set: stopping %s\n' "${active[*]}"
            ctl stop "${active[@]}"
        fi
    fi
elif [ -e "$STATE_FILE" ]; then
    # Debounce brief target transitions; re-check after the sleep.
    sleep "${LLM_GUARD_SETTLE_SEC:-4}"
    if [ ! -e "$FLAG_FILE" ]; then
        mapfile -t saved < "$STATE_FILE"
        rm -f "$STATE_FILE"
        if [ "${#saved[@]}" -gt 0 ]; then
            printf 'gaming-stop flag cleared: restoring %s\n' "${saved[*]}"
            ctl start "${saved[@]}"
        fi
    fi
fi
