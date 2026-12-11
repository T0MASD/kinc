#!/usr/bin/env bash
#
# Assert that the disk backstop is off unless asked for, renders what was asked
# for when it is, and refuses what cannot work.
#
# Usage: ./tools/ci-verify-node-disk.sh [image]
#
# Runs inside the built image and needs no cluster, so a rendering or
# validation bug fails in seconds rather than as a node that never becomes
# Ready - which is how every one of these faults would otherwise present.
#
# The default-off case is the one worth guarding hardest. evictionHard is
# pinned at 0% upstream for a real reason: a node's view of the filesystem is
# the host's, shared with every other node and the user's own machine. This
# feature only makes that settable. A default that quietly changed would turn
# somebody's full laptop into cluster-wide eviction.
set -euo pipefail

IMAGE="${1:-localhost/kinc/node:v1.37.4}"
SCRIPT_PATH=/etc/kinc/scripts/kinc-node-disk.sh
DROPIN=/etc/kubernetes/kubelet.conf.d/21-kinc-node-disk.conf
status=0

fail() { printf '❌ %s\n' "$*"; status=1; }
ok()   { printf '✅ %s\n' "$*"; }

# Run the renderer in a throwaway container and print the drop-in it produced,
# or the word ABSENT. Any env assignments are passed as VAR=VALUE arguments.
render() {
    local envs=() a
    for a in "$@"; do envs+=(-e "$a"); done
    podman run --rm --entrypoint /bin/bash "${envs[@]}" "$IMAGE" -c \
        "$SCRIPT_PATH >/dev/null 2>&1; if [ -f $DROPIN ]; then cat $DROPIN; else echo ABSENT; fi"
}

# Read ONE field back out of the rendered drop-in, parsed rather than grepped.
#
# yq, not grep: the drop-in is YAML, and asserting on its text ties the test to
# quoting and key order instead of to the value. `evictionHard."nodefs.available"`
# is the thing that must be "10%" - whether it was written with quotes, in flow
# style, or in a different order is not what this test is about. Run inside the
# image because that is where yq is; the runner is not guaranteed to have it.
field() {
    local path="$1"; shift
    local envs=() a
    for a in "$@"; do envs+=(-e "$a"); done
    podman run --rm --entrypoint /bin/bash "${envs[@]}" "$IMAGE" -c \
        "$SCRIPT_PATH >/dev/null 2>&1; yq eval '${path} // \"MISSING\"' $DROPIN 2>/dev/null || echo MISSING"
}

want() { # want <description> <expected> <actual>
    if [ "$3" = "$2" ]; then ok "$1 = $3"; else fail "$1: expected '$2', got '$3'"; fi
}

# Run the renderer and report only its exit status.
rc() {
    local envs=() a
    for a in "$@"; do envs+=(-e "$a"); done
    podman run --rm --entrypoint /bin/bash "${envs[@]}" "$IMAGE" -c "$SCRIPT_PATH >/dev/null 2>&1"
}

echo "── off unless asked for ──"
out=$(render)
[ "$out" = "ABSENT" ] && ok "nothing set: no drop-in written" \
                      || { fail "nothing set: wrote a drop-in"; printf '%s\n' "$out" | sed 's/^/     /'; }

echo "── eviction thresholds render ──"
EV='KINC_NODE_EVICTION_HARD=nodefs.available=10%,imagefs.available=10%,nodefs.inodesFree=5%'
render "$EV" | sed 's/^/     /'
for pair in "nodefs.available 10%" "imagefs.available 10%" "nodefs.inodesFree 5%"; do
    sig=${pair%% *}; val=${pair##* }
    want "evictionHard.${sig}" "$val" "$(field ".evictionHard.\"${sig}\"" "$EV")"
done
want "kind" "KubeletConfiguration" "$(field '.kind' "$EV")"

echo "── image GC thresholds render ──"
render KINC_NODE_IMAGE_GC_HIGH=85 KINC_NODE_IMAGE_GC_LOW=70 | sed 's/^/     /'
want "imageGCHighThresholdPercent" "85" \
     "$(field '.imageGCHighThresholdPercent' KINC_NODE_IMAGE_GC_HIGH=85 KINC_NODE_IMAGE_GC_LOW=70)"
want "imageGCLowThresholdPercent" "70" \
     "$(field '.imageGCLowThresholdPercent' KINC_NODE_IMAGE_GC_HIGH=85 KINC_NODE_IMAGE_GC_LOW=70)"

echo "── refuses what the kubelet would refuse ──"
rc 'KINC_NODE_EVICTION_HARD=nodfs.available=10%'       && fail "accepted a misspelled signal" || ok "misspelled signal refused"
rc 'KINC_NODE_EVICTION_HARD=nodefs.available=plenty'   && fail "accepted a non-threshold"     || ok "non-threshold refused"
rc 'KINC_NODE_EVICTION_HARD=nodefs.available'          && fail "accepted signal with no value" || ok "signal with no value refused"
rc KINC_NODE_IMAGE_GC_HIGH=70 KINC_NODE_IMAGE_GC_LOW=85 && fail "accepted GC high below low"   || ok "GC high below low refused"
rc KINC_NODE_IMAGE_GC_HIGH=850                          && fail "accepted a GC percent above 100" || ok "GC percent above 100 refused"

echo "── a quantity is a valid threshold, not just a percentage ──"
want "evictionHard.nodefs.available" "2Gi" \
     "$(field '.evictionHard."nodefs.available"' 'KINC_NODE_EVICTION_HARD=nodefs.available=2Gi')"

echo "── unsetting removes the render ──"
# Both runs in one container, so the second genuinely sees the first's file.
out=$(podman run --rm --entrypoint /bin/bash \
        -e 'KINC_NODE_EVICTION_HARD=nodefs.available=10%' "$IMAGE" -c \
        "$SCRIPT_PATH >/dev/null 2>&1; test -f $DROPIN || { echo 'NOT-WRITTEN'; exit 0; }
         unset KINC_NODE_EVICTION_HARD
         $SCRIPT_PATH >/dev/null 2>&1
         if [ -f $DROPIN ]; then echo STILL-THERE; else echo REMOVED; fi")
[ "$out" = "REMOVED" ] && ok "clearing the variable clears the setting" \
                       || fail "unsetting left the drop-in in place (${out})"

exit "$status"
