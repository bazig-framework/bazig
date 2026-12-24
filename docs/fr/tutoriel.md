# De la première application à la production

<!-- source-sha256: 02becada917285840fdfbbbdbbac3aa1c86e6575d3a2d7b940300c11c2d2c346 -->

Ce tutoriel part de `bazig new` et vous guide jusqu’au déploiement sur un serveur Linux, avec TLS, un service systemd, une sauvegarde et une sonde de santé. Il utilise le modèle MVC avec comptes et SQLite. Installez Zig 0.17.1. Vous pouvez développer sous Windows ou Linux. Pour la production, prévoyez un hôte Linux x86_64 et un proxy inverse.

## 1. Créer et lancer l’application

```sh
bazig new notes --mvc --auth
cd notes
bazig migrate
bazig serve
```

Ouvrez `http://127.0.0.1:8000`, inscrivez-vous et connectez-vous. `bazig routes` affiche les routes et leurs noms. `bazig dev` relance le serveur quand les fichiers changent. Consultez le [guide des générateurs](../generators.md) pour les options et le [guide de développement](../development.md) pour l’arborescence du projet. Pour PostgreSQL ou MySQL, passez `--db=postgres` ou `--db=mysql`. Pour fermer les inscriptions au public, passez `--registration=closed`, qui ajoute la commande `bazig admin:create NAME`.

## 2. Ajouter et tester une route

Les routes sont enregistrées dans `src/routes.zig`. Ajoutez un gestionnaire et une route nommée, puis testez-la sans ouvrir de socket.

```zig
fn about(ctx: *bazig.Context) !void {
    try ctx.text("Notes, version 1");
}
```

```zig
try app.named(.GET, "/about", "about", about);
```

```zig
var response = try bazig.testing.Client.init(&app, t.allocator, t.io).get("/about");
defer response.deinit();
try t.expectEqualStrings("Notes, version 1", response.body);
```

Ici, `t` désigne `std.testing` et `app` l’application finalisée. Lancez `zig build test --test-timeout 15s --summary all`. Les guides [HTTP](http.md#durée-de-vie-des-requêtes-et-des-réponses) et [de développement](../development.md#test-without-a-socket) décrivent les gestionnaires, le client de test et la durée de vie des requêtes. Ajoutez un [contrat](../contracts.md) pour une route d’API JSON afin de générer le document OpenAPI et le client TypeScript correspondant.

## 3. Compiler pour la production

```sh
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl --prefix out
```

ReleaseSafe conserve les contrôles de sécurité, ce qui convient à un service public. La commande produit un seul binaire statique, `out/bin/bazig-app`, qui inclut SQLite. Elle fonctionne aussi sous Windows.

## 4. Préparer l’hôte

`bazig new` a créé le dossier `deploy/` avec `notes.service` (une unité systemd renforcée), `notes.env.example`, `Caddyfile`, `nginx.conf` et un `Dockerfile`. Sur le serveur, exécutez les commandes suivantes.

```sh
sudo useradd --system --home /var/lib/notes --shell /usr/sbin/nologin notes
sudo install -d -o notes -g notes -m 750 /var/lib/notes
sudo install -d -m 755 /opt/notes/bin
sudo install -m 755 out/bin/bazig-app /opt/notes/bin/
sudo install -d -m 750 /etc/notes
sudo install -m 640 -g notes deploy/notes.env.example /etc/notes/notes.env
sudo cp deploy/notes.service /etc/systemd/system/
```

Modifiez `/etc/notes/notes.env`. Si l’application signe des cookies ou des URL, générez une clé de signature avec `openssl rand -base64 32`. Consultez le [guide de rotation des clés](../keys.md#rotate-a-key).

## 5. Vérifier, migrer et démarrer

```sh
set -a; . /etc/notes/notes.env; set +a
bazig deploy:check
sudo -u notes sh -c 'set -a; . /etc/notes/notes.env; /opt/notes/bin/bazig-app migrate'
sudo systemctl daemon-reload && sudo systemctl enable --now notes
```

`deploy:check` renvoie le code 1 si `APP_ENV` vaut `development`, si `APP_DEBUG` est activé, si l’URL de la base de données contient un mot de passe d’exemple, si une clé de signature est mal formée ou si des migrations restent à appliquer. La commande signale aussi un cookie de session non sécurisé ou une clé absente. Lancez-la depuis le dossier du projet, car elle utilise `zig` pour connaître l’état des migrations. Consultez le [guide de déploiement](deploiement.md#vérifier-la-configuration).

## 6. Terminer TLS sur le proxy

Installez Caddy, copiez `deploy/Caddyfile` vers `/etc/caddy/Caddyfile`, remplacez le nom d’hôte et rechargez la configuration. Caddy obtient les certificats et transmet les requêtes à `127.0.0.1:8000`. Le fichier nginx offre la même configuration avec des certificats existants. Les deux laissent passer les événements serveur sans mise en tampon. Voir le [guide du temps réel](../realtime.md#behind-a-proxy).

## 7. Surveiller et sauvegarder

- Configurez le répartiteur de charge ou la sonde de disponibilité pour interroger une route de disponibilité. Définissez `BAZIG_METRICS_ADDR=127.0.0.1:9090` pour collecter les métriques. Voir le [guide de l’observabilité](../observability.md#health).
- Sauvegardez SQLite avec `bazig-app db:backup /var/lib/notes/backups/$(date +%F).sqlite`. La destination doit être nouvelle. Copiez également le dossier des fichiers téléversés. Les applications PostgreSQL utilisent `pg_dump` et une copie du dossier de stockage. Voir [Sauvegarder PostgreSQL](deploiement.md#sauvegarder-postgresql).
- Pour une mise à jour, compilez et copiez le nouveau binaire, faites une sauvegarde, lancez `bazig-app migrate`, puis `sudo systemctl restart notes`. Les requêtes en cours se terminent avant l’arrêt.

## Pour aller plus loin

Consultez les guides sur [la persistance](../persistence.md) pour les modèles et migrations, [Identity](identite.md) pour les comptes et rôles, [les files d’attente](../queue.md) et [la planification](../scheduler.md) pour les tâches de fond, et [le temps réel](../realtime.md) pour les mises à jour en direct. Si un service refuse de démarrer, consultez le [guide de dépannage](depannage.md).
