# TP4 – Mettre à jour sans interruption

Date : 30/11/2026

Le but est de passer l'API de 1.0 à 2.0 sans une seule requête en erreur, puis de déployer une version cassée (2.1) et de laisser Swarm revenir seul en arrière.

| Fichier | Contenu |
|---|---|
| [stack.yml](stack.yml) | la stack du TP3, plus les healthchecks, `update_config`, `rollback_config` et `API_VERSION` |
| [demo.sh](demo.sh) | la démo de soutenance (bonus) |
| [.gitignore](.gitignore) | exclut `db_password.txt` (copié depuis `tp3/`, hors Git) |

## Mes mesures

| Étape | Ce que je fais | Requêtes | Erreurs |
|---|---|---|---|
| 2 | `docker service update --image …:2.0`, sans healthcheck ni stratégie | 324 | **20** (toutes en `502`) |
| 5 | `API_VERSION=2.0 docker stack deploy`, avec healthchecks et `start-first` | 470 | **0** |
| 6 | `API_VERSION=2.1` (cassée), puis rollback automatique | 473 | **0** |
| bonus | 1.0 → 2.0 avec `DRAIN_SECONDS=0` et `stop_grace_period: 1s` | 221 | 0 |
| bonus | front 1.0 → 1.1 (nouvelle couleur) | 133 | 0 |

### Où tourne `hammer.sh`

Au TP3, je lançais `hammer.sh` depuis Git Bash sous Windows. Il n'arrivait qu'à 2 requêtes par seconde, parce que lancer `curl` coûte cher sous Windows. Pour ce TP, où on compte les erreurs, je l'ai donc lancé **dans `manager1`**, sur `http://localhost:8080`, ce qui passe par le routing mesh comme une requête de l'extérieur. Il fallait d'abord installer `curl`, qui n'est pas dans l'image `docker:dind` :

```console
$ docker exec lab-manager1 apk add -q curl
$ docker exec lab-manager1 sh -c 'cd /work && scripts/hammer.sh http://localhost:8080/api/info > /tmp/h5.txt 2>&1 & echo $! > /tmp/hammer.pid'
...
$ docker exec lab-manager1 sh -c 'kill -TERM $(cat /tmp/hammer.pid)'
```

On obtient environ 4,5 requêtes par seconde. Les heures des extraits sont celles du conteneur, en UTC (une heure de moins que mon PC).

Un piège que j'ai rencontré : pour arrêter `hammer.sh`, `Ctrl+C` (SIGINT) ne marche pas quand il est lancé en arrière-plan avec `&` depuis un script. Un shell non interactif fait ignorer SIGINT à ses processus d'arrière-plan, et un `trap` ne peut pas le rétablir. Il faut envoyer TERM, que `hammer.sh` intercepte aussi. Avant ça, j'avais essayé `pkill -f hammer.sh`, qui a tué la commande `sh -c` qui le lançait, puisque sa ligne de commande contient aussi « hammer.sh ».

## La procédure de mise à jour, pas à pas

Sur le manager, dans `tp4/` :

```sh
# 1. construire et pousser la nouvelle version
cd /work && scripts/build-push.sh api 2.0 && cd /repo/tp4

# 2. vérifier que la stack actuelle est saine (toutes les tâches "healthy")
docker stack services quickpoll
docker service ps quickpoll_api --filter desired-state=running

# 3. lancer la sonde dans un autre terminal
scripts/hammer.sh http://localhost:8080/api/info

# 4. déployer la nouvelle version et attendre la fin
API_VERSION=2.0 docker stack deploy --detach=false -c stack.yml quickpoll

# 5. contrôler le résultat
docker service inspect --format '{{json .UpdateStatus}}' quickpoll_api   # "completed" ou "rollback_completed"
curl -s http://localhost:8080/api/info                                   # la version servie
```

Si `UpdateStatus` vaut `rollback_completed`, la nouvelle version a été refusée et l'ancienne tourne toujours. On regarde alors `docker service ps --no-trunc quickpoll_api`, puis les journaux de la tâche refusée. Pour revenir en arrière à la main, mieux vaut redéployer avec l'ancienne version (`API_VERSION=1.0 docker stack deploy …`) que lancer `docker service rollback`. On verra à l'étape 7 pourquoi.

## 1. Deux nouvelles versions

```console
$ cd /work
$ scripts/build-push.sh api 2.0
poussée : 127.0.0.1:5000/quickpoll-api:2.0
$ scripts/build-push.sh api 2.1 broken
poussée : 127.0.0.1:5000/quickpoll-api:2.1
$ wget -qO- http://127.0.0.1:5000/v2/quickpoll-api/tags/list
{"name":"quickpoll-api","tags":["1.0","2.0","2.1"]}
```

## 2. La mise à jour naïve

La stack du TP3 tourne : aucun healthcheck, et la stratégie de mise à jour par défaut (une tâche à la fois, `stop-first`, aucun délai).

```console
14:42:45 $ docker service update --image 127.0.0.1:5000/quickpoll-api:2.0 quickpoll_api
verify: Service quickpoll_api converged
14:43:21 (fin)
```

Extrait de `hammer.sh` :

```
14:42:54 200 1.0 quickpoll_api.3
14:42:55 200 1.0 quickpoll_api.3
14:42:55 502
14:42:55 502
14:42:55 200 1.0 quickpoll_api.3
14:42:56 200 1.0 quickpoll_api.2
14:42:56 200 1.0 quickpoll_api.2
14:42:56 502
14:42:56 502
14:42:56 200 1.0 quickpoll_api.2
14:42:57 200 1.0 quickpoll_api.2
14:42:57 502
14:42:57 502
...
14:42:59 200 2.0 quickpoll_api.1
...
Total: 324 requests, 304 OK, 20 errors
```

**20 erreurs, toutes en `502 Bad Gateway`**, en trois paquets d'environ 4 secondes : un par réplique remplacée (14:42:55, 14:43:05 et 14:43:15).

Elles viennent de là :
1. En `stop-first`, Swarm arrête l'ancienne tâche, puis lance la nouvelle.
2. Sans healthcheck, la nouvelle tâche est considérée comme prête (`Running`) dès que son conteneur démarre, et Swarm l'ajoute aussitôt derrière l'adresse virtuelle de `api`.
3. Mais l'API met 3 secondes à ouvrir son port (`WARMUP_SECONDS`). Pendant ce temps, les connexions que nginx lui envoie sont refusées, et nginx répond `502` (il n'a pas pu parler à l'API).

Les erreurs arrivent par deux, parce que les deux fronts tombent chacun leur tour sur la tâche qui démarre (j'en ai parlé au TP3). Avec 3 répliques, environ une requête sur trois échoue pendant ces quelques secondes.

## 3 et 4. Healthchecks et stratégie de mise à jour

Les ajouts dans [stack.yml](stack.yml) :

```yaml
  api:
    image: 127.0.0.1:5000/quickpoll-api:${API_VERSION:-1.0}
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=2)"]
      interval: 5s
      timeout: 3s
      retries: 3
      start_period: 10s
    stop_grace_period: 15s
    deploy:
      update_config:
        parallelism: 1
        delay: 5s
        order: start-first
        monitor: 15s
        failure_action: rollback
      rollback_config:
        parallelism: 0        # 0 = toutes les répliques d'un coup
        order: start-first
```

- Le healthcheck passe par Python, parce que l'image n'a pas `curl`. `urlopen` lève une exception sur un code 503, donc Python sort avec le code 1 et le test échoue.
- `start_period: 10s` est plus long que les 3 s de démarrage : pendant ce délai, un échec ne compte pas.
- `stop_grace_period: 15s` : à l'arrêt, l'API reçoit SIGTERM, finit ses requêtes pendant 5 s (`DRAIN_SECONDS`) puis s'arrête. 15 s laisse de la marge avant le SIGKILL.
- Le front utilise `wget -q -O /dev/null http://127.0.0.1/healthz`, et la base `pg_isready -U quickpoll -d quickpoll`. J'ai aussi mis le front en `start-first`.

**Pourquoi la base reste en `stop-first`.** En `start-first`, Swarm lancerait un deuxième Postgres avant d'arrêter le premier. Les deux tourneraient sur le même nœud (`db=true`) et sur le **même volume** `db-data`. Postgres refuse normalement de démarrer sur un dossier déjà utilisé, grâce à son fichier `postmaster.pid`, et la nouvelle tâche échouerait. Si ce verrou ne jouait pas, ce serait pire encore : deux serveurs qui écrivent les mêmes fichiers, donc une base corrompue. Pour une base, on accepte une courte coupure : on arrête l'ancienne, puis on démarre la nouvelle.

Redéploiement en 1.0 avec ces réglages :

```console
$ API_VERSION=1.0 docker stack deploy --detach=false -c stack.yml quickpoll
$ docker service inspect --pretty quickpoll_api | sed -n '/UpdateConfig/,/RollbackConfig/p'
UpdateConfig:
 Parallelism:	1
 Delay:		5s
 On failure:	rollback
 Monitoring Period: 15s
 Max failure ratio: 0
 Update order:      start-first
RollbackConfig:
[worker1] $ docker ps --filter name=quickpoll_api
NAMES                                       IMAGE                              STATUS
quickpoll_api.2.rp5l7go4azeo92o9cx9yrnv8s   127.0.0.1:5000/quickpoll-api:1.0   Up 32 seconds (healthy)
```

## 5. La mise à jour sans interruption

```console
14:45:17 $ API_VERSION=2.0 docker stack deploy --detach=false -c stack.yml quickpoll
Updating service quickpoll_front (id: z3bj66s0c2zbofmkqfg327u4e)
Updating service quickpoll_api (id: lo7m4xphtoxllfdyfug0c821w)
Updating service quickpoll_db (id: svubwdv8psbqqm7r0izgc6vje)
verify: Service lo7m4xphtoxllfdyfug0c821w converged
14:46:06 (fin)
```

`docker service ps quickpoll_api --filter desired-state=running` pendant la mise à jour :

```
--- 14:45:25
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running 2 seconds ago
quickpoll_api.2 127.0.0.1:5000/quickpoll-api:1.0 worker1 Running 49 seconds ago
quickpoll_api.3 127.0.0.1:5000/quickpoll-api:1.0 worker2 Running 38 seconds ago
--- 14:45:34
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running 10 seconds ago
quickpoll_api.2 127.0.0.1:5000/quickpoll-api:2.0 worker2 Starting 5 seconds ago
quickpoll_api.2 127.0.0.1:5000/quickpoll-api:1.0 worker1 Running 57 seconds ago
quickpoll_api.3 127.0.0.1:5000/quickpoll-api:1.0 worker2 Running 46 seconds ago
--- 14:45:42
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running 18 seconds ago
quickpoll_api.2 127.0.0.1:5000/quickpoll-api:2.0 worker2 Running 7 seconds ago
quickpoll_api.3 127.0.0.1:5000/quickpoll-api:2.0 worker1 Starting 2 seconds ago
quickpoll_api.3 127.0.0.1:5000/quickpoll-api:1.0 worker2 Running 55 seconds ago
--- 14:45:51
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running 27 seconds ago
quickpoll_api.2 127.0.0.1:5000/quickpoll-api:2.0 worker2 Running 16 seconds ago
quickpoll_api.3 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running 6 seconds ago
```

On voit le `start-first` : à 14:45:34, le slot 2 a **deux** tâches, la 2.0 en `Starting` (son healthcheck n'est pas encore passé) et la 1.0 toujours en `Running`. L'ancienne n'est arrêtée qu'une fois la nouvelle saine. Tant qu'elle est en `Starting`, la nouvelle ne reçoit aucune requête.

Le résultat de `hammer.sh` :

```
14:45:23 200 1.0 quickpoll_api.3
14:45:24 200 1.0 quickpoll_api.2
14:45:24 200 1.0 quickpoll_api.1
14:45:24 200 2.0 quickpoll_api.1
14:45:24 200 1.0 quickpoll_api.3
14:45:25 200 1.0 quickpoll_api.2
14:45:25 200 1.0 quickpoll_api.1
14:45:25 200 2.0 quickpoll_api.1
...
Total: 470 requests, 470 OK, 0 errors
```

**0 erreur.** Pendant un court moment, deux `quickpoll_api.1` répondent : la 1.0 et la 2.0. C'est le chevauchement du `start-first`. Un client peut donc voir alterner les deux versions pendant la mise à jour : il faut que la 1.0 et la 2.0 soient compatibles, par exemple sur le schéma de la base.

La mise à jour a pris 49 secondes, contre 36 pour la naïve. Pour chaque réplique, il faut attendre le healthcheck, puis 15 s de surveillance (`monitor`) et 5 s de délai. C'est plus lent, mais personne ne le voit.

## 6. La version défectueuse

```console
14:47:22 $ API_VERSION=2.1 docker stack deploy --detach=false -c stack.yml quickpoll
overall progress: 0 out of 3 tasks
...
overall progress: rolling back update: 3 out of 3 tasks
verify: Service lo7m4xphtoxllfdyfug0c821w converged
rollback: rollback completed
14:48:11 (fin)
$ docker service inspect --format '{{json .UpdateStatus}}' quickpoll_api
{"State":"rollback_completed","StartedAt":"2026-11-30T14:47:22.292034143Z","CompletedAt":"2026-11-30T14:47:51.027938004Z","Message":"rollback completed"}
```

```
14:47:39 200 2.0 quickpoll_api.2
14:47:40 200 2.0 quickpoll_api.1
14:47:40 200 2.0 quickpoll_api.3
...
Total: 473 requests, 473 OK, 0 errors
```

À la fin, c'est **toujours la 2.0** qui tourne, et il n'y a eu **aucune erreur** : les 473 réponses viennent de la 2.0. La 2.1 n'a jamais reçu une seule requête.

Ce que montre `docker service ps quickpoll_api` pour la tâche 2.1 :

```
--- 14:47:29
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.1 worker2 Running Starting 6 seconds ago
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running Running 2 minutes ago
--- 14:47:43
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.1 worker2 Running Starting 21 seconds ago
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running Running 2 minutes ago
--- 14:47:51
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.1 worker2 Shutdown Complete less than a second ago
quickpoll_api.1 127.0.0.1:5000/quickpoll-api:2.0 worker1 Running Running 2 minutes ago
```

La tâche 2.1 reste bloquée en **`Starting`** : elle ne passe jamais en `Running`, parce que son healthcheck ne réussit jamais. Pendant ce temps, l'ancienne 2.0 du même slot continue de servir (`start-first`). La tâche finit en `Shutdown` / `Complete`. Je m'attendais plutôt à `Failed`, alors je suis allé voir le conteneur sur worker2 :

```console
[worker2] $ docker inspect 4f87dae054cb --format '{{.State.Health.Status}} {{.State.Health.FailingStreak}}'
unhealthy 4
[worker2] $ docker inspect 4f87dae054cb --format '{{range .State.Health.Log}}…{{end}}'
14:47:28 code=1 HTTP Error 503: Service Unavailable
14:47:32 code=1 HTTP Error 503: Service Unavailable
14:47:37 code=1 HTTP Error 503: Service Unavailable
14:47:42 code=1 HTTP Error 503: Service Unavailable
[worker2] $ docker logs 4f87dae054cb
14:47:23 QuickPoll API 2.1 (BROKEN), démarrage dans 3s
14:47:26 prête, écoute sur :8000
14:47:45 SIGTERM, on finit les requêtes en cours pendant 5s
14:47:50 arrêtée
```

Voici la chaîne complète :
1. L'API démarre normalement, mais `/api/health` répond 503.
2. Les premiers échecs tombent dans le `start_period` et ne comptent pas. Ensuite, 3 échecs de suite rendent le conteneur `unhealthy`.
3. Swarm considère alors la mise à jour comme ratée, et `failure_action: rollback` déclenche le retour arrière.
4. Swarm arrête la tâche 2.1 proprement (SIGTERM, drain, sortie avec le code 0), d'où `Complete`.

Tout s'est passé en 29 secondes, sans que les utilisateurs voient quoi que ce soit.

Seule la **première** réplique a été tentée. Avec `parallelism: 1`, Swarm n'est jamais passé aux deux autres.

Il y a un piège : la stack dit maintenant « 2.1 », alors que le service tourne en 2.0. Le prochain `docker stack deploy` lancé avec `API_VERSION=2.1` réessaiera la version cassée. Le fichier n'est plus la vérité tant qu'on n'a pas corrigé la version.

## 7. Le retour arrière manuel

J'ai affiché, après chaque commande, l'image du service, l'image de sa spec précédente (`PreviousSpec`) et la version que répond `/api/info` :

```console
                                                          image   précédente   /api/info
(départ, juste après le rollback automatique)             2.0     (aucune)     2.0
$ docker service update --image …/quickpoll-api:1.0 quickpoll_api
                                                          1.0     2.0          1.0
$ docker service rollback quickpoll_api
                                                          2.0     1.0          2.0
$ docker service rollback quickpoll_api        (2e fois)
                                                          1.0     2.0          1.0
$ docker stack deploy -c stack.yml quickpoll   (sans API_VERSION)
                                                          1.0     1.0          1.0
```

- Après `update --image 1.0` puis `rollback`, c'est la **2.0** qui tourne. `rollback` revient à la spec **précédente** du service, c'est-à-dire celle d'avant le dernier changement, et non « la bonne version ».
- Un **second `rollback`** remet la **1.0**. Swarm ne garde qu'une seule spec précédente : chaque rollback échange l'actuelle et la précédente. Ce n'est pas un historique où l'on remonte pas à pas. Lancer deux fois `rollback` annule donc le premier.
- `docker stack deploy` sans `API_VERSION` déploie la **1.0**, la valeur par défaut `${API_VERSION:-1.0}`. Le fichier de stack écrase ce qu'on a fait à la main avec `service update` ou `rollback`. C'est pour ça que je préfère redéployer avec une version explicite plutôt que de compter sur `rollback`.

Juste après le rollback automatique de l'étape 6, `PreviousSpec` était vide. Un `docker service rollback` à ce moment-là n'aurait eu nulle part où revenir.

## Vérifier

```console
$ docker service inspect --pretty quickpoll_api | sed -n '/UpdateConfig/,/RollbackConfig/p'
UpdateConfig:
 Parallelism:	1
 Delay:		5s
 On failure:	rollback
 Monitoring Period: 15s
 Max failure ratio: 0
 Update order:      start-first
[worker1] $ docker ps --filter name=quickpoll_api
quickpoll_api.2.rp5l7go4azeo92o9cx9yrnv8s   127.0.0.1:5000/quickpoll-api:1.0   Up 32 seconds (healthy)
```

- Étape 2 : des `502`. Étapes 5 et 6 : `0 errors`.
- Étape 6 : `"State":"rollback_completed"`, avec l'API restée en 2.0.

## Bonus

### Sans drain (`DRAIN_SECONDS=0`, `stop_grace_period: 1s`)

```console
$ docker service update --env-add DRAIN_SECONDS=0 --stop-grace-period 1s quickpoll_api
$ docker service update --image 127.0.0.1:5000/quickpoll-api:2.0 quickpoll_api
Total: 221 requests, 221 OK, 0 errors
```

Je n'ai vu **aucune différence** : 0 erreur aussi. À l'arrêt d'une tâche, Swarm la retire d'abord de l'adresse virtuelle, puis lui envoie SIGTERM. Aucune nouvelle requête n'arrive donc sur une tâche qui s'arrête. Le drain ne sert que pour les requêtes **déjà en cours** au moment du SIGTERM. Les nôtres durent quelques millisecondes, et avec 4,5 requêtes par seconde, la probabilité d'en couper une est presque nulle. Le drain compterait avec des requêtes longues : un upload, un export, une requête SQL lente. Pour le voir, il faudrait une route lente dans l'API.

J'ai ensuite remis les réglages du fichier avec un `stack deploy`.

### Le front en 1.1, sans coupure

J'ai construit le front 1.1 à partir d'une copie du kit, pour ne pas modifier `starter/`, en changeant la couleur principale :

```console
$ cp -r /work/app/front /tmp/front-1.1
$ sed -i "s/--accent: #2563eb/--accent: #16a34a/" /tmp/front-1.1/index.html
$ docker build -t 127.0.0.1:5000/quickpoll-front:1.1 --build-arg VERSION=1.1 /tmp/front-1.1
$ docker push 127.0.0.1:5000/quickpoll-front:1.1
$ docker service update --image 127.0.0.1:5000/quickpoll-front:1.1 quickpoll_front
Total: 133 requests, 133 OK, 0 errors        # hammer.sh sur http://localhost:8080/
$ curl -s localhost:8080/version.txt
1.1
```

La page est passée du bleu au vert sans erreur, grâce au healthcheck `/healthz` et au `start-first` du front. Le `stack deploy` suivant (la démo) l'a remis en 1.0, puisque le fichier dit `front:1.0`.

### Le script de démo

[demo.sh](demo.sh) lance `hammer.sh` en arrière-plan, déploie la version demandée, arrête la sonde, puis affiche l'état de la mise à jour, les versions vues et le bilan :

```console
$ ./demo.sh 2.0
== avant : {"version": "1.0", "hostname": "quickpoll_api.2", "node": "worker2", "db": "up"}
== 14:56:07 déploiement de l'API 2.0
verify: Service lo7m4xphtoxllfdyfug0c821w converged
...
== 14:56:58 terminé
{"State":"completed","StartedAt":"2026-11-30T14:56:07.402166442Z","CompletedAt":"2026-11-30T14:56:55.421534963Z","Message":"update completed"}
== versions vues pendant la démo :
     91    1.0
    146    2.0
Total: 237 requests, 237 OK, 0 errors
```

Je l'ai relancé avec `./demo.sh 1.0` pour laisser la stack en 1.0 pour le TP5 (260 requêtes, 0 erreur).
