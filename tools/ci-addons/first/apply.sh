#!/usr/bin/env bash
# CI add-on: creates the ConfigMap the second one needs, so the pair proves order.
# Idempotent, as every add-on must be: apply, not create.
set -euo pipefail
kubectl -n kube-public create configmap kinc-ci-addons \
    --from-literal=first="$KINC_CLUSTER_NAME" --dry-run=client -o yaml | kubectl apply -f -
