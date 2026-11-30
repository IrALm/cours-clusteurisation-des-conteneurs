#!/bin/sh
# Envoie environ 5 requêtes par seconde sur une URL et compte les erreurs.
# Ctrl+C (ou la fin des N requêtes) affiche le bilan.
#
#   scripts/hammer.sh http://localhost:8080/api/info
#   scripts/hammer.sh http://localhost:8080/api/poll 250    # s'arrête après 250 requêtes
#
# Une ligne par requête : heure, code HTTP, puis version et réplique (/api/info)
# ou total des votes (/api/poll). Le code 000 veut dire « pas de réponse ».

url=${1:?usage: $0 <url> [nombre de requêtes]}
max=${2:-0}
delay=${DELAY:-0.2}

total=0
ok=0
errors=0

summary() {
  echo
  echo "Total: $total requests, $ok OK, $errors errors"
  exit 0
}
trap summary INT TERM

while [ "$max" -eq 0 ] || [ "$total" -lt "$max" ]; do
  out=$(curl -s -m 2 -w '\n%{http_code}' "$url")
  code=$(printf '%s\n' "$out" | tail -n 1)
  body=$(printf '%s\n' "$out" | sed '$d')

  total=$((total + 1))
  case $code in
    2??) ok=$((ok + 1)) ;;
    *)   errors=$((errors + 1)) ;;
  esac

  version=$(printf '%s' "$body" | sed -n 's/.*"version": *"\([^"]*\)".*/\1/p')
  replica=$(printf '%s' "$body" | sed -n 's/.*"hostname": *"\([^"]*\)".*/\1/p')
  votes=$(printf '%s' "$body" | sed -n 's/.*"total": *\([0-9]*\).*/\1/p')

  line="$(date +%T) $code"
  [ -n "$version" ] && line="$line $version $replica"
  [ -n "$votes" ] && line="$line total=$votes"
  echo "$line"

  sleep "$delay"
done
summary
