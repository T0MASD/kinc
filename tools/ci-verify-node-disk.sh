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

IMAGE="${1:-localhost/kinc/node:v1.37.3}"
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
out=$(render 'KINC_NODE_EVICTION_HARD=nodefs.available=10%,imagefs.available=10%,nodefs.inodesFree=5%')
printf '%s\n' "$out" | sed 's/^/     /'
for pair in "nodefs.available 10%" "imagefs.available 10%" "nodefs.inodesFree 5%"; do
    sig=${pair%% *}; val=${pair##* }
    printf '%s\n' "$out" | grep -qF "${sig}: \"${val}\"" \
        || fail "eviction: ${sig} did not render as ${val}"
done
printf '%s\n' "$out" | grep -q "^kind: KubeletConfiguration" || fail "eviction: no kind on the drop-in"

echo "── image GC thresholds render ──"
out=$(render 'KINC_NODE_IMAGE_GC_HIGH=85' 'KINC_NODE_IMAGE_GC_LOW=70')
printf '%s\n' "$out" | sed 's/^/     /'
printf '%s\n' "$out" | grep -q 'imageGCHighThresholdPercent: 85' || fail "image GC: high did not render"
printf '%s\n' "$out" | grep -q 'imageGCLowThresholdPercent: 70'  || fail "image GC: low did not render"

echo "── what is rendered is valid KubeletConfiguration YAML ──"
if podman run --rm --entrypoint /bin/bash \
     -e 'KINC_NODE_EVICTION_HARD=nodefs.available=10%,imagefs.available=10%' \
     -e KINC_NODE_IMAGE_GC_HIGH=85 -e KINC_NODE_IMAGE_GC_LOW=70 "$IMAGE" -c \
     "$SCRIPT_PATH >/dev/null 2>&1 && yq eval '.evictionHard.\"nodefs.available\"' $DROPIN | grep -qx '10%'"; then
    ok "parses, and yq reads the signal back"
else
    fail "the rendered drop-in did not parse as YAML, or the signal read back wrong"
fi

echo "── refuses what the kubelet would refuse ──"
rc 'KINC_NODE_EVICTION_HARD=nodfs.available=10%'       && fail "accepted a misspelled signal" || ok "misspelled signal refused"
rc 'KINC_NODE_EVICTION_HARD=nodefs.available=plenty'   && fail "accepted a non-threshold"     || ok "non-threshold refused"
rc 'KINC_NODE_EVICTION_HARD=nodefs.available'          && fail "accepted signal with no value" || ok "signal with no value refused"
rc KINC_NODE_IMAGE_GC_HIGH=70 KINC_NODE_IMAGE_GC_LOW=85 && fail "accepted GC high below low"   || ok "GC high below low refused"
rc KINC_NODE_IMAGE_GC_HIGH=850                          && fail "accepted a GC percent above 100" || ok "GC percent above 100 refused"

echo "── a quantity is a valid threshold, not just a percentage ──"
out=$(render 'KINC_NODE_EVICTION_HARD=nodefs.available=2Gi')
printf '%s\n' "$out" | grep -qF 'nodefs.available: "2Gi"' || fail "a quantity threshold was not rendered"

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
