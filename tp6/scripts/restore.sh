#!/bin/sh
# Restaure une sauvegarde dans la base, avec une tâche ponctuelle (replicated-job).
#   scripts/restore.sh                                     # la plus récente
#   scripts/restore.sh quickpoll-20261130-150655.dump      # un fichier précis
# À lancer sur un manager. La tâche tourne sur le nœud backup=true (celui du volume).
set -eu
file=${1:-}

docker service rm restore >/dev/null 2>&1 || true
docker service create --name restore --mode replicated-job --detach=false \
  --network quickpoll_back \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint node.labels.backup==true \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  --env FILE="$file" \
  postgres:17-alpine sh -c 'export PGPASSWORD="$(cat /run/secrets/db_password)";
    f=${FILE:+/backups/$FILE}; f=${f:-$(ls -1t /backups/*.dump | head -1)};
    echo "restoring $f";
    pg_restore -h db -U quickpoll -d quickpoll --clean --if-exists "$f" && echo "restore OK"' >/dev/null
docker service logs --raw restore
docker service ls --filter name=restore
docker service rm restore >/dev/null
