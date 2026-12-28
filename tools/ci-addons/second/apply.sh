#!/usr/bin/env bash
# CI add-on: fails unless the first one already ran, then records itself.
set -euo pipefail
kubectl -n kube-public get configmap kinc-ci-addons >/dev/null
kubectl -n kube-public patch configmap kinc-ci-addons --type=merge \
    -p "{\"data\":{\"second\":\"$(basename "$ADDON_DIR")\"}}"
