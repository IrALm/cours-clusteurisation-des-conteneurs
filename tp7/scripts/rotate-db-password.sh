#!/bin/sh
# Rotation du mot de passe de la base, sans perdre de vote.
#   scripts/rotate-db-password.sh quickpoll_db_password quickpoll_db_password_v2
# Prérequis : le nouveau secret existe déjà (docker secret create … ) et stack.yml
# l'utilise déjà (source: db_password_v2, target: db_password).
# À lancer sur le manager, depuis tp7/.
set -eu
old=${1:?usage: $0 <ancien secret> <nouveau secret>}
new=${2:?usage: $0 <ancien secret> <nouveau secret>}
t() { date +%T; }

# 1. La base d'abord : Postgres ne relit pas POSTGRES_PASSWORD_FILE une fois
#    initialisée, il faut changer le mot de passe du rôle en SQL.
#    On se connecte avec l'ancien mot de passe, par le réseau, comme l'API.
echo "$(t) 1. ALTER ROLE dans la base"
docker service rm pw-rotate >/dev/null 2>&1 || true
docker service create --name pw-rotate --mode replicated-job --detach=false \
  --network quickpoll_back \
  --secret source="$old",target=old --secret source="$new",target=new \
  postgres:17-alpine sh -c 'export PGPASSWORD="$(cat /run/secrets/old)";
    echo "ALTER ROLE quickpoll PASSWORD :'"'"'pw'"'"';" |
    psql -h db -U quickpoll -d quickpoll -v ON_ERROR_STOP=1 -v pw="$(cat /run/secrets/new)"' >/dev/null
docker service logs --raw pw-rotate
docker service rm pw-rotate >/dev/null

# 2. Tout de suite l'API, toutes les répliques d'un coup (start-first) : à partir
#    d'ici, celles qui ont l'ancien mot de passe sont refusées par la base.
echo "$(t) 2. l'API passe sur $new"
docker service update --detach=false --quiet \
  --secret-rm "$old" --secret-add source="$new",target=db_password \
  --update-parallelism 0 --update-delay 0s --update-monitor 5s quickpoll_api

# 3. Le reste (base, sauvegarde) suit le fichier de stack.
echo "$(t) 3. stack deploy (db, backup, et l'API retrouve ses réglages de mise à jour)"
docker stack deploy --detach=false -c stack.yml quickpoll 2>&1 | grep -E "^Updating|rollback" || true

# 4. Plus personne n'utilise l'ancien secret : on le supprime.
echo "$(t) 4. suppression de $old"
docker secret rm "$old"
echo "$(t) terminé"
