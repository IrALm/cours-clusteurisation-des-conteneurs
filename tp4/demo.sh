#!/bin/sh
# Démo de soutenance : met à jour l'API pendant que hammer.sh tourne, puis affiche le bilan.
#
#   ./demo.sh 2.0          # mise à jour normale, on attend 0 erreur
#   ./demo.sh 2.1          # version cassée, on attend un rollback et 0 erreur
#
# À lancer sur le manager, depuis le dossier tp4/. URL et KIT se changent par variables.
set -u

version=${1:?usage: $0 <version de l API>}
url=${URL:-http://localhost:8080/api/info}
kit=${KIT:-/work}
log=/tmp/demo-hammer.txt

echo "== avant : $(curl -s "$url")"

"$kit/scripts/hammer.sh" "$url" > "$log" 2>&1 &
hammer=$!
sleep 3

echo "== $(date +%T) déploiement de l'API $version"
API_VERSION=$version docker stack deploy --detach=false -c stack.yml quickpoll 2>&1 \
  | grep -E "rollback|converged|paused" | sort -u
sleep 3

# TERM et pas INT : un processus lancé avec & dans un script ignore SIGINT
kill -TERM "$hammer"
wait "$hammer" 2>/dev/null

echo "== $(date +%T) terminé"
docker service inspect --format '{{json .UpdateStatus}}' quickpoll_api
echo "== versions vues pendant la démo :"
awk '/^[0-9]/ && NF >= 4 { print "   " $3 }' "$log" | sort | uniq -c
grep -v " 200 " "$log" | grep -v "^Total" | grep . | head -5
tail -n 1 "$log"
