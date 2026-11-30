# TP1 – Premiers services

Date : 30/11/2026

## Environnement

J'ai fait le TP dans le lab du kit (`starter/lab/compose.yml`), pas directement sur mon Docker Desktop. Je ne voulais pas transformer mon Docker de tous les jours en Swarm, et le lab se jette facilement après. Pour ce TP, je n'ai utilisé que `manager1`, donc un Swarm à un seul nœud. Les deux workers sont restés éteints côté Swarm, sauf pour une vérification à l'étape 6.

```console
$ LAB_PREFIX=lab- LAB_PORT_8081=18081 docker compose -f starter/lab/compose.yml up -d
$ docker exec -it lab-manager1 sh
```

Deux adaptations à cause de ma machine :
- les conteneurs s'appellent `lab-manager1`, etc., parce que des conteneurs `worker1` et `worker2` d'un ancien TP existent encore ;
- le port 8081 du lab est publié sur le 18081 de mon PC, parce que Keycloak occupe déjà le 8081. Dans le Swarm, le service est bien publié sur 8081, et c'est seulement depuis Windows que j'appelle `localhost:18081`.

Docker Engine 29.10.1 dans les nœuds.

## 1. Le Swarm

```console
$ docker info | grep Swarm
 Swarm: inactive
$ docker swarm init
Swarm initialized: current node (1u3xygx7kofhz0ri1tnu8jtol) is now a manager.

To add a worker to this swarm, run the following command:

    docker swarm join --token SWMTKN-1-3emq…(coupé)…7rug3gx 172.29.0.3:2377

To add a manager to this swarm, run 'docker swarm join-token manager' and follow the instructions.
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
1u3xygx7kofhz0ri1tnu8jtol *   manager1   Ready     Active         Leader           29.10.1
```

Mon nœud est un **manager**. Le premier nœud d'un Swarm est forcément manager, puisqu'il faut quelqu'un pour garder l'état du cluster. Le `*` indique que c'est le nœud sur lequel je tape la commande.

`Leader` : les managers se mettent d'accord sur l'état du cluster avec l'algorithme Raft, et l'un d'eux est élu leader. C'est lui qui prend les décisions (où placer les tâches, etc.) et qui les réplique aux autres managers. Avec un seul manager, il n'y a pas d'élection : il est leader d'office.

J'ai coupé le jeton dans ce README. Même pour un lab, ça ne coûte rien de prendre l'habitude.

## 2. Un service répliqué

```console
$ docker service create --name web --replicas 3 \
    --publish published=8081,target=80 traefik/whoami:v1.11
verify: Service z2v1zqu7alyl5d8om6c77pl1g converged
$ docker service ls
ID             NAME      MODE         REPLICAS   IMAGE                  PORTS
z2v1zqu7alyl   web       replicated   3/3        traefik/whoami:v1.11   *:8081->80/tcp
$ docker service ps web
ID             NAME      IMAGE                  NODE       DESIRED STATE   CURRENT STATE           ERROR     PORTS
5y90j88wed2c   web.1     traefik/whoami:v1.11   manager1   Running         Running 5 seconds ago
r6adqq56e4ui   web.2     traefik/whoami:v1.11   manager1   Running         Running 6 seconds ago
3rxconqwcpuk   web.3     traefik/whoami:v1.11   manager1   Running         Running 6 seconds ago
```

Six appels (depuis Windows, donc sur le port 18081) :

```console
$ for i in 1 2 3 4 5 6; do curl -s localhost:18081 | grep Hostname; done
Hostname: 1c090a51b0d9
Hostname: 068f1e9e9013
Hostname: 3320011d7a96
Hostname: 1c090a51b0d9
Hostname: 068f1e9e9013
Hostname: 3320011d7a96
```

Chaque appel tombe sur une réplique différente, et l'ordre se répète tous les 3 appels : c'est du round robin. Le `Hostname` est l'ID court du conteneur. Le port 8081 n'appartient à aucun conteneur en particulier : il est publié sur le réseau `ingress` (le routing mesh), qui répartit les connexions entre les 3 tâches derrière une adresse virtuelle.

Dans un navigateur, on voit moins bien l'alternance : il garde la connexion ouverte (keep-alive) et retombe souvent sur la même réplique. Avec `curl`, chaque appel ouvre une nouvelle connexion.

## 3. La réconciliation

```console
$ docker ps
CONTAINER ID   IMAGE                  COMMAND     CREATED          STATUS          PORTS     NAMES
1c090a51b0d9   traefik/whoami:v1.11   "/whoami"   10 seconds ago   Up 10 seconds   80/tcp    web.1.5y90j88wed2c16l0ezvxjuq3j
068f1e9e9013   traefik/whoami:v1.11   "/whoami"   11 seconds ago   Up 10 seconds   80/tcp    web.2.r6adqq56e4uiqjw2jp2v13u4j
3320011d7a96   traefik/whoami:v1.11   "/whoami"   11 seconds ago   Up 11 seconds   80/tcp    web.3.3rxconqwcpukgmabbzqpubtzp
$ docker rm -f 068f1e9e9013
068f1e9e9013
```

8 secondes plus tard :

```console
$ docker service ps web
ID             NAME        IMAGE                  NODE       DESIRED STATE   CURRENT STATE            ERROR                         PORTS
5y90j88wed2c   web.1       traefik/whoami:v1.11   manager1   Running         Running 19 seconds ago
8226657v5jso   web.2       traefik/whoami:v1.11   manager1   Running         Running 2 seconds ago
r6adqq56e4ui    \_ web.2   traefik/whoami:v1.11   manager1   Shutdown        Failed 8 seconds ago     "task: non-zero exit (137)"
3rxconqwcpuk   web.3       traefik/whoami:v1.11   manager1   Running         Running 19 seconds ago
```

J'ai tué le conteneur de `web.2`. Swarm a vu que la tâche avait échoué (code 137, donc tuée par un SIGKILL). Le service demande 3 répliques et il n'y en avait plus que 2 : il a créé une **nouvelle tâche** pour le slot 2, avec un nouvel ID (`8226657v5jso`) et un nouveau conteneur. Il ne redémarre pas l'ancien conteneur, il le remplace. Il s'est passé environ 6 secondes entre l'échec et le nouveau `Running`, ce qui correspond au délai de redémarrage par défaut (5 s) plus le temps de démarrage.

La ligne `\_ web.2` en `Shutdown` est l'ancienne tâche, gardée dans l'historique. `DESIRED STATE Shutdown` veut dire que Swarm ne veut plus la faire tourner, et `CURRENT STATE Failed` explique pourquoi elle s'est arrêtée. Par défaut, Swarm garde les 5 dernières tâches de chaque slot (`--task-history-limit`), et c'est pratique pour retrouver l'erreur d'un crash.

## 4. Mise à l'échelle et observation

```console
$ docker service scale web=5
verify: Service web converged
$ docker service ls
ID             NAME      MODE         REPLICAS   IMAGE                  PORTS
z2v1zqu7alyl   web       replicated   5/5        traefik/whoami:v1.11   *:8081->80/tcp
$ docker service logs web
web.5.omrimi9nym0k@manager1    | 2026/11/30 14:05:59 Starting up on port 80
web.3.3rxconqwcpuk@manager1    | 2026/11/30 14:05:34 Starting up on port 80
web.1.5y90j88wed2c@manager1    | 2026/11/30 14:05:35 Starting up on port 80
web.2.8226657v5jso@manager1    | 2026/11/30 14:05:51 Starting up on port 80
web.4.b096ougkynox@manager1    | 2026/11/30 14:05:59 Starting up on port 80
```

Le préfixe a la forme `<service>.<slot>.<id de la tâche>@<nœud>`. On voit par exemple que `web.2` a un autre ID qu'au départ (c'est la tâche recréée à l'étape 3), et que `web.4` et `web.5` ont démarré en même temps, au moment du `scale`. Sur un vrai cluster, le `@nœud` sert à savoir sur quelle machine aller voir.

Les lignes ne sont pas dans l'ordre, puisque chaque réplique envoie ses journaux de son côté. `whoami` n'écrit qu'une ligne au démarrage et ne journalise pas les requêtes, d'où le peu de lignes.

```console
$ docker service inspect --pretty web
...
UpdateConfig:
 Parallelism:	1
 On failure:	pause
 Monitoring Period: 5s
 Max failure ratio: 0
 Update order:      stop-first
RollbackConfig:
 Parallelism:	1
 On failure:	pause
 Monitoring Period: 5s
 Max failure ratio: 0
 Rollback order:    stop-first
...
```

Valeurs par défaut d'`UpdateConfig` :

| Réglage | Valeur | Ce que ça veut dire |
|---|---|---|
| Parallelism | 1 | une tâche mise à jour à la fois |
| Delay | 0s | pas d'attente entre deux tâches (`--pretty` ne l'affiche pas quand il vaut 0) |
| On failure | pause | si une tâche échoue, la mise à jour s'arrête là |
| Monitoring Period | 5s | Swarm surveille chaque nouvelle tâche pendant 5 s avant de la juger correcte |
| Max failure ratio | 0 | aucun échec toléré |
| Update order | stop-first | l'ancienne tâche est arrêtée avant que la nouvelle démarre |

## 5. Une nouvelle image

J'ai lancé la mise à jour avec `--detach` pour pouvoir regarder `docker service ps` en même temps :

```console
$ docker service update --detach --image traefik/whoami:v1.10 web
```

```
--- après 2 s (tâches voulues en Running)
web.1 traefik/whoami:v1.11 Running 38 seconds ago
web.2 traefik/whoami:v1.11 Running 21 seconds ago
web.4 traefik/whoami:v1.11 Running 13 seconds ago
web.5 traefik/whoami:v1.11 Running 13 seconds ago
--- après 6 s
web.2 traefik/whoami:v1.11 Running 26 seconds ago
web.3 traefik/whoami:v1.10 Running 2 seconds ago
web.4 traefik/whoami:v1.11 Running 18 seconds ago
web.5 traefik/whoami:v1.11 Running 18 seconds ago
--- après 12 s
web.1 traefik/whoami:v1.10 Running 4 seconds ago
web.2 traefik/whoami:v1.10 Running less than a second ago
web.3 traefik/whoami:v1.10 Running 8 seconds ago
web.5 traefik/whoami:v1.11 Running 24 seconds ago
```

À la fin :

```console
$ docker service ps web
ID             NAME        IMAGE                  NODE       DESIRED STATE   CURRENT STATE             ERROR                         PORTS
jmsjxcb2pbt4   web.1       traefik/whoami:v1.10   manager1   Running         Running 20 seconds ago
5y90j88wed2c    \_ web.1   traefik/whoami:v1.11   manager1   Shutdown        Shutdown 20 seconds ago
qyejfsl5ppdl   web.2       traefik/whoami:v1.10   manager1   Running         Running 16 seconds ago
8226657v5jso    \_ web.2   traefik/whoami:v1.11   manager1   Shutdown        Shutdown 16 seconds ago
r6adqq56e4ui    \_ web.2   traefik/whoami:v1.11   manager1   Shutdown        Failed 52 seconds ago     "task: non-zero exit (137)"
osntbrz9ziff   web.3       traefik/whoami:v1.10   manager1   Running         Running 24 seconds ago
3rxconqwcpuk    \_ web.3   traefik/whoami:v1.11   manager1   Shutdown        Shutdown 24 seconds ago
chtp54teqm0w   web.4       traefik/whoami:v1.10   manager1   Running         Running 12 seconds ago
b096ougkynox    \_ web.4   traefik/whoami:v1.11   manager1   Shutdown        Shutdown 12 seconds ago
ohckksqhs2aj   web.5       traefik/whoami:v1.10   manager1   Running         Running 8 seconds ago
omrimi9nym0k    \_ web.5   traefik/whoami:v1.11   manager1   Shutdown        Shutdown 8 seconds ago
$ docker service inspect web --format '{{json .UpdateStatus}}'
{"State":"completed","StartedAt":"2026-11-30T14:06:11.312527207Z","CompletedAt":"2026-11-30T14:06:36.467579931Z","Message":"update completed"}
```

Non, les répliques ne sont pas remplacées en même temps. Elles passent **une par une** (Parallelism 1), environ toutes les 4 secondes, et la mise à jour complète a pris 25 secondes pour 5 répliques. L'ordre des slots ne suit pas la numérotation (3, 1, 2, 4, 5).

Comme l'ordre est `stop-first`, il n'y a que 4 répliques actives pendant un court moment, à chaque remplacement : à 2 s, `web.3` est déjà arrêtée et sa remplaçante n'est pas encore là. Avec 5 répliques, ça passe sans qu'on le remarque. Avec une seule, ce serait une coupure.

J'ai « mis à jour » vers une version plus ancienne (v1.10). Pour Swarm, ça ne change rien : il remplace l'image demandée, peu importe le numéro.

## 6. Un service global

```console
$ docker service create --name agent --mode global alpine:3.20 sleep infinity
verify: Service wmjtop2f23cr3retp9uowyvqh converged
$ docker service ls
ID             NAME      MODE         REPLICAS   IMAGE                  PORTS
wmjtop2f23cr   agent     global       1/1        alpine:3.20
z2v1zqu7alyl   web       replicated   5/5        traefik/whoami:v1.10   *:8081->80/tcp
$ docker service ps agent
ID             NAME                              IMAGE         NODE       DESIRED STATE   CURRENT STATE           ERROR     PORTS
wv5w57wek54q   agent.1u3xygx7kofhz0ri1tnu8jtol   alpine:3.20   manager1   Running         Running 5 seconds ago
```

**1 tâche**, parce qu'il y a 1 nœud. En mode global, la tâche n'a pas de numéro de slot : son nom porte l'ID du nœud.

Sur 3 nœuds, il y en aurait 3. Je l'ai vérifié en joignant les deux workers du lab quelques secondes :

```console
$ docker swarm join --token … 172.29.0.3:2377      # sur worker1 puis worker2
This node joined a swarm as a worker.
$ docker service ps agent
NAME                              NODE       CURRENT STATE
agent.1u3xygx7kofhz0ri1tnu8jtol   manager1   Running 20 seconds ago
agent.495wus74vrvtjiptj3dcv9tjd   worker1    Running 4 seconds ago
agent.doiomrew4ag7cxwfnoo06cves   worker2    Running 4 seconds ago
```

Les workers ont reçu leur tâche dès leur arrivée, sans que je touche au service. Et on ne peut pas choisir le nombre de tâches :

```console
$ docker service scale agent=3
agent: scale can only be used with replicated or replicated-job mode
```

Ce mode sert pour tout ce qui doit tourner **sur chaque machine** : un agent de supervision (node-exporter, cAdvisor), un collecteur de journaux, un antivirus, un agent de sauvegarde. Un nouveau nœud est équipé automatiquement. On peut aussi limiter le service à certains nœuds avec une contrainte, par exemple `node.role==worker`.

## 7. Le ménage

```console
$ docker service rm web agent
web
agent
$ docker swarm leave --force          # les workers étaient sortis avant avec docker swarm leave
Node left the swarm.
$ docker info | grep Swarm
 Swarm: inactive
```

J'ai quitté le Swarm plutôt que de le garder, parce que le TP2 recommence avec un `docker swarm init --advertise-addr` et trois nœuds. Le lab, lui, reste allumé.

## Bonus

### Une image qui n'existe pas

```console
$ docker service create --detach --name broken nginx:0.0.0
image nginx:0.0.0 could not be accessed on a registry to record
its digest. Each node will access nginx:0.0.0 independently,
possibly leading to different nodes running different
versions of the image.
$ docker service ps --no-trunc broken
ID                          NAME           IMAGE         NODE      DESIRED STATE   CURRENT STATE             ERROR
ypum78y1q2w069xlckiuks5xz   broken.1       nginx:0.0.0   worker1   Ready           Rejected 3 seconds ago    "failed to resolve reference "docker.io/library/nginx:0.0.0": docker.io/library/nginx:0.0.0: not found"
ysf3obxfid8icffwhydw5x2g6    \_ broken.1   nginx:0.0.0   worker1   Shutdown        Rejected 8 seconds ago    "failed to resolve reference "docker.io/library/nginx:0.0.0": docker.io/library/nginx:0.0.0: not found"
qju4pu41xjdq095ozidqsiem9    \_ broken.1   nginx:0.0.0   worker1   Shutdown        Rejected 13 seconds ago   "failed to resolve reference "docker.io/library/nginx:0.0.0": docker.io/library/nginx:0.0.0: not found"
p4oguwhjb5o2f5dzv3ab4p3ha    \_ broken.1   nginx:0.0.0   worker2   Shutdown        Rejected 14 seconds ago   "failed to resolve reference "docker.io/library/nginx:0.0.0": docker.io/library/nginx:0.0.0: not found"
$ docker service ls --filter name=broken
ID             NAME      MODE         REPLICAS   IMAGE         PORTS
qpvnf1wot3bi   broken    replicated   0/1        nginx:0.0.0
```

(Les workers étaient encore dans le Swarm à ce moment-là, d'où `worker1` et `worker2`.)

Docker prévient dès la création qu'il n'arrive pas à résoudre l'image, mais il crée quand même le service. Chaque tâche est **rejetée** (`Rejected`) par le nœud qui n'a pas pu télécharger l'image, et Swarm en recrée une toutes les 5 secondes environ, parfois sur un autre nœud. Ça continue sans fin, le service reste à `0/1`. Sans `--no-trunc`, le message d'erreur est coupé. Avec, on lit la vraie cause (`not found`), et c'est le premier réflexe à avoir quand un service ne monte pas.

### Comparaison avec `docker run --restart always`

```console
$ docker run -d --name solo --restart always alpine:3.20 sleep 3600
$ kill -9 $(docker inspect -f "{{.State.Pid}}" solo)     # un crash du processus
$ docker ps --filter name=solo
solo  Up 3 seconds
$ docker inspect -f "{{.RestartCount}}" solo
1
$ docker rm -f solo
$ docker ps -a --filter name=solo
CONTAINER ID   IMAGE     COMMAND   CREATED   STATUS    PORTS     NAMES
```

`--restart always` relance bien le conteneur après un crash. En revanche :
- après un `docker rm -f`, il n'y a plus rien, contrairement à l'étape 3 où Swarm a recréé la tâche ;
- un `docker kill` ou un `docker stop` compte comme un arrêt volontaire, et Docker ne relance pas le conteneur (je l'ai vu en essayant d'abord avec `docker kill`) ;
- le redémarrage se fait toujours sur la même machine. Si la machine tombe, le conteneur tombe avec.

Un service ajoute un **état voulu** stocké dans le cluster (« 3 répliques de cette image »), et Swarm le compare en permanence à ce qui tourne. Ça donne aussi le nombre de répliques et la mise à l'échelle, le placement sur d'autres nœuds en cas de panne, la répartition de charge avec le routing mesh, les mises à jour progressives avec retour arrière, et les journaux de toutes les répliques dans une seule commande.
