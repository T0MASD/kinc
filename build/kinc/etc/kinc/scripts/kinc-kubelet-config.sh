#!/bin/bash
# Put this IMAGE's kubelet settings in front of the kubelet, on every boot.
#
# The kubelet reads /var/lib/kubelet/config.yaml, which kubeadm writes once - at
# init, and at join from the kubelet-config ConfigMap the control plane
# uploaded. /var is a volume. So on a cluster that is resumed rather than
# rebuilt, every KubeletConfiguration value in the image's kubeadm.conf is
# frozen at whatever the FIRST image set, and no amount of rebuilding the node
# changes it: the baked /var/lib/kubelet/config.yaml is masked by the volume,
# and kubeadm-init.service is gated on /var/lib/kubeadm-initialized and never
# runs again.
#
# Measured on a fleet of eight 2026-12-03. imageMaximumGCAge: 168h shipped in
# PR #71 and NOT ONE kubelet was running it - every node reported 0s, their
# cluster's ConfigMap dated from seven weeks before the image serving it, and
# nothing had ever collected an image. One node had 119 of them.
#
# kinc-node-resources.sh already solved this shape for the values it computes,
# by running every boot and writing a drop-in under --config-dir. This does the
# same for the values the image DECLARES. Numbered 10 so that 20-kinc-node-
# resources.conf still wins: those are measured from this machine, these are
# what the image asks for, and the machine is the better authority about itself.
set -euo pipefail

DROPIN_DIR=/etc/kubernetes/kubelet.conf.d
DROPIN="${DROPIN_DIR}/10-kinc-image-config.conf"

# The mounted copy wins, exactly as setup_configuration() in kinc-preflight.sh
# prefers it - a consumer that mounts its own kubeadm.conf has replaced the
# baked one whole, and its kubelet settings are the ones that should reach the
# kubelet.
CONFIG=/etc/kinc/kubeadm.conf
[[ -f /etc/kinc/config/kubeadm.conf ]] && CONFIG=/etc/kinc/config/kubeadm.conf

log() { echo "[kinc-kubelet-config] $*"; }

[[ -f "$CONFIG" ]] || { log "no kubeadm config at ${CONFIG}; nothing to render"; exit 0; }

mkdir -p "$DROPIN_DIR"

tmp="${DROPIN}.tmp"
if ! yq eval 'select(.kind == "KubeletConfiguration")' "$CONFIG" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    log "WARNING ${CONFIG} has no readable KubeletConfiguration; leaving the kubelet as it is"
    exit 0
fi

# An empty document means the config carries no KubeletConfiguration at all. A
# worker's join config is the case: writing an empty drop-in would be harmless
# but says nothing, and removing a previous render would quietly drop settings
# the node already has. Leave both alone.
if [[ ! -s "$tmp" ]] || ! grep -q 'kind:[[:space:]]*KubeletConfiguration' "$tmp"; then
    rm -f "$tmp"
    log "${CONFIG} declares no KubeletConfiguration; leaving ${DROPIN} as it is"
    exit 0
fi

# Refuse to hand the kubelet a placeholder. Nothing in KubeletConfiguration is
# substituted today - the placeholders live in InitConfiguration and
# ClusterConfiguration - but a value rendered literally here would be a setting
# silently wrong rather than absent, which is the harder failure to see.
if grep -qE '[A-Z_]+_PLACEHOLDER' "$tmp"; then
    rm -f "$tmp"
    log "WARNING ${CONFIG} leaves a placeholder inside KubeletConfiguration; not rendering"
    exit 0
fi

# Written whole and moved, so a kubelet starting concurrently reads either the
# previous render or this one, never half of one.
mv -f "$tmp" "$DROPIN"
log "wrote ${DROPIN} from ${CONFIG}"
