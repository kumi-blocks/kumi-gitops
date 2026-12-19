#!/bin/bash
# Deletes the local k3d cluster with all its volumes, and the mirrors. The images and the license stay for the next up.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
k3d cluster delete "${KUMI_CLUSTER:-kumi}"
rm -rf "$here/.state/git" "$here/.state/kubeconfig"
