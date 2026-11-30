#!/bin/sh
# Sauvegarde à la demande, sans attendre le service backup (tâche ponctuelle pg_dump).
#   scripts/backup-now.sh            # écrit /backups/quickpoll-manual-<date>.dump
set -eu
docker service rm backup-now >/dev/null 2>&1 || true
docker service create --name backup-now --mode replicated-job --detach=false \
  --network quickpoll_back \
  --secret source=quickpoll_db_password,target=db_password \
  --constraint node.labels.backup==true \
  --mount type=volume,source=quickpoll_backups,target=/backups \
  postgres:17-alpine sh -c 'export PGPASSWORD="$(cat /run/secrets/db_password)";
    f=/backups/quickpoll-manual-$(date +%Y%m%d-%H%M%S).dump;
    pg_dump -h db -U quickpoll -d quickpoll -Fc -f "$f.tmp" && mv "$f.tmp" "$f" && echo "saved $f"' >/dev/null
docker service logs --raw backup-now
docker service rm backup-now >/dev/null
