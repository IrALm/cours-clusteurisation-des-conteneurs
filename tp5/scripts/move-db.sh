#!/bin/sh
# Déménage la base d'un nœud à un autre sans perdre de vote.
#   scripts/move-db.sh manager1 worker2
# À lancer sur le manager, depuis tp5/.
set -eu
from=${1:?usage: $0 <nœud actuel> <nouveau nœud>}
to=${2:?usage: $0 <nœud actuel> <nouveau nœud>}
api_replicas=$(docker service inspect quickpoll_api --format '{{.Spec.Mode.Replicated.Replicas}}')
t() { date +%T; }

echo "$(t) 1. plus aucune écriture : l'API passe à 0 réplique"
docker service scale --detach=false quickpoll_api=0 >/dev/null

echo "$(t) 2. sauvegarde à la demande"
saved=$(sh scripts/backup-now.sh | sed -n 's/.*saved \/backups\///p')
echo "        $saved"

echo "$(t) 3. étiquette db=true : $from -> $to"
docker node update --label-rm db "$from" >/dev/null
docker node update --label-add db=true "$to" >/dev/null

echo "$(t) 4. attente d'une base saine sur $to"
until docker service ps quickpoll_db --filter desired-state=running \
        --format '{{.Node}} {{.CurrentState}}' | grep -q "^$to Running"; do
  sleep 1
done

echo "$(t) 5. restauration de $saved"
sh scripts/restore.sh "$saved" | grep -E "restoring|restore OK"

echo "$(t) 6. l'API revient à $api_replicas répliques"
docker service scale --detach=false quickpoll_api="$api_replicas" >/dev/null

echo "$(t) terminé"
