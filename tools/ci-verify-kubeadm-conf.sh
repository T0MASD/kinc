#!/usr/bin/env bash
# The kubeadm config a mounted-config cluster is deployed with
# (lib-kubeadm-conf.sh): the image's own, with only the cluster's name,
# control-plane name and subnets substituted, and KINC_KUBEADM_CONF honoured.
#
# Needs no cluster, so it fails in seconds rather than after a deploy - and it
# checks what a deploy cannot show: that nothing BUT those values differs from
# the image, and that the config names the kubeadm the image installs.
#
# Usage: ci-verify-kubeadm-conf.sh <image>
set -uo pipefail

IMAGE="$1"
# shellcheck source=tools/lib-kubeadm-conf.sh
. "$(dirname "$0")/lib-kubeadm-conf.sh"

fail=0
ok()  { echo "✅ $*"; }
bad() { echo "❌ $*"; fail=1; }

image_conf=$(podman run --rm --entrypoint cat "$IMAGE" /etc/kinc/kubeadm.conf)
got=$(cluster_kubeadm_conf "$IMAGE" c1 10.244.8.0/21 10.44.0.0/16) \
    || { echo "❌ cluster_kubeadm_conf failed"; exit 1; }

# The cluster's values are in.
for want in 'clusterName: kinc-c1' 'podSubnet: 10.244.8.0/21' \
            'serviceSubnet: 10.44.0.0/16' 'kinc-c1-control-plane'; do
    grep -qF -- "$want" <<<"$got" && ok "carries '${want}'" || bad "missing '${want}'"
done

# And nothing else changed: undo exactly those substitutions and the image's
# config must come back, comments and all.
back=$(sed -e 's/kinc-c1-control-plane/kinc-control-plane/g' \
           -e 's/clusterName: kinc-c1/clusterName: kinc/g' \
           -e 's|podSubnet: 10\.244\.8\.0/21|podSubnet: 10.244.0.0/16|g' \
           -e 's|serviceSubnet: 10\.44\.0\.0/16|serviceSubnet: 10.96.0.0/16|g' <<<"$got")
if [ "$back" = "$image_conf" ]; then
    ok "everything else is the image's config, line for line"
else
    bad "differs from the image's config beyond the cluster's values:"
    diff <(printf '%s\n' "$image_conf") <(printf '%s\n' "$back") | sed 's/^/    /' | head -20
fi

# The point of taking it from the image: it names the kubeadm the image has.
have=$(podman run --rm --entrypoint kubeadm "$IMAGE" version -o short)
want=$(sed -n 's/^kubernetesVersion: *//p' <<<"$got")
[ "$want" = "$have" ] && ok "kubernetesVersion ${want} is the image's kubeadm" \
                     || bad "kubernetesVersion ${want}, but the image has kubeadm ${have}"

# KINC_KUBEADM_CONF replaces the image's config, and a config that sets its
# own subnets keeps them.
own=$(mktemp)
trap 'rm -f "$own"' EXIT
sed 's|podSubnet: 10\.244\.0\.0/16|podSubnet: 10.50.0.0/16|' <<<"$image_conf" > "$own"
echo "# kinc-ci-override-marker" >> "$own"
over=$(KINC_KUBEADM_CONF="$own" cluster_kubeadm_conf "$IMAGE" c1 10.244.8.0/21 10.44.0.0/16)
grep -q 'kinc-ci-override-marker' <<<"$over" && ok "KINC_KUBEADM_CONF is used" \
                                              || bad "KINC_KUBEADM_CONF was ignored"
grep -q 'podSubnet: 10.50.0.0/16' <<<"$over" && ok "a config's own podSubnet is kept" \
                                              || bad "a config's own podSubnet was replaced"

if KINC_KUBEADM_CONF=/nonexistent/kubeadm.conf cluster_kubeadm_conf "$IMAGE" c1 a b >/dev/null 2>&1; then
    bad "a KINC_KUBEADM_CONF that is not a file was accepted"
else
    ok "a KINC_KUBEADM_CONF that is not a file is refused"
fi

exit $fail
