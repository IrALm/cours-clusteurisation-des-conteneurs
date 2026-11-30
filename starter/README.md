# Kit de départ QuickPoll

Je n'avais pas le kit de départ du cours, alors je l'ai refait à partir de ce que décrivent les sujets des TP 3 à 7 : mêmes noms de fichiers, mêmes commandes, mêmes sorties. Si le kit officiel arrive, il suffit de le mettre à la place de ce dossier.

```
starter/
├── app/
│   ├── api/      API Python (port 8000) : /api/health, /api/info, /api/poll, /api/vote
│   └── front/    nginx : la page, /healthz, et /api/* envoyé à l'API
├── compose.yml   l'application sur une seule machine (point de départ du TP3)
├── lab/
│   └── compose.yml   3 nœuds Docker-in-Docker : manager1, worker1, worker2
└── scripts/
    ├── build-push.sh   build + push d'une image dans le registre du cluster
    └── hammer.sh       5 requêtes/s sur une URL, puis le bilan des erreurs
```

## L'application

Trois tiers : `front` (nginx) → `api` (Python) → `db` (PostgreSQL 17). Le sondage pose une seule question, avec trois réponses possibles.

L'API se règle avec des variables d'environnement :

| Variable | Défaut | Rôle |
|---|---|---|
| `APP_VERSION` | celle du build | renvoyée par `/api/info` |
| `WARMUP_SECONDS` | 3 | l'API attend ce temps avant d'ouvrir son port |
| `DRAIN_SECONDS` | 5 | après un `SIGTERM`, temps laissé aux requêtes en cours avant de s'arrêter |
| `NODE_NAME` | `?` | le nœud, à passer depuis la stack (`{{.Node.Hostname}}`) |
| `DB_HOST`, `DB_NAME`, `DB_USER` | `db`, `quickpoll`, `quickpoll` | connexion à la base |
| `DB_PASSWORD_FILE` ou `DB_PASSWORD` | | le mot de passe (le fichier est relu à chaque connexion) |

`/api/health` ne vérifie que le processus, pas la base. Si la base tombe, Swarm ne doit pas tuer les API en boucle. L'image construite avec `broken` répond 503 sur cette route.

L'image de l'API n'a pas `curl`. Pour un healthcheck, il faut passer par Python :

```sh
python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=2)"
```

## Sur une seule machine

```console
$ docker compose up -d --build
$ curl -s http://localhost:8080/api/info
{"version": "1.0", "hostname": "0cbcb25a6b46", "node": "?", "db": "up"}
$ docker compose down -v
```

## Le lab

```console
$ docker compose -f lab/compose.yml up -d
$ docker exec -it manager1 sh
```

Dans `manager1`, le kit est monté sur `/work` et le dépôt de TP entier sur `/repo`. Les ports 8080, 8081 et 8082 de `manager1` sont publiés sur la machine.

Sur mon PC, deux choses étaient déjà prises : d'anciens conteneurs `worker1` et `worker2`, et le port 8081 (Keycloak). Le fichier accepte donc un préfixe et des ports de remplacement :

```console
$ LAB_PREFIX=lab- LAB_PORT_8081=18081 docker compose -f lab/compose.yml up -d
$ docker exec -it lab-manager1 sh
```

Les noms d'hôte restent `manager1`, `worker1` et `worker2`. Ce sont eux que Swarm affiche.

Sous Git Bash, il faut `export MSYS_NO_PATHCONV=1`. Sinon `docker exec … ls /work` devient `C:/Program Files/Git/work`.

## Les scripts

```console
$ scripts/build-push.sh front 1.0
$ scripts/build-push.sh api 2.1 broken
$ scripts/hammer.sh http://localhost:8080/api/info
15:03:36 200 1.0 quickpoll_api.2
^C
Total: 4 requests, 4 OK, 0 errors
```

`hammer.sh` accepte un nombre de requêtes en 2e argument, et s'arrête tout seul une fois ce nombre atteint (`hammer.sh <url> 250`). `DELAY=0.5` ralentit le rythme.

Le fichier `.gitattributes` force les fins de ligne LF : avec `core.autocrlf=true` sous Windows, les scripts recevraient sinon des CRLF et ne tourneraient plus dans les conteneurs.
