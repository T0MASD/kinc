#!/usr/bin/env bash
# The kubeadm config a mounted-config cluster is deployed with.
#
# It comes from the image being deployed, not from a copy in this repository.
# There used to be two - one baked into the image, one here to mount - and they
# drifted: a change landed in one and had to be mirrored into the other after
# the fact, and a CI check existed only to catch the next time. Taken from the
# image, the config always belongs to the kubeadm that image installs.
#
# KINC_KUBEADM_CONF names a file to use instead, for a config of your own.
#
# shellcheck shell=bash

# Prints the cluster's kubeadm config on stdout: the source config with the
# cluster's name, control-plane name and subnets substituted. The subnets are
# replaced only while the source still has the image's defaults, so a config
# that sets its own keeps them.
#
#   cluster_kubeadm_conf <image> <cluster> <pod-subnet> <service-subnet>
cluster_kubeadm_conf() {
    local image="$1" cluster="$2" pod="$3" svc="$4" src
    if [ -n "${KINC_KUBEADM_CONF:-}" ]; then
        [ -f "$KINC_KUBEADM_CONF" ] || {
            echo "❌ KINC_KUBEADM_CONF names '${KINC_KUBEADM_CONF}', which is not a file" >&2
            return 1; }
        src=$(cat "$KINC_KUBEADM_CONF")
    else
        src=$(podman run --rm --entrypoint cat "$image" /etc/kinc/kubeadm.conf) || {
            echo "❌ could not read /etc/kinc/kubeadm.conf from ${image}" >&2
            return 1; }
    fi
    [ -n "$src" ] || { echo "❌ the kubeadm config is empty" >&2; return 1; }
    printf '%s\n' "$src" | sed \
        -e "s/clusterName: kinc/clusterName: kinc-${cluster}/g" \
        -e "s/kinc-control-plane/kinc-${cluster}-control-plane/g" \
        -e "s|podSubnet: 10\.244\.0\.0/16|podSubnet: ${pod}|g" \
        -e "s|serviceSubnet: 10\.96\.0\.0/16|serviceSubnet: ${svc}|g"
}
