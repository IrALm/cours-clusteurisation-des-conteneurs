#!/bin/sh
# Envoie N votes (défaut 10), un toutes les DELAY secondes, et note l'heure et le code HTTP de chacun.
#   scripts/vote.sh 10
#   DELAY=0.5 scripts/vote.sh 0 > votes.txt     # 0 = sans fin, pour mesurer un RPO
url=${URL:-http://localhost:8080/api/vote}
n=${1:-10}
delay=${DELAY:-0.2}
options="swarm kubernetes nomad"
i=0
trap 'echo "envoyés: $i"; exit 0' TERM INT
while [ "$n" -eq 0 ] || [ "$i" -lt "$n" ]; do
  i=$((i + 1))
  opt=$(echo $options | cut -d' ' -f$((i % 3 + 1)))
  code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' -d "{\"option\":\"$opt\"}" "$url")
  echo "$(date +%T) vote $i $opt $code"
  sleep "$delay"
done
echo "envoyés: $i"
