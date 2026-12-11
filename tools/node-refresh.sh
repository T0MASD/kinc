#!/usr/bin/env bash
# Says which of this host's kinc nodes run a unit older than the current
# template, and with --apply brings them up to date.
#
# A node's unit (~/.config/containers/systemd/<node>.container) is written once,
# when the node is created, and nothing afterwards owns it: a fix to the template
# reached new nodes only, and an existing node kept the unit it was born with for
# as long as it lived (#87). Measured on a worker joined before PidsLimit=-1
# landed: pids.max 2048 while the template said unlimited, and nothing reported
# the difference.
#
# Every node deploy.sh or join-host.sh renders records what it was rendered from
# (render_node in lib-render.sh). This renders each recorded node again from the
# template in this checkout and compares it with the unit the host runs.
#
#   node-refresh.sh           report: up to date, or the diff; exits 1 if any
#                             node is behind or cannot be re-rendered
#   node-refresh.sh --apply   also write the new units and reload systemd
#
# It never restarts a node. A unit takes effect when its node restarts, which
# bounces the node - the kubelet, CRI-O and every pod on it - so when is yours to
# choose; the commands are printed.
#
# A node rendered before kinc recorded its inputs is listed, not guessed at:
# re-render it once with the tool that made it - KINC_REFRESH=true join-host.sh
# with its original arguments, or a deploy.sh resume - and it is covered from
# then on. So is a node whose template has gained an input its record lacks,
# which is refused with the input named.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tools/lib-render.sh
. tools/lib-render.sh

APPLY=false
case "${1:-}" in
    "") ;;
    --apply) APPLY=true ;;
    *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

Q="$HOME/.config/containers/systemd"
STATE="$HOME/.local/share/kinc"
strip() { grep -vE '^[[:space:]]*(#|$)' "$1"; }

current=0; behind=0; stuck=0; applied=()
declare -A recorded=()
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

while IFS= read -r -d '' rec; do
    mapfile -d '' -t a < "$rec"
    tpl="${a[0]}"; out="${a[1]}"
    unit=$(basename "$out" .container)
    recorded["$out"]=1
    if ! err=$(render "$tpl" "$tmp" "${a[@]:2}" 2>&1); then
        echo "⚠️  ${unit}: cannot be re-rendered from the current template - ${err#❌ }"
        echo "    Re-render it with the tool that made it: KINC_REFRESH=true join-host.sh, or a deploy.sh resume."
        stuck=$(( stuck + 1 ))
        continue
    fi
    if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
        echo "✅ ${unit} is up to date"
        current=$(( current + 1 ))
        continue
    fi
    if [ -f "$out" ] && [ "$(strip "$tmp")" = "$(strip "$out")" ]; then
        echo "🔁 ${unit} differs from the current template in comments only"
    else
        echo "🔁 ${unit} differs from the current template:"
        diff -u --label "${out} (running)" --label "current template" "$out" "$tmp" \
            | grep -E '^[-+][^-+]' | grep -vE '^[-+][[:space:]]*#' | sed 's/^/    /'
    fi
    behind=$(( behind + 1 ))
    if $APPLY; then
        cp "$tmp" "$out"
        applied+=("$unit")
    fi
done < <(find "$STATE" -path '*/units/*.render' -print0 2>/dev/null | sort -z)

# kinc nodes the host runs that nothing recorded: rendered before this existed.
for u in "$Q"/*.container; do
    [ -f "$u" ] || continue
    grep -q '^Description=kinc Kubernetes ' "$u" || continue
    [ -n "${recorded[$u]:-}" ] && continue
    echo "⚠️  $(basename "$u" .container): rendered before kinc recorded what a unit is rendered from."
    echo "    Re-render it once with the tool that made it: KINC_REFRESH=true join-host.sh with its"
    echo "    original arguments, or a deploy.sh resume. It is covered from then on."
    stuck=$(( stuck + 1 ))
done

echo
echo "${current} up to date, ${behind} behind, ${stuck} that this cannot re-render"
if [ ${#applied[@]} -gt 0 ]; then
    systemctl --user daemon-reload
    echo "✅ wrote ${#applied[@]} unit(s) and reloaded systemd. Each takes effect when its node"
    echo "   restarts, which bounces the node:"
    for u in "${applied[@]}"; do echo "     systemctl --user restart ${u}.service"; done
    behind=0
fi
[ "$behind" -eq 0 ] && [ "$stuck" -eq 0 ]
