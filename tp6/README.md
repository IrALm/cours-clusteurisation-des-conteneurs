# TP6 – Réseaux et reverse proxy

Date : 30/11/2026

Le cluster n'a plus qu'un seul point d'entrée : Traefik, sur le port 8080 du manager. Il envoie chaque requête au bon service selon le nom de domaine ou le chemin. QuickPoll n'est plus publié directement. En chemin, j'ai regardé comment les services se trouvent entre eux : DNS interne, adresse virtuelle et réseaux isolés.

| Fichier | Contenu |
|---|---|
| [stack.yml](stack.yml) | la stack du TP5, sans port publié, avec le front et `whoami` derrière Traefik et le réseau `back` chiffré |
| [proxy.yml](proxy.yml) | la stack `proxy` : Traefik et son tableau de bord |
| [backup.sh](backup.sh), [scripts/](scripts/) | repris du TP5 (la sauvegarde tourne toujours) |
| [.gitignore](.gitignore) | exclut `db_password.txt` |

## Qui voit qui

```
                 navigateur
                     │  :8080 (mode host, sur manager1 seulement)
                     ▼
               ┌───────────┐
               │  traefik  │  socket Docker en lecture seule
               └─────┬─────┘
          réseau proxy (overlay, attachable)
          ┌──────────┴───────────┐
          ▼                      ▼
     ┌─────────┐            ┌─────────┐
     │ front×2 │            │whoami×3 │
     └────┬────┘            └─────────┘
  réseau quickpoll_front (overlay, attachable)
          ▼
     ┌─────────┐
     │  api×3  │
     └────┬────┘
  réseau quickpoll_back (overlay, chiffré IPsec, non attachable)
          ├──────────────┐
          ▼              ▼
     ┌─────────┐    ┌─────────┐
     │  db×1   │    │ backup  │
     └─────────┘    └─────────┘
```

| Service | proxy | quickpoll_front | quickpoll_back | Il peut joindre |
|---|---|---|---|---|
| traefik | ✓ | | | front, whoami |
| front | ✓ | ✓ | | traefik, whoami, api |
| whoami | ✓ | | | traefik, front |
| api | | ✓ | ✓ | front, db, backup |
| db, backup | | | ✓ | api, entre eux |

Deux services ne se voient que s'ils partagent un réseau. Le front et la base n'en partagent aucun, Traefik et l'API non plus.

## Déploiement des deux stacks

Sur le manager (`docker exec -it lab-manager1 sh`), dans `/repo/tp6` :

```sh
# une seule fois : le réseau partagé entre Traefik et ce qu'il expose
docker network create --driver overlay --attachable proxy

# QuickPoll d'abord (le front n'a plus de port publié)
docker stack deploy --detach=false -c stack.yml quickpoll

# puis Traefik, qui découvre les services grâce à leurs étiquettes
docker stack deploy --detach=false -c proxy.yml proxy

# vérifier
curl -s http://quickpoll.localhost:8080/api/info
curl -s http://whoami.localhost:8080
curl -s http://traefik.localhost:8080/api/http/routers
```

L'ordre n'a pas beaucoup d'importance. Traefik relit l'état de Swarm régulièrement et ajoute les routeurs dès que les services apparaissent. En revanche, `proxy` doit exister avant les deux stacks, puisqu'il est déclaré `external: true`.

Les noms en `.localhost` pointent tout seuls vers 127.0.0.1, dans le navigateur comme dans `curl`. Le lab redirige le 8080 de mon PC vers celui de manager1, donc `http://quickpoll.localhost:8080` marche directement depuis Windows. Les mesures de `hammer.sh` (étape 9) sont faites dans manager1, comme au TP4.

Images : `traefik:v3.6` a été copiée depuis mon PC vers manager1 (`docker save | docker load`), toujours à cause du `429` de Docker Hub sur les nœuds du lab. `traefik/whoami:v1.11` était déjà sur les trois nœuds depuis le TP2.

## 1. Le DNS interne

J'ai ajouté `attachable: true` au réseau `front` et redéployé. Ça n'a **rien changé**, et Docker n'a même pas prévenu :

```console
$ docker stack deploy -c stack.yml quickpoll
Updating service quickpoll_front ...
$ docker network inspect quickpoll_front --format 'attachable={{.Attachable}}'
attachable=false
```

Comme pour le chiffrement de l'étape 3, un réseau existant ne change pas d'options. J'ai dû faire un `docker stack rm quickpoll` (les volumes restent, les 140 votes aussi) puis un nouveau `deploy`. Ensuite, `attachable=true`.

```console
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup api
Name:	api
Address: 10.0.2.5
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup tasks.api
Name:	tasks.api
Address: 10.0.2.6
Name:	tasks.api
Address: 10.0.2.7
Name:	tasks.api
Address: 10.0.2.8
$ docker service inspect quickpoll_api --format '{{json .Endpoint.VirtualIPs}}'
[{"NetworkID":"coyvl1yjtiptvwn9b1r1a3qlw","Addr":"10.0.1.4/24"},{"NetworkID":"dqs4xui3yh41opdzega4376h6","Addr":"10.0.2.5/24"}]
```

(`coyvl1…` est `quickpoll_back`, `dqs4xui…` est `quickpoll_front`.)

- `api` donne **une seule adresse**, `10.0.2.5`. C'est l'**adresse virtuelle** (VIP) du service sur le réseau `front`, celle qu'affiche `Endpoint.VirtualIPs`. Elle n'appartient à aucun conteneur : le noyau de chaque nœud (IPVS) répartit les connexions vers cette adresse entre les tâches. Elle ne change pas quand les tâches sont remplacées.
- `tasks.api` donne **les adresses réelles des 3 tâches**, sans répartition. C'est utile pour un outil qui veut parler à chaque réplique, comme Traefik à l'étape 7.
- L'API a **une VIP par réseau** : `10.0.1.4` sur `back` et `10.0.2.5` sur `front`. Sur chaque réseau, `api` résout vers l'adresse de ce réseau-là.

```console
$ docker run --rm --network quickpoll_front alpine:3.20 nslookup db
Non-authoritative answer:

$ docker run --rm --network quickpoll_back alpine:3.20 true
docker: Error response from daemon: failed to set up container networking: Could not attach to network quickpoll_back: rpc error: code = PermissionDenied desc = network quickpoll_back not manually attachable
```

`nslookup db` ne renvoie **aucune adresse** sur `front` : la base n'est pas sur ce réseau, donc le DNS de ce réseau ne la connaît pas. Chaque réseau a son propre espace de noms. Et on ne peut pas brancher un conteneur à la main sur `back`, qui n'est pas `attachable`. Il n'y a donc pas de porte dérobée vers la base avec un simple `docker run`.

## 2. L'isolement

Dans un conteneur du front (sur worker2) :

```console
/ # wget -T 3 -qO- http://api:8000/api/health
{"status": "ok"}
/ # nc -zv -w 3 db 5432
nc: bad address 'db'
/ # ip -4 -o addr
lo 127.0.0.1/8
eth0 10.0.0.30/24      <- ingress
eth1 172.18.0.4/16     <- docker_gwbridge (sortie vers l'extérieur)
eth2 10.0.2.4/24       <- quickpoll_front
/ # nc -zv -w 3 10.0.1.11 5432          # la VIP de db sur back
nc: 10.0.1.11 (10.0.1.11:5432): Operation timed out
```

- Le front joint l'API : ils partagent le réseau `front`, donc le nom `api` existe et la VIP est routable.
- Le front ne joint pas la base : il n'a **aucune interface** sur `back` (10.0.1.0/24). Le nom `db` n'existe pas pour lui (`bad address`), et même avec l'IP de la base, le paquet part par la route par défaut et n'arrive nulle part (`timed out`). L'isolement ne vient pas du DNS, mais du fait que le conteneur n'est pas branché sur ce réseau.

Si quelqu'un prend le contrôle du front (nginx, exposé sur Internet), il ne peut pas attaquer directement la base. Il doit d'abord passer par l'API.

## 3. Chiffrer le réseau de la base

```yaml
  back:
    driver: overlay
    driver_opts:
      encrypted: "true"
```

```console
$ docker stack rm quickpoll
Removing network quickpoll_back
Removing network quickpoll_front
(réseaux disparus après 15 s)
$ docker stack deploy -c stack.yml quickpoll
Creating network quickpoll_back
Creating network quickpoll_front
$ docker network inspect quickpoll_back --format '{{json .Options}}'
{"com.docker.network.driver.overlay.vxlanid_list":"4105","encrypted":"true"}
```

Pour vérifier que ce n'était pas qu'une option affichée, j'ai regardé sur worker1, le nœud de la base. J'ai installé `iproute2` et `tcpdump`, puisque le `ip` de BusyBox ne connaît pas `xfrm` :

```console
[worker1] $ ip xfrm state | grep -c ^src
8
[worker1] $ ip xfrm state
src 192.168.77.13 dst 192.168.77.12
	proto esp spi 0x33d01062 reqid 13681891 mode transport
...
[worker1] $ tcpdump -ni eth0 -c 6 "esp or udp port 4789"      # pendant des appels à /api/poll
15:21:15.409478 IP 192.168.77.12 > 192.168.77.13: ESP(spi=0xde79c3a3,seq=0x62), length 572
15:21:15.409839 IP 192.168.77.13 > 192.168.77.12: ESP(spi=0xe5faec2f,seq=0x85), length 164
...
```

Le trafic entre l'API de worker2 (`.13`) et la base de worker1 (`.12`) passe en **ESP**, c'est-à-dire en IPsec chiffré, et non plus en VXLAN lisible (UDP 4789). Je craignais que ça ne marche pas en Docker-in-Docker, qui partage le noyau WSL2, mais si : les 140 votes sont toujours lus.

**Ce que ça protège :** le trafic **entre les nœuds** sur ce réseau. Quelqu'un qui écoute le réseau physique entre deux machines (un switch, le réseau du fournisseur cloud) ne voit plus les requêtes SQL ni les données des votes. Ça couvre le cas où le trafic Postgres n'est pas chiffré lui-même, comme ici, puisqu'il n'y a pas de TLS entre l'API et Postgres.

**Ce que ça ne protège pas :**
- le trafic entre deux conteneurs **du même nœud**, qui ne sort jamais du nœud et n'est pas chiffré ;
- un attaquant qui est **dans** un conteneur branché sur `back` (l'API, par exemple) : il voit tout en clair, comme un client légitime ;
- les données au repos : le volume de la base sur le disque, et les sauvegardes ;
- les autres réseaux : `front`, `proxy` et `ingress` restent en clair.

Ça a aussi un coût en CPU et en latence, et ça ne fonctionne pas sous Windows comme nœud Swarm.

## 4. VIP ou DNS round robin

```console
$ docker network create --driver overlay --attachable proxy
$ docker service create --name rr --network proxy --replicas 3 \
    --endpoint-mode dnsrr traefik/whoami:v1.11
$ docker run --rm --network proxy alpine:3.20 nslookup rr
Name:	rr
Address: 10.0.3.3
Name:	rr
Address: 10.0.3.4
Name:	rr
Address: 10.0.3.2
$ (3 fois de suite)
Address: 10.0.3.3 Address: 10.0.3.2 Address: 10.0.3.4
Address: 10.0.3.4 Address: 10.0.3.3 Address: 10.0.3.2
Address: 10.0.3.3 Address: 10.0.3.4 Address: 10.0.3.2
$ docker service inspect rr --format '{{json .Endpoint.VirtualIPs}} {{.Spec.EndpointSpec.Mode}}'
null dnsrr
```

Comparé à `nslookup api` (une seule VIP), `rr` renvoie **directement les 3 adresses des tâches**, dans un ordre qui change à chaque requête. Il n'y a pas de VIP (`VirtualIPs` vaut `null`). La répartition est confiée au client : il prend en général la première adresse, et il ne la remet en cause que lorsqu'il refait une résolution DNS. Si une tâche est remplacée, un client qui a mis l'ancienne adresse en cache continue à l'utiliser.

```console
$ docker service update --publish-add published=8082,target=80 rr
Error response from daemon: rpc error: code = InvalidArgument desc = EndpointSpec: port published with ingress mode can't be used with dnsrr mode
$ docker service rm rr
```

Docker refuse : le routing mesh (le mode `ingress`) repose justement sur une VIP vers laquelle il renvoie les connexions. Sans VIP, il n'y a rien vers quoi renvoyer. Un service en `dnsrr` ne peut être publié qu'en `mode: host`.

## 5. Traefik

[proxy.yml](proxy.yml) :

```yaml
services:
  traefik:
    image: traefik:v3.6
    command:
      - --entrypoints.web.address=:80
      - --providers.swarm.endpoint=unix:///var/run/docker.sock
      - --providers.swarm.exposedByDefault=false
      - --providers.swarm.network=proxy
      - --api.dashboard=true
      - --accesslog=true
    ports:
      - target: 80
        published: 8080
        protocol: tcp
        mode: host
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - proxy
    deploy:
      placement:
        constraints:
          - node.role == manager

networks:
  proxy:
    external: true
```

- `exposedByDefault=false` : Traefik ignore tout service qui ne porte pas `traefik.enable=true`. Sans ça, il exposerait aussi la base, la sauvegarde, etc.
- `network=proxy` : le réseau par lequel il joint les services. Le front est sur deux réseaux, et Traefik doit savoir lequel prendre.
- Le socket Docker est en **lecture seule**. Traefik ne fait que lire l'état du Swarm. Mais attention, `:ro` ne protège que le fichier : l'API Docker reste accessible en entier par ce socket. Quelqu'un qui prend le contrôle de Traefik peut lancer des conteneurs sur le manager. C'est le point faible de cette configuration.
- **Sur le manager**, parce que l'API Swarm (la liste des services) ne répond que sur un manager.

J'ai retiré le port `8080:80` du front, puis redéployé :

```console
$ docker service inspect quickpoll_front --format '{{json .Endpoint.Ports}}'
null
$ docker stack deploy --detach=false -c proxy.yml proxy
Creating service proxy_traefik
$ docker service ps proxy_traefik
proxy_traefik.1 manager1 Running 10 seconds ago *:8080->80/tcp,*:8080->80/tcp
$ curl -s -w ' -> %{http_code}\n' http://localhost:8080/
404 page not found
 -> 404
```

Traefik répond, avec un `404` pour l'instant, puisqu'aucun service ne l'a encore autorisé à le router.

## 6. Exposer QuickPoll

Le front rejoint le réseau `proxy` et reçoit ses étiquettes **sous `deploy.labels`**. Ce sont les étiquettes du service, celles que lit le fournisseur Swarm. Les `labels` au niveau du conteneur seraient ignorées.

```yaml
    deploy:
      labels:
        traefik.enable: "true"
        traefik.http.routers.quickpoll.rule: Host(`quickpoll.localhost`)
        traefik.http.services.quickpoll.loadbalancer.server.port: "80"
```

```console
$ curl -s http://quickpoll.localhost:8080/api/info
{"version": "1.0", "hostname": "quickpoll_api.1", "node": "worker2", "db": "up"}
$ curl -s -o /dev/null -w "%{http_code}\n" http://quickpoll.localhost:8080/
200
$ curl -s -w " %{http_code}\n" http://localhost:8080/
404 page not found
 404
$ curl -s -H "Host: quickpoll.localhost" http://127.0.0.1:8080/api/info
{"version": "1.0", "hostname": "quickpoll_api.2", "node": "worker1", "db": "up"}
```

`http://localhost:8080` répond **`404 page not found`**. Traefik choisit un routeur selon l'en-tête `Host` de la requête, et `localhost` ne correspond à aucune règle. Le `404` vient de Traefik lui-même, pas de nginx. Avec `-H "Host: quickpoll.localhost"` sur `127.0.0.1`, on retombe bien sur QuickPoll : c'est l'en-tête qui compte, pas l'adresse. C'est aussi ce qu'il faudrait faire avec des VM, sans toucher au fichier `hosts`.

## 7. Un deuxième service

```yaml
  whoami:
    image: traefik/whoami:v1.11
    networks:
      - proxy
    deploy:
      replicas: 3
      labels:
        traefik.enable: "true"
        traefik.http.services.whoami.loadbalancer.server.port: "80"
        traefik.http.routers.whoami.rule: Host(`whoami.localhost`)
        traefik.http.routers.whoami.service: whoami
        traefik.http.routers.whoami-path.rule: Host(`quickpoll.localhost`) && PathPrefix(`/whoami`)
        traefik.http.routers.whoami-path.service: whoami
        traefik.http.routers.whoami-path.middlewares: whoami-strip
        traefik.http.middlewares.whoami-strip.stripprefix.prefixes: /whoami
```

```console
$ curl -s http://whoami.localhost:8080          # 3 fois
Hostname: 67e540da559b
IP: 10.0.3.21
RemoteAddr: 10.0.3.13:40846
X-Forwarded-For: 192.168.77.1
X-Real-Ip: 192.168.77.1
---
Hostname: d9dbfaa6fa18
IP: 10.0.3.23
RemoteAddr: 10.0.3.13:51322
X-Forwarded-For: 192.168.77.1
---
Hostname: a6329a76698a
IP: 10.0.3.22
RemoteAddr: 10.0.3.13:57664
X-Forwarded-For: 192.168.77.1
$ curl -s http://quickpoll.localhost:8080/whoami/test
Hostname: d9dbfaa6fa18
GET /test HTTP/1.1
X-Forwarded-Prefix: /whoami
$ curl -s -o /dev/null -w "%{http_code}\n" http://quickpoll.localhost:8080/api/info
200
$ docker run --rm --network proxy alpine:3.20 sh -c 'nslookup tasks.quickpoll_whoami; nslookup tasks.proxy_traefik'
Address: 10.0.3.22
Address: 10.0.3.21
Address: 10.0.3.23
Address: 10.0.3.13
```

**Les IP qui répondent :** `10.0.3.21`, `.22` et `.23`, à tour de rôle. Ce sont les **IP des tâches** sur le réseau `proxy` (la même chose que `tasks.quickpoll_whoami`), et pas une VIP. Par défaut, Traefik lit la liste des tâches et fait sa propre répartition. `RemoteAddr`, toujours `10.0.3.13`, est l'adresse de Traefik sur `proxy` : pour whoami, c'est Traefik le client.

**`X-Forwarded-For`** contient `192.168.77.1`, l'adresse d'où vient vraiment la requête. Dans le lab, c'est la passerelle du réseau Docker par laquelle arrive le trafic de mon PC. Traefik l'ajoute pour que l'application connaisse le client d'origine. C'est possible grâce au **mode host** : la connexion arrive directement sur Traefik avec l'IP source d'origine. Avec le routing mesh, elle serait passée par `ingress`, et Traefik n'aurait vu qu'une adresse interne en `10.0.0.x`.

Sur `/whoami/test`, whoami reçoit `GET /test`. Le middleware `stripprefix` a retiré `/whoami` et l'a noté dans `X-Forwarded-Prefix`. Les deux routeurs sur `quickpoll.localhost` ne se gênent pas. Traefik donne la priorité à la règle la plus longue : `/whoami…` va à whoami, et tout le reste à QuickPoll (`/api/info` répond toujours 200).

## 8. Le tableau de bord

Étiquettes du service `traefik` dans [proxy.yml](proxy.yml) :

```yaml
      labels:
        traefik.enable: "true"
        traefik.http.routers.dashboard.rule: Host(`traefik.localhost`)
        traefik.http.routers.dashboard.service: api@internal
        traefik.http.services.dashboard.loadbalancer.server.port: "8080"
```

La dernière ligne ne sert à rien pour `api@internal`. Mais le fournisseur Swarm refuse un service sans port, et il faut donc lui en donner un.

```console
$ curl -s -o /dev/null -w "%{http_code}\n" http://traefik.localhost:8080/dashboard/
200
$ curl -s http://traefik.localhost:8080/api/http/routers      # mis en forme
dashboard@swarm              enabled  Host(`traefik.localhost`)  -> api@internal
quickpoll@swarm              enabled  Host(`quickpoll.localhost`)  -> quickpoll
whoami-path@swarm            enabled  Host(`quickpoll.localhost`) && PathPrefix(`/whoami`)  -> whoami  [whoami-strip@swarm]
whoami@swarm                 enabled  Host(`whoami.localhost`)  -> whoami
$ curl -s http://traefik.localhost:8080/api/http/services
quickpoll@swarm          enabled  ['http://10.0.3.18:80', 'http://10.0.3.16:80']
whoami@swarm             enabled  ['http://10.0.3.23:80', 'http://10.0.3.21:80', 'http://10.0.3.22:80']
```

Dans le navigateur (`http://traefik.localhost:8080/dashboard/`), on retrouve les 4 routeurs avec leur règle, leur service et le middleware. Ils viennent tous du fournisseur `@swarm`.

Le tableau de bord est **ouvert à tout le monde**, sans mot de passe. Il montre la carte complète des services et leurs IP internes. Je ne le laisserais pas comme ça en production : il faudrait au minimum un `basicauth` (bonus), ou ne pas l'exposer du tout.

## 9. Mettre Traefik à l'épreuve

### Mise à jour du front, à travers Traefik

L'image `quickpoll-front:1.1` existait déjà dans le registre : c'est celle du bonus du TP4, le front en vert.

```console
15:25:31 $ docker service update --image 127.0.0.1:5000/quickpoll-front:1.1 quickpoll_front
verify: Service quickpoll_front converged
15:25:53 (fin)
$ scripts/hammer.sh http://quickpoll.localhost:8080/api/info 250
15:25:43 000
15:25:45 000
15:25:48 000
15:25:50 000
Total: 250 requests, 246 OK, 4 errors
```

Les journaux de Traefik montrent d'où viennent ces erreurs :

```
"GET /api/info HTTP/1.1" 499 21 "-" "-" 69 "quickpoll@swarm" "http://10.0.3.16:80" 2002ms
"GET /api/info HTTP/1.1" 499 21 "-" "-" 71 "quickpoll@swarm" "http://10.0.3.16:80" 2006ms
"GET /api/info HTTP/1.1" 499 21 "-" "-" 73 "quickpoll@swarm" "http://10.0.3.16:80" 2010ms
"GET /api/info HTTP/1.1" 499 21 "-" "-" 75 "quickpoll@swarm" "http://10.0.3.16:80" 2012ms
```

**4 erreurs**, alors que la même mise à jour sans Traefik faisait 0 erreur au TP4. Traefik envoie les requêtes directement aux **IP des tâches**, et il ne relit la liste des tâches que périodiquement (toutes les 15 s par défaut). Quand l'ancienne tâche `10.0.3.16` a été arrêtée, Traefik a continué à lui envoyer des requêtes pendant quelques secondes. Elles sont restées bloquées jusqu'à ce que `curl` abandonne au bout de 2 s : `000` côté client, `499` (« le client a fermé la connexion ») côté Traefik. Le `start-first` et les healthchecks de Swarm ne servent à rien si le proxy ne sait pas qu'une tâche a disparu.

### Avec `traefik.swarm.lbswarm: "true"`

```console
$ docker service update --label-add traefik.swarm.lbswarm=true quickpoll_front
$ curl -s http://traefik.localhost:8080/api/http/services/quickpoll@swarm      # 20 s plus tard
['http://10.0.3.15:80']
$ docker service inspect quickpoll_front --format '{{json .Endpoint.VirtualIPs}}'
[{"NetworkID":"mpuwjvge2zs6…","Addr":"10.0.2.2/24"},{"NetworkID":"pdpvr76iu2v4…","Addr":"10.0.3.15/24"}]
15:27:15 $ docker service update --image 127.0.0.1:5000/quickpoll-front:1.0 quickpoll_front
15:27:36 (fin)
$ scripts/hammer.sh http://quickpoll.localhost:8080/api/info 250
Total: 250 requests, 250 OK, 0 errors
```

Avec cette étiquette, Traefik n'a plus qu'**un seul serveur** pour QuickPoll : `10.0.3.15`, la **VIP** du front sur le réseau `proxy`. La répartition entre les tâches revient à Swarm (IPVS), qui retire une tâche de la VIP **avant** de l'arrêter et n'ajoute la nouvelle qu'une fois saine. Résultat : **0 erreur**. En échange, on perd les fonctions de répartition de Traefik (sessions collantes, healthchecks propres à Traefik, choix de la tâche la moins chargée). J'ai mis l'étiquette dans [stack.yml](stack.yml).

### Traefik à 2 répliques

```console
$ docker service scale proxy_traefik=2
overall progress: 1 out of 2 tasks
$ docker service ps proxy_traefik
NAME              NODE       CURRENT STATE            ERROR
proxy_traefik.1   manager1   Running 7 minutes ago
proxy_traefik.2              Pending 30 seconds ago   "no suitable node (scheduling constraints not satisfied on 2 nodes; host-mode port already in use on 1 node)"
```

La 2e réplique reste en **`Pending`**, pour deux raisons que le message donne toutes les deux. Les 2 workers sont exclus par la contrainte `node.role == manager`. Et sur le seul manager, le port 8080 est déjà pris par la première réplique : en `mode: host`, le port est ouvert directement sur le nœud, et deux conteneurs ne peuvent pas écouter sur le même port du même nœud. Il faudrait plusieurs managers, ou passer Traefik en `mode: global` sur les managers, avec un répartiteur devant, ou un DNS avec plusieurs IP. Je suis revenu à 1 réplique.

### Depuis un worker

```console
[worker2] $ wget -qO- http://worker1:8080
wget: can't connect to remote host (192.168.77.12): Connection refused
[worker2] $ wget -qO- --header "Host: quickpoll.localhost" http://manager1:8080/api/info
{"version": "1.0", "hostname": "quickpoll_api.3", "node": "worker2", "db": "up"}
[worker1] $ netstat -ltn | grep 8080
(rien)
[manager1] $ netstat -ltn | grep 8080
tcp        0      0 0.0.0.0:8080            0.0.0.0:*               LISTEN
```

La requête vers `worker1:8080` **n'aboutit pas** (`Connection refused`). En `mode: host`, le port 8080 n'est ouvert que sur le nœud qui fait tourner Traefik, manager1. Aux TP précédents, avec le routing mesh, un port publié était ouvert sur **tous** les nœuds (au TP2, le 5000 du registre écoutait sur worker1 sans aucun conteneur), et n'importe quel nœud renvoyait vers le bon service. Maintenant, il faut viser l'IP du manager. En contrepartie, Traefik voit la vraie IP du client, il n'y a plus de saut supplémentaire par `ingress`, et un seul point d'entrée est exposé.

## Vérifier

```console
$ docker network ls --filter driver=overlay
NAME              DRIVER    SCOPE
ingress           overlay   swarm
proxy             overlay   swarm
quickpoll_back    overlay   swarm
quickpoll_front   overlay   swarm
$ curl -s http://quickpoll.localhost:8080/api/info
{"version": "1.0", "hostname": "quickpoll_api.1", "node": "worker2", "db": "up"}
$ curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8080/
404
$ docker service inspect quickpoll_front --format '{{json .Endpoint.Ports}}'
null
$ docker network inspect quickpoll_back --format '{{json .Options}}'
{"com.docker.network.driver.overlay.vxlanid_list":"4105","encrypted":"true"}
```

- Seul Traefik est publié : le front a `Ports` à `null`.
- `quickpoll_back` est chiffré, et j'ai vérifié qu'IPsec était réellement actif (étape 3).
- Mise à jour du front avec `hammer.sh` : 0 erreur, à condition d'avoir `lbswarm` (étape 9).
- Les 140 votes ont survécu aux deux `stack rm`.

## Bonus (non faits)

- **HTTPS auto-signé :** un deuxième point d'entrée `websecure` sur `:443`, le certificat et la clé dans des **secrets**, et un fichier de configuration dynamique (`tls.certificates`) dans une **config** Docker, lue par `--providers.file.filename`. Il faut aussi une redirection de `web` vers `websecure`.
- **`basicauth` sur le tableau de bord :** un middleware `basicauth` avec `usersfile` pointant sur un secret qui contient la ligne `admin:$apr1$…` générée par `htpasswd`. Il ne faut surtout pas mettre le hachage en clair dans les étiquettes, puisque `docker service inspect` les affiche.
- **`dig` avec `nicolaka/netshoot` pendant un `scale` :** `dig tasks.api` renverrait 3 puis 5 adresses au fil de l'arrivée des tâches, et `dig api` toujours la même VIP. C'est la différence de l'étape 1, observée en direct.
