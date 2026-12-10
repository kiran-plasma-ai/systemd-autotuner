#!/usr/bin/env bash
# Strict unit verification: systemd-analyze --user verify exits 0 even on
# "Unknown key" warnings, so isolate XDG_CONFIG_HOME and fail on any
# directive/section diagnostic on stderr. Substitutes template placeholders
# into a temporary copy so shipped files stay unmodified.
#
# Drop-ins (*.d/*.conf) are verified against a synthetic base unit, so a bad
# override cannot hide just because its base unit lives outside this repo.
# Targets, timers, and sockets are verified too, not only slices/services.
set -euo pipefail
shopt -s nullglob

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/xdg" "$TMP/units/agent" "$TMP/units/desktop"

cp -r "$ROOT/units/agent/." "$TMP/units/agent/"
cp -r "$ROOT/units/desktop/." "$TMP/units/desktop/"
for f in "$TMP"/units/*/*.example; do
    [ -e "$f" ] || continue
    cp "$f" "${f%.example}"
done
grep -rl '@GAMING_FLAG_' "$TMP/units" | while IFS= read -r f; do
    sed -i -e 's|@GAMING_FLAG_FILE@|/tmp/gaming-guard/active|g' \
           -e 's|@GAMING_FLAG_DIR@|/tmp/gaming-guard|g' "$f"
done

status=0
for role in desktop agent; do
    dir="$TMP/units/$role"
    synth="$TMP/$role-synth"
    mkdir -p "$synth"
    units=("$dir"/*.slice "$dir"/*.service "$dir"/*.path \
           "$dir"/*.target "$dir"/*.timer "$dir"/*.socket)
    drops=0

    # A drop-in only loads when its base unit exists. Synthesize a minimal
    # base matching the unit suffix, then let SYSTEMD_UNIT_PATH resolve the
    # real drop-in directory from the copied tree.
    for d in "$dir"/*.d; do
        [ -d "$d" ] || continue
        unit=$(basename "$d" .d)
        [ -e "$dir/$unit" ] && continue
        [ -e "$synth/$unit" ] && continue
        case "$unit" in
            *.slice)   printf '[Slice]\n' > "$synth/$unit" ;;
            *.service) printf '[Service]\nType=oneshot\nExecStart=/bin/true\n' > "$synth/$unit" ;;
            *.target)  printf '[Unit]\n' > "$synth/$unit" ;;
            *.timer)   printf '[Timer]\n' > "$synth/$unit" ;;
            *.path)    printf '[Path]\n' > "$synth/$unit" ;;
            *.socket)  printf '[Socket]\n' > "$synth/$unit" ;;
            *) continue ;;
        esac
        units+=("$synth/$unit")
        drops=$((drops + $(find "$d" -maxdepth 1 -type f | wc -l)))
    done

    err="$TMP/$role.err"
    rc=0
    XDG_CONFIG_HOME="$TMP/xdg" \
        SYSTEMD_UNIT_PATH="$synth:$dir:/usr/lib/systemd/user" \
        systemd-analyze --user verify "${units[@]}" 2>"$err" || rc=$?
    if grep -v ' is not executable: ' "$err" | grep -q .; then
        echo "FAIL($role): unit directive/section errors:" >&2
        grep -v ' is not executable: ' "$err" >&2
        status=1
        continue
    fi
    if [ "$rc" -ne 0 ] && ! grep -q ' is not executable: ' "$err"; then
        echo "FAIL($role): systemd-analyze exited $rc with no diagnostic" >&2
        status=1
        continue
    fi
    extra=""
    [ "$drops" -gt 0 ] && extra=", $drops drop-ins"
    echo "OK($role): ${#units[@]} units$extra, 0 directive errors"
done

exit "$status"
