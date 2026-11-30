# TP2 – Un cluster à 3 nœuds

Date : 30/11/2026

J'ai pris l'option B, le lab du kit : 3 conteneurs Docker-in-Docker sur mon PC. Pour Swarm, ce sont 3 machines avec chacune son IP et son propre moteur Docker. « Éteindre un nœud » revient à `docker stop` sur le conteneur.

## Recréer le cluster de zéro

Depuis la racine du dépôt, sur ma machine (Git Bash) :

```sh
export MSYS_NO_PATHCONV=1                 # sinon Git Bash réécrit les chemins /work, /repo...
export LAB_PREFIX=lab- LAB_PORT_8081=18081
docker compose -f starter/lab/compose.yml up -d
```

Le préfixe `lab-` et le port 18081 viennent de ma machine : d'anciens conteneurs `worker1` et `worker2` existent encore, et Keycloak occupe le 8081. Sur une machine propre, on peut s'en passer. Les noms d'hôte, ceux que Swarm affiche, restent `manager1`, `worker1` et `worker2`.

J'ai donné des IP fixes aux nœuds dans le `compose.yml` du lab (`192.168.77.11` à `.13`). Sans ça, un conteneur arrêté puis relancé peut changer d'adresse, et les managers ne se retrouvent plus. Je préférais ne pas découvrir ce problème au milieu de l'étape 3.

Ensuite :

```sh
docker exec lab-manager1 docker swarm init --advertise-addr 192.168.77.11
TOKEN=$(docker exec lab-manager1 docker swarm join-token -q worker)
docker exec lab-worker1 docker swarm join --token $TOKEN 192.168.77.11:2377
docker exec lab-worker2 docker swarm join --token $TOKEN 192.168.77.11:2377

docker exec lab-manager1 docker node update --label-add db=true manager1
docker exec lab-manager1 docker service create --name registry --publish 5000:5000 \
  --constraint node.role==manager \
  --mount type=volume,source=registry-data,target=/var/lib/registry registry:3
```

Pour tout effacer : `docker compose -f starter/lab/compose.yml down -v`. Le `-v` supprime aussi les volumes, donc l'état Swarm des 3 nœuds.

État final :

```console
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
41e4p8k0nmer19mh720jksqht     worker2    Ready     Active                          29.10.1
$ docker node inspect --format '{{.Spec.Labels}}' manager1
map[db:true]
```

Dans la suite, toutes les commandes sont lancées sur `manager1` (`docker exec lab-manager1 …`), sauf quand j'indique `[worker1]` ou `[worker2]`.

## 1. Initialiser

```console
$ ip -4 addr show eth0
    inet 192.168.77.11/24 brd 192.168.77.255 scope global eth0
$ docker swarm init --advertise-addr 192.168.77.11
Swarm initialized: current node (fbufn2s44gotl20t6f4myykju) is now a manager.

To add a worker to this swarm, run the following command:

    docker swarm join --token SWMTKN-1-4740…(coupé)…gtvq0c 192.168.77.11:2377

To add a manager to this swarm, run 'docker swarm join-token manager' and follow the instructions.
```

`--advertise-addr` donne l'adresse que le manager annonce aux autres nœuds : c'est là qu'ils viendront le joindre (port 2377) et qu'ils lui enverront le trafic de contrôle. Si la machine a plusieurs interfaces, Docker ne sait pas laquelle choisir et refuse de deviner. Il faut aussi éviter qu'il annonce une adresse que les autres ne peuvent pas atteindre, comme une IP NAT ou une interface interne.

Le message contient l'ID du nœud, la commande complète à lancer sur les workers (jeton + `IP:2377`) et la commande qui donne le jeton manager. Le jeton est en quelque sorte le mot de passe du cluster : quiconque l'a peut y faire entrer une machine. Je l'ai donc coupé ici.

## 2. Joindre les workers

```console
[worker1] $ docker swarm join --token … 192.168.77.11:2377
This node joined a swarm as a worker.
[worker2] $ docker swarm join --token … 192.168.77.11:2377
This node joined a swarm as a worker.
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active                          29.10.1
```

Les mêmes commandes, lancées sur un worker :

```console
[worker1] $ docker swarm join --token … 192.168.77.11:2377
Error response from daemon: This node is already part of a swarm. Use "docker swarm leave" to leave this swarm and join another one.
[worker1] $ docker node ls
Error response from daemon: This node is not a swarm manager. Worker nodes can't be used to view or modify cluster state. Please run this command on a manager node or promote the current node to a manager.
```

Un worker n'a pas de copie de l'état du cluster (la base Raft) : il reçoit seulement les tâches qu'il doit faire tourner. Il ne peut donc ni lister les nœuds ni modifier quoi que ce soit, et toutes les commandes de gestion passent par un manager. Rejoindre un deuxième Swarm est refusé, parce qu'un nœud n'appartient qu'à un seul cluster.

## 3. Trois managers

```console
$ docker node promote worker1 worker2
Node worker1 promoted to a manager in the swarm.
Node worker2 promoted to a manager in the swarm.
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active         Reachable        29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active         Reachable        29.10.1
```

`MANAGER STATUS` vaut `Leader` pour manager1, et `Reachable` pour les deux autres : ce sont des managers, joignables, qui suivent le leader et ont une copie de l'état. La colonne reste vide pour un simple worker.

**Un manager éteint**

```console
15:16:54 $ docker stop lab-worker2          # sur mon PC
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active         Reachable        29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active         Unreachable      29.10.1
$ docker service create --name ping --replicas 2 alpine:3.20 sleep infinity
verify: Service jr55zbcteup9vtc77l0n7e9o6 converged
$ docker service ps ping
ID             NAME      IMAGE         NODE       DESIRED STATE   CURRENT STATE           ERROR     PORTS
w4fm2vmh4z0t   ping.1    alpine:3.20   worker1    Running         Running 5 seconds ago
tmms987lid0v   ping.2    alpine:3.20   manager1   Running         Running 5 seconds ago
```

Oui, le cluster accepte encore la création : il reste 2 managers sur 3, donc une majorité. `worker2` passe tout de suite en `Unreachable` côté managers, mais il reste `Ready` quelques secondes, le temps que les heartbeats expirent.

**Deux managers éteints**

```console
15:17:15 $ docker stop lab-worker1
15:17:26 $ docker service ls
ID             NAME      MODE         REPLICAS   IMAGE         PORTS
jr55zbcteup9   ping      replicated   2/2        alpine:3.20
$ docker service create --name test alpine:3.20 sleep 1
Error response from daemon: rpc error: code = Unknown desc = raft: failed to process the request: node lost leader status
15:17:44 $ docker service ls
Error response from daemon: rpc error: code = Unknown desc = The swarm does not have a leader. It's possible that too few managers are online. Make sure more than half of the managers are online.
$ docker ps
NAMES                              STATUS
ping.2.tmms987lid0vg9ytp7g9yalt6   Up 40 seconds
```

Une chose m'a surpris : pendant une dizaine de secondes, `manager1` répondait encore à `docker service ls`. Il se croyait toujours leader. Puis, au moment d'écrire (le `service create`), il s'est rendu compte qu'il n'avait plus de majorité et a perdu son statut. Ensuite, plus aucune commande de gestion ne passe : `The swarm does not have a leader`.

Je l'ai découvert bien plus tard, au TP7 : le service `test` avait **quand même été créé** (`CreatedAt` à 14:17:28 UTC, la seconde de ma commande), malgré l'erreur. L'écriture avait été acceptée dans le journal Raft juste avant la perte du statut de leader, et elle a été appliquée quand le quorum est revenu. Une erreur renvoyée pendant une perte de quorum ne veut donc pas dire que rien n'a été fait. Il faut vérifier après coup. Ce service tournait en boucle (`sleep 1`) depuis, et je l'ai supprimé.

Le service `ping` continue quand même à tourner : `docker ps` montre toujours la tâche `ping.2` sur `manager1`. Sans quorum, le cluster ne peut plus rien **changer** (ni créer, ni replanifier, ni réparer), mais les conteneurs déjà lancés ne sont pas arrêtés. Le plan de contrôle est en panne, pas les applications.

**Retour des deux managers**

```console
15:17:45 $ docker start lab-worker1 lab-worker2
### node ls répond après 5 s (15:17:51)
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Unknown   Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active         Reachable        29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Down      Active         Unreachable      29.10.1
15:18:06 $ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active         Reachable        29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active         Reachable        29.10.1
```

`docker node ls` a répondu **5 secondes** après le `docker start`, une fois que le moteur Docker de `worker1` était démarré et que manager1 et lui avaient de nouveau une majorité (2 sur 3). Il a fallu environ **20 secondes** pour que tout soit propre et `Ready`. Le `Unknown` de manager1, entre les deux, est passager.

Au retour, `ping.1` était en `Failed` sur worker1 (son conteneur avait disparu avec le nœud), et Swarm l'a recréé tout seul.

**Pannes tolérées selon le nombre de managers**

Il faut une majorité stricte de managers en ligne, soit `N/2 + 1`. Le nombre de pannes tolérées est donc `(N - 1) / 2`, arrondi à l'entier inférieur.

| Managers (N) | Majorité nécessaire | Pannes tolérées |
|---|---|---|
| 1 | 1 | 0 |
| 2 | 2 | 0 |
| 3 | 2 | 1 |
| 4 | 3 | 1 |
| 5 | 3 | 2 |

Un nombre pair de managers n'apporte rien : 4 managers ne tolèrent pas plus de pannes que 3. Il y a seulement un nœud de plus qui peut tomber.

## 4. Revenir à 1 manager

```console
$ docker service rm ping
ping
$ docker node demote worker1 worker2
Manager worker1 demoted in the swarm.
Manager worker2 demoted in the swarm.
$ docker node update --label-add db=true manager1
manager1
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active                          29.10.1
$ docker node inspect --format '{{.Spec.Labels}}' manager1
map[db:true]
```

## 5. Drainer un worker

```console
$ docker service create --name web --replicas 6 \
    --publish published=8081,target=80 traefik/whoami:v1.11
$ docker service ps web
ID             NAME      IMAGE                  NODE       DESIRED STATE   CURRENT STATE           ERROR     PORTS
pqptch51jjds   web.1     traefik/whoami:v1.11   worker1    Running         Running 7 seconds ago
kaje3791ptib   web.2     traefik/whoami:v1.11   manager1   Running         Running 6 seconds ago
1koacuck6vlv   web.3     traefik/whoami:v1.11   worker2    Running         Running 5 seconds ago
grulyenr8079   web.4     traefik/whoami:v1.11   worker1    Running         Running 6 seconds ago
v8o20ataxto4   web.5     traefik/whoami:v1.11   manager1   Running         Running 7 seconds ago
vn1k79416wd1   web.6     traefik/whoami:v1.11   worker2    Running         Running 6 seconds ago
```

Les 6 tâches sont réparties de manière égale, **2 par nœud**, manager compris. Par défaut, un manager est aussi un nœud de travail, et l'ordonnanceur place chaque tâche sur le nœud qui en a le moins pour ce service.

```console
$ docker node update --availability drain worker2
$ docker service ps web
ID             NAME        IMAGE                  NODE       DESIRED STATE   CURRENT STATE            ERROR     PORTS
pqptch51jjds   web.1       traefik/whoami:v1.11   worker1    Running         Running 15 seconds ago
kaje3791ptib   web.2       traefik/whoami:v1.11   manager1   Running         Running 15 seconds ago
b0rx9z74tat1   web.3       traefik/whoami:v1.11   worker1    Running         Running 3 seconds ago
1koacuck6vlv    \_ web.3   traefik/whoami:v1.11   worker2    Shutdown        Shutdown 4 seconds ago
grulyenr8079   web.4       traefik/whoami:v1.11   worker1    Running         Running 15 seconds ago
v8o20ataxto4   web.5       traefik/whoami:v1.11   manager1   Running         Running 16 seconds ago
ubnypj05gofq   web.6       traefik/whoami:v1.11   manager1   Running         Running 3 seconds ago
vn1k79416wd1    \_ web.6   traefik/whoami:v1.11   worker2    Shutdown        Shutdown 4 seconds ago
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Drain                           29.10.1
```

Les deux tâches de worker2 ont été arrêtées (`Shutdown`, pas `Failed` : c'est un arrêt voulu) et recréées ailleurs, une sur worker1 et une sur manager1. On obtient 3 et 3. Le nœud reste `Ready` dans le cluster, mais il ne reçoit plus de tâches. C'est ce qu'on fait avant une maintenance.

```console
$ docker node update --availability active worker2
$ docker service ps web --filter desired-state=running --format '{{.Node}}' | sort | uniq -c    # 10 s plus tard
      3 manager1
      3 worker1
```

Non, les tâches **ne reviennent pas** sur worker2. Swarm ne déplace jamais une tâche qui fonctionne juste pour rééquilibrer. worker2 recevra seulement les prochaines tâches créées (un `scale`, un crash, une mise à jour).

```console
$ docker service update --force web
verify: Service web converged
      2 manager1
      2 worker1
      2 worker2
```

`--force` relance une mise à jour du service même si rien n'a changé dans sa définition. Toutes les tâches sont remplacées une par une, et à chaque remplacement l'ordonnanceur choisit le nœud le moins chargé, ce qui revient à rééquilibrer. On retrouve 2 tâches par nœud. Ça fonctionne comme une vraie mise à jour, donc avec les mêmes risques (ici `stop-first`, une réplique en moins pendant chaque remplacement).

## 6. Un jeton qui a fuité

```console
$ docker swarm join-token --rotate worker
Successfully rotated worker join token.

To add a worker to this swarm, run the following command:

    docker swarm join --token SWMTKN-1-…(nouveau)… 192.168.77.11:2377
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Ready     Active                          29.10.1
```

Les workers déjà membres ne sont **pas déconnectés** : ils restent `Ready`. Le jeton ne sert qu'au moment du `join`. Ensuite, un nœud s'authentifie avec son certificat TLS, que le cluster lui a délivré à son arrivée.

Pour tester l'ancien jeton, j'ai fait sortir worker2 puis j'ai essayé de le faire revenir :

```console
[worker2] $ docker swarm leave
Node left the swarm.
[worker2] $ docker swarm join --token <ancien jeton> 192.168.77.11:2377
Error response from daemon: rpc error: code = InvalidArgument desc = A valid join token is necessary to join this cluster
[worker2] $ docker swarm join --token <nouveau jeton> 192.168.77.11:2377
This node joined a swarm as a worker.
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
41e4p8k0nmer19mh720jksqht     worker2    Ready     Active                          29.10.1
z72xkwvr31rfxn1vx13epidr6     worker2    Down      Active                          29.10.1
```

L'ancien jeton est refusé, le nouveau fonctionne. worker2 revient avec un **nouvel ID**, et l'ancienne entrée reste dans la liste en `Down`, parce qu'un `leave` côté worker ne prévient pas les managers de supprimer le nœud. Il faut faire le ménage soi-même :

```console
$ docker node rm z72xkwvr31rfxn1vx13epidr6
$ docker service rm web
```

Si le jeton manager avait fuité, ce serait plus grave : quelqu'un pourrait faire entrer une machine qui a accès à tout l'état du cluster, secrets compris. Il se tourne pareil, avec `docker swarm join-token --rotate manager`.

## 7. Le registre du TP3

```console
$ docker service create --name registry --publish 5000:5000 \
    --constraint node.role==manager registry:3
verify: Service tkligux6ahl9q3tlvw83y3ebp converged
$ docker pull alpine:3.20 && docker tag alpine:3.20 127.0.0.1:5000/alpine:3.20
$ docker push 127.0.0.1:5000/alpine:3.20
The push refers to repository [127.0.0.1:5000/alpine]
25f1d6b1951a: Pushed
3.20: digest: sha256:c64c687cbea9300178b30c95835354e34c4e4febc4badfe27102879de0483b5e size: 1023
[worker1] $ docker pull 127.0.0.1:5000/alpine:3.20
3.20: Pulling from alpine
Digest: sha256:c64c687cbea9300178b30c95835354e34c4e4febc4badfe27102879de0483b5e
Status: Downloaded newer image for 127.0.0.1:5000/alpine:3.20
[worker1] $ docker ps
CONTAINER ID   IMAGE     COMMAND   CREATED   STATUS    PORTS     NAMES
[worker1] $ netstat -ltn | grep 5000
tcp        0      0 0.0.0.0:5000            0.0.0.0:*               LISTEN
```

Le registre ne tourne que sur manager1, et pourtant `127.0.0.1:5000` répond sur worker1, qui n'a aucun conteneur. C'est le **routing mesh** : un port publié par un service est ouvert sur **tous** les nœuds du Swarm (le `netstat` le montre sur worker1). Une connexion qui arrive sur n'importe quel nœud passe par le réseau `ingress` et part vers une tâche du service, où qu'elle soit. Chaque nœud parle donc à « son » 127.0.0.1, et le mesh fait le reste.

Il faut aussi que Docker accepte ce registre : il est en HTTP simple, sans TLS. Docker refuse normalement ce genre de registre, sauf sur `127.0.0.0/8`, qu'il considère comme sûr par défaut. Avec l'IP du manager (`192.168.77.11:5000`), il aurait fallu déclarer un `insecure-registries` sur chaque nœud.

**Un problème que j'ai rencontré.** Pendant le bonus autolock, j'ai redémarré manager1, et le registre est revenu **vide** :

```console
$ docker service ps registry
registry.1       registry:3   manager1   Running    Running less than a second ago
 \_ registry.1   registry:3   manager1   Shutdown   Failed 11 seconds ago   "task: non-zero exit (2)"
$ wget -qO- http://127.0.0.1:5000/v2/_catalog
{"repositories":[]}
```

Les images étaient stockées dans la couche du conteneur. Swarm a créé une nouvelle tâche, donc un nouveau conteneur, et tout a disparu. J'ai ajouté un volume (et c'est cette commande que j'ai mise dans la procédure en haut) :

```console
$ docker service update --mount-add type=volume,source=registry-data,target=/var/lib/registry registry
$ docker push 127.0.0.1:5000/alpine:3.20
$ docker restart lab-manager1        # sur mon PC
$ wget -qO- http://127.0.0.1:5000/v2/_catalog
{"repositories":["alpine"]}
```

Cette fois, l'image survit au redémarrage. La contrainte `node.role==manager` a aussi son utilité ici : le volume est local, et la tâche doit retomber sur le même nœud pour retrouver ses données.

## Bonus

### 2 managers, moins sûr qu'un seul ?

Avec 2 managers, la majorité est de 2 : si **l'un ou l'autre** tombe, le cluster n'a plus de leader (voir le tableau). On tolère toujours 0 panne, comme avec un seul manager, mais il y a maintenant deux machines dont la panne bloque tout, au lieu d'une. La probabilité de perdre le contrôle du cluster double à peu près. Il faut passer directement de 1 à 3.

### L'autolock

```console
$ docker swarm update --autolock=true
Swarm updated.
To unlock a swarm manager after it restarts, run the `docker swarm unlock`
command and provide the following key:

    SWMKEY-1-…(clé masquée)…

Remember to store this key in a password manager, since without it you
will not be able to restart the manager.
$ docker restart lab-manager1        # sur mon PC
$ docker node ls
Error response from daemon: Swarm is encrypted and needs to be unlocked before it can be used. Please use "docker swarm unlock" to unlock it.
$ docker info | grep Swarm
 Swarm: locked
$ docker swarm unlock               # la clé est passée sur l'entrée standard
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
...
```

Après le redémarrage, le manager démarre mais reste **verrouillé**. La base Raft et les clés TLS sont chiffrées sur le disque, et il faut fournir la clé à la main avec `docker swarm unlock` pour qu'il reprenne sa place. Tant que ce n'est pas fait, comme c'est notre seul manager, il n'y a plus de plan de contrôle.

Mon premier `unlock` a échoué avec `invalid key string`. Je lançais la commande avec `docker exec` sans `-i`, donc elle ne recevait rien sur l'entrée standard. Avec `docker exec -i`, ça passe.

J'ai remis `--autolock=false` à la fin, pour ne pas avoir à déverrouiller à chaque redémarrage du lab pendant les TP suivants (le TP7 y revient). La clé n'est écrite nulle part dans le dépôt.

### Des managers en `drain`

Avantages : les managers ne font plus tourner que Raft et l'ordonnancement. Une application qui consomme trop de CPU ou de mémoire ne peut plus ralentir le plan de contrôle ni lui faire perdre le quorum. En production, c'est ce qu'on recommande.

Le coût, sur un cluster de 3 nœuds avec 1 seul manager, c'est un tiers de la capacité qui ne sert plus aux applications. Il reste 2 workers. Et ici, ce serait même cassant : le registre est contraint à `node.role==manager`, et la base du TP3 au label `db=true`, posé sur manager1. Avec manager1 en `drain`, ces deux tâches n'auraient plus aucun nœud où tourner et resteraient en `Pending`. Il faudrait déplacer le label et accepter que le registre tourne sur un worker. Avec 3 managers sur 3 nœuds, en revanche, plus aucun nœud ne pourrait faire tourner l'application : le `drain` des managers n'a de sens qu'avec des nœuds en plus.

## Pour la suite

Le cluster reste allumé pour le TP3 : 1 manager, 2 workers, `db=true` sur manager1, et le registre avec son volume.
