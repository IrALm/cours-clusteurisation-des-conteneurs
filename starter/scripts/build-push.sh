#!/bin/sh
# Construit une image QuickPoll et la pousse dans le registre du cluster.
#
#   scripts/build-push.sh front 1.0
#   scripts/build-push.sh api 2.0
#   scripts/build-push.sh api 2.1 broken     # /api/health répond 503
#
# REGISTRY change le registre (défaut 127.0.0.1:5000).
set -eu

svc=${1:?usage: $0 <front|api> <version> [broken]}
version=${2:?usage: $0 <front|api> <version> [broken]}
variant=${3:-}

case $svc in
  front|api) ;;
  *) echo "service inconnu : $svc (front ou api)" >&2; exit 1 ;;
esac

broken=0
[ "$variant" = broken ] && broken=1

root=$(cd "$(dirname "$0")/.." && pwd)
image="${REGISTRY:-127.0.0.1:5000}/quickpoll-$svc:$version"

docker build -t "$image" \
  --build-arg VERSION="$version" \
  --build-arg BROKEN="$broken" \
  "$root/app/$svc"
docker push "$image"
echo "poussée : $image"
