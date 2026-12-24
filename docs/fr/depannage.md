# Dépannage

<!-- source-sha256: 436e2bc4f31acba7b1bf23f5ab2e07d4cd97a3083274634cf89d9ea778f33304 -->

Ce guide couvre les problèmes courants d’installation, de compilation et de vérification de Bazig. Consultez le [guide de développement](../development.md) et les [instructions de contribution](../../CONTRIBUTING.md) pour les commandes.

## Zig et SQLite

- **Mauvaise version de Zig**. Bazig fixe la version à `0.17.1` dans `build.zig.zon`. La compilation échoue avec une autre version. Installez Zig 0.17.1 avec `zvm` ou votre gestionnaire de paquets, puis rouvrez le terminal.
- **Échec du téléchargement de SQLite ou empreinte incorrecte**. Laissez `zig build` récupérer le paquet SQLite dans le cache de Zig. Une entrée créée à la main avec `zig fetch` peut échouer à la vérification de l’empreinte sous Windows avec Zig 0.17.1. Si le cache par défaut est inaccessible, définissez `ZIG_GLOBAL_CACHE_DIR` sur un chemin absolu accessible en écriture.
- **Échec de `-Dsqlite=system`**. Installez `libsqlite3-dev` sous Linux. Windows utilise `winsqlite3.dll`, livré à partir de Windows 10. Dans un environnement Linux minimal dépourvu du lien symbolique de développement, indiquez à `--search-prefix` un répertoire contenant le lien `lib/libsqlite3.so -> /usr/lib/x86_64-linux-gnu/libsqlite3.so.0`.
- **`error.Busy` ou base verrouillée**. SQLite autorise une seule écriture à la fois. Gardez les transactions courtes, rendez les connexions au pool et évitez de garder un curseur de lecture ouvert pendant une écriture sur une autre connexion. En test, une base `:memory:` appartient à une seule connexion. Utilisez un pool de taille 1 ou un fichier temporaire.
- **`error.RowsOpen`**. Une instruction a été lancée alors qu’un résultat précédent de la même connexion contenait encore des lignes à lire. Lisez-les toutes ou appelez d’abord `rows.deinit()`. Voir [Un résultat à la fois](donnees.md).
- **`error.MigrationDrift`**. Une migration déjà appliquée a été modifiée, renommée ou supprimée. Rétablissez-la et placez le changement dans une nouvelle migration. Voir [les migrations](../persistence.md#migrations-and-seeders) (en anglais).
- **Colonne `delivery_key` inconnue dans la boîte de réception**. Ajoutez `notifications.Inbox.deliveries_schema` à vos migrations et lancez `migrate`.

## Node, npm et Vite

- **Compilation Zig sans Node**. La commande `zig build` et les projets de départ MVC, API, minimal et web se passent de Node. Node 24 et npm sont nécessaires lors de l’exécution des outils frontend, par exemple `bazig dev`, `npm test`, `npm run typecheck`, `npm run build` ou `bazig build --release` dans un projet Vite.
- **Installation explicite**. Exécutez `npm ci --no-audit --no-fund` dans le projet à partir du fichier de verrouillage versionné. Depuis la racine du framework, utilisez `npm ci --prefix examples/journal` ou `npm ci --prefix examples/fullstack`. Bazig ne lance jamais `npm install` et `bazig dev` échoue immédiatement si `node_modules/vite` manque.
- **Erreurs `vue-tsc` ou TypeScript**. Les projets de départ Vue épinglent `typescript@6.0.3` parce que `vue-tsc@3.4.2` importe `typescript/lib/tsc`, que TypeScript 7 n’exporte plus. Gardez la version 6.0.3 pour Vue. Les tests CLI et client peuvent utiliser TypeScript 7 dans `.zig-cache/typescript`.
- **Chemin de base de Vite**. Définissez `base: command === "build" ? "/build/" : "/"` dans `vite.config.ts`. En production, `Vite.tags` résout les chemins `/build/...` d’après `.vite/manifest.json`. En développement, les chemins partent de l’origine de Vite.
- **Port de `bazig dev` déjà utilisé**. Passez `--vite-port=PORT` ou `--vite-host=HOST`, définissez `APP_PORT=0` pour obtenir un port temporaire côté serveur, ou arrêtez l’ancien processus Vite. `bazig dev` supervise les deux processus avec un Job Object sous Windows et des groupes de processus sur POSIX. Une interruption au démarrage ne laisse aucun processus orphelin.
- **Rechargement complet Inertia (409)**. Une version de page différente de `X-Inertia-Version` déclenche un rechargement (`409 Conflict` et `X-Inertia-Location`). Supprimez un répertoire `public/build` périmé ou reconstruisez le manifeste Vite après avoir mis à jour le serveur.
- **Erreur « bad port » dans `python tests/services_client.py` ou `fullstack.py`**. L’API Fetch des navigateurs bloque certains ports, dont 6667. Les tests choisissent un port libre autorisé. Évitez ces ports si vous écrivez votre propre script de vérification.

## Modèles, traduction et ressources

- **Diagnostics de modèles**. Lisez le nom du fichier, la ligne, la colonne et l’extrait du code. Les erreurs de fragments indiquent la chaîne d’inclusion. Les blocs et fragments doivent commencer et finir dans du texte HTML. Le moteur refuse les noms d’éléments dynamiques, les scripts et styles intégrés, les gestionnaires d’événements, `<svg>` et MathML. Réservez `view.trusted` au HTML déjà assaini.
- **Dépassement de taille et réponse en flux**. `view.respond` met la réponse en mémoire et renvoie `error.PageTooLarge` avant l’envoi des en-têtes. `view.stream` envoie les fragments puis ferme la connexion si une erreur survient après l’envoi des en-têtes. Utilisez des modèles appartenant à la requête et conservez leurs données jusqu’à la fin du rendu.
- **Clé de traduction ou paramètre inconnu**. La compilation indique la clé et la langue en cause. Ajoutez d’abord les clés manquantes au catalogue par défaut `en`. Les autres langues peuvent omettre une traduction pour utiliser le texte de repli. Elles doivent conserver les mêmes clés et paramètres. Exécutez `bazig lang:check --strict`.
- **Messages serveur visibles dans le catalogue client**. Exportez uniquement les domaines publics avec `bazig.lang(b, dep).typescript(dir, "en", &.{"common"})`. Excluez `validation.json` et `server.json` du générateur de types client et du motif `import.meta.glob`.
- **Empreintes absentes ou périmées**. Reconstruisez les ressources après modification (`zig build build` dans une application ou `zig build` dans les exemples). Un fichier dont le contenu diffère du manifeste déclenche `error.AssetMismatch` (500). Enregistrez uniquement les entrées du manifeste avec `Mount.register` ou `ViteMount`.

## HTTP, Identity et CSRF

- **403 « Reload the form and try again. »** Le jeton CSRF de la session a changé après une connexion, une déconnexion ou un changement d’état intermédiaire, ou la page utilise un ancien jeton. Rendez le champ caché `_csrf` dans le formulaire ou envoyez `X-CSRF-Token` avec JSON ou Fetch. Rechargez les données de session après la connexion.
- **401 avec un défi Bearer**. Le jeton manque, a expiré ou a été révoqué. Vérifiez `store.resolveToken`, les portées et `auth.bearer(store, ctx, scope)`. Les erreurs CSRF ou d’en-tête renvoient 403.
- **Cookie de session absent**. Les navigateurs envoient les cookies `Secure` sous HTTPS uniquement. Définissez `SESSION_SECURE_COOKIE=false` en HTTP local ou utilisez TLS.
- **Corps trop volumineux, 413 ou 415**. Les routes ordinaires mettent le corps en mémoire dans la limite de `Config.body_bytes`. Les routes d’envoi de fichiers utilisent les limites de `app.upload` (`max_bytes` plus le cadrage multipart, avec `body_bytes` d’au moins 4 Kio). Envoyez le `Content-Type` déclaré par le contrat typé.
- **Erreurs non gérées en production**. Limitez `APP_ENV=development` à l’interface de bouclage pour activer les réponses de diagnostic et `/docs`. En production, consultez le journal d’accès ou la cause de l’erreur dans le gestionnaire.
- **Client Scalar dans `/docs` incapable de joindre une API externe**. La politique CSP limite les scripts, styles, polices, images et requêtes à la même origine et désactive la télémétrie et les outils d’IA. Utilisez une API de même origine, curl ou le client généré.

## Tests, navigateurs et services

- **Tests navigateur ignorés ou en échec**. Si Chrome ou Edge se trouve hors des emplacements habituels, définissez `BAZIG_CHROMIUM` sur le chemin de l’exécutable. Évitez de réutiliser un profil personnel et fermez les processus restants après un test interrompu. Les tests utilisent le WebSocket natif de Node 24 et le protocole Chrome DevTools sans paquet supplémentaire.
- **Tests TypeScript ou client sans `tsc`**. Installez TypeScript dans `.zig-cache/typescript` avec `npm install --prefix .zig-cache/typescript typescript@7.0.2` ou définissez `BAZIG_TSC`. Les vérifications Vite utilisent `npm install --prefix .zig-cache/vite vite@8.4.4` ou la variable `BAZIG_REAL_VITE`.
- **Tests PostgreSQL, MySQL ou Redis ignorés**. Exportez les variables `BAZIG_TEST_*_URL` documentées (voir `.env.example` et la configuration CI). Utilisez des bases jetables et des espaces de noms `bazig_test_` isolés. Exécutez les mêmes commandes dans votre service d’intégration continue.
- **Tests de notifications avec langue dans les tâches**. Mettez à jour les consommateurs avant les producteurs. Une langue invalide ou obsolète déclenche `InvalidLocale`. Les tâches antérieures sans langue explicite prennent celle de l’application par défaut.
- **Éditeur Journal absent ou sans style**. Compilez le frontend isolé (`npm ci --prefix examples/journal`, `npm run build --prefix examples/journal`) et faites pointer `JOURNAL_ASSETS_DIR` vers `examples/journal/public/build`. Le CSS est embarqué. Sans manifeste, la zone de texte native reste disponible.
- **Données de test Vue ou full-stack persistantes**. Chaque test Python utilise une base SQLite temporaire et un profil Chromium isolé. Si un processus ne s’arrête pas, vérifiez s’il reste un processus `bazig-*` ou Chrome, puis relancez le test. Gardez vos données personnelles hors de ces essais.

## Services et traitements en arrière-plan

- **Tâches en attente**. Lancez un consommateur de la file avec `queue:work --stop-when-empty` pour la vider, ou `queue:work` pour un traitement continu. La publication place une tâche `events` qui crée les tâches `notify`. `notify:work` transmet les notifications à la boîte de réception ou par courriel.
- **Échecs permanents consultables**. Un objet absent du stockage déclenche un échec permanent. Consultez `queue:failed`, restaurez l’objet manquant ou corrigez la cause, puis lancez `queue:retry ID`. Le planificateur exécute au plus une fois chaque occurrence. Vérifiez `schedule:status` et l’état du processus de traitement.
- **Envoi de fichiers désactivé dans l’exemple de services**. Définissez un `ADMIN_TOKEN` d’au moins 32 caractères. Les jetons plus courts désactivent les routes d’envoi et de publication.
- **Identifiants de corrélation**. `ctx.correlation_id` est propagé aux tâches, aux événements, aux relais de la boîte d’envoi et aux courriels en file. L’en-tête entrant `X-Correlation-ID` est ignoré sauf si `Config.adopt_correlation` est activé derrière un proxy de confiance. Les envois par canal de notification ne portent pas encore d’identifiant de corrélation.
