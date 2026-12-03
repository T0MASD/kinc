#!/bin/bash
# What the cluster-scoped provisioning in this image would install, as one id.
#
# kinc-postinit.sh creates objects that belong to the CLUSTER rather than to a
# node: the CNI, CoreDNS, kube-proxy's patch, the storage classes, and the
# kubelet ConfigMap it uploads. Those are installed once, by whichever node ran
# kubeadm init, and kinc-postinit.service used to be gated on a marker in
# /var/lib - which is a volume. So on a cluster that is resumed rather than
# rebuilt, that marker survives, postinit never runs again, and every one of
# those objects stays as the image that first built the cluster left it.
#
# This is the same shape kinc-node-resources.sh describes for the NODE-scoped
# half, and which it fixes by running on every boot. The cluster-scoped half
# cannot simply run every boot - it applies manifests and waits on readiness -
# so it runs when what it would install has changed, and this is how that is
# decided.
#
# The id is a hash of postinit's own inputs, not of the image:
#
#   - the kubeadm config that is actually in effect. The MOUNTED copy wins
#     where there is one, because setup_configuration() in kinc-preflight.sh
#     prefers it, and a consumer that mounts its own config changes what
#     `kubeadm init phase upload-config kubelet` uploads without the image
#     changing at all.
#   - the manifests postinit applies.
#   - kinc-postinit.sh itself, so a change in what it does counts.
#
# Deliberately NOT the image digest. An image rebuild that changes none of
# these - a package update, a new binary - would re-apply manifests and wait on
# rollouts for nothing. And deliberately not /etc/kinc/patches: those are read
# by kubeadm when it writes the static pods, not by postinit.
set -uo pipefail

CONFIG=/etc/kinc/kubeadm.conf
[ -f /etc/kinc/config/kubeadm.conf ] && CONFIG=/etc/kinc/config/kubeadm.conf

MARKER=/var/lib/kinc-initialized

current() {
    {
        cat "$CONFIG"
        cat /kinc/manifests/*.yaml
        cat /etc/kinc/scripts/kinc-postinit.sh
    } 2>/dev/null | sha256sum | cut -c1-16
}

case "${1:---print}" in
    --print)
        current
        ;;
    --write)
        # Written only after postinit has succeeded, by ExecStartPost. A failed
        # run leaves the previous id in place, so the next boot tries again.
        current > "$MARKER"
        ;;
    --is-current)
        # Exit 0 when this image's provisioning is already what the cluster has.
        # A marker that does not exist, or that an older kinc wrote as an empty
        # file, is not current - which is what makes the first boot after this
        # change re-provision once, on purpose.
        [ -s "$MARKER" ] || exit 1
        [ "$(cat "$MARKER")" = "$(current)" ]
        ;;
    *)
        echo "usage: $(basename "$0") [--print|--write|--is-current]" >&2
        exit 2
        ;;
esac
