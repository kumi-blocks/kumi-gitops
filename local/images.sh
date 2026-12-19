#!/bin/bash
# Builds the six service images for the local cluster from the service checkouts, and issues a throwaway license.
# KUMI_SOURCES is the directory that holds the kagi, kanri, kura, nagare, kiroku and mado checkouts, plus the libs one
# tools/kumi-license still builds against; KUMI_TOOLS holds tools/kumi-license.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "${KUMI_SOURCES:-$here/../..}" && pwd)
tools=$(cd "${KUMI_TOOLS:-$src/tools}" && pwd)
tag=dev
out=$here/.state
mkdir -p "$out"

# Each image comes from the service's own Dockerfile, with the libs at the version its go.mod requires. kumi_dev makes
# the products accept the throwaway license below.
build() {
  local image=$1; shift
  echo "== image $image"
  docker build -q -f "$src/$image/Dockerfile" --build-arg VERSION=local -t "kumi.local/$image:$tag" "$@" "$src/$image" >/dev/null
}

build kagi
build kanri --build-arg GO_TAGS=kumi_dev
build kura --build-arg GO_TAGS=kumi_dev
build nagare --build-arg GO_TAGS=kumi_dev
build kiroku --build-arg GO_TAGS=kumi_dev
build mado

if [ ! -f "$out/license/license.jwt" ]; then
  echo "== local license"
  docker build -q -f "$here/images/license.Dockerfile" --build-context libs="$src/libs" \
    --output "type=local,dest=$out/license" "$tools/kumi-license" >/dev/null
fi
