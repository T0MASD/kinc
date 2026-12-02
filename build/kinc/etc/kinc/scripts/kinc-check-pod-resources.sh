#!/usr/bin/env bash
# Refuse a control plane this node cannot carry.
#
# kinc-node-resources.sh computes what the node may offer and makes the kubelet
# advertise it honestly. Nothing checked the other direction: a static pod in
# /etc/kubernetes/manifests may carry a memory limit larger than the allocatable
# the same node advertises, and when it does the limit is unreachable. The node
# runs out of memory before the container approaches its cgroup limit, so the
# kernel kills the process rather than the cgroup throttling it.
#
# What makes that expensive is how it presents. The apiservers rotate through
# unhealthy instead of staying down, so every client sees intermittent failure
# and each one looks like its own bug - 'no route to host' in Argo, sidecars
# losing their lease, 'TLS handshake timeout' from kubectl. None of them name
# memory. Worse, a Prometheus query for OOMKilled can come back EMPTY during
# the incident, because kube-state-metrics is restarting in the same churn, and
# an empty result reads as "no OOMKills".
#
# The numbers are knowable at boot, so this says it at boot.
#
# Two faults, refused for different reasons. A memory LIMIT above allocatable
# is the one above: unreachable, so the kernel kills instead of the cgroup
# throttling. The sum of memory REQUESTS above allocatable is not that at all -
# nothing is killed, because the kubelet admits a static pod whatever it asks
# for - it means the node's own control plane wants more than the node has, so
# every pod the scheduler sends here lands on memory already spoken for.
#
# Usage:
#   kinc-check-pod-resources.sh [--manifests DIR] [--allocatable-bytes N] [--warn]
#
#   --warn   report and exit 0. Used on the every-boot path, where a cluster
#            that is already running should not be taken down by this check -
#            see the call site in kinc-node-resources.sh for why.
#
# Both overrides exist so this is testable without a cluster: tools/ci-verify-
# pod-resources.sh runs it inside the image against fixture manifests.
set -euo pipefail

MANIFEST_DIR=/etc/kubernetes/manifests
DROPIN=/etc/kubernetes/kubelet.conf.d/20-kinc-node-resources.conf
ALLOCATABLE=""
WARN_ONLY=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --manifests)          MANIFEST_DIR="$2"; shift 2 ;;
        --allocatable-bytes)  ALLOCATABLE="$2";  shift 2 ;;
        --dropin)             DROPIN="$2";       shift 2 ;;
        --warn)               WARN_ONLY=true;    shift ;;
        *) echo "[kinc-check-pod-resources] unknown argument: $1" >&2; exit 2 ;;
    esac
done

log() { echo "[kinc-check-pod-resources] $*"; }

# Kubernetes quantity -> bytes, with KUBERNETES' units rather than systemd's.
#
# This is the one place in kinc where G and Gi must NOT mean the same thing.
# Elsewhere kinc deliberately reads both as binary, because KINC_NODE_MEMORY
# feeds a systemd cgroup limit and systemd's K/M/G are 1024-based. Here the
# input is a Kubernetes manifest, where 1G is 10^9 and 1Gi is 2^30 - a 7%
# difference, which is exactly the size of the margin this check is looking
# for. Reading a manifest with systemd's units would make the check wrong in
# the direction that matters: it would under-read every limit and pass the
# borderline cases it exists to catch.
k8s_bytes() {
    local v="${1:-}"
    [[ -n "$v" && "$v" != "null" ]] || return 1
    case "$v" in
        *[0-9])        printf '%s\n' "$v" ;;                      # plain bytes
        *Ki|*Mi|*Gi|*Ti|*Pi|*Ei) numfmt --from=iec "${v%i}" ;;     # binary
        *K|*M|*G|*T|*P|*E)       numfmt --from=si  "$v"     ;;     # decimal
        *m)            awk -v v="${v%m}" 'BEGIN { printf "%d\n", (v + 999) / 1000 }' ;;
        *)             return 1 ;;
    esac
}

mi() { awk -v b="${1:-0}" 'BEGIN { printf "%.0f", b / 1048576 }'; }

# Allocatable, from the same two facts the kubelet uses: the machine's memory
# and what kinc reserved out of it. Recomputed here rather than read back from
# the API, because at the point this runs on a first boot there is no API yet -
# the manifests are written and the kubelet has not started.
if [[ -z "$ALLOCATABLE" ]]; then
    _total_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
    ALLOCATABLE=$(( _total_kb * 1024 ))
    if [[ -f "$DROPIN" ]] && command -v yq >/dev/null 2>&1; then
        for _k in systemReserved kubeReserved; do
            _r=$(yq eval ".${_k}.memory // \"\"" "$DROPIN" 2>/dev/null || true)
            if _rb=$(k8s_bytes "$_r" 2>/dev/null); then
                ALLOCATABLE=$(( ALLOCATABLE - _rb ))
            fi
        done
    fi
fi

if [[ ! -d "$MANIFEST_DIR" ]]; then
    # A first boot reaches this before kubeadm has written anything. Nothing to
    # check is not a failure.
    exit 0
fi

shopt -s nullglob
manifests=( "$MANIFEST_DIR"/*.yaml "$MANIFEST_DIR"/*.yml )
shopt -u nullglob
(( ${#manifests[@]} )) || exit 0

if ! command -v yq >/dev/null 2>&1; then
    log "⚠️  yq not available; cannot read static pod manifests, skipping"
    exit 0
fi

log "allocatable on this node: $(mi "$ALLOCATABLE")Mi"

violations=0
sum_requests=0
request_faults=0

for m in "${manifests[@]}"; do
    pod=$(yq eval '.metadata.name // ""' "$m" 2>/dev/null || true)
    [[ -n "$pod" ]] || pod="$(basename "$m")"

    # One line per container: name|limit|request. Written as explicit string
    # concatenation rather than @tsv so it behaves the same whichever yq is
    # installed, and `// ""` turns an absent resources block into empty fields
    # instead of the string "null".
    while IFS='|' read -r cname climit crequest; do
        [[ -n "${cname:-}" ]] || continue
        # yq separates documents with '---'. A single kubeadm manifest is one
        # document, but a hand-written one need not be, and the separator would
        # otherwise be read as a container with no limits.
        [[ "$cname" != "---" ]] || continue

        if lb=$(k8s_bytes "${climit:-}" 2>/dev/null); then
            if (( lb > ALLOCATABLE )); then
                log "❌ ${pod}/${cname}: memory limit ${climit} ($(mi "$lb")Mi) exceeds allocatable $(mi "$ALLOCATABLE")Mi"
                log "   This limit can never be reached. The node runs out of memory first and the"
                log "   kernel OOM-kills the container, which surfaces as unrelated client errors."
                violations=$(( violations + 1 ))
            fi
        elif [[ -n "${climit:-}" ]]; then
            log "⚠️  ${pod}/${cname}: memory limit '${climit}' is not a quantity this can read"
        fi

        if rb=$(k8s_bytes "${crequest:-}" 2>/dev/null); then
            sum_requests=$(( sum_requests + rb ))
        fi
    done < <(yq eval '.spec.containers[] | (.name // "") + "|" + (.resources.limits.memory // "") + "|" + (.resources.requests.memory // "")' "$m" 2>/dev/null || true)
done

# The sum of requests fails for a different reason than a limit does, and the
# distinction is worth keeping: nothing here is OOM-killed. Static pods are
# admitted by the kubelet whatever they request. But a node whose own control
# plane asks for more memory than the node has is a node that cannot host a
# control plane - every pod the scheduler sends here afterwards is placed
# against memory already spoken for, and the scheduler cannot see it.
#
# A tight fit is not this. A control plane sized to be exactly a control plane
# reports requests just under allocatable and passes; only exceeding refuses.
#
# The figure is the manifests present when this runs, which on the init path is
# not all of them: kinc-kubeadm-init.sh writes the scheduler's manifest last,
# after the kubelet is up, to keep it from starting before its own RBAC exists.
# So init sees etcd, the API server and the controller manager, and the first
# boot after that sees all four. The count is logged for that reason.
if (( sum_requests > ALLOCATABLE )); then
    log "❌ static pod memory requests total $(mi "$sum_requests")Mi against allocatable $(mi "$ALLOCATABLE")Mi"
    log "   This node is too small to host a control plane: its own static pods ask"
    log "   for more memory than the node has, so nothing scheduled here can fit."
    request_faults=1
fi

if (( violations > 0 || request_faults > 0 )); then
    if $WARN_ONLY; then
        if (( violations > 0 )); then
            log "⚠️  ${violations} static pod memory limit(s) above allocatable - not failing on this path"
        fi
        if (( request_faults > 0 )); then
            log "⚠️  static pod memory requests exceed allocatable - not failing on this path"
        fi
        exit 0
    fi
    if (( violations > 0 )); then
        log "❌ refusing to start the kubelet with ${violations} unreachable memory limit(s)"
        log "   Raise the node's memory (KINC_NODE_MEMORY) or lower the limit in the patch"
        log "   that set it. A limit above allocatable is never honoured, only OOM-killed."
    fi
    if (( request_faults > 0 )); then
        log "   Raise the node's memory (KINC_NODE_MEMORY), or lower the requests in the"
        log "   patches that set them - /etc/kinc/patches by default."
    fi
    exit 1
fi

log "✅ ${#manifests[@]} static pod manifest(s) read; every memory limit fits inside"
log "   allocatable, and requests total $(mi "$sum_requests")Mi of $(mi "$ALLOCATABLE")Mi"
