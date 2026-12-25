# Démarrer avec Bazig

<!-- source-sha256: 0dbd6090669889be751026c0d9a53f11fb63c95798d00b95453d6a5d6de9d4f6 -->

Bazig est un framework web full-stack pour Zig 0.17.1. Le [statut du projet](../../README.md#statut) précise les fonctionnalités prises en charge et les limites de la version 0.1.1.

[Documentation](https://www.bazig.tech/fr/docs) · [Référence API](https://www.bazig.tech/api) · [Mesures de performance](../engineering/benchmarking.md) · [Compatibilité](compatibilite.md) · [llms.txt](https://www.bazig.tech/llms.txt) · [Journal des modifications](../../CHANGELOG.md)

## En un coup d’œil

| Domaine | Détails |
| --- | --- |
| Compilateur | Zig 0.17.1 (une seule version de Zig prise en charge par version mineure) |
| Plateformes | Linux x86_64 en production (`aarch64` compile), Windows 11 et Linux en développement ; macOS non pris en charge |
| HTTP et temps réel | HTTP/1.1, `epoll` Linux optionnel, TLS OpenSSL 3 optionnel, gzip/Brotli, SSE, WebSocket |
| Bases de données et ORM | SQLite 3.55.0 embarqué (ou `-Dsqlite=system`), PostgreSQL, MySQL 8.4/9.x et MariaDB 11.4 en Zig pur |
| Services | Cache mémoire/SQL/Redis 7/Valkey 8, stockage local/S3, files d’attente, événements, courriel, planificateur |
| Interfaces et API | Modèles natifs `.bz.html`, i18n, Vue 3, Inertia, contrats typés, OpenAPI 3.1, clients TypeScript |
| Sécurité par défaut | Écoute sur `127.0.0.1`, sessions `HttpOnly`/`SameSite=Lax`/`Secure`, CSRF, Argon2id, rotation de clés |
| Licence | MIT (0.1.1 pré-1.0) |

Pour créer une application et la mettre en production, suivez le [tutoriel](tutoriel.md) puis le [guide de déploiement](deploiement.md). Retrouvez aussi les guides sur [HTTP](http.md), les [données](donnees.md), l’[authentification](identite.md), la [compatibilité](compatibilite.md), la [stabilité de l’API](stabilite-api.md) et le [dépannage](depannage.md).

## Installation locale et premier projet

Consultez le [guide d’installation](https://www.bazig.tech/docs/quickstart) pour installer Bazig en une commande sous Linux ou Windows. Il faut Zig 0.17.1 et Git.

Dans le dépôt du framework :

```sh
zig build install-cli
export PATH="$PWD/zig-out/bin:$PATH"   # PowerShell : $env:Path = "$PWD\zig-out\bin;$env:Path"
cd ..
bazig new journal --api
cd journal
bazig routes
bazig test
bazig serve
```

Ouvrez l’URL affichée, par exemple `http://127.0.0.1:8000/api/posts/42`. `bazig serve` reconstruit et redémarre l’application quand `src/`, `resources/`, `database/`, `build.zig` ou `.env` change. Entrée arrête le serveur. Les projets générés utilisent par défaut un chemin local vers le framework ; `BAZIG_PACKAGE_URL` et `BAZIG_PACKAGE_HASH` permettent de pointer vers une archive publiée épinglée lorsqu’elle existe.

## Choisir un modèle de départ

| Commande | Résultat |
| --- | --- |
| `bazig new NAME` / `--minimal` | Route texte minimale avec test HTTP. |
| `bazig new NAME --api` | API JSON typée avec validation, routes nommées et `bazig openapi:generate`. |
| `bazig new NAME --auth` | Authentification Identity : inscription, vérification, récupération, jetons API, rôles optionnels. |
| `bazig new NAME --mvc [--auth]` | CRUD de notes SQLite avec vues natives `.bz.html`, formulaires et catalogues en/fr. |
| `bazig new NAME --web` | Application SQLite de notes avec migrations, graine, connexion et formulaire protégé (sans Node). |
| `bazig new NAME --vue [--ui=default\|none]` | Vue 3 piloté par le serveur via Inertia, TypeScript strict, Tailwind et Vite. |
| `bazig new NAME --vue --spa [--ui=default\|none]` | SPA Vue autonome avec Vue Router et client Fetch généré. |

Les commandes de base de données (`bazig migrate`, `migrate:status`, `migrate:rollback`, `migrate:reset`, `migrate:fresh [--seed]`, `db:seed`) s’appliquent aux projets concernés.

## Application MVC native

```sh
bazig new carnet --mvc --auth
cd carnet
bazig migrate
bazig test
bazig serve
```

Créez un compte, connectez-vous puis ouvrez `/notes`. Le contrôleur décode le formulaire, applique la validation, limite les lectures à 50 notes et rend un modèle `.bz.html` dans la mise en page compilée. Modifiez `resources/views/notes.bz.html` et les fichiers `resources/lang/<langue>/notes.json`, puis vérifiez avec `bazig lang:check --strict`. Sans `--auth`, les notes sont partagées.

## Interface localisée

Les catalogues JSON sous `resources/lang/<tag>/<domaine>.json` sont compilés par `bazig.lang(b, dep).compile(...)`. La langue est choisie par requête (paramètre d’URL, cookie `locale`, `Accept-Language`) avec `lang.select(ctx, .{})`. Les titres et contenus rédigés ne sont pas traduits ; seuls les libellés, erreurs, courriels et messages d’interface le sont. Pour le navigateur, n’exportez que les domaines publics (`common`) avec `bazig.lang(b, dep).typescript(...)` et gardez `validation.json`/`server.json` côté serveur.

## API typée, OpenAPI et client

Déclarez une opération avec `bazig.Contract`, enregistrez-la avec `app.operation` (ou `app.uploadOperation` pour un multipart), puis générez :

```sh
bazig openapi:generate
bazig client:generate
bazig openapi:check
bazig client:check
bazig openapi:diff
```

Le client Fetch généré dans `resources/js/generated/api.ts` renvoie des résultats typés (`success`, `error`, `unexpected`, `transport`, `cancelled`) et gère `X-CSRF-Token` via `csrf.token`. `app.describeProblems` localise les messages des erreurs RFC 9457.

## Frontends Vue et assets

```sh
bazig new tableau --vue
# ou : bazig new tableau --vue --spa
cd tableau
npm ci        # installation explicite ; jamais lancée automatiquement
npm run typecheck
npm test
bazig dev
bazig build --release
```

Les dépendances frontend sont épinglées dans `package.json` et `package-lock.json` (Node 24/npm). Les builds Zig ordinaires restent sans Node. `bazig build --release` compile Vite dans `public/build`, puis le binaire Zig sert les fichiers via `ViteMount` avec cache immuable. Sans Node, `bazig_assets.build` empreinte les fichiers de `resources/` et `assets.Mount` ne sert que les entrées du manifeste ; `Resolver.origin` permet un CDN et `Manifest.init` un déploiement embarqué.

## Vérifier

```sh
zig fmt --check build.zig build.zig.zon src tests examples benchmarks cli
zig build test --test-timeout 15s --summary all
zig build test --test-timeout 15s -Doptimize=safe
python tests/fullstack.py -v
```

Pour vérifier que vos données restent correctes quand un appel à la base, au stockage ou au serveur de courriel échoue, voir [Faire échouer chaque appel à la base de données](../development.md#fail-every-database-call) (en anglais).

Voir les guides en anglais sur le [développement](../development.md), la [pile complète](../fullstack.md) et les [recettes](../cookbook.md).
