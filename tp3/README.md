# TP3 – Une stack multi-tiers

Date : 30/11/2026

QuickPoll tourne sur le cluster du TP2 (lab DinD : `manager1` + 2 workers), en trois tiers : `front` (nginx) → `api` (Python) → `db` (PostgreSQL). Les fichiers :

| Fichier | Contenu |
|---|---|
| [stack.yml](stack.yml) | la stack, tirée de `starter/compose.yml` |
| [.gitignore](.gitignore) | exclut `db_password.txt` |

Les commandes sont lancées dans `manager1` (`docker exec -it lab-manager1 sh`). Le kit y est monté dans `/work` et le dépôt dans `/repo`, donc ce dossier est `/repo/tp3`. Les `curl` sont faits depuis Windows, sur `localhost:8080`, que le lab redirige vers le 8080 de manager1.

## Construire, déployer, vérifier

```sh
# 1. le registre (déjà là depuis le TP2, avec son volume)
docker service ls --filter name=registry

# 2. les images
cd /work
scripts/build-push.sh front 1.0
scripts/build-push.sh api 1.0

# 3. le secret (une seule fois, sur ma machine, dans tp3/) et l'étiquette de la base
openssl rand -hex 16 > db_password.txt
docker node update --label-add db=true manager1

# 4. le déploiement
cd /repo/tp3
docker stack deploy -c stack.yml quickpoll

# 5. les vérifications
docker stack services quickpoll
docker stack ps quickpoll
curl -s http://localhost:8080/api/info
```

### Les images

```console
$ scripts/build-push.sh front 1.0
ERROR: failed to build: failed to solve: nginx:1.27-alpine: failed to resolve source metadata for docker.io/library/nginx:1.27-alpine: unexpected status from HEAD request to https://registry-1.docker.io/v2/library/nginx/manifests/1.27-alpine: 429 Too Many Requests
```

Premier essai raté : les nœuds du lab ne sont pas connectés à Docker Hub, et la limite de téléchargements anonymes était atteinte (`429`). C'est exactement ce que le sujet voulait éviter avec le `docker login`. Ma machine, elle, arrivait à télécharger. J'ai donc copié les images de base depuis Windows vers manager1, au lieu de mettre mon compte Docker Hub dans le lab :

```console
$ docker save python:3.13-slim nginx:1.27-alpine postgres:17-alpine | docker exec -i lab-manager1 docker load
Loaded image: python:3.13-slim
Loaded image: nginx:1.27-alpine
Loaded image: postgres:17-alpine
```

Ensuite, ça passe :

```console
$ scripts/build-push.sh front 1.0
39c2ddfd6010: Pushed
1.0: digest: sha256:98a6e948286cd9f3fd081728ccaad9608fb18de73b6641bbd685120322a36db5 size: 856
poussée : 127.0.0.1:5000/quickpoll-front:1.0
$ scripts/build-push.sh api 1.0
40748add9f4f: Pushed
1.0: digest: sha256:374f280942c6106b919a07f40bbf63ae0d398f5a46df78b7551e05a45dc73467 size: 856
poussée : 127.0.0.1:5000/quickpoll-api:1.0
[worker1] $ docker pull 127.0.0.1:5000/quickpoll-api:1.0
Status: Downloaded newer image for 127.0.0.1:5000/quickpoll-api:1.0
127.0.0.1:5000/quickpoll-api:1.0
```

Le script ne fait qu'un `docker build -t 127.0.0.1:5000/quickpoll-<service>:<version>` avec `--build-arg VERSION=…`, suivi d'un `docker push`. Les workers ne construisent rien : ils téléchargent l'image depuis le registre, comme le montre le `pull` sur worker1.

`postgres:17-alpine` ne passe pas par notre registre. Ça marche quand même, parce que la base est placée sur manager1, qui a l'image en local. Au déploiement, Docker affiche d'ailleurs un avertissement (`could not be accessed on a registry to record its digest`), toujours à cause du `429`.

### Le fichier de stack

Ce que j'ai changé par rapport au `compose.yml` du kit :

- **Supprimé** : `build` (Swarm ne construit pas, il lance des images qui existent déjà dans un registre), `container_name` (il y a plusieurs répliques, donc un nom fixe n'a pas de sens), `restart` (remplacé par `deploy.restart_policy`) et `depends_on` (ignoré par Swarm, qui démarre tout en même temps). Ce dernier ne pose pas de problème ici : l'API ne se connecte à la base qu'au moment d'une requête et ne plante pas si elle n'est pas encore là. Au pire, elle répond 503 quelques secondes.
- **Mot de passe** : la variable `POSTGRES_PASSWORD: quickpoll` en clair est devenue un secret (`secrets.db_password.file: ./db_password.txt`). La base lit `POSTGRES_PASSWORD_FILE`, l'API `DB_PASSWORD_FILE`, et les deux pointent sur `/run/secrets/db_password`.
- **Réseaux** : `front` (front ↔ api) et `back` (api ↔ db), en `overlay`. Le front n'est pas sur `back`, donc il ne peut pas joindre la base.
- **Placement** : l'API va sur `node.role == worker` avec `max_replicas_per_node: 2`, et la base sur `node.labels.db == true`.
- **`hostname: "{{.Service.Name}}.{{.Task.Slot}}"` et `NODE_NAME: "{{.Node.Hostname}}"`** : ce sont des modèles que Swarm remplit pour chaque tâche. Ça donne `quickpoll_api.2` sur `worker1`, au lieu d'un ID de conteneur illisible.
- **Ressources** : des limites et des réservations pour chaque service. Les réservations sont faibles, parce que les 3 nœuds partagent la mémoire de mon PC. L'API a 128 Mo au maximum et 64 Mo réservés. La base a 512 Mo au maximum et 256 Mo réservés, pour que Postgres ait de la marge.
- **`restart_policy`** : `on-failure` pour le front et l'API, avec 5 essais au plus sur 60 s, pour qu'une image cassée ne redémarre pas en boucle sans fin. La base est en `any`, parce qu'elle doit revenir quoi qu'il arrive.

Le secret ne se voit pas dans les variables d'environnement. C'est un fichier en lecture seule dans le conteneur :

```console
[worker1] $ docker exec <conteneur api> sh -c 'ls -l /run/secrets; hostname; env | grep -E "NODE_NAME|DB_"'
total 4
-r--r--r-- 1 root root 34 Nov 30 14:25 db_password
quickpoll_api.2
DB_NAME=quickpoll
NODE_NAME=worker1
DB_PASSWORD_FILE=/run/secrets/db_password
DB_HOST=db
DB_USER=quickpoll
```

### Le déploiement

```console
$ docker stack deploy -c stack.yml quickpoll
Creating network quickpoll_front
Creating network quickpoll_back
Creating secret quickpoll_db_password
Creating service quickpoll_api
Creating service quickpoll_db
Creating service quickpoll_front
$ docker stack services quickpoll
ID             NAME              MODE         REPLICAS               IMAGE                                PORTS
kgqq726m03hg   quickpoll_api     replicated   3/3 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
0f5ij20vgxe6   quickpoll_db      replicated   1/1                    postgres:17-alpine
zp0m9mmyqngu   quickpoll_front   replicated   2/2                    127.0.0.1:5000/quickpoll-front:1.0   *:8080->80/tcp
$ docker stack ps quickpoll
ID             NAME                IMAGE                                NODE       DESIRED STATE   CURRENT STATE            ERROR     PORTS
pvcycghpzwhq   quickpoll_api.1     127.0.0.1:5000/quickpoll-api:1.0     worker1    Running         Running 23 seconds ago
jbay7y24m7l7   quickpoll_api.2     127.0.0.1:5000/quickpoll-api:1.0     worker1    Running         Running 23 seconds ago
5pzm7teqtlj6   quickpoll_api.3     127.0.0.1:5000/quickpoll-api:1.0     worker2    Running         Running 20 seconds ago
ueoqxc78isuu   quickpoll_db.1      postgres:17-alpine                   manager1   Running         Running 22 seconds ago
d508oaile2jw   quickpoll_front.1   127.0.0.1:5000/quickpoll-front:1.0   worker1    Running         Running 22 seconds ago
vn666gmqr1jg   quickpoll_front.2   127.0.0.1:5000/quickpoll-front:1.0   manager1   Running         Running 23 seconds ago
$ docker network ls --filter driver=overlay
NETWORK ID     NAME              DRIVER    SCOPE
aidbj52x0pf1   ingress           overlay   swarm
ijwxntvr25gj   quickpoll_back    overlay   swarm
g4yhrhauwpzj   quickpoll_front   overlay   swarm
```

Les points de la section « Vérifier » sont bons : aucune API sur manager1, la base sur le nœud `db=true` (manager1), et deux réseaux overlay préfixés `quickpoll_`. Le secret est créé par la stack sous le nom `quickpoll_db_password`.

Quelques votes, puis `/api/info` six fois :

```console
$ curl -s http://localhost:8080/api/poll
{"question": "Quel orchestrateur pour la prod ?", "results": [{"id": "swarm", "label": "Docker Swarm", "votes": 3}, {"id": "kubernetes", "label": "Kubernetes", "votes": 1}, {"id": "nomad", "label": "Nomad", "votes": 1}], "total": 5}
$ for i in 1 2 3 4 5 6; do curl -s http://localhost:8080/api/info; echo; done
{"version": "1.0", "hostname": "quickpoll_api.3", "node": "worker2", "db": "up"}
{"version": "1.0", "hostname": "quickpoll_api.3", "node": "worker2", "db": "up"}
{"version": "1.0", "hostname": "quickpoll_api.1", "node": "worker1", "db": "up"}
{"version": "1.0", "hostname": "quickpoll_api.1", "node": "worker1", "db": "up"}
{"version": "1.0", "hostname": "quickpoll_api.2", "node": "worker1", "db": "up"}
{"version": "1.0", "hostname": "quickpoll_api.2", "node": "worker1", "db": "up"}
```

Les réponses arrivent par paires, et il m'a fallu un moment pour comprendre pourquoi. Il y a deux niveaux de répartition. Le routing mesh envoie mes requêtes en alternance vers front.1 puis front.2. Ensuite, chaque nginx appelle l'adresse virtuelle de `api`, et chaque conteneur front a sa propre table de répartition, donc son propre tour. front.1 envoie vers api.3, puis front.2 envoie aussi vers api.3, parce que c'est également son premier choix. Puis les deux passent à api.1, et ainsi de suite. Sur 6 requêtes, chaque API en reçoit bien 2.

Dans le navigateur, le pied de page affiche `API 1.0 · réplique quickpoll_api.3 · nœud worker2 · base up` et change au fil des rafraîchissements.

Attention : sous Git Bash, `openssl rand -hex 16 > db_password.txt` écrit une fin de ligne Windows (`\r\n`). Ici, ça ne gênait ni Postgres ni l'API, mais ça m'a coûté une sauvegarde ratée au TP5 (voir `tp5/README.md`). J'ai retiré le `\r` ensuite avec `tr -d '\r'`.

`db_password.txt` est bien ignoré par Git :

```console
$ git status --short --ignored tp3
?? tp3/
!! tp3/db_password.txt
```

## Étape 6 – Mettre à l'épreuve

### Passer l'API à 5 répliques

```console
$ docker service scale quickpoll_api=5
4/5: no suitable node (max replicas per node limit exceed; scheduling constrain…
$ docker service ls --filter name=quickpoll_api
ID             NAME            MODE         REPLICAS               IMAGE                              PORTS
kgqq726m03hg   quickpoll_api   replicated   4/5 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
$ docker service ps quickpoll_api
NAME              NODE      CURRENT STATE                ERROR
quickpoll_api.1   worker1   Running about a minute ago
quickpoll_api.2   worker1   Running about a minute ago
quickpoll_api.3   worker2   Running about a minute ago
quickpoll_api.4             Pending 40 seconds ago       "no suitable node (max replicas per node limit exceed; scheduling constraints not satisfied on 1 node)"
quickpoll_api.5   worker2   Running 39 seconds ago
```

**4 répliques tournent sur 5.** L'API n'a le droit d'aller que sur les workers (il y en a 2), et pas plus de 2 par nœud, soit 4 places au maximum. La 5e tâche reste en `Pending`, et le message explique les deux raisons : la limite par nœud est atteinte sur les workers, et la contrainte n'est pas satisfaite sur 1 nœud (manager1). Elle n'est pas en erreur : elle attend qu'une place se libère, par exemple l'arrivée d'un troisième worker.

`docker service scale` ne rend pas la main tant que le service n'a pas convergé. Je l'ai donc lancé avec un `timeout`, d'où le `context canceled` à la fin.

### Drainer worker1

Je suis revenu à 3 répliques, puis j'ai lancé `hammer.sh` sur `/api/info` depuis Windows avant de drainer worker1.

```console
$ docker service scale quickpoll_api=3
$ docker service ps quickpoll_api --filter desired-state=running
quickpoll_api.1 worker1 Running about a minute ago
quickpoll_api.2 worker1 Running about a minute ago
quickpoll_api.3 worker2 Running about a minute ago
15:27:15 $ docker node update --availability drain worker1
$ docker service ps quickpoll_api
NAME                  NODE      DESIRED STATE   CURRENT STATE                ERROR
quickpoll_api.1                 Running         Pending 15 seconds ago       "no suitable node (1 node not …"
 \_ quickpoll_api.1   worker1   Shutdown        Shutdown 5 seconds ago
quickpoll_api.2       worker2   Running         Running 4 seconds ago
 \_ quickpoll_api.2   worker1   Shutdown        Shutdown 5 seconds ago
quickpoll_api.3       worker2   Running         Running about a minute ago
$ docker stack services quickpoll
ID             NAME              MODE         REPLICAS               IMAGE                                PORTS
kgqq726m03hg   quickpoll_api     replicated   2/3 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
0f5ij20vgxe6   quickpoll_db      replicated   1/1                    postgres:17-alpine
zp0m9mmyqngu   quickpoll_front   replicated   2/2                    127.0.0.1:5000/quickpoll-front:1.0   *:8080->80/tcp
$ docker stack ps quickpoll --filter desired-state=running
quickpoll_api.1  Pending 15 seconds ago
quickpoll_api.2 worker2 Running 5 seconds ago
quickpoll_api.3 worker2 Running about a minute ago
quickpoll_db.1 manager1 Running about a minute ago
quickpoll_front.1 worker2 Running 11 seconds ago
quickpoll_front.2 manager1 Running about a minute ago
```

Les deux API de worker1 sont arrêtées. Une seule peut être recréée, sur worker2, parce que worker2 a déjà api.3 et ne peut en prendre que 2. L'autre reste en `Pending`, puisque le seul autre nœud est le manager, qui est interdit. L'API passe donc à **2/3**. Le front qui était sur worker1 est parti sur worker2 : lui n'a pas de contrainte.

**Le site répond encore**, avec 2 API au lieu de 3. Mais pas sans à-coups. Voici un extrait de `hammer.sh` :

```
15:27:14 200 1.0 quickpoll_api.1
15:27:15 200 1.0 quickpoll_api.1
15:27:24 200 1.0 quickpoll_api.3
15:27:25 200 1.0 quickpoll_api.3
15:27:26 200 1.0 quickpoll_api.3
15:27:26 502
15:27:27 502
15:27:27 200 1.0 quickpoll_api.3
15:27:28 200 1.0 quickpoll_api.3
15:27:29 502
15:27:29 502
15:27:33 200 1.0 quickpoll_api.3
15:27:34 502
15:27:34 502
15:27:35 200 1.0 quickpoll_api.2
...
Total: 66 requests, 60 OK, 6 errors
```

Les 6 erreurs sont des `502 Bad Gateway`, renvoyées par nginx quand l'API qu'il appelle ne répond pas. L'API attend 3 secondes avant d'ouvrir son port (`WARMUP_SECONDS`). Or Swarm la considère `Running` dès que le conteneur démarre et l'ajoute tout de suite dans la répartition. Pendant ces 3 secondes, une partie des requêtes tombe sur une API qui n'écoute pas encore. Les dernières (15:27:34) correspondent au retour sur worker1, juste après la réactivation. Un healthcheck réglerait ça : c'est le sujet du TP4.

Il y a aussi un trou de 9 secondes sans aucune ligne entre 15:27:15 et 15:27:24, au moment du drain. Je ne l'explique pas complètement. Je pense que ce sont des requêtes bloquées sur le front de worker1 pendant son arrêt. `hammer.sh` ne fait d'ailleurs que 2 requêtes par seconde environ sous Git Bash au lieu de 5, parce que lancer `curl` coûte cher sous Windows.

### Réactiver worker1

```console
15:27:31 $ docker node update --availability active worker1
$ docker service ps quickpoll_api --filter desired-state=running
NAME              NODE      CURRENT STATE
quickpoll_api.1   worker1   Running 11 seconds ago
quickpoll_api.2   worker2   Running 18 seconds ago
quickpoll_api.3   worker2   Running 2 minutes ago
$ docker stack services quickpoll
ID             NAME              MODE         REPLICAS               IMAGE                                PORTS
kgqq726m03hg   quickpoll_api     replicated   3/3 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
...
```

La tâche `Pending` est tout de suite placée sur worker1 et l'API revient à **3/3**. Au TP2, les tâches ne revenaient pas sur le nœud réactivé, mais ce n'est pas le même cas : ici, une tâche attendait une place. Swarm ne déplace pas ce qui tourne, mais il place dès que possible ce qui attend. Le front, lui, reste sur worker2.

## Bonus

### Spread sur une zone

J'ai posé une étiquette `zone` sur les nœuds, en faisant comme si manager1 et worker1 étaient dans la même salle :

```console
$ docker node update --label-add zone=a manager1
$ docker node update --label-add zone=a worker1
$ docker node update --label-add zone=b worker2
```

Puis j'ai ajouté au front, dans `stack.yml` :

```yaml
placement:
  preferences:
    - spread: node.labels.zone
```

Redéployer ne déplace pas les tâches qui tournent déjà (`UpdateStatus` reste à `null`). Le changement s'applique aux prochaines tâches placées. Je l'ai vu en montant à 4 répliques :

```console
$ docker service scale quickpoll_front=4
$ docker service ps quickpoll_front --filter desired-state=running --format '{{.Name}} {{.Node}}'
quickpoll_front.1 worker2
quickpoll_front.2 manager1
quickpoll_front.3 worker1
quickpoll_front.4 worker2
```

Il y a 2 tâches en zone a (manager1, worker1) et 2 en zone b. worker2 en porte deux à lui seul, parce qu'il est le seul de sa zone. Sans la préférence, Swarm répartit par nœud. Je m'attendais donc plutôt à 2 / 1 / 1, soit 3 tâches en zone a (je ne l'ai pas testé). Avec 2 répliques, on a toujours une tâche par zone : si une « salle » tombe, le front survit. Je suis ensuite revenu à 2.

### Adminer

```console
$ docker service create --name adminer --network quickpoll_back \
    --publish 8082:8080 --constraint node.hostname==manager1 adminer:5
```

(J'ai chargé l'image `adminer:5` depuis ma machine, pour la même raison de `429`, et je l'ai donc contrainte sur manager1.)

Sur `http://localhost:8082` (serveur `db`, utilisateur `quickpoll`, le mot de passe du fichier), j'arrive sur `Schema: public - db - Adminer` et je vois la table `votes`. Le service n'est que sur `back`, mais il est publié sur le routing mesh, donc joignable depuis **n'importe quel nœud** et depuis l'extérieur.

En production, ce serait une porte d'entrée directe sur la base, protégée uniquement par le mot de passe de la base. Tout l'intérêt d'avoir isolé la base sur `back` disparaît. Et Adminer est une application web de plus, avec ses propres failles. J'ai supprimé le service tout de suite après (`docker service rm adminer`). Si on en a besoin, on le lance quelques minutes, ou on passe par un tunnel SSH.

### Supprimer et redéployer la stack

```console
avant : "total": 5
$ docker stack rm quickpoll
Removing service quickpoll_api
Removing service quickpoll_db
Removing service quickpoll_front
Removing secret quickpoll_db_password
Removing network quickpoll_front
Removing network quickpoll_back
$ docker volume ls --filter name=quickpoll
DRIVER    VOLUME NAME
local     quickpoll_db-data
$ docker stack deploy -c stack.yml quickpoll
...
après : "total": 5
```

Les votes sont toujours là. `docker stack rm` supprime les services, les réseaux et le secret, mais **jamais les volumes**. `quickpoll_db-data` est resté sur manager1. Au redéploiement, la base retombe sur manager1 grâce à l'étiquette `db=true`, retrouve son volume et ses données. Si l'étiquette avait été sur un autre nœud, on aurait eu une base vide. C'est le sujet du TP5.

Le secret, lui, est recréé à partir de `db_password.txt`. Si j'avais régénéré ce fichier entre-temps, la base, qui est déjà initialisée, aurait gardé l'ancien mot de passe, et l'API aurait été refusée.
