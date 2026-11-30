# TP7 – Secrets et sécurité du cluster

Date : 30/11/2026

Que pourrait lire ou faire quelqu'un qui récupère le dépôt Git, un conteneur ou le disque du manager ? Je l'ai vérifié, puis j'ai réduit ces risques un par un, en mesurant chaque fois l'avant et l'après.

Pour chaque manipulation, j'écris d'abord ce que je pensais qu'il allait se passer (**Prédiction**), puis ce qui s'est passé (**Résultat**).

| Fichier | Contenu |
|---|---|
| [stack.yml](stack.yml) | la stack du TP6 avec un secret versionné, une config nginx, les services durcis et les images corrigées |
| [proxy.yml](proxy.yml) | Traefik, inchangé |
| [configs/nginx.v1.conf](configs/nginx.v1.conf), [configs/nginx.v2.conf](configs/nginx.v2.conf) | les deux versions de la config du front |
| [scripts/rotate-db-password.sh](scripts/rotate-db-password.sh) | la rotation du mot de passe (runbook) |
| [images/](images/) | les Dockerfile corrigés après le scan, et `.trivyignore` (les vulnérabilités acceptées) |
| [.gitignore](.gitignore) | `db_password*.txt`, `*.key`, `*.dump` |

Les mesures sont faites avec `hammer.sh`, lancé dans manager1 comme aux TP précédents (sauf à l'étape 5).

## Mesures avant / après

| | Avant | Après |
|---|---|---|
| Mot de passe de la base | `db_password.txt` du TP3, secret `0444` lisible par tous les utilisateurs du conteneur | nouveau mot de passe, secret `0400` réservé à l'uid 1000. L'ancien est refusé. |
| Coupure pendant la rotation | | 102 réponses `503` sur 328, en deux fenêtres (23 s + 8 s), 0 vote perdu |
| Config nginx | dans l'image (reconstruire pour la changer) | config Docker v1 puis v2, retour arrière en une commande, 0 erreur sur 3 820 requêtes |
| CA du Swarm | empreinte `9B:50:6C…` | empreinte `01:62:15…`, nouveaux certificats sur les 3 nœuds en 4 s, 0 erreur |
| Disque du manager volé | clés de la base Raft lisibles sur le disque | autolock : il faut la clé pour démarrer le manager |
| API | root, système de fichiers en écriture, 14 capacités par défaut | uid 1000, lecture seule, 0 capacité |
| Front | root, écriture, capacités par défaut | maître root, lecture seule (+2 `tmpfs`), 3 capacités |
| Vulnérabilités HIGH/CRITICAL de l'API | 59, dont 6 avec correctif | 53, dont 0 avec correctif (acceptées et datées) |
| Vulnérabilités HIGH/CRITICAL du front | 77 (3 CRITICAL), toutes avec correctif | **0** |

## 1. L'inventaire : qui peut lire quoi ?

**Prédiction :** le mot de passe actuel ne sera nulle part, sauf dans le fichier de secret à l'intérieur des conteneurs qui le montent. Je m'attends en revanche à retrouver dans Git le mot de passe de l'ancienne version de QuickPoll.

| Endroit | Trouvé ? | Comment j'ai vérifié |
|---|---|---|
| Le fichier de stack | Non | `grep -c "<mdp>" stack.yml` donne 0. Seuls le nom du secret et le chemin (`DB_PASSWORD_FILE: /run/secrets/db_password`) y figurent. |
| L'historique Git, mot de passe actuel | Non | `git log --all -S"<mdp>"` et `git grep "<mdp>" $(git rev-list --all)` ne donnent rien. `db_password.txt` est dans `.gitignore` depuis le TP3. |
| L'historique Git, ancien QuickPoll | **Oui** | `git log --all -S'SuperSecret2026!'` trouve les commits `3f0b9a6` et `f221974`. On le trouve aussi dans `HEAD` : `tp-02-quickpoll/stack.original.yml`, `RENDU.md`, `captures/07-risques-invisibles.txt`. |
| Ce que Docker affiche du secret | Non | `docker secret inspect` ne montre que le nom, l'ID, les dates et les étiquettes, jamais le contenu. |
| Ce que Docker affiche des services | Non | `docker service inspect quickpoll_api` (et db, backup) ne contient pas le mot de passe (`grep -c` donne 0). On y voit `"SecretName":"quickpoll_db_password"`, `"Mode":292` (`0444`), UID et GID `0`. |
| Les variables d'environnement de l'API | Non | `docker exec <api> env` donne seulement `DB_PASSWORD_FILE=/run/secrets/db_password`. |
| Le système de fichiers de l'API | **Oui** | `grep -rl "<mdp>" /` (hors `/proc` et `/sys`) trouve `/run/secrets/db_password`. |
| Le même endroit dans le front | Non | `ls /run/secrets` donne `No such file or directory`. Le front ne reçoit pas le secret. |
| Le disque du manager | Non | Rien dans `/var/lib/docker/swarm` : la base Raft est dans `raft/wal-v3-encrypted/`, donc chiffrée. |

**Résultat :** conforme à ma prédiction. Le mot de passe de l'ancien QuickPoll, lui, est en clair dans Git pour toujours : l'effacer du dossier ne suffit pas, il reste dans les commits. Comme ce mot de passe a fuité, il ne doit plus jamais être réutilisé. Pour le faire vraiment disparaître, il faudrait réécrire l'historique (`git filter-repo`) puis forcer le push, et ça ne servirait à rien pour les copies déjà clonées.

**Où le secret est monté :**

```console
$ docker exec <api> mount | grep secrets
tmpfs on /run/secrets/db_password type tmpfs (ro,relatime)
$ docker exec <api> ls -ln /run/secrets
-r--r--r-- 1 0 0 33 Nov 30 15:20 db_password
$ docker exec <api> id
uid=0(root) gid=0(root) groups=0(root)
```

Il est monté dans `/run/secrets/db_password`, sur un système de fichiers **`tmpfs`** (en mémoire, jamais écrit sur le disque du nœud), en **lecture seule**, appartenant à root, avec les droits `0444` : lisible par tous les utilisateurs du conteneur.

**Ce que protège un secret Docker :**
- il est chiffré dans la base Raft des managers, et chiffré pendant le transport vers les nœuds (TLS mutuel) ;
- il n'est envoyé qu'aux nœuds qui font tourner une tâche qui en a besoin, et n'existe qu'en mémoire sur ces nœuds ;
- il n'apparaît ni dans l'image, ni dans `docker inspect`, ni dans les variables d'environnement. Celles-ci finissent souvent dans les journaux, les rapports d'erreur ou `/proc/<pid>/environ` ;
- seuls les services qui le déclarent le reçoivent : le front ne l'a pas.

**Ce qu'il ne protège pas,** si un attaquant entre dans le conteneur de l'API : un simple `cat /run/secrets/db_password` lui donne le mot de passe. L'application elle-même doit pouvoir le lire, donc quiconque exécute du code avec ses droits le lit aussi. Ça vaut aussi pour root sur un nœud qui fait tourner l'API, et pour une application qui l'écrirait dans ses journaux. Le secret protège le stockage et le transport, pas l'usage.

## 2. Changer le mot de passe de la base

### La solution évidente

**Prédiction :** Docker refusera de modifier le secret, comme au TP5.

```console
$ openssl rand -hex 16 | tr -d '\r' > db_password.txt          # nouveau contenu, même nom
$ docker stack deploy -c stack.yml quickpoll
failed to update secret quickpoll_db_password: Error response from daemon: rpc error: code = InvalidArgument desc = only updates to Labels are allowed
$ docker secret rm quickpoll_db_password
Error response from daemon: rpc error: code = InvalidArgument desc = secret 'quickpoll_db_password' is in use by the following services: quickpoll_backup, quickpoll_api, quickpoll_db
```

**Résultat :** un secret est immuable, et on ne peut pas supprimer un secret utilisé par un service. J'ai remis l'ancien fichier en place, et le nouveau mot de passe est devenu `db_password_v2.txt`.

### Deux versions côte à côte

Le secret change de **nom**, mais garde la même **cible** dans le conteneur :

```yaml
    secrets:
      - source: db_password_v2   # le secret change de nom...
        target: db_password      # ...mais l'application lit toujours /run/secrets/db_password

secrets:
  db_password_v2:
    external: true
    name: quickpoll_db_password_v2
```

Je crée le secret à part (`docker secret create quickpoll_db_password_v2 db_password_v2.txt`), au lieu de le laisser créer par la stack. Comme ça, le nom de la version est explicite et ne dépend pas d'un fichier sur le disque du manager. Pendant la bascule, les deux secrets existent : les tâches déjà lancées gardent l'ancien, les nouvelles reçoivent le nouveau, au même chemin.

### L'ordre : la base, puis l'application

**Prédiction :** l'image Postgres ne lit `POSTGRES_PASSWORD_FILE` qu'à la création de la base.

```console
$ docker run --rm --entrypoint sh postgres:17-alpine -c 'grep -n "DATABASE_ALREADY_EXISTS\|appears to contain" /usr/local/bin/docker-entrypoint.sh'
247:		DATABASE_ALREADY_EXISTS='true'
347:		if [ -z "$DATABASE_ALREADY_EXISTS" ]; then
376:				PostgreSQL Database directory appears to contain a database; Skipping initialization
```

**Résultat :** confirmé, aussi par la documentation de l'image (« will not have any effect if you start the container with a data directory that is already initialized »). Donner un nouveau secret à la base ne change **pas** son mot de passe. Il faut le changer en SQL (`ALTER ROLE`), et c'est donc la base qui passe en premier. Dans l'autre ordre, l'API arriverait avec un mot de passe que la base ne connaît pas encore. Dès le `ALTER ROLE`, les API qui ont encore l'ancien mot de passe sont refusées : il faut les basculer juste après, le plus vite possible.

[scripts/rotate-db-password.sh](scripts/rotate-db-password.sh) :
1. `ALTER ROLE quickpoll PASSWORD …` par une tâche ponctuelle sur le réseau `back`, qui reçoit les deux secrets (`old` et `new`), se connecte avec l'ancien et définit le nouveau. Personne ne tape le mot de passe, et il ne passe ni dans une commande ni dans une variable d'environnement.
2. Tout de suite, l'API passe au nouveau secret (`--secret-rm` / `--secret-add … target=db_password`, `--update-parallelism 0`).
3. `docker stack deploy` pour la base et la sauvegarde, qui reprennent le nouveau secret et qui retrouvent leurs réglages de mise à jour.
4. `docker secret rm` de l'ancien.

### La mesure

**Prédiction :** une coupure de quelques secondes entre le `ALTER ROLE` et l'arrivée des nouvelles API.

```console
$ docker secret create quickpoll_db_password_v2 db_password_v2.txt
votes avant : "total": 140
$ scripts/rotate-db-password.sh quickpoll_db_password quickpoll_db_password_v2
15:37:35 1. ALTER ROLE dans la base
ALTER ROLE
15:37:38 2. l'API passe sur quickpoll_db_password_v2
15:38:04 3. stack deploy (db, backup, et l'API retrouve ses réglages de mise à jour)
15:38:31 4. suppression de quickpoll_db_password
15:38:31 terminé

hammer.sh sur /api/poll :
Total: 328 requests, 226 OK, 102 errors        (toutes en 503)
erreurs de 15:37:37 à 15:38:00, puis de 15:38:06 à 15:38:14
votes après : "total": 140
```

**Résultat :** plus long que prévu. **102 erreurs `503`, en deux fenêtres, et 0 vote perdu.**
- **23 s (15:37:37 à 15:38:00)** : les API qui ont l'ancien mot de passe sont refusées par la base. J'avais demandé `--update-parallelism 0` pour tout remplacer d'un coup, mais le nombre d'erreurs diminue petit à petit : les API ont été remplacées **une par une**. L'API est limitée à 2 répliques par worker (`max_replicas_per_node: 2`), donc 4 places pour 3 répliques. En `start-first`, il ne reste qu'une place libre pour démarrer une nouvelle tâche avant d'arrêter une ancienne. Je n'avais pas vu ce lien entre placement et mise à jour.
- **8 s (15:38:06 à 15:38:14)** : la base redémarre, parce que son secret change. Elle est en `stop-first` (une seule base sur son volume), d'où la coupure.

Pour faire mieux la prochaine fois :
- relever temporairement `max_replicas_per_node` pendant la rotation ;
- ou passer par un deuxième rôle Postgres (créer `quickpoll_v2`, basculer l'API, puis supprimer l'ancien rôle) : pendant la bascule, les deux mots de passe sont valides et il n'y a aucune coupure. C'est le bonus « rôle avec les droits nécessaires », et c'est surtout la vraie bonne façon de faire.

### Prouver que l'ancien mot de passe ne marche plus

Le piège annoncé par le sujet existe bien :

```console
[worker1] $ docker exec <db> psql -U quickpoll -tAc "select count(*) from votes"      # aucun mot de passe demandé
140
[worker1] $ docker exec <db> sh -c 'grep -vE "^#|^$" $PGDATA/pg_hba.conf'
local   all             all                                     trust
host    all             all             127.0.0.1/32            trust
...
host all all all scram-sha-256
```

Dans le conteneur de la base, les connexions locales sont en `trust` : aucun mot de passe n'est vérifié. Un test fait là ne prouverait donc rien. J'ai testé **par le réseau**, comme l'API, avec une tâche ponctuelle par mot de passe :

```console
$ docker secret create pwtest_old db_password.txt
$ docker service create --name pwtest --mode replicated-job --restart-condition none \
    --network quickpoll_back --secret source=pwtest_old,target=pw postgres:17-alpine \
    sh -c 'PGPASSWORD="$(cat /run/secrets/pw)" psql -h db -U quickpoll -d quickpoll -tAc "select count(*) from votes"'
psql: error: connection to server at "db" (10.0.1.2), port 5432 failed: FATAL:  password authentication failed for user "quickpoll"
$ (même chose avec quickpoll_db_password_v2)
140
$ docker secret rm pwtest_old
```

L'ancien mot de passe est **refusé**, le nouveau fonctionne, et le total des votes n'a pas changé. Mon premier essai n'avait pas `--restart-condition none` : comme la tâche échouait (c'était le but), Swarm la relançait sans fin, et `--detach=false` attendait pour toujours.

La sauvegarde a repris avec le nouveau secret : `15:41:21 saved /backups/quickpoll-20261130-154121.dump`.

## 3. Sortir la configuration de l'image

La config nginx du front est maintenant une **config Docker**, montée à la place de celle de l'image :

```yaml
  front:
    configs:
      - source: front_nginx_v2
        target: /etc/nginx/conf.d/default.conf

configs:
  front_nginx_v1:
    file: ./configs/nginx.v1.conf
  front_nginx_v2:
    file: ./configs/nginx.v2.conf
```

La v1 masque la version de nginx et ajoute un en-tête qui permet de savoir quelle config est active :

```console
(avant)  Server: nginx/1.27.5
$ docker stack deploy -c stack.yml quickpoll
Creating config quickpoll_front_nginx_v1
(après)  Server: nginx
         X-Quickpoll-Config: v1
```

**Prédiction :** modifier `nginx.v1.conf` et redéployer échouera, comme pour le secret.

```console
$ docker stack deploy -c stack.yml quickpoll        # nginx.v1.conf modifié
failed to update config quickpoll_front_nginx_v1: Error response from daemon: rpc error: code = InvalidArgument desc = only updates to Labels are allowed
```

**Résultat :** refusé. Deuxième changement, donc une v2 qui ajoute des en-têtes de sécurité :

```console
$ docker stack deploy --detach=false -c stack.yml quickpoll
Creating config quickpoll_front_nginx_v2
X-Quickpoll-Config: v2
X-Content-Type-Options: nosniff
X-Frame-Options: DENY
Referrer-Policy: no-referrer
$ docker service rollback quickpoll_front
rollback: manually requested rollback
X-Quickpoll-Config: v1
$ docker stack deploy --detach=false -c stack.yml quickpoll       # retour à la v2
X-Quickpoll-Config: v2

hammer.sh sur / pendant tout ça : Total: 3820 requests, 3820 OK, 0 errors
```

**Pourquoi Docker refuse de modifier une config :** une tâche doit pouvoir être recréée à l'identique. Si le contenu d'une config pouvait changer sous le même nom, deux répliques du même service pourraient tourner avec deux contenus différents. Et une tâche recréée après une panne prendrait silencieusement la nouvelle version, sans passer par une mise à jour progressive ni par les healthchecks. Avec des versions immuables, changer de config est une **mise à jour du service** comme une autre (progressive, surveillée, avec retour arrière automatique).

**L'avantage pour le retour arrière :** l'ancienne version existe toujours. `docker service rollback` est revenu à la v1 en quelques secondes, sans rien reconstruire ni retrouver l'ancien fichier, et sans aucune erreur. Il suffit de ne pas supprimer une config tant qu'on peut encore vouloir y revenir.

**Config ou secret :**

| | Config | Secret |
|---|---|---|
| Stockage | base Raft des managers | base Raft, chiffré |
| Dans le conteneur | fichier sur le disque du nœud, droits `0444` par défaut | `tmpfs` en mémoire, jamais sur le disque du nœud |
| Lisible par un administrateur | **oui** : `docker config inspect --pretty` affiche le contenu (`Data:`) | non, jamais réaffiché après la création |
| Exemples | `nginx.conf`, config Traefik, règles Prometheus, `backup.sh` | mot de passe de la base, clé privée TLS, jeton d'API, `htpasswd` |

En résumé : tout ce qu'on accepterait de voir dans un dépôt public va dans une config, tout ce qui donne un accès va dans un secret.

## 4. L'identité des nœuds

```console
$ docker info
  CA Configuration:
   Expiry Duration: 3 months
$ docker info --format '{{json .Swarm.Cluster.Spec.CAConfig}}'
{"NodeCertExpiry":7776000000000000}
[worker1] $ openssl x509 -in /var/lib/docker/swarm/certificates/swarm-node.crt -noout -subject -issuer -dates
subject=O=j5bo55mox79i7vaiufciaml1i, OU=swarm-worker, CN=m78jtrxygsy081uid06vffro6
issuer=CN=swarm-ca
notBefore=Nov 30 13:18:00 2026 GMT
notAfter=Feb 28 14:18:00 2027 GMT
[manager1] $ openssl x509 -in /var/lib/docker/swarm/certificates/swarm-root-ca.crt -noout -subject -dates -fingerprint -sha256
subject=CN=swarm-ca
notAfter=Nov 25 14:12:00 2046 GMT
sha256 Fingerprint=9B:50:6C:A8:4D:D0:38:D9:…
```

Les certificats des nœuds sont signés par **l'autorité de certification interne du Swarm** (`CN=swarm-ca`), que les managers détiennent et qui a été créée au `docker swarm init`. Ils sont valables **3 mois** par défaut (`7776000000000000` ns, soit 90 jours) et renouvelés automatiquement avant l'expiration. Le certificat porte l'identité du nœud : `O` est l'ID du cluster, `OU` le **rôle** (`swarm-worker` ou `swarm-manager`) et `CN` l'ID du nœud. C'est ce rôle signé qui empêche un worker de se faire passer pour un manager. La CA racine, elle, est valable 20 ans.

**Prédiction :** les nœuds resteront connectés pendant le renouvellement de la CA, puisque Swarm signe les nouveaux certificats avec l'ancienne CA et la nouvelle pendant la transition.

```console
15:59:22 $ docker swarm ca --rotate
-----BEGIN CERTIFICATE-----
…
-----END CERTIFICATE-----
15:59:26 (fin)
$ docker node ls
manager1   Ready     Active         Leader
worker1    Ready     Active
worker2    Ready     Active
[manager1] notBefore=Nov 30 14:59:00 2026 GMT notAfter=Feb 28 15:59:00 2027 GMT sha256 Fingerprint=01:62:15:16:CE:C2:36:…
[worker1]  notBefore=Nov 30 14:59:00 2026 GMT notAfter=Feb 28 15:59:00 2027 GMT sha256 Fingerprint=01:62:15:16:CE:C2:36:…
[worker2]  notBefore=Nov 30 14:59:00 2026 GMT notAfter=Feb 28 15:59:00 2027 GMT sha256 Fingerprint=01:62:15:16:CE:C2:36:…
hammer.sh sur /api/poll : Total: 50 requests, 50 OK, 0 errors
```

**Résultat :** en 4 secondes, nouvelle CA (empreinte `9B:50…` remplacée par `01:62…`) et nouveaux certificats sur les 3 nœuds. Tous sont restés `Ready`, et l'application a répondu sans erreur. On le ferait après le vol d'une clé de manager, ou si la CA a été compromise.

**Le trafic API ↔ base est-il chiffré par ces certificats ? Non.** Les certificats des nœuds protègent le **plan de contrôle** : la communication entre les nœuds et les managers (port 2377, TLS mutuel), la réplication Raft entre managers, et la distribution des tâches, des secrets et des configs. Le trafic des **applications** sur un réseau overlay passe dans des tunnels VXLAN (UDP 4789), qui sont **en clair** par défaut. Ici, il se trouve que l'échange API ↔ base est chiffré, mais grâce à l'option `encrypted` du réseau `back` (TP6), c'est-à-dire IPsec. Les clés IPsec sont générées par les managers, envoyées aux nœuds par le canal TLS et renouvelées toutes les 12 heures. Les certificats servent donc à distribuer ces clés, pas à chiffrer le trafic. Les réseaux `front` et `proxy`, eux, sont en clair entre les nœuds.

## 5. Verrouiller les managers

```console
$ docker swarm update --autolock=true
Swarm updated.
To unlock a swarm manager after it restarts, run the `docker swarm unlock`
command and provide the following key:

    SWMKEY-1-…(masquée)…
```

J'ai mis la clé **avant de continuer** dans un fichier en dehors du dépôt et du cluster, sur mon PC (dans un gestionnaire de mots de passe pour un vrai cluster). Elle n'apparaît dans aucun fichier du dépôt ni dans ce README.

**Prédiction :** après le redémarrage, le manager restera verrouillé, sans plan de contrôle. Les conteneurs des workers continueront de tourner, mais ceux de manager1 ne repartiront pas. Comme Traefik ne tourne que sur manager1 (mode host), **le site sera entièrement coupé**, même si l'API et la base fonctionnent toujours.

Mesure avec `hammer.sh`, cette fois depuis Windows (lancé dans manager1, il serait mort avec lui) :

```console
15:59:55 $ docker restart lab-manager1
15:59:58 (dockerd du manager répond)
$ docker node ls
Error response from daemon: Swarm is encrypted and needs to be unlocked before it can be used. Please use "docker swarm unlock" to unlock it.
$ docker info | grep Swarm
 Swarm: locked
$ docker ps                       # sur manager1
(rien)
[worker1] $ docker ps
quickpoll_whoami.3…   Up About a minute
quickpoll_front.1…    Up 14 minutes (healthy)
quickpoll_db.1…       Up 21 minutes (healthy)
quickpoll_api.3…      Up 22 minutes (healthy)
[worker2] l'API interrogée de l'intérieur :
{"version": "1.0", "hostname": "quickpoll_api.2", "node": "worker2", "db": "up"}
16:00:20 toujours verrouillé :  Swarm: locked
16:00:32 $ docker swarm unlock          # clé passée sur l'entrée standard
16:00:33 déverrouillé
16:01:15 le site répond
$ docker swarm unlock-key --rotate
Successfully rotated manager unlock key.
```

**Résultat :** exactement ce que j'avais prédit. Le site a été coupé **78 secondes**. Environ 36 s correspondent au temps où j'observais le manager verrouillé, l'équivalent du temps de réaction d'un humain. Il a fallu **42 s** de plus après le déverrouillage pour que Swarm relance Traefik sur manager1 et que Traefik retrouve ses routes. Pendant toute la coupure, l'API et la base tournaient sur les workers sans rien voir : seule l'entrée manquait. J'ai ensuite fait tourner la clé (`unlock-key --rotate`) et remplacé l'ancienne par la nouvelle dans mon fichier.

**Contre quelle attaque :** le **vol du disque** (ou d'une sauvegarde, ou d'un snapshot de VM) d'un manager. Sans autolock, la clé qui chiffre la base Raft est stockée sur le même disque, dans `swarm-node.key`. Avec le disque, un attaquant déchiffre la base Raft et lit **tous les secrets du cluster** en clair, ainsi que la clé de la CA, avec laquelle il peut fabriquer des certificats de nœud. Avec l'autolock, cette clé est elle-même chiffrée par la clé de déverrouillage, qui n'est pas sur le disque.

**Son prix, un dimanche à 3 h du matin :** le manager redémarre après une mise à jour du noyau ou une coupure de courant, et il reste verrouillé tant que personne ne vient taper la clé. Pas de nouvelle tâche, pas de réparation, pas de déploiement. Et ici, comme le seul point d'entrée tourne sur le manager, le site est coupé. Il faut une astreinte qui a accès à la clé. Avec 3 managers, ça se passe mieux : un seul manager verrouillé ne bloque pas le cluster, puisque les deux autres gardent le quorum.

**Si la clé est perdue et qu'il n'y a qu'un seul manager :** il n'y a aucun moyen de déverrouiller. `--force-new-cluster` exige lui aussi un manager déverrouillé. Il reste à repartir de zéro :
1. `docker swarm leave --force` sur le manager, et `docker swarm leave` sur les workers ;
2. nouveau `docker swarm init`, puis on refait joindre les nœuds et on remet les étiquettes (`db=true`, `backup=true`) ;
3. on **recrée les secrets à partir de leur source**, puisque leur contenu est perdu avec la base Raft. D'où l'importance de garder le mot de passe ailleurs, dans un gestionnaire de mots de passe ;
4. on redéploie les stacks. Les volumes `local` des nœuds survivent, donc la base retrouve ses données si elle retombe sur le même nœud, et les sauvegardes sont toujours là.

Avec plusieurs managers, il suffit qu'un seul soit déverrouillé pour retirer et rajouter les autres.

**État final : l'autolock est activé** (`Autolock Managers: true`). Au prochain redémarrage du lab, il faudra `docker exec -i lab-manager1 docker swarm unlock` avec la clé.

## 6. Durcir les services

Un réglage à la fois, en vérifiant l'application entre chaque. Les mises à jour du front ont `failure_action: rollback` (TP4), donc un réglage qui casse le service est annulé automatiquement, sans coupure.

### L'API

| Réglage | Prédiction | Résultat |
|---|---|---|
| `user: "1000:1000"` | Ça marche, l'API n'écrit nulle part et écoute sur le port 8000. | OK, `uid=1000`. Mais le secret restait lisible, puisqu'il est en `0444`. |
| secret `uid: "1000"`, `gid: "1000"`, `mode: 0400` | Seul l'uid 1000 pourra le lire. | OK : `-r-------- 1 1000 1000 db_password`. |
| `read_only: true` | Ça marche : Python n'écrit pas de `.pyc` pour le script principal. | OK. `touch /app/x` et `touch /tmp/x` donnent `Read-only file system`, et l'API fonctionne. |
| `cap_drop: [ALL]` | Ça marche : port 8000 et aucune opération privilégiée. | OK. `CapEff: 0000000000000000`. |
| `security_opt: [no-new-privileges:true]` | Appliqué. | **Ignoré**, voir plus bas. |

### Le front

| Réglage | Prédiction | Résultat |
|---|---|---|
| `user: "101:101"` (nginx) | Ça casse : l'image est prévue pour démarrer en root. | **Cassé**, retour arrière automatique. |
| `read_only: true` | Ça casse : nginx écrit son cache et son PID. | **Cassé**, retour arrière automatique. |
| plus `tmpfs` sur `/var/cache/nginx` et `/var/run` | Ça repasse. | OK. |
| `cap_drop: [ALL]` | Ça casse : le maître root fait des `chown` et lance les workers sous un autre utilisateur. | **Cassé**, retour arrière automatique. |
| plus `cap_add: [CHOWN, SETUID, SETGID]` | Ça repasse. Il faudra peut-être aussi `NET_BIND_SERVICE` pour le port 80. | OK sans `NET_BIND_SERVICE` (0 erreur sur 168 requêtes pendant le déploiement). |

Ce que disent les journaux quand ça casse (`docker service logs quickpoll_front`) :

```
# user: "101:101"
nginx: [emerg] mkdir() "/var/cache/nginx/client_temp" failed (13: Permission denied)
# read_only: true
10-listen-on-ipv6-by-default.sh: info: can not modify /etc/nginx/conf.d/default.conf (read-only file system?)
nginx: [emerg] mkdir() "/var/cache/nginx/client_temp" failed (30: Read-only file system)
# cap_drop: [ALL]
nginx: [emerg] chown("/var/cache/nginx/client_temp", 101) failed (1: Operation not permitted)
```

Chaque fois, `UpdateStatus` passe en `rollback_completed` et la page reste en `200`.

**Les dossiers dont nginx a réellement besoin en écriture :** `/var/cache/nginx` (fichiers temporaires des requêtes et du proxy) et `/var/run` (le fichier `nginx.pid`). C'est tout. Je les ai montés en `tmpfs` (en mémoire, vidés à chaque démarrage), et le reste de l'image est en lecture seule :

```yaml
    read_only: true
    cap_drop: [ALL]
    cap_add: [CHOWN, SETUID, SETGID]
    volumes:
      - type: tmpfs
        target: /var/cache/nginx
      - type: tmpfs
        target: /var/run
```

```console
$ docker exec <front> sh -c 'grep CapEff /proc/1/status; ps -o user,args'
CapEff:	00000000000000c1
USER     COMMAND
root     nginx: master process nginx -g daemon off;
nginx    nginx: worker process
nginx    nginx: worker process
$ docker exec <front> cat /proc/sys/net/ipv4/ip_unprivileged_port_start
0
```

`0xc1` correspond à CHOWN, SETGID et SETUID, et rien d'autre. Le port 80 n'a pas eu besoin de `NET_BIND_SERVICE` : Docker fixe `ip_unprivileged_port_start=0` dans le réseau du conteneur, donc n'importe quel port est autorisé.

### Ce que `docker stack deploy` applique vraiment

```console
$ docker stack deploy -c stack.yml quickpoll
Ignoring unsupported options: security_opt
$ docker service inspect quickpoll_api --format '…'
User=1000:1000 ReadOnly=true CapDrop=[ALL] CapAdd=[] Privileges={"CredentialSpec":null,"SELinuxContext":null,"NoNewPrivileges":false}
[worker1] $ docker inspect <api> --format '{{.HostConfig.CapDrop}} {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.SecurityOpt}} {{.Config.User}}'
[ALL] true [] 1000:1000
[worker1] $ docker exec <api> grep NoNewPrivs /proc/1/status
NoNewPrivs:	0
```

`user`, `read_only`, `cap_drop`, `cap_add` et les montages `tmpfs` sont bien appliqués. **`security_opt` est ignoré**, et la sortie le dit en une ligne qu'il est facile de manquer. `NoNewPrivileges` reste à `false` jusque dans le conteneur. Le champ existe dans l'API Swarm, mais `docker service create/update --help` n'a aucune option pour le régler. Sans la vérification avec `inspect`, j'aurais cru être protégé. Il faut toujours vérifier ce qui est réellement appliqué, et pas seulement ce qui est écrit dans le fichier. J'ai retiré `security_opt` du fichier et laissé un commentaire.

## 7. Scanner les images

Trivy, lancé sur mon PC dans un conteneur (`aquasec/trivy`, avec le socket Docker et un volume de cache), sur les images du kit reconstruites en local :

```console
$ docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v trivy-cache:/root/.cache \
    aquasec/trivy:latest image -q --severity HIGH,CRITICAL quickpoll-front:1.0
```

| Image | Base | HIGH/CRITICAL | Avec correctif |
|---|---|---|---|
| `quickpoll-api:1.0` | `python:3.13-slim`, Debian 13.8 | 59 HIGH (54 Debian, 5 Python) | 6 (1 Debian, les 5 Python) |
| `quickpoll-front:1.0` | `nginx:1.27-alpine`, **Alpine 3.21.3, fin de vie** | 77 (74 HIGH, **3 CRITICAL**) | **77** |

Les 5 vulnérabilités Python (`msgpack`, `setuptools`, `urllib3`) ne viennent pas de notre code : elles viennent de `pip` et `setuptools`, livrés avec l'image Python de base. Le front, lui, tournait sur une version d'Alpine qui ne reçoit plus de correctifs (`EOSL: True`).

Les corrections, dans [images/](images/), sans toucher au kit (`docker build -f tp7/images/….Dockerfile … starter/app/…`) :
- **front 1.2** : base `nginx:1.30-alpine` (branche stable, Alpine 3.24), plus `apk upgrade --no-cache`. Le simple changement de base faisait passer de 77 à 6, et l'`apk upgrade` règle les 6 qui restaient ;
- **API 1.1** : `apt-get upgrade -y`, puis `pip uninstall -y pip setuptools` après l'installation des dépendances (ils ne servent qu'à installer), et `USER 1000:1000` directement dans l'image.

| Image | Avant | Après | Avec correctif après |
|---|---|---|---|
| front | 77 (3 CRITICAL) | **0** | 0 |
| API | 59 | **53** | **0** |

Puis déploiement des deux images corrigées, à travers Traefik : `Total: 269 requests, 269 OK, 0 errors`.

**Les vulnérabilités sans correctif.** Il en reste 53 dans l'API, soit **13 CVE distinctes** (la même CVE compte une fois par paquet) : util-linux (9 paquets), ncurses, OpenSSL (QUIC), systemd/udev, acl, sqlite, perl. Debian les marque toutes `affected`, sans correctif publié. **Ma décision : les accepter pour l'instant, avec une date d'expiration**, parce que l'API n'utilise aucun de ces composants de manière exploitable :
- elle ne monte rien et n'a aucune capacité (`CAP_SYS_ADMIN` serait nécessaire pour les failles de util-linux) ;
- elle ne fait pas de QUIC (OpenSSL) ;
- elle ne lance ni terminal, ni sqlite, ni perl.

**Où je l'écris :** dans [images/.trivyignore](images/.trivyignore), à côté du Dockerfile. Chaque CVE y est listée avec sa justification et une date `exp:2027-01-31`. Passé cette date, Trivy les signale de nouveau et oblige à refaire le point. Avec ce fichier, `trivy image --ignorefile images/.trivyignore --exit-code 1 quickpoll-api:1.1` sort avec le code `0`, ce qui permettrait de l'utiliser en CI. La vraie solution, plutôt que d'ignorer ces CVE, serait une image de base plus petite qui ne contient pas ces paquets (`python:3.13-alpine` ou une image distroless). Je l'ai notée dans le même fichier.

## Un incident pendant le TP

Au premier redéploiement de l'étape 3, `whoami` est tombé à **0/3**, et `stack deploy --detach=false` a attendu sans fin. Voici ce qui s'est passé :
1. Docker Hub répondait `429 Too Many Requests` aux nœuds du lab. `stack deploy` n'a donc pas pu résoudre le digest de `traefik/whoami:v1.11`, et la spec du service est passée d'une image avec digest à un simple tag.
2. Ce changement de spec a déclenché un remplacement des tâches.
3. Les nœuds ont alors voulu résoudre le tag sur Docker Hub, se sont fait refuser, et ont rejeté la tâche (`Rejected … 429 Too Many Requests`), alors que l'image était déjà présente en local.

La correction : `whoami` est copié dans notre registre (`127.0.0.1:5000/whoami:v1.11`), comme les images QuickPoll, dans `tp7/stack.yml` et dans `tp6/stack.yml`. Une image qui ne vient que de Docker Hub dépend d'un service extérieur à chaque redéploiement.

J'ai aussi trouvé un service `test` oublié du TP2, qui tournait en boucle depuis. Je l'ai supprimé, et l'histoire est racontée dans `tp2/README.md`.

## Vérifier

```console
mot de passe actuel dans Git (historique complet) : 0 / dans les fichiers suivis ou non ignorés : 0
dans docker service inspect (api, db, backup) : 0
$ docker exec <api> env | grep -i pass
DB_PASSWORD_FILE=/run/secrets/db_password
ancien mot de passe par le réseau : FATAL:  password authentication failed for user "quickpoll"
votes : 140 avant et après la rotation
$ docker info | grep Autolock
  Autolock Managers: true
après redémarrage : Swarm: locked ; après unlock : manager1, worker1, worker2 Ready
API: User=1000:1000 ReadOnly=true CapDrop=[ALL]
$ git status --short --ignored tp7
!! tp7/db_password.txt
!! tp7/db_password_v2.txt
```

## À l'oral

**1. « Je supprime l'ancien secret juste après avoir créé le nouveau. »** Docker refuse tant qu'un service l'utilise (`secret … is in use by the following services`). Si on force en retirant d'abord le secret des services, les tâches sont recréées avec le nouveau secret, et l'API utilise le nouveau mot de passe **avant** le `ALTER ROLE` : elle est refusée par la base, et c'est une coupure. Surtout, il n'y a plus de retour arrière possible : un `docker service rollback` voudrait remonter l'ancien secret, qui n'existe plus. On ne supprime l'ancien qu'à la toute fin, quand plus rien ne s'en sert et que la nouvelle version est validée.

**2. L'API affiche une erreur d'authentification après la rotation : mes deux premières vérifications.**
- Quel secret les tâches de l'API ont **vraiment** reçu : `docker service inspect quickpoll_api --format '{{json .Spec.TaskTemplate.ContainerSpec.Secrets}}'` (le `SecretName` et la `target`), et si toutes les tâches ont été remplacées (`docker service ps quickpoll_api`).
- Si le mot de passe a vraiment changé dans Postgres, **en testant par le réseau** avec chacun des deux secrets (comme à l'étape 2), et pas avec un `psql` dans le conteneur de la base, qui passe toujours grâce au `trust` local.

Ensuite, je vérifie les fins de ligne du fichier (`od -c`). Un `\r` m'a déjà coûté une sauvegarde au TP5.

**3. Un attaquant vole le disque d'un manager.**
- **Sans autolock :** il a la base Raft **et** la clé qui la déchiffre (dans `swarm-node.key`). Il lit tous les secrets en clair (mots de passe, clés TLS), toutes les configs, la définition de tous les services, et la clé de la CA, qui lui permet de fabriquer des certificats de nœud, y compris de manager, et d'entrer dans le cluster.
- **Avec autolock :** la base Raft et la clé de la CA sont chiffrées par une clé qui n'est pas sur le disque. Il ne lit rien du Swarm. Il lui reste ce qui est hors Swarm sur ce disque : les volumes `local` (la base de données si elle tournait sur ce nœud, les sauvegardes sur manager1) et les images.

**4. Le réglage de durcissement auquel j'ai renoncé.**
- Le **front en non root**. L'image nginx officielle est prévue pour démarrer en root : avec `user: 101`, nginx ne peut pas créer ses dossiers. Il aurait fallu préparer les droits des `tmpfs` ou changer d'image (`nginxinc/nginx-unprivileged`, qui écoute sur 8080 au lieu de 80, et il faut alors changer le port dans le routage Traefik). J'ai préféré garder le maître en root, mais avec 3 capacités seulement et en lecture seule ; les workers qui traitent les requêtes tournent déjà en `nginx`. C'est la prochaine étape.
- **`no-new-privileges`**, mais pas par choix : `docker stack deploy` l'ignore, et la CLI ne permet pas de le régler sur un service.
