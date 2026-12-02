#!/usr/bin/env bash
# Let a deployment that owns its filesystem ask for a disk backstop.
#
# A kinc node has one for memory and none for disk. MemoryHigh throttles and
# reclaims before MemoryMax kills, and the config says so. Disk has no cgroup
# bound, no eviction signal - evictionHard is pinned at 0%, which cannot fire -
# and no image collection by threshold. So a node's image store grows without
# limit, DiskPressure can never become true, and the scheduler keeps placing
# work on a node that cannot start it.
#
# Observed when one filled: image pulls failing with "no space left on device",
# then CRI-O losing its own state database, then the node going Ready=Unknown
# with "Kubelet stopped posting node status" - which reads like a network fault.
# The node sharing that VM was a control plane, so one full disk took out a
# control plane and a worker together while the cluster kept quorum and kept
# answering, and nothing pointed at disk.
#
# WHY THIS IS OPT-IN, AND MUST STAY THAT WAY
#
# The pinned 0% is not an oversight, and the reasoning in kubeadm.conf is
# right: a node's view of the filesystem is the HOST's, not its own share. With
# several nodes and the user's own machine behind one filesystem, 15% free
# means 15% of someone's laptop, and a threshold would fire for reasons that
# have nothing to do with the cluster - or never fire at all.
#
# What changed is not that reasoning but who is deploying. The config's own
# comment names the case where a threshold IS meaningful - "on a small
# dedicated VM, where one node is most of the host, it approximates real
# pressure" - and that is exactly how kinc is deployed when a cluster spans
# machines, one or two nodes per VM. Such a deployment knows something kinc
# cannot infer: that this filesystem is the node's.
#
# So this ships disabled. Unset, nothing is written, and the node behaves
# exactly as before. The operator asserts the topology by setting the value.
#
# Rendered as a kubelet drop-in rather than into kubeadm.conf, for the reason
# kinc-node-resources.sh documents at length: kubeadm owns and rewrites
# /var/lib/kubelet/config.yaml on init AND again on join from the uploaded
# ConfigMap, so anything written there is lost on a worker and frozen on a
# resumed cluster. A drop-in under --config-dir survives both, and runs on
# every boot so the setting can also be CHANGED or removed.
set -euo pipefail

DROPIN_DIR=/etc/kubernetes/kubelet.conf.d
DROPIN="${DROPIN_DIR}/21-kinc-node-disk.conf"

log() { echo "[kinc-node-disk] $*"; }

EVICTION="${KINC_NODE_EVICTION_HARD:-}"
GC_HIGH="${KINC_NODE_IMAGE_GC_HIGH:-}"
GC_LOW="${KINC_NODE_IMAGE_GC_LOW:-}"

# Nothing asked for means nothing written - and any previous render must still
# go, so that removing the variable removes the behaviour. Leaving the last one
# in place is the freezing bug kinc-node-resources.sh exists to avoid: a
# cluster would carry a threshold nobody asked for and no way to clear it.
if [[ -z "${EVICTION}${GC_HIGH}${GC_LOW}" ]]; then
    if [[ -f "$DROPIN" ]]; then
        rm -f "$DROPIN"
        log "no disk backstop asked for; removed the previous render"
    fi
    exit 0
fi

install -d -m 0755 "$DROPIN_DIR"

# The signals the kubelet actually understands. A typo is refused rather than
# rendered: the kubelet rejects an unknown eviction signal by refusing to
# start, which would present as a node that never joins rather than as the
# typo it is.
is_signal() {
    case "$1" in
        memory.available|nodefs.available|nodefs.inodesFree| \
        imagefs.available|imagefs.inodesFree| \
        pid.available) return 0 ;;
        *) return 1 ;;
    esac
}

# A percentage, or a resource quantity such as 1Gi. Both are what the kubelet
# accepts for an eviction threshold.
is_threshold() {
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)?%$ ]] && return 0
    [[ "$1" =~ ^[0-9]+([KMGTPE]i?)?$ ]] && return 0
    return 1
}

# REPLACES rather than merges. A kubelet config drop-in overwrites a map field
# whole, and the baked kubeadm.conf already sets all three nodefs/imagefs
# signals to 0%. So a drop-in naming only one signal does not leave the other
# two at 0% - it removes them, and they fall back to the kubelet's own
# defaults. State every signal you mean to set.
eviction_yaml=""
if [[ -n "$EVICTION" ]]; then
    IFS=',' read -r -a _pairs <<< "$EVICTION"
    for _p in "${_pairs[@]}"; do
        _p="${_p// /}"
        [[ -n "$_p" ]] || continue
        _sig="${_p%%=*}"; _val="${_p#*=}"
        if [[ "$_sig" == "$_p" || -z "$_val" ]]; then
            log "❌ KINC_NODE_EVICTION_HARD: '${_p}' is not signal=value"
            log "   Example: nodefs.available=10%,imagefs.available=10%,nodefs.inodesFree=5%"
            exit 1
        fi
        is_signal "$_sig" || {
            log "❌ KINC_NODE_EVICTION_HARD: '${_sig}' is not an eviction signal the kubelet knows"
            log "   One of: memory.available nodefs.available nodefs.inodesFree imagefs.available imagefs.inodesFree pid.available"
            exit 1; }
        is_threshold "$_val" || {
            log "❌ KINC_NODE_EVICTION_HARD: '${_val}' is not a percentage or a quantity"
            exit 1; }
        eviction_yaml="${eviction_yaml}  ${_sig}: \"${_val}\""$'\n'
    done
fi

if [[ -n "$GC_HIGH$GC_LOW" ]]; then
    for _v in "$GC_HIGH" "$GC_LOW"; do
        [[ -z "$_v" || "$_v" =~ ^[0-9]{1,3}$ ]] || {
            log "❌ image GC thresholds are whole percentages: got '${_v}'"
            exit 1; }
        [[ -z "$_v" ]] || (( _v <= 100 )) || {
            log "❌ image GC thresholds are percentages: got '${_v}'"
            exit 1; }
    done
    # The kubelet refuses to start when high is not above low, so catch it here
    # where the message can say which two numbers, rather than as a node that
    # never becomes Ready.
    if [[ -n "$GC_HIGH" && -n "$GC_LOW" ]] && (( GC_HIGH <= GC_LOW )); then
        log "❌ KINC_NODE_IMAGE_GC_HIGH (${GC_HIGH}) must be above KINC_NODE_IMAGE_GC_LOW (${GC_LOW})"
        log "   The kubelet refuses to start otherwise."
        exit 1
    fi
fi

tmp="${DROPIN}.tmp"
{
    echo "apiVersion: kubelet.config.k8s.io/v1beta1"
    echo "kind: KubeletConfiguration"
    if [[ -n "$eviction_yaml" ]]; then
        echo "evictionHard:"
        printf '%s' "$eviction_yaml"
    fi
    [[ -n "$GC_HIGH" ]] && echo "imageGCHighThresholdPercent: ${GC_HIGH}"
    [[ -n "$GC_LOW"  ]] && echo "imageGCLowThresholdPercent: ${GC_LOW}"
} > "$tmp"
mv -f "$tmp" "$DROPIN"

[[ -n "$eviction_yaml" ]] && log "eviction: ${EVICTION}"
[[ -n "$GC_HIGH$GC_LOW" ]] && log "image GC: high=${GC_HIGH:-unset} low=${GC_LOW:-unset}"
log "wrote ${DROPIN}"

# Say what the filesystem actually looks like, once, at boot.
#
# The third option in the issue this closes: even with everything above left
# off, the condition is invisible from the cluster - kubectl reports
# DiskPressure=False regardless, because the signal that would set it cannot
# fire. One line in the journal turns "kubelet stopped posting node status"
# into "this node is out of disk" for whoever reads it next.
if command -v df >/dev/null 2>&1; then
    log "filesystem: $(df -h /var 2>/dev/null | awk 'NR==2 { printf "%s used of %s (%s), %s free", $3, $2, $5, $4 }')"
fi
