#!/usr/bin/env bash
#
# Assert that postinit re-runs when what it would install has changed, and only
# then.
#
# Usage: ci-verify-provisioning-id.sh [cluster]
#
# kinc-postinit.service used to be gated on ConditionPathExists=! against
# /var/lib/kinc-initialized. /var is a volume, so that marker asks "has this
# node ever run postinit" and keeps answering yes for as long as the state disk
# lives. For a consumer whose clusters are RESUMED rather than rebuilt - the
# case tools/ci-verify-image-change-restart.sh was written for - that means the
# CNI, CoreDNS, kube-proxy's patch, the storage classes and the uploaded kubelet
# ConfigMap all stay as the image that FIRST built the cluster left them, no
# matter how many images the nodes have run since. Measured on one such fleet:
# the kubelet ConfigMap was seven weeks older than the image serving it, and
# three manifest fixes shipped in that window had reached nothing.
#
# kinc-provisioning-id.sh replaces that question with "would this image install
# what the cluster already has". This checks both answers are reachable: an
# unchanged image is a no-op, a changed one is not.
set -euo pipefail

CLUSTER="${1:-default}"
CP="kinc-${CLUSTER}-control-plane"
ID=/etc/kinc/scripts/kinc-provisioning-id.sh
MANIFEST=/kinc/manifests/default-storage.yaml

x() { podman exec "$CP" "$@"; }
gen() { podman exec "$CP" env KUBECONFIG=/etc/kubernetes/admin.conf \
            kubectl -n kube-system get "$1" -o jsonpath='{.metadata.generation}'; }

echo "=== ${CLUSTER}: postinit re-runs on a changed image and not otherwise ==="

# 1. A cluster that has just been provisioned is current, and the marker holds
#    the id rather than being the empty file an older kinc touched.
x "$ID" --is-current \
    || { echo "❌ a freshly provisioned cluster does not report itself current"; exit 1; }
marker=$(x cat /var/lib/kinc-initialized)
printed=$(x "$ID" --print)
[ -n "$marker" ] && [ "$marker" = "$printed" ] \
    || { echo "❌ marker is '${marker}', provisioning id is '${printed}'"; exit 1; }
echo "✅ provisioned, and the marker records which provisioning: ${printed}"

# 2. Change what postinit would install. A comment is enough and is exactly the
#    point: the id is over postinit's INPUTS, so any change to them counts,
#    which is the only way a resumed cluster can learn that it is behind.
x cp "$MANIFEST" "${MANIFEST}.ci-backup"
x sh -c "echo '# ci-verify-provisioning-id' >> $MANIFEST"
if x "$ID" --is-current; then
    x mv "${MANIFEST}.ci-backup" "$MANIFEST"
    echo "❌ a changed manifest still reports current - a resumed cluster would never re-provision"
    exit 1
fi
echo "✅ a changed manifest is not current"

# 3. And the unit then actually runs, rather than being skipped by a condition.
kp_before=$(gen daemonset/kube-proxy)
dns_before=$(gen deployment/coredns)
x systemctl reset-failed kinc-postinit.service 2>/dev/null || true
if ! x systemctl restart kinc-postinit.service; then
    x mv "${MANIFEST}.ci-backup" "$MANIFEST"
    echo "❌ kinc-postinit failed on the changed image"
    x journalctl -u kinc-postinit.service --no-pager -n 40 || true
    exit 1
fi
x "$ID" --is-current \
    || { x mv "${MANIFEST}.ci-backup" "$MANIFEST"
         echo "❌ postinit ran but did not record the new provisioning id"; exit 1; }
echo "✅ postinit re-ran and recorded the new id"

# It re-provisioned without rolling anything, which is the #70 guarantee holding
# on this path too: a re-run that rolled kube-proxy on every node is what made
# the old failure expensive rather than merely wrong.
kp_after=$(gen daemonset/kube-proxy)
dns_after=$(gen deployment/coredns)
x mv "${MANIFEST}.ci-backup" "$MANIFEST"
[ "$kp_after" = "$kp_before" ] \
    || { echo "❌ kube-proxy generation ${kp_before} -> ${kp_after}: the re-run rolled it"; exit 1; }
[ "$dns_after" = "$dns_before" ] \
    || { echo "❌ coredns generation ${dns_before} -> ${dns_after}: the re-run rolled it"; exit 1; }
echo "✅ nothing rolled"

# 4. Back to the shipped manifest, the id is the original again - so the id
#    follows content and not merely "something was edited once".
[ "$(x "$ID" --print)" = "$printed" ] \
    || { echo "❌ restoring the manifest did not restore the id"; exit 1; }

# 5. With a current id the unit is a no-op: it starts, exits 0, and says so.
#
# Two restarts, and the first is not redundant. Restoring the manifest moved the
# id again, so the marker now records the edited one - the first restart brings
# the cluster back to the shipped provisioning and writes that id, and only the
# second meets a cluster that is already current.
x systemctl restart kinc-postinit.service \
    || { echo "❌ kinc-postinit failed re-provisioning back to the shipped manifest"; exit 1; }
x systemctl restart kinc-postinit.service \
    || { echo "❌ kinc-postinit failed when already current"; exit 1; }
x journalctl -u kinc-postinit.service --no-pager -n 20 \
    | grep -q "already provisioned by this image" \
    || { echo "❌ a current cluster did not take the early exit"
         x journalctl -u kinc-postinit.service --no-pager -n 20 || true; exit 1; }
echo "✅ an unchanged image is a no-op"

echo "=== ${CLUSTER}: provisioning id behaves ==="
