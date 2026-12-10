#!/usr/bin/env bash
# Rootless installer for the desktop (gaming) and agent (LLM) user units.
# Backs up overwritten units as *.bak-autotuner, reloads user systemd, and
# never restarts running LLM or desktop services.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROLE=""
FLAG_FILE=""
GROUP=""
DRY_RUN=0
UNINSTALL=0
CHECK=0

usage() {
    cat <<'EOF'
Usage:
  install.sh desktop [--flag-file PATH] [--group SHARED_GROUP] [--dry-run] [--check] [--uninstall]
  install.sh agent --flag-file PATH [--dry-run] [--check] [--uninstall]

Run once as the desktop user (gaming-start/stop.target hooks) and once as
the agent user (LLM slices + inotify gaming guard). Never uses sudo.
--check compares installed files with this repo and exits 1 on drift.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        desktop|agent) ROLE="$1"; shift ;;
        --flag-file) FLAG_FILE="${2:?missing path}"; shift 2 ;;
        --group) GROUP="${2:?missing group}"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --check) CHECK=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [ "$(id -u)" -eq 0 ]; then
    echo "run as the target user, not root" >&2
    exit 1
fi
if [ "$ROLE" != "desktop" ] && [ "$ROLE" != "agent" ]; then
    usage >&2
    exit 2
fi

UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
BIN_DIR="$HOME/.local/bin"
DEFAULT_FLAG="$HOME/.local/share/gaming-guard/active"

run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '+ %s\n' "$*"
    else
        "$@"
    fi
}

copy_unit() {
    local src="$1" dst="$2"
    if [ -e "$dst" ] && [ ! -e "$dst.bak-autotuner" ]; then
        run cp -p "$dst" "$dst.bak-autotuner"
    fi
    run install -D -m 0644 "$src" "$dst"
}

if [ "$UNINSTALL" -eq 1 ]; then
    if [ "$ROLE" = "agent" ]; then
        run systemctl --user disable --now llm-gaming-guard.path || true
        run rm -f "$UNIT_DIR/llm-gaming-guard.path" "$UNIT_DIR/llm-gaming-guard.service" \
            "$UNIT_DIR/llm-gaming-guard.service.d/flag.conf" "$BIN_DIR/llm-gaming-guard.sh"
    else
        run rm -f "$UNIT_DIR/gaming-llm-guard.service" "$UNIT_DIR/gaming-llm-guard.service.d/flag.conf" \
            "$UNIT_DIR/gaming-start.target.d/10-llm-guard.conf" "$UNIT_DIR/gaming-stop.target.d/10-llm-guard.conf"
    fi
    run systemctl --user daemon-reload
    echo "Removed gaming-guard glue. Restore any *.bak-autotuner files you want to keep."
    exit 0
fi

if [ "$ROLE" = "desktop" ]; then
    FLAG_FILE="${FLAG_FILE:-$DEFAULT_FLAG}"
fi
if [ -z "$FLAG_FILE" ]; then
    echo "agent install requires --flag-file /path/to/desktop/.local/share/gaming-guard/active" >&2
    exit 2
fi
FLAG_DIR=$(dirname "$FLAG_FILE")

if [ "$CHECK" -eq 1 ]; then
    drift=0
    while IFS= read -r -d '' src; do
        rel="${src#"$ROOT/units/$ROLE/"}"
        dst="$UNIT_DIR/$rel"
        if [ ! -e "$dst" ]; then
            printf 'missing %s\n' "${dst#"$HOME"/}"
            drift=1
            continue
        fi
        if [ "$ROLE" = "agent" ]; then
            cmp -s <(sed -e "s|@GAMING_FLAG_FILE@|$FLAG_FILE|g" \
                         -e "s|@GAMING_FLAG_DIR@|$FLAG_DIR|g" "$src") "$dst" || {
                printf 'drift   %s\n' "${dst#"$HOME"/}"
                drift=1
            }
        elif ! cmp -s "$src" "$dst"; then
            printf 'drift   %s\n' "${dst#"$HOME"/}"
            drift=1
        fi
    done < <(find "$ROOT/units/$ROLE" -type f -print0)

    if [ "$ROLE" = "agent" ]; then
        if ! cmp -s "$ROOT/bin/llm-gaming-guard.sh" "$BIN_DIR/llm-gaming-guard.sh"; then
            printf 'drift   %s\n' "${BIN_DIR#"$HOME"/}/llm-gaming-guard.sh"
            drift=1
        fi
        flag_conf="$UNIT_DIR/llm-gaming-guard.service.d/flag.conf"
        if [ ! -e "$flag_conf" ] || \
           ! grep -qx "Environment=LLM_GUARD_FLAG_FILE=$FLAG_FILE" "$flag_conf"; then
            printf 'drift   %s\n' "${flag_conf#"$HOME"/}"
            drift=1
        fi
    elif [ "$FLAG_FILE" != "$DEFAULT_FLAG" ]; then
        flag_conf="$UNIT_DIR/gaming-llm-guard.service.d/flag.conf"
        if [ ! -e "$flag_conf" ] || \
           ! grep -qx "Environment=GAMING_FLAG_FILE=$FLAG_FILE" "$flag_conf"; then
            printf 'drift   %s\n' "${flag_conf#"$HOME"/}"
            drift=1
        fi
    fi

    if [ "$drift" -eq 1 ]; then
        echo "drift detected; re-run without --check to update" >&2
        exit 1
    fi
    echo "in sync: $UNIT_DIR"
    exit 0
fi

if [ "$ROLE" = "desktop" ]; then
    while IFS= read -r -d '' src; do
        rel="${src#"$ROOT/units/desktop/"}"
        copy_unit "$src" "$UNIT_DIR/$rel"
    done < <(find "$ROOT/units/desktop" -type f -print0)

    if [ "$FLAG_FILE" != "$DEFAULT_FLAG" ]; then
        run install -d -m 0755 "$UNIT_DIR/gaming-llm-guard.service.d"
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '+ write %s (GAMING_FLAG_FILE=%s)\n' "$UNIT_DIR/gaming-llm-guard.service.d/flag.conf" "$FLAG_FILE"
        else
            printf '[Service]\nEnvironment=GAMING_FLAG_FILE=%s\n' "$FLAG_FILE" > "$UNIT_DIR/gaming-llm-guard.service.d/flag.conf"
        fi
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "+ mkdir -p '$FLAG_DIR' && chmod 2775 '$FLAG_DIR'"
    else
        mkdir -p "$FLAG_DIR"
        chmod 2775 "$FLAG_DIR"
        if [ -n "$GROUP" ]; then
            chgrp "$GROUP" "$FLAG_DIR"
        fi
    fi
    run systemctl --user daemon-reload
    echo "Desktop units installed. Shared flag file: $FLAG_FILE"
    if [ -z "$GROUP" ]; then
        echo "If the agent user cannot write here, run: chgrp <shared-group> '$FLAG_DIR'"
    fi
    echo "Next: run the agent installer as the LLM user with --flag-file '$FLAG_FILE'"
else
    if [ ! -d "$FLAG_DIR" ]; then
        echo "warning: $FLAG_DIR does not exist yet; install the desktop role first" >&2
    fi

    while IFS= read -r -d '' src; do
        rel="${src#"$ROOT/units/agent/"}"
        dst="$UNIT_DIR/$rel"
        if [ -e "$dst" ] && [ ! -e "$dst.bak-autotuner" ]; then
            run cp -p "$dst" "$dst.bak-autotuner"
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '+ install %s -> %s\n' "$rel" "$dst"
        else
            mkdir -p "$(dirname "$dst")"
            sed -e "s|@GAMING_FLAG_FILE@|$FLAG_FILE|g" -e "s|@GAMING_FLAG_DIR@|$FLAG_DIR|g" "$src" > "$dst"
            chmod 0644 "$dst"
        fi
    done < <(find "$ROOT/units/agent" -type f -print0)

    run install -D -m 0755 "$ROOT/bin/llm-gaming-guard.sh" "$BIN_DIR/llm-gaming-guard.sh"
    run install -d -m 0755 "$UNIT_DIR/llm-gaming-guard.service.d"
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '+ write %s (LLM_GUARD_FLAG_FILE=%s)\n' "$UNIT_DIR/llm-gaming-guard.service.d/flag.conf" "$FLAG_FILE"
    else
        printf '[Service]\nEnvironment=LLM_GUARD_FLAG_FILE=%s\n' "$FLAG_FILE" > "$UNIT_DIR/llm-gaming-guard.service.d/flag.conf"
    fi
    run systemctl --user daemon-reload
    run systemctl --user enable --now llm-gaming-guard.path
    echo "Agent units installed; llm-gaming-guard.path is active (0 resident daemons)."
    echo "Move an existing LLM service into ai.slice by setting Slice=ai.slice and restarting it when convenient."
fi
