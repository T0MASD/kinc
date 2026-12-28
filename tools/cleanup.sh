#!/bin/bash
set -euo pipefail

echo "🧹 kinc Rootless Cluster Cleanup"
echo "================================"

# Configuration: Cluster name, as an argument or CLUSTER_NAME.
#
# The argument used to be ignored: "cleanup.sh cluster01" cleaned the default
# cluster and said so, and cluster01 was left running. CI called it that way
# for its second cluster.
CLUSTER_NAME="${1:-${CLUSTER_NAME:-default}}"
echo "🏷️  Cleaning up cluster: $CLUSTER_NAME"

STATE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/kinc/${CLUSTER_NAME}"

# Every node of this cluster, control plane and workers alike. Worker names are
# discovered from the quadlets on disk rather than from a count, so a cleanup
# after a partial deploy still finds them.
NODES=(kinc-${CLUSTER_NAME}-control-plane)
for f in ~/.config/containers/systemd/kinc-${CLUSTER_NAME}-w*.container; do
    [ -e "$f" ] || continue
    NODES+=("$(basename "$f" .container)")
done
echo "🧩 Nodes: ${NODES[*]}"

echo "Stopping user services..."
for node in "${NODES[@]}"; do
    systemctl --user stop ${node}.service ${node}-var-data-volume.service \
        ${node}-etc-kubernetes-volume.service 2>/dev/null || true
done
systemctl --user stop kinc-${CLUSTER_NAME}-var-data-volume.service kinc-${CLUSTER_NAME}-config-volume.service \
    kinc-${CLUSTER_NAME}-etc-kubernetes-volume.service 2>/dev/null || true
# The network outlives its containers, so it is stopped after them.
systemctl --user stop kinc-${CLUSTER_NAME}-network.service 2>/dev/null || true

# systemctl stop returns once the stop job has finished, so a unit still active
# now did not stop - it is not slow. Said, and cleanup carries on: what follows
# removes the containers by force either way.
for node in "${NODES[@]}"; do
    systemctl --user is-active --quiet "${node}.service" \
        && echo "⚠️  ${node}.service is still active after stop; its container is removed below"
done

# Force kill any remaining pasta processes
pkill -f "pasta.*6443" 2>/dev/null || true
echo "✅ Services stopped"

echo "Removing containers..."
for node in "${NODES[@]}"; do
    podman rm -f "$node" 2>/dev/null || true
done
echo "✅ Containers removed"

echo "Removing volumes..."
for node in "${NODES[@]}"; do
    podman volume rm "${node}-var-data" "${node}-etc-kubernetes" 2>/dev/null || true
done
podman volume rm kinc-${CLUSTER_NAME}-var-data kinc-${CLUSTER_NAME}-config \
    kinc-${CLUSTER_NAME}-etc-kubernetes 2>/dev/null || true

# The cluster's PersistentVolumes. Removed with the cluster, like its other
# volumes - export it first if the data matters:
#   podman volume export kinc-${CLUSTER_NAME}-storage > storage.tar
podman volume rm kinc-${CLUSTER_NAME}-storage 2>/dev/null || true
echo "✅ Volumes removed"

echo "Removing cluster network..."
podman network rm -f kinc-${CLUSTER_NAME} 2>/dev/null || true
echo "✅ Network removed"

# The CA and the rendered join configs. They are the cluster's, so they go with
# it: a redeploy under the same name mints a new CA and renders new configs.
# Each node's image store lives under here too, and its layer directories are
# owned by the container's mapped UIDs - an unprivileged rm cannot touch them
# and stops at "Permission denied", leaving the store behind. Removing it from
# inside the user namespace that owns it is the only thing that works.
#
# A store left behind is not cosmetic: the next deploy mounts it again, and a
# half-removed store is one whose layers.json no longer describes what is on
# disk. So this asserts the directory is gone rather than hoping.
echo "Removing cluster state..."
if [ -d "${STATE_DIR}" ]; then
    podman unshare rm -rf "${STATE_DIR}"
fi
if [ -e "${STATE_DIR}" ]; then
    echo "❌ ${STATE_DIR} survived removal - a later deploy would reuse it"
    exit 1
fi
echo "✅ Cluster state removed"

echo "Removing Quadlet files..."
# The glob also matches the user's per-node drop-in directories (kinc-<cluster>-<node>.container.d), which are
# theirs to keep. rm deletes every file it can and fails only on those, so the guard preserves them and stops
# that failure aborting the cleanup under set -e.
rm -f ~/.config/containers/systemd/kinc-${CLUSTER_NAME}-*.* 2>/dev/null || true
# The network unit is kinc-<cluster>.network, with no dash for the glob above to
# match. Left behind, it named a network that no longer existed and kept a unit
# of the removed cluster in user systemd.
rm -f ~/.config/containers/systemd/kinc-${CLUSTER_NAME}.network
# Asserted rather than hoped, as the state above is: a unit left here still
# generates a service for a cluster that no longer exists. Only files count - the drop-in
# directories the glob also matches are the user's to keep.
_left=$(find ~/.config/containers/systemd -maxdepth 1 -type f \
          \( -name "kinc-${CLUSTER_NAME}-*.*" -o -name "kinc-${CLUSTER_NAME}.network" \) 2>/dev/null || true)
if [ -n "$_left" ]; then
    echo "❌ Quadlet files survived removal:"
    echo "$_left"
    exit 1
fi
rm -f ~/.config/systemd/user/kinc-${CLUSTER_NAME}.slice
echo "✅ Quadlet files removed"

echo "Reloading user systemd..."
systemctl --user daemon-reload
systemctl --user reset-failed 2>/dev/null || true
echo "✅ User systemd reloaded"

echo
echo "🎯 Complete cleanup commands (for reference):"
echo "  systemctl --user stop kinc-${CLUSTER_NAME}-control-plane.service kinc-${CLUSTER_NAME}-var-data-volume.service kinc-${CLUSTER_NAME}-config-volume.service"
echo "  podman rm -f kinc-${CLUSTER_NAME}-control-plane"
echo "  podman volume rm kinc-${CLUSTER_NAME}-var-data kinc-${CLUSTER_NAME}-config kinc-${CLUSTER_NAME}-etc-kubernetes"
echo "  rm -f ~/.config/containers/systemd/kinc-${CLUSTER_NAME}-*.* ~/.config/containers/systemd/kinc-${CLUSTER_NAME}.network"
echo "  systemctl --user daemon-reload"
echo
echo "✅ Rootless cleanup complete!"
