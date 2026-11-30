# TP5 – Données, sauvegardes et perte du nœud de la base

Date : 30/11/2026

Swarm sait relancer le conteneur de la base ailleurs, mais pas ses données. J'ai vérifié ce point, mis en place une sauvegarde toutes les minutes sur un autre nœud, restauré, déménagé la base sans perte, puis simulé la perte du nœud de la base en mesurant ce qu'on perd.

Les résultats mesurés :

| | Mesure |
|---|---|
| **RPO** (panne du nœud de la base, étape 6) | **31 s de données, soit 59 votes**. En comptant les 5 votes écrits dans la base vide puis écrasés par la restauration, **64 votes perdus** au total. |
| **RTO** (étape 6) | **1 min 22 s** entre la panne et des données correctes, dont 1 min où j'ai volontairement observé la panne. La reprise elle-même a pris **9 s**. |
| Déménagement planifié (étape 5) | **0 vote perdu**, votes refusés pendant **36 s**, procédure complète en 53 s |

| Fichier | Contenu |
|---|---|
| [stack.yml](stack.yml) | la stack du TP4, plus le service `backup` |
| [backup.sh](backup.sh) | le script du sujet, fourni au service par une config Docker |
| [.gitignore](.gitignore) | exclut le mot de passe, les `*.dump` et `backups/` |
| [scripts/backup-now.sh](scripts/backup-now.sh) | sauvegarde à la demande (tâche ponctuelle `pg_dump`) |
| [scripts/restore.sh](scripts/restore.sh) | restauration de la dernière sauvegarde ou d'un fichier choisi |
| [scripts/move-db.sh](scripts/move-db.sh) | déménagement de la base sans perte (étape 5) |
| [scripts/vote.sh](scripts/vote.sh) | envoie des votes et note l'heure et le code HTTP de chacun |

Comme au TP4, `hammer.sh` et `vote.sh` tournent dans `manager1`, sur `http://localhost:8080`. Les heures sont en UTC.

## Où vivent les données

| Donnée | Où | Nœud |
|---|---|---|
| la base (`quickpoll_db-data`) | volume `local` monté sur `/var/lib/postgresql/data` | le nœud `db=true`, aujourd'hui **worker1** |
| les sauvegardes (`quickpoll_backups`) | volume `local` monté sur `/backups` du service `backup` | le nœud `backup=true`, **manager1** |
| une copie hors du cluster | `tp5/backups/` sur mon PC (ignoré par Git) | ma machine |
| le mot de passe | secret Swarm `quickpoll_db_password`, chiffré dans la base Raft des managers | managers, monté en mémoire dans les conteneurs qui en ont besoin |
| le script de sauvegarde | config Swarm `quickpoll_backup_script` | managers |

Les autres services (front, API) n'ont aucune donnée : on peut les perdre et les recréer n'importe où.

## 1. Où sont les données ?

J'ai d'abord voté 10 fois (on passe de 5 à 15 votes), puis :

```console
[manager1] $ docker volume ls --filter name=quickpoll
DRIVER    VOLUME NAME
local     quickpoll_db-data
[worker1] $ docker volume ls --filter name=quickpoll
DRIVER    VOLUME NAME
[worker2] $ docker volume ls --filter name=quickpoll
DRIVER    VOLUME NAME
[manager1] $ docker volume inspect quickpoll_db-data --format '{{.Mountpoint}}'
/var/lib/docker/volumes/quickpoll_db-data/_data
[worker1] $ docker volume inspect quickpoll_db-data
[]
Error response from daemon: get quickpoll_db-data: no such volume
```

Le volume n'existe **que sur manager1**, le nœud qui fait tourner la base. Un volume `local` n'est pas un objet du cluster : c'est un dossier sur le disque d'**un** nœud. Docker le crée au moment où une tâche qui en a besoin démarre sur ce nœud. Ni l'API ni le front ne montent `db-data`, donc il n'y a aucune raison qu'il existe sur les workers.

Le dossier de `Mountpoint` contient le répertoire de données de PostgreSQL (`PGDATA`) :

```console
[manager1] $ ls /var/lib/docker/volumes/quickpoll_db-data/_data
PG_VERSION  base  global  pg_commit_ts  pg_dynshmem  pg_hba.conf  pg_ident.conf  pg_logical
pg_multixact  pg_notify  pg_replslot  pg_serial  pg_snapshots  pg_stat  pg_stat_tmp  pg_subtrans
pg_tblspc  pg_twophase  pg_wal  pg_xact  postgresql.auto.conf  postgresql.conf  postmaster.opts  postmaster.pid
[manager1] $ du -sh /var/lib/docker/volumes/quickpoll_db-data/_data
46.5M
```

On y trouve les tables (`base/`), le journal des transactions (`pg_wal/`), la configuration, et `postmaster.pid`, présent tant qu'un serveur utilise ce dossier.

## 2. Le déménagement raté

```console
$ curl -s http://localhost:8080/api/poll
... "total": 15
$ docker node update --label-rm db manager1
$ docker node update --label-add db=true worker2
$ docker service ps quickpoll_db
ID             NAME                 IMAGE                NODE       DESIRED STATE   CURRENT STATE             ERROR
yckxrh0o339r   quickpoll_db.1       postgres:17-alpine   worker2    Ready           Ready 1 second ago
yzx4lm06ejcn    \_ quickpoll_db.1   postgres:17-alpine   manager1   Shutdown        Rejected 3 seconds ago    "assigned node no longer meets…"
```

Dès que l'étiquette quitte manager1, la tâche ne respecte plus sa contrainte (`assigned node no longer meets constraints`). Swarm l'arrête et en crée une nouvelle sur **worker2**, qui est en `Running` 25 s plus tard.

```console
$ curl -s http://localhost:8080/api/poll
{"error": "base indisponible"}          # une fois par réplique d'API
... "total": 0
[manager1] quickpoll_db-data
[worker2]  quickpoll_db-data
```

QuickPoll affiche **0 vote**. La nouvelle base a démarré sur un **nouveau volume vide**, créé sur worker2, et Postgres l'a initialisé de zéro. Le volume de manager1 est toujours là avec ses 15 votes, mais personne ne le lit. Il y a maintenant **deux** volumes `quickpoll_db-data`, qui portent le même nom mais ont des contenus différents.

Les premières requêtes ont répondu 503 : chaque réplique d'API pensait que la table existait déjà, et elle a reçu `relation "votes" does not exist` (visible dans `docker service logs quickpoll_api`). L'API oublie alors cette information et recrée la table à la requête suivante. C'est pour ça qu'il y a une erreur par réplique.

En remettant l'étiquette sur manager1 :

```console
$ docker node update --label-rm db worker2
$ docker node update --label-add db=true manager1
$ docker service ps quickpoll_db
NAME                 NODE       DESIRED STATE   CURRENT STATE
quickpoll_db.1       manager1   Running         Running 19 seconds ago
 \_ quickpoll_db.1   worker2    Shutdown        Rejected 30 seconds ago
$ curl -s http://localhost:8080/api/poll
... "total": 15
```

Les votes **reviennent**, parce que la base retombe sur manager1 et y retrouve son ancien volume, qui n'a jamais été effacé. Swarm déplace la tâche, mais le volume reste là où il a été créé. Celui de worker2 reste en orphelin.

## 3. Le service de sauvegarde

Ajouts dans [stack.yml](stack.yml) :

```yaml
  backup:
    image: postgres:17-alpine
    entrypoint: ["/bin/sh", "/backup.sh"]
    environment:
      INTERVAL: "60"
      KEEP: "10"
    configs:
      - source: backup_script
        target: /backup.sh
    secrets:
      - db_password
    volumes:
      - backups:/backups
    networks:
      - back
    deploy:
      placement:
        constraints:
          - node.labels.backup == true

configs:
  backup_script:
    file: ./backup.sh
```

```console
$ docker node update --label-add backup=true manager1
$ docker stack deploy --detach=false -c stack.yml quickpoll
Creating config quickpoll_backup_script
Creating service quickpoll_backup
```

(À ce moment-là, la base est encore sur manager1, comme la sauvegarde. Elle part sur worker2 à l'étape 5.)

### Un mot de passe avec un `\r`

Premier essai :

```console
$ docker service logs quickpoll_backup
pg_dump: error: connection to server at "db" (10.0.1.2), port 5432 failed: FATAL:  password authentication failed for user "quickpoll"
15:03:34 backup FAILED
```

L'API, elle, se connectait sans problème avec le même secret. C'est en regardant les octets du fichier que j'ai compris :

```console
$ od -c db_password.txt | tail -2
0000040  \r  \n
```

J'avais créé le fichier au TP3 avec `openssl rand -hex 16 > db_password.txt` sous Git Bash, et l'`openssl` de Windows termine la ligne par `\r\n`. Trois programmes lisent ce fichier, chacun à sa façon :
- `initdb`, à la création de la base, retire `\r` et `\n` : le vrai mot de passe n'a pas de `\r` ;
- l'API fait un `.strip()` et retire tout ;
- `backup.sh` fait `$(cat …)`, qui ne retire que le `\n`. Il envoyait donc le mot de passe suivi d'un `\r`.

J'ai corrigé la cause, et pas le script : j'ai retiré le `\r` des fichiers `db_password.txt` (`tr -d '\r'`). Mais un secret Swarm ne se modifie pas :

```console
$ docker stack deploy -c stack.yml quickpoll
failed to update secret quickpoll_db_password: Error response from daemon: rpc error: code = InvalidArgument desc = only updates to Labels are allowed
```

J'ai donc fait un `docker stack rm quickpoll`, qui garde les volumes et donc les votes, puis un nouveau `deploy` pour recréer le secret. Le vrai mot de passe de la base n'a pas changé, puisqu'il n'avait jamais contenu de `\r`. La prochaine fois, je générerai le fichier dans un conteneur Linux, ou avec `| tr -d '\r'`.

### La sauvegarde fonctionne

```console
$ docker service logs quickpoll_backup
quickpoll_backup.1.ynmd95fg8wfe@manager1    | pg_dump: error: could not translate host name "db" to address: Name has no usable address
quickpoll_backup.1.ynmd95fg8wfe@manager1    | 15:05:55 backup FAILED
quickpoll_backup.1.ynmd95fg8wfe@manager1    | 15:06:55 saved /backups/quickpoll-20261130-150655.dump (4.0K)
$ docker exec $(docker ps -qf name=quickpoll_backup) ls -l /backups
-rw-r--r--    1 root     root          2905 Nov 30 15:06 quickpoll-20261130-150655.dump
$ docker exec $(docker ps -qf name=quickpoll_backup) sh -c 'pg_restore --list "$(ls -1t /backups/*.dump | head -1)" | head'
;
; Archive created at 2026-11-30 15:06:55 UTC
;     dbname: quickpoll
;     TOC Entries: 11
;     Compression: gzip
;     Format: CUSTOM
;     Dumped from database version: 17.12
...
218; 1259 16386 TABLE public votes quickpoll
3458; 0 16386 TABLE DATA public votes quickpoll
```

La toute première sauvegarde a échoué parce que la base n'avait pas fini de démarrer (`depends_on` n'existe pas dans Swarm). Le script ne s'arrête pas pour autant : il réessaie à la minute suivante. Ensuite, on a bien une ligne `saved` par minute, et le dump contient la table `votes` et ses données.

**Pourquoi d'abord en `.tmp`, puis renommé ?** `pg_dump` met un certain temps à écrire le fichier. Si le conteneur est tué au milieu, ou si la base tombe, il reste un fichier à moitié écrit. La restauration prend « le plus récent `.dump` » (`ls -1t | head -1`) : elle choisirait ce fichier tronqué. La rotation `KEEP`, elle, le compterait comme une bonne sauvegarde et supprimerait une vraie à la place. Le `mv`, dans le même dossier, est **atomique** : soit le `.dump` complet existe, soit il n'existe pas. Le fichier ne prend son nom définitif qu'une fois `pg_dump` terminé sans erreur.

**Pourquoi sur un autre nœud que la base ?** Si les sauvegardes sont sur le même disque que la base, elles disparaissent avec elle quand le nœud meurt, et c'est justement le cas où on en a besoin. C'est ce que montre l'étape 6 : worker2 s'éteint avec la base, et les sauvegardes, sur manager1, restent disponibles.

## 4. Une restauration

```console
départ : "total": 15
$ scripts/vote.sh 5
après 5 votes : "total": 20 à 15:08:01
nouvelle sauvegarde : 15:08:55 saved /backups/quickpoll-20261130-150855.dump (4.0K)
$ scripts/vote.sh 5
après 5 votes de plus : "total": 25 à 15:08:56
$ docker service create --name restore --mode replicated-job \
    --network quickpoll_back --secret source=quickpoll_db_password,target=db_password \
    --constraint node.labels.backup==true \
    --mount type=volume,source=quickpoll_backups,target=/backups \
    postgres:17-alpine sh -c '…pg_restore -h db -U quickpoll -d quickpoll --clean --if-exists "$f"'
job complete
$ docker service ls --filter name=restore
ID             NAME      MODE             REPLICAS              IMAGE                PORTS
zpgpzuodjc9m   restore   replicated job   0/1 (1/1 completed)   postgres:17-alpine
$ docker service logs restore
restore.0.6zp14e22rns6@manager1    | restoring /backups/quickpoll-20261130-150855.dump
$ docker service rm restore
après restauration : "total": 20
```

Après la restauration, QuickPoll affiche **20 votes**. Les 5 votes envoyés après la sauvegarde de 15:08:55 sont perdus : la restauration remet la base dans l'état exact du dump, et `--clean` supprime la table avant de la recréer.

**RPO maximal avec une sauvegarde toutes les 60 s :** dans le pire cas, on perd tout ce qui a été écrit depuis la dernière sauvegarde réussie, soit **60 secondes de votes**, plus la durée du `pg_dump` (négligeable ici). En pratique, c'est plus si une sauvegarde échoue, comme pendant la panne de l'étape 6.

**`replicated-job` dans `docker service ls` :** le mode est `replicated job`, et `REPLICAS` vaut `0/1 (1/1 completed)` : aucune tâche active, une tâche terminée avec succès. La tâche est en `Complete`, elle a fait son travail et n'est pas relancée. Avec un service `replicated` classique, la commande se terminerait, Swarm verrait une tâche arrêtée alors qu'il en veut une qui tourne, et il la **relancerait sans fin**. La base serait restaurée en boucle, avec à chaque fois l'effacement des votes arrivés entre-temps. C'est pour ça qu'une restauration doit être un job.

## 5. Le déménagement réussi

### La procédure, écrite avant de la jouer

1. **Couper les écritures** : passer l'API à 0 réplique. Plus aucun vote ne peut arriver, donc rien ne peut se glisser entre la sauvegarde et la bascule.
2. **Sauvegarde à la demande** ([scripts/backup-now.sh](scripts/backup-now.sh)) : une tâche ponctuelle `pg_dump`, qui écrit `quickpoll-manual-<date>.dump` dans le volume des sauvegardes.
3. **Déplacer l'étiquette** : `--label-rm db manager1`, puis `--label-add db=true worker2`.
4. **Attendre une base vide et saine sur worker2.** Comme la base a un healthcheck `pg_isready`, sa tâche ne passe en `Running` qu'une fois prête.
5. **Restaurer** la sauvegarde manuelle par son nom ([scripts/restore.sh](scripts/restore.sh) `<fichier>`), et pas « la plus récente ». Le service `backup` pourrait avoir sauvegardé entre-temps la nouvelle base vide.
6. **Remettre l'API** à son nombre de répliques.

Le tout est dans [scripts/move-db.sh](scripts/move-db.sh).

### L'exécution chronométrée

Avec `vote.sh` qui envoie un vote toutes les 0,5 s pendant toute la durée :

```console
avant : "total": 20
$ time scripts/move-db.sh manager1 worker2
15:09:20 1. plus aucune écriture : l'API passe à 0 réplique
15:09:35 2. sauvegarde à la demande
        quickpoll-manual-20261130-150936.dump
15:09:37 3. étiquette db=true : manager1 -> worker2
15:09:37 4. attente d'une base saine sur worker2
15:09:48 5. restauration de quickpoll-manual-20261130-150936.dump
restoring /backups/quickpoll-manual-20261130-150936.dump
restore OK
15:09:50 6. l'API revient à 3 répliques
15:10:12 terminé
real	0m 52.76s
```

```
votes acceptés pendant le test : 49
     49 201
     65 502
      1 504
premier refus  : 15:09:21 vote 10 kubernetes 502
dernier refus  : 15:09:56 vote 75 swarm 502
reprise        : 15:09:57 vote 76 kubernetes 201
après : "total": 69
```

20 votes au départ, plus 49 votes acceptés, donne 69 : **aucun vote perdu**. Les votes ont été **refusés pendant 36 secondes** (de 15:09:21 à 15:09:57), avec des `502`, parce que nginx n'a plus d'API derrière lui. Un vote refusé n'est pas un vote perdu : le client reçoit une erreur, il sait que son vote n'est pas passé.

La procédure complète a pris 53 s. Les votes reviennent avant la fin du script, dès que la première API est saine. Le plus long, ce sont les 15 s de l'étape 1 : chaque API finit ses requêtes en cours (`DRAIN_SECONDS=5`) avant de s'arrêter, et `scale --detach=false` attend. Pour réduire la coupure, on pourrait passer l'API en lecture seule plutôt que de l'arrêter, ce qui garderait la consultation des résultats, mais l'API ne sait pas faire ça.

**Comment éviter qu'un vote arrive entre la sauvegarde et la bascule ?** En coupant les écritures **avant** la sauvegarde (étape 1). Sans ça, tout vote accepté après le `pg_dump` serait écrit dans l'ancienne base, puis perdu à la restauration sur la nouvelle.

## 6. La panne du nœud de la base

La base tourne sur worker2. Dans `manager1`, `hammer.sh` interroge `/api/poll` et `vote.sh` vote toutes les 0,5 s. J'ai attendu une sauvegarde automatique (15:10:54), puis 30 secondes, pour tomber au milieu de l'intervalle :

```console
dernière sauvegarde : 15:10:55 saved /backups/quickpoll-20261130-151054.dump (4.0K)
15:11:25 $ docker stop lab-worker2          # sur mon PC
```

### Après une minute

```console
$ docker node ls
ID                            HOSTNAME   STATUS    AVAILABILITY   MANAGER STATUS   ENGINE VERSION
fbufn2s44gotl20t6f4myykju *   manager1   Ready     Active         Leader           29.10.1
m78jtrxygsy081uid06vffro6     worker1    Ready     Active                          29.10.1
41e4p8k0nmer19mh720jksqht     worker2    Down      Active                          29.10.1
$ docker service ps quickpoll_db
NAME                 NODE       DESIRED STATE   CURRENT STATE            ERROR
quickpoll_db.1                  Running         Pending 50 seconds ago   "no suitable node (scheduling …"
 \_ quickpoll_db.1   worker2    Shutdown        Running 2 minutes ago
$ docker stack services quickpoll
NAME               MODE         REPLICAS               IMAGE
quickpoll_api      replicated   3/3 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
quickpoll_backup   replicated   1/1                    postgres:17-alpine
quickpoll_db       replicated   1/1                    postgres:17-alpine
quickpoll_front    replicated   3/2                    127.0.0.1:5000/quickpoll-front:1.0
```

Swarm a vu que worker2 était `Down` et a voulu remplacer la base. La nouvelle tâche reste en **`Pending`** (`no suitable node`) : la contrainte `node.labels.db == true` ne correspond qu'à worker2, qui est éteint. Swarm ne sait pas qu'on accepterait un autre nœud. Et même s'il relançait la base ailleurs, ce serait sur un volume vide, puisque les données sont sur le disque de worker2. C'est ce qu'on a vu à l'étape 2. Il fait bien de ne rien faire tout seul : choisir de repartir d'une sauvegarde est une décision humaine.

`docker stack services` est **trompeur** ici. Il affiche `1/1` pour la base et `3/2` pour le front, parce qu'il compte encore les tâches du nœud mort, que Swarm n'a aucun moyen d'arrêter. `docker service ps` dit la vérité.

```console
$ curl -s -w ' %{http_code}\n' http://localhost:8080/api/info
{"version": "1.0", "hostname": "quickpoll_api.3", "node": "worker1", "db": "down"} 200
$ curl -s -w ' %{http_code}\n' http://localhost:8080/api/poll
{"error": "base indisponible"} 503
$ curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8080/
200
```

Le site n'est **pas entièrement en panne**. La page s'affiche et `/api/info` répond, en indiquant `"db": "down"`, parce que le front et l'API ont été recréés sur les nœuds restants. Seules les routes qui ont besoin de la base (`/api/poll`, `/api/vote`) répondent 503. Le healthcheck de l'API ne teste pas la base, et c'est voulu : sinon Swarm tuerait les API en boucle à cause d'un problème qu'elles ne peuvent pas régler.

### Reprise sans worker2

```console
15:12:38 $ docker node update --label-rm db worker2       # possible même nœud éteint
$ docker node update --label-add db=true worker1
15:12:45 base vide et saine sur worker1
$ scripts/restore.sh
restoring /backups/quickpoll-20261130-151054.dump
restore OK
15:12:48 restauration terminée
```

Ce que voit `hammer.sh` sur `/api/poll` :

```
15:11:21 200 total=151
...
15:11:25 503                  <- panne
...
15:12:44 503
15:12:45 200 total=1          <- la nouvelle base répond, vide
15:12:46 200 total=3
15:12:47 200 total=5
15:12:47 200 total=100        <- restauration
15:12:48 200 total=101
```

Il y a un détail que je n'avais pas prévu. Entre 15:12:45 et 15:12:47, la nouvelle base était saine mais vide, et l'API acceptait déjà des votes. **5 votes** y ont été écrits, puis effacés par la restauration (`--clean`). Pour éviter ça, la procédure d'urgence doit, comme à l'étape 5, couper l'API avant de restaurer. Je l'ai ajouté au runbook.

### RPO et RTO mesurés

| | Heure | |
|---|---|---|
| dernière sauvegarde | 15:10:54 | 100 votes dans le dump |
| panne (`docker stop`) | 15:11:25 | premier `503`, dernier vote accepté : 15:11:25, 159 votes en base |
| début de la reprise | 15:12:38 | après 1 min d'observation (questions ci-dessus) |
| base neuve saine | 15:12:45 | premier `200` |
| restauration terminée | 15:12:47 | 100 votes, données correctes |

- **RPO mesuré : 31 secondes de données**, soit **59 votes** (de 100 à 159). En comptant les 5 votes écrasés pendant la reprise, on arrive à **64 votes perdus**. Le calcul : 69 votes au départ + 135 votes acceptés pendant le test = 204, alors que QuickPoll affiche 140 à la fin.
- **RTO mesuré : 1 min 20 s** jusqu'au premier `200`, et **1 min 22 s** jusqu'à des données correctes. Sur ce temps, j'ai passé 1 min à observer la panne, ce qui correspond au temps de diagnostic. La partie technique (étiquette, nouvelle base, restauration) n'a pris que **9 secondes**. Dans la vraie vie, le RTO dépend surtout du temps qu'il faut pour être prévenu et pour décider.

Pendant la panne, la sauvegarde de 15:11:54 a échoué (`backup FAILED`, la base était injoignable), et elle n'a donc rien écrasé. Il y a quand même un risque : si la reprise avait pris plus d'une minute, le service `backup` aurait sauvegardé la **nouvelle base vide**, et c'est elle que « la plus récente » aurait désignée. Avec `KEEP=10`, au bout de 10 minutes, toutes les bonnes sauvegardes auraient été supprimées. Dans le runbook, je restaure donc un fichier choisi par son nom.

### Retour de worker2

```console
15:13:46 $ docker start lab-worker2
$ docker node ls -q | xargs docker node inspect --format '{{.Description.Hostname}} {{.Spec.Labels}}'
manager1 map[backup:true zone:a]
worker1 map[db:true zone:a]
worker2 map[zone:b]
[worker2] $ docker volume ls --filter name=quickpoll
DRIVER    VOLUME NAME
local     quickpoll_db-data
```

Son ancien volume est **toujours là**, et j'ai voulu voir ce qu'il contenait. J'ai lancé un Postgres temporaire, hors Swarm, sur ce volume :

```console
[worker2] $ docker run -d --name oldpg -v quickpoll_db-data:/var/lib/postgresql/data postgres:17-alpine
[worker2] $ docker exec oldpg psql -U quickpoll -d quickpoll -tAc "select count(*), max(created_at) from votes"
159|2026-11-30 15:11:25.385911+00
[worker2] $ docker rm -f oldpg
```

Les **159 votes**, jusqu'à la seconde de la panne. Les 59 votes « perdus » ne le sont donc pas vraiment, tant que ce disque existe. On pourrait réinjecter dans la base actuelle les votes de ce volume postérieurs à 15:10:54. Je ne l'ai pas fait, mais c'est une piste réelle quand le nœud revient.

**Le risque si `db=true` était resté sur worker2 :** deux nœuds porteraient l'étiquette. Au prochain replacement de la base (mise à jour, redémarrage de worker1, `stack deploy`), Swarm pourrait choisir worker2 et redémarrer la base sur ce **vieux volume** : on reviendrait silencieusement à l'état de 15:11:25, et tout ce qui a été voté depuis la reprise disparaîtrait. Rien ne prévient qu'on a changé de données. C'est pour ça que j'ai retiré l'étiquette de worker2 pendant la reprise, alors qu'il était éteint.

Le nettoyage. Le volume était encore référencé par l'ancien conteneur arrêté de la base, il a fallu le supprimer d'abord :

```console
[worker2] $ docker volume rm quickpoll_db-data
Error response from daemon: remove quickpoll_db-data: volume is in use - [404660af7e02…]
[worker2] $ docker rm $(docker ps -aq --filter volume=quickpoll_db-data)
[worker2] $ docker volume rm quickpoll_db-data
```

J'ai fait la même chose sur manager1, où restait la copie de la base d'avant le déménagement de l'étape 5. J'ai aussi retiré les étiquettes `zone` du bonus du TP3.

## 7. Deux bases ?

Avec `replicas: 2` et `db=true` sur deux nœuds, Swarm lancerait **deux Postgres indépendants**, chacun avec son propre volume `local` vide. Il n'y a aucune réplication entre eux : ce seraient deux bases différentes qui portent le même nom de service. L'adresse virtuelle `db` répartirait les connexions de l'API entre les deux. Chaque vote atterrirait au hasard dans l'une ou l'autre, et `/api/poll` afficherait un total différent selon la base qui répond. Si les deux tâches tombaient sur le même nœud, elles partageraient le même dossier : la deuxième refuserait de démarrer à cause de `postmaster.pid`, ou bien la base serait corrompue.

La bonne solution, c'est que la **base elle-même** gère sa haute disponibilité :
- une base **primaire** et une ou plusieurs **réplicas** en réplication en continu (streaming replication de Postgres), chacune avec ses propres données ;
- un outil qui détecte la panne de la primaire et promeut une réplica, sans risque d'avoir deux primaires : Patroni, avec un etcd pour se mettre d'accord, ou repmgr ;
- un point d'entrée qui suit la primaire (HAProxy, PgBouncer) ;
- ou, plus simplement, une base managée hors du cluster (RDS, Cloud SQL…), dont c'est le métier.

Swarm sait placer des conteneurs. Il ne sait pas répliquer des données.

## Runbook : sauvegarder et restaurer la base

Toutes les commandes se lancent sur le manager, dans `tp5/`.

### Où en sont les sauvegardes ?

```sh
docker service logs --tail 5 quickpoll_backup                         # une ligne "saved" par minute ?
docker exec $(docker ps -qf name=quickpoll_backup) ls -lt /backups     # les fichiers, du plus récent au plus ancien
```

### Sauvegarder tout de suite

```sh
sh scripts/backup-now.sh
# saved /backups/quickpoll-manual-20261130-150936.dump
```

### Restaurer une sauvegarde

```sh
# 1. couper les écritures (sinon les votes reçus pendant la restauration sont perdus)
docker service scale --detach=false quickpoll_api=0
# 2. choisir le fichier (par son nom, ne pas se fier à "le plus récent" après une panne)
docker exec $(docker ps -qf name=quickpoll_backup) ls -lt /backups
# 3. restaurer
sh scripts/restore.sh quickpoll-20261130-151054.dump
# 4. relancer l'API et vérifier
docker service scale --detach=false quickpoll_api=3
curl -s http://localhost:8080/api/poll
```

### Déménager la base (planifié, sans perte)

```sh
sh scripts/move-db.sh <nœud actuel> <nouveau nœud>     # ex. manager1 worker2
```

### Le nœud de la base est mort

```sh
docker node ls                                          # le nœud est Down
docker service scale --detach=false quickpoll_api=0     # couper les écritures
docker node update --label-rm db <nœud mort>            # fonctionne même s'il est éteint
docker node update --label-add db=true <autre nœud>     # pas le nœud backup=true
docker service ps quickpoll_db                          # attendre "Running" sur le nouveau nœud
docker exec $(docker ps -qf name=quickpoll_backup) ls -lt /backups   # choisir la dernière BONNE sauvegarde
sh scripts/restore.sh <fichier>
docker service scale --detach=false quickpoll_api=3
# quand le nœud mort revient : vérifier qu'il n'a plus db=true, récupérer si besoin
# les votes de son ancien volume, puis supprimer ce volume sur ce nœud :
#   docker rm $(docker ps -aq --filter volume=quickpoll_db-data) && docker volume rm quickpoll_db-data
```

## Vérifier

```console
$ docker service ls --filter name=quickpoll_
ID             NAME               MODE         REPLICAS               IMAGE                                PORTS
qhbpcnqv4oae   quickpoll_api      replicated   3/3 (max 2 per node)   127.0.0.1:5000/quickpoll-api:1.0
w5fi4twiy40x   quickpoll_backup   replicated   1/1                    postgres:17-alpine
u4sadlqgsyn4   quickpoll_db       replicated   1/1                    postgres:17-alpine
blq9tavs41zc   quickpoll_front    replicated   2/2                    127.0.0.1:5000/quickpoll-front:1.0   *:8080->80/tcp
$ docker node ls -q | xargs docker node inspect --format '{{.Description.Hostname}} {{.Spec.Labels}}'
manager1 map[backup:true]
worker1 map[db:true]
worker2 map[]
$ docker service logs --raw --tail 3 quickpoll_backup
15:11:54 backup FAILED
15:12:54 saved /backups/quickpoll-20261130-151254.dump (4.0K)
15:13:54 saved /backups/quickpoll-20261130-151354.dump (4.0K)
```

- La base (worker1) ne tourne pas sur le même nœud que `backup` (manager1).
- `/backups` contient 8 fichiers à ce moment-là. La rotation garde les 10 plus récents (`KEEP=10`).
- Une restauration rend le total de votes de la sauvegarde choisie : 25 → 20 à l'étape 4, 100 à l'étape 6.

## Bonus

**Copie hors du cluster (fait).** J'ai copié la dernière sauvegarde sur mon PC, dans `tp5/backups/`, un dossier ignoré par Git :

```console
[manager1] $ docker cp $(docker ps -qf name=quickpoll_backup):/backups/quickpoll-20261130-151354.dump /repo/tp5/backups/
```

Si manager1 disparaît lui aussi, il ne reste que ce qui est sorti du cluster. Sans copie externe, la perte de manager1 et du nœud de la base en même temps (même salle, même alimentation, même erreur humaine) ferait tout perdre. À automatiser avec `rclone` vers un bucket S3 après chaque sauvegarde.

**NFS (non fait).** Le lab DinD n'a pas de serveur NFS. Avec un volume NFS, le service `backup` pourrait tourner sur n'importe quel nœud. Je ne mettrais pas la base sur NFS pour autant :
- un Postgres sur NFS est plus lent ;
- il dépend de la manière dont NFS gère `fsync` et les verrous, avec un risque de corruption si c'est mal configuré ;
- le serveur NFS devient le nouveau point unique de panne ;
- rien n'empêche deux instances d'ouvrir les mêmes fichiers.

**swarm-cronjob (non fait).** Il relance un `replicated-job` selon une expression cron. On n'a plus de conteneur qui tourne en permanence avec une boucle `sleep`, chaque sauvegarde est une tâche visible dans `docker service ps` avec son propre succès ou échec, et on peut caler l'heure (par exemple `0 * * * *`).

**Tester les sauvegardes (non fait, mais à faire).** Un job qui lance un Postgres temporaire, y restaure le dernier dump et compte les votes. Une sauvegarde qu'on n'a jamais restaurée n'est qu'un espoir. Mon incident du `\r` le montre : sans les journaux, j'aurais pu croire que les sauvegardes tournaient.
