#!/bin/bash
# Builds the six service images for the local cluster from the service checkouts, and issues a throwaway license.
# KUMI_SOURCES is the directory that holds the kagi, kanri, kura, nagare, kiroku, mado and libs checkouts;
# KUMI_TOOLS holds tools/kumi-license.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "${KUMI_SOURCES:-$here/../..}" && pwd)
tools=$(cd "${KUMI_TOOLS:-$src/tools}" && pwd)
tag=${KUMI_IMAGE_TAG:-dev}
out=$here/.state
mkdir -p "$out"

build() {
  local image=$1 dockerfile=$2 context=$3; shift 3
  echo "== image $image"
  docker build -q -f "$here/images/$dockerfile" --build-context libs="$src/libs" -t "kumi.local/$image:$tag" "$@" "$context" >/dev/null
}

build kagi kagi.Dockerfile "$src/kagi"
build kanri go.Dockerfile "$src/kanri" --build-arg BIN=platform-kanri
build kura go.Dockerfile "$src/kura" --build-arg BIN=core-kura
build nagare go.Dockerfile "$src/nagare" --build-arg BIN=platform-nagare
build kiroku go.Dockerfile "$src/kiroku" --build-arg BIN=platform-kiroku
build mado mado.Dockerfile "$src/mado"

if [ ! -f "$out/license/license.jwt" ]; then
  echo "== local license"
  docker build -q -f "$here/images/license.Dockerfile" --build-context libs="$src/libs" \
    --output "type=local,dest=$out/license" "$tools/kumi-license" >/dev/null
fi
