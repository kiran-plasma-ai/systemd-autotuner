#!/usr/bin/env bash
# Read-only snapshot of the installed setup. Makes no cgroup or systemd
# writes: memory pressure, RAM/swap, VRAM, the gaming guard, and the live
# limits/events of every top-level slice in this user's systemd subtree.
set -uo pipefail

base=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service
flag=${LLM_GUARD_FLAG_FILE:-${XDG_DATA_HOME:-$HOME/.local/share}/gaming-guard/active}

human() {
    case "$1" in
        ''|infinity|max) printf '%s' "${1:-?}" ;;
        *) numfmt --to=iec --suffix=B "$1" 2>/dev/null || printf '%s' "$1" ;;
    esac
}

some=$(awk -F'avg10=' '/^some/{split($2,a," ");print a[1]}' /proc/pressure/memory)
full=$(awk -F'avg10=' '/^full/{split($2,a," ");print a[1]}' /proc/pressure/memory)
read -r avail total < <(awk '/MemAvailable/{a=$2} /MemTotal/{t=$2} END{print a,t}' /proc/meminfo)
read -r swapused swaptotal < <(awk '/SwapTotal/{t=$2} /SwapFree/{f=$2} END{print t-f,t}' /proc/meminfo)

printf 'memory: psi some=%s%% full=%s%% | avail=%s/%s (%d%%) | swap=%s/%s\n' \
    "$some" "$full" "$(human $((avail*1024)))" "$(human $((total*1024)))" \
    "$(awk -v a="$avail" -v t="$total" 'BEGIN{printf "%d", a*100/t}')" \
    "$(human $((swapused*1024)))" "$(human $((swaptotal*1024)))"

vused=0 vtotal=0
for f in /sys/class/drm/card*/device/mem_info_vram_total; do
    [ -r "$f" ] || continue
    t=$(cat "$f")
    if [ "$t" -gt "$vtotal" ]; then
        vtotal=$t
        vused=$(cat "$(dirname "$f")/mem_info_vram_used" 2>/dev/null || echo 0)
    fi
done
if [ "$vtotal" -gt 0 ]; then
    printf 'vram:   %s/%s (%d%%)\n' "$(human "$vused")" "$(human "$vtotal")" \
        "$((vused * 100 / vtotal))"
fi

if [ -e "$flag" ]; then guard="gaming (flag present)"; else guard="idle"; fi
printf 'guard:  %s | path=%s\n' "$guard" \
    "$(systemctl --user is-active llm-gaming-guard.path 2>/dev/null || true)"
oomd=$(systemctl is-active systemd-oomd 2>/dev/null)
printf 'oomd:   %s (ManagedOOM*= keys only act while systemd-oomd runs)\n' \
    "${oomd:-unknown}"

printf '\n%-22s %6s %9s %9s %9s %11s %8s\n' \
    slice weight high max swap.max high_events oom_kill
for d in "$base"/*.slice; do
    [ -d "$d" ] || continue
    s=$(basename "$d")
    mapfile -t v < <(systemctl --user show "$s" \
        -p CPUWeight -p MemoryHigh -p MemoryMax -p MemorySwapMax --value 2>/dev/null)
    if [ -r "$d/memory.events" ]; then
        high=$(awk '$1=="high"{print $2}' "$d/memory.events")
        kill=$(awk '$1=="oom_kill"{print $2}' "$d/memory.events")
    else
        high=- kill=-
    fi
    printf '%-22s %6s %9s %9s %9s %11s %8s\n' "$s" "${v[0]:-?}" \
        "$(human "${v[1]:-}")" "$(human "${v[2]:-}")" "$(human "${v[3]:-}")" \
        "${high:--}" "${kill:--}"
done
