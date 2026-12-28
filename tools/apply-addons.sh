#!/usr/bin/env bash
# Apply a running cluster's add-ons again: after fixing one that failed a deploy,
# after changing one, or after joining a control plane (kubeadm's join can reset
# what an add-on patched into its own objects, CoreDNS for one).
#
#   CLUSTER_NAME=<name> KINC_ADDONS_DIR=<dir> KINC_ADDONS="<a> <b>" ./tools/apply-addons.sh
#
# The same add-ons, contract and order as deploy.sh (lib-addons.sh). On the
# cluster's own host, the API's address and port are read from the control
# plane's quadlet, which is what the cluster was actually published with, so
# nothing about them is passed again.
#
# From anywhere else - a workstation that drives a remote kinc host, holding the
# helm and credentials the add-ons need - set KINC_ADDONS_KUBECONFIG to a
# kubeconfig that reaches the cluster, and no node is consulted.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tools/lib-addons.sh
. tools/lib-addons.sh

CLUSTER_NAME="${1:-${CLUSTER_NAME:-default}}"
if [ -z "${KINC_ADDONS:-}" ]; then
    echo "❌ KINC_ADDONS is empty: name the add-ons to apply (with KINC_ADDONS_DIR)" >&2
    exit 1
fi
validate_addons

if [ -n "${KINC_ADDONS_KUBECONFIG:-}" ]; then
    if [ ! -r "$KINC_ADDONS_KUBECONFIG" ]; then
        echo "❌ KINC_ADDONS_KUBECONFIG: '${KINC_ADDONS_KUBECONFIG}' is not a readable file" >&2
        exit 1
    fi
    apply_addons "$CLUSTER_NAME" "$KINC_ADDONS_KUBECONFIG"
    exit $?
fi

unit=~/.config/containers/systemd/kinc-${CLUSTER_NAME}-control-plane.container
if [ ! -f "$unit" ]; then
    echo "❌ No cluster '${CLUSTER_NAME}': ${unit} does not exist" >&2
    exit 1
fi
# PublishPort=<bind>:<port>:6443/tcp
pub=$(sed -n 's|^PublishPort=\(.*\):\([0-9]*\):6443/tcp$|\1 \2|p' "$unit" | head -1)
if [ -z "$pub" ]; then
    echo "❌ ${unit} publishes no API port (PublishPort=...:6443/tcp)" >&2
    exit 1
fi
read -r bind port <<< "$pub"

kc=$(mktemp)
trap 'rm -f "$kc"' EXIT
host_kubeconfig "$CLUSTER_NAME" "$bind" "$port" "$kc" || {
    echo "❌ Could not read kinc-${CLUSTER_NAME}-control-plane's kubeconfig: is it running?" >&2
    exit 1
}
apply_addons "$CLUSTER_NAME" "$kc"
