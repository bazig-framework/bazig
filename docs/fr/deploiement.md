# Déployer une application Bazig

<!-- source-sha256: b53c5aa2faecb9fd501a33fa737dbfada5305628dc2851178a5241402c265578 -->

Une application Bazig se déploie sous la forme d’un binaire Linux statique derrière un proxy inverse qui termine TLS. Chaque modèle `bazig new` fournit les fichiers nécessaires. Ce guide décrit ces fichiers, les vérifications de production, les sauvegardes et les mises à jour, avec Bazig Journal sous systemd comme exemple. Le [tutoriel](tutoriel.md) reprend ces étapes pour une nouvelle application. Aucun guide Kubernetes ni propre à une plateforme n’est fourni.

## Fichiers de déploiement générés

Chaque modèle `bazig new` écrit un dossier `deploy/` et un fichier `.dockerignore`. Le dossier contient `Caddyfile`, `nginx.conf`, `NAME.service` (unité systemd renforcée), `NAME.env.example` et un `Dockerfile` à plusieurs étapes qui compile un binaire statique `x86_64-linux-musl` et l’exécute sans privilèges root dans une image distroless. Remplacez `NAME.example.org`, puis suivez les étapes du tutoriel avec le nom de votre application. Celle-ci écoute sur `127.0.0.1:8000`.

Les deux fichiers de configuration du proxy laissent passer les [événements serveur](http.md#événements-envoyés-par-le-serveur). Sous Linux, le serveur utilise par défaut `epoll` (`epoll_connections = 4096`), si bien que les connexions persistantes inactives et les clients lents n’occupent aucun worker ; hors Linux, le mode par threads ferme les connexions persistantes dès que tous les workers sont occupés. Comme `epoll` exécute les gestionnaires directement sur la boucle du worker, évitez les attentes synchrones longues (utilisez `ctx.deferAfter`, `Store.requestPasswordResetDeferred` ou une file de tâches). Sous Linux, le serveur active `SO_REUSEADDR` pour permettre un redémarrage immédiat et garde le port exclusif : chaque worker `epoll` possède son propre socket `SO_REUSEPORT` pour répartir les connexions, mais un second serveur est refusé sauf si `reuse_port` est activé. Sur les autres plateformes, les deux options sont désactivées par défaut. Sur les systèmes comme macOS où Zig active les deux options ensemble, `reuse_address` et `reuse_port` doivent avoir la même valeur, sinon le démarrage échoue avec `error.OptionUnsupported`. Les navigateurs autorisent six connexions HTTP/1.1 par origine. Bazig utilise HTTP/1.1, donc faites passer SSE par un proxy HTTP/2. Caddy le fait par défaut. Pour nginx, activez `http2 on`. L’application envoie déjà `Cache-Control: immutable` pour les ressources dont le nom inclut une empreinte, et les proxys transmettent cet en-tête. Tous deux relaient aussi les connexions [WebSocket](../realtime.md#websockets) : Caddy par défaut, nginx grâce au bloc `map` et aux en-têtes `Upgrade` et `Connection`.

Lorsque `build.zig.zon` utilise un chemin local (le choix par défaut jusqu’à la publication d’un paquet), le Dockerfile généré copie le framework depuis un contexte nommé BuildKit. Sa première ligne indique la commande à lancer, par exemple `docker build -f deploy/Dockerfile --build-context bazig=../framework -t shop .`. Le `.dockerignore` du framework exclut ses caches de ce contexte. Pour une compilation autonome, renseignez `BAZIG_PACKAGE_URL` et `BAZIG_PACKAGE_HASH` à la génération du projet. Les modèles Vue ajoutent une étape Node qui lance `npm ci && npm run build`.

### Vérifier la configuration

Comme le serveur, `bazig deploy:check` charge `.env` et l’environnement du processus. La commande renvoie le code 1 si elle détecte une erreur.

| Constat | Niveau |
| --- | --- |
| `APP_ENV=development` ou `APP_DEBUG=true` | erreur |
| `DB_URL` contient des identifiants `CHANGE_ME` ou `postgres:postgres@` | erreur |
| `BAZIG_APP_KEY` ou `BAZIG_PREVIOUS_KEYS` défini avec une valeur qui ne représente pas 32 à 64 octets en Base64 | erreur |
| Migrations en attente. La commande lance `zig build run -- migrate:status` dans le dossier du projet. `zig` doit donc figurer dans `PATH`. En cas d’impossibilité, elle signale que cette vérification a été omise. | erreur |
| `SESSION_SECURE_COOKIE` a une valeur autre que `true`, ou `BAZIG_APP_KEY` est absent | avertissement |
| Des routes SSE ou WebSocket sont enregistrées (`bazig routes` les marque `sse` ou `websocket`) | avertissement |
| `APP_HOST` désigne une adresse autre que `localhost` ou une adresse de bouclage. Comme chaque connexion occupe un worker, utilisez un proxy qui met les requêtes en tampon. Cet avertissement est attendu avec l’image de conteneur générée, qui écoute sur `0.0.0.0` pour un proxy sur le réseau du conteneur. | avertissement |
| Une variable contient une URL `redis://` vers une adresse autre que `localhost` ou une adresse de bouclage | avertissement |
| Une variable dont le nom contient `S3` contient une URL `http://` vers un tel hôte | avertissement |

Chargez l’environnement de production avant de lancer la commande, par exemple avec `set -a; . /etc/NAME/NAME.env; set +a; bazig deploy:check`.

### Sauvegarder PostgreSQL

Exportez la base et copiez le dossier de stockage au cours de la même sauvegarde, puis restaurez les deux sur un hôte vierge.

```sh
pg_dump --format=custom --file=app.dump "$DB_URL"
tar -C /var/lib/NAME -czf storage.tgz media
# restore
createdb app && pg_restore --dbname=app app.dump
tar -C /var/lib/NAME -xzf storage.tgz
```

Les modèles SQLite utilisent `bazig db:backup PATH`, décrit plus bas.

## Exemple complet avec Bazig Journal et systemd

Journal s’exécute dans un seul processus sur un seul hôte avec une base SQLite et un dossier d’images. Il faut une distribution qui utilise systemd et un compte `journal` sans privilèges. Les fichiers sont dans [examples/journal/deploy](../../examples/journal/deploy). Les modèles générés suivent la même structure, avec `NAME` à la place de `journal`.

### Compiler

Compilez sur une machine équipée de Zig 0.17.1. ReleaseSafe conserve les contrôles de sécurité, ce qui convient à un service public.

```sh
zig build -Doptimize=ReleaseSafe --prefix /opt/journal          # on the Linux host
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-gnu --prefix out/linux   # from Windows
```

Copiez `bin/bazig-journal` vers `/opt/journal/bin/` sur l’hôte. Le binaire intègre SQLite et la feuille de style de Journal, dont le nom inclut une empreinte. Le site public et l’éditeur avec zone de texte fonctionnent donc sans installer de paquets de base de données ni Node sur l’hôte.

Pour activer l’éditeur Tiptap isolé, compilez explicitement le frontend sur une machine équipée de Node 24 et npm, puis copiez la sortie de Vite à côté du binaire.

```sh
npm ci --prefix examples/journal
npm run build --prefix examples/journal
sudo install -d -m 755 /opt/journal/public
sudo cp -r examples/journal/public/build /opt/journal/public/
```

Définissez `JOURNAL_ASSETS_DIR=/opt/journal/public/build` dans l’environnement du service. En l’absence de ce dossier, Journal sert la feuille de style intégrée et utilise la zone de texte HTML native.

### Préparer l’hôte

```sh
sudo useradd --system --home /var/lib/journal --shell /usr/sbin/nologin journal
sudo install -d -o journal -g journal -m 750 /var/lib/journal /var/lib/journal/media
sudo install -d -m 750 /etc/journal
sudo install -m 640 -g journal examples/journal/deploy/journal.env.example /etc/journal/journal.env
```

Modifiez `/etc/journal/journal.env`. Conservez `APP_HOST=127.0.0.1` pour que seul le proxy puisse joindre le processus et `SESSION_SECURE_COOKIE=true` derrière HTTPS.

| Variable | Signification |
| --- | --- |
| `APP_ENV=production` | Masque les erreurs internes et limite l’arrêt aux signaux SIGINT et SIGTERM |
| `APP_HOST`, `APP_PORT` | Adresse de bouclage vers laquelle le proxy transmet les requêtes |
| `BAZIG_WORKERS` | Nombre de connexions simultanées et taille du pool de connexions à la base |
| `DB_DATABASE` | Fichier SQLite. Le mode WAL crée les fichiers `-wal` et `-shm` à côté |
| `MEDIA_DIR` | Images téléversées. Les flux de téléversement passent par `MEDIA_DIR/.uploads` |
| `SESSION_SECURE_COOKIE` | Ajoute `Secure` au cookie de session |
| `BAZIG_APP_KEY`, `BAZIG_PREVIOUS_KEYS` | Clé de signature et anciennes clés réservées à la vérification, pour les applications qui signent des valeurs, cookies ou URL. Voir [la rotation des clés](../keys.md#rotate-a-key) |
| `JOURNAL_ASSETS_DIR` | Dossier facultatif contenant le manifeste Vite `.vite/manifest.json` de l’éditeur. Si ce dossier manque ou si la variable est absente, l’éditeur utilise la zone de texte |

Créez le schéma et le premier compte de rédaction. La commande lit le mot de passe sur l’entrée standard.

```sh
sudo -u journal sh -c 'set -a; . /etc/journal/journal.env; /opt/journal/bin/bazig-journal migrate'
sudo -u journal sh -c 'set -a; . /etc/journal/journal.env; /opt/journal/bin/bazig-journal user:create alice'
```

### Lancer le service avec systemd

```sh
sudo cp examples/journal/deploy/journal.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now journal
journalctl -u journal -f
```

L’unité s’exécute en tant que `journal`, avec le système en lecture seule et un accès en écriture limité à `/var/lib/journal`. Elle journalise un objet JSON par requête. À l’appel de `systemctl stop`, systemd envoie SIGTERM. Journal cesse d’accepter les connexions, laisse jusqu’à cinq secondes aux requêtes déjà prises en charge, puis renvoie le code 0.

### Configurer un proxy inverse

[Caddyfile](../../examples/journal/deploy/Caddyfile) obtient automatiquement les certificats. [nginx.conf](../../examples/journal/deploy/nginx.conf) utilise des certificats existants. Les deux transmettent les requêtes à `127.0.0.1:8080` et acceptent des corps de requête jusqu’à 6 Mio, ce qui permet d’envoyer des images de 5 Mio. Bazig parle uniquement HTTP/1.1 ; confiez HTTP/2 au proxy. Sous Linux, `BAZIG_EPOLL_CONNECTIONS` ajuste le nombre maximal de connexions du moteur `epoll` utilisé par défaut. Les déploiements à forte concurrence peuvent activer TLS OpenSSL 3 direct via `-Dtls=openssl` (`Config.tls`) et Brotli facultatif via `-Dbrotli=system`, tout en conservant les compilations par défaut statiques et sans dépendances externes.

### Mettre à jour

1. Compilez et copiez le nouveau binaire à côté de l’ancien.
2. Sauvegardez avec `bazig-journal db:backup /var/lib/journal/backups/$(date +%F-%H%M).sqlite`. La destination doit être nouvelle.
3. Appliquez les migrations avec `bazig-journal migrate`. SQLite les exécute en série avec les écritures en cours.
4. Lancez `sudo systemctl restart journal`. Les requêtes en cours se terminent avant l’arrêt de l’ancien processus.

En cas de doute, consultez `migrate:status`. Utilisez `migrate:rollback` uniquement si le binaire précédent a besoin de l’ancien schéma.

### Sauvegarder et restaurer SQLite

`db:backup PATH` écrit une copie cohérente de la base en service avec `VACUUM INTO`. Copiez aussi le dossier d’images, par exemple avec `rsync -a /var/lib/journal/media/ BACKUP/media/`. Copiez la base avant les images, qui peuvent être ajoutées ou supprimées mais jamais modifiées. Pour restaurer, arrêtez le service, remplacez `journal.sqlite`, supprimez les fichiers `-wal` et `-shm` associés, restaurez `media/` et redémarrez le service.

## Vérifications effectuées

Le 15 décembre 2026, ces étapes ont été vérifiées avec un service systemd **utilisateur** dans WSL2 Ubuntu 26.04.1 sur Linux 6.18. L’unité provenait de `journal.service`. Les directives de confinement qui exigent des privilèges ont été retirées, car le gestionnaire utilisateur ne peut pas les appliquer. Le binaire ReleaseSafe pesait 12,7 Mo. Le test [tests/journal.py](../../tests/journal.py) s’est connecté, a téléversé une image, a publié un article, l’a lu sans authentification, l’a retrouvé par une recherche, a supprimé l’article et l’image, puis s’est déconnecté. `systemctl --user stop` a été lancé pendant la réception du corps d’une requête. Le service a répondu avant de signaler `Result=success` avec le code 0. `db:backup` et `migrate:status` ont été lancés après l’arrêt. Le confinement de l’unité système, les proxys inverses et TLS restent à vérifier.

Le 16 décembre 2026, sous Windows avec Node 24.21, npm 11.19 et Chromium sans interface, `python tests/journal_editor.py -v` a vérifié le module Tiptap isolé. Le test couvre la connexion, la localisation française, la mise en forme par la barre d’outils, les liens avec titre, le téléversement d’images par l’API JSON avec insertion d’une figure et de sa légende, le mode source, l’enregistrement, l’aperçu, la publication et le retour à la zone de texte quand JavaScript est désactivé. La vérification dans un navigateur sous Linux natif reste à faire.

Lancez le même test sur votre déploiement.

```sh
JOURNAL_PASSWORD='…' python3 tests/journal.py --url http://127.0.0.1:8080 --user alice
```
