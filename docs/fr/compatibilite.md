# Compatibilité

<!-- source-sha256: 3fb90c9cb18e5e8a3a8583e0971c06de57e00ec29c764ea3b3ee510faae3a0b9 -->

Bazig prend en charge une seule version de Zig par version mineure. Bazig 0.1.1 prend en charge Zig 0.17.1.

| Domaine | Versions prises en charge | Vérification (2026-12-18) |
| --- | --- | --- |
| Zig | 0.17.1 | Toutes les suites de tests. |
| Système de production | Linux x86_64 et aarch64 | x86_64 : suite d’injection de pannes, essai d’endurance et vérification des performances sous WSL2 (noyau 6.18). aarch64 : compilation avec `zig build check -Dtarget=aarch64-linux`, sans essai d’exécution. |
| Système de développement | Windows 11 | `zig build test`, `tests/cli.py` et les suites navigateur. macOS reste hors du périmètre. |
| PostgreSQL | 15 à 19 | Les versions 15 et 19 passent la matrice ci-dessous. La version 18 passe la suite d’injection de pannes. Les versions 16 et 17 restent à vérifier. |
| MySQL | 8.4 LTS et 9.x | `mysql:8.4` et `mysql:9` passent. |
| MariaDB | 11.4 LTS | `mariadb:11.4` passe. |
| SQLite | 3.55.0 intégrée ou version système | La version intégrée est utilisée par défaut. L’intégration continue exécute `-Dsqlite=system` sous Linux. Ce test n’a pas été relancé ici. |
| Redis et Valkey | Redis 7 et Valkey 8 | `redis:7` et `valkey/valkey:8` passent. Redis 8 passe la suite d’injection de pannes. |
| Node | 24 LTS | Les suites Vite et Vue ont été exécutées sur la version 24.21.0. |
| Navigateurs | Chromium, Firefox, WebKit | `python tests/cross_browser.py` passe dans les trois navigateurs avec Playwright. Voir [les essais](#navigateurs-et-lecteurs-décran). |

## Matrice des serveurs

`python3 tests/compatibility.py [NAME ...]` démarre chaque serveur avec Docker sous Linux ou WSL2, puis lance les suites correspondantes. PostgreSQL exécute `test-postgres`. MySQL et MariaDB exécutent `test-mysql`. Tous trois exécutent aussi `test-schema`, `test-mapper`, `test-factory`, `test-auth` et les suites du cache, des files, des événements, des notifications et du planificateur avec un vrai serveur. Redis et Valkey exécutent `tests/redis.py` (10 tests, dont TLS et les verrous distribués) dans un conteneur.

| Nom | Image | Résultat |
| --- | --- | --- |
| `postgres-15` | `postgres:15-alpine` | Réussi |
| `postgres-19` | `postgres:19-alpine` | Réussi |
| `mysql-8.4` | `mysql:8.4` | Réussi |
| `mysql-9` | `mysql:9` | Réussi |
| `mariadb-11.4` | `mariadb:11.4` | Réussi |
| `redis-7` | `redis:7` | Réussi |
| `valkey-8` | `valkey/valkey:8` | Réussi |

Les étiquettes des images suivent chaque série. Une nouvelle exécution peut donc récupérer un correctif plus récent. La matrice exécute les suites avec serveurs sur la compilation Linux sous WSL2. Les compilations Windows et aarch64 ne sont pas testées contre ces serveurs par cette matrice.

## Navigateurs et lecteurs d’écran

`python tests/cross_browser.py` démarre Journal et le serveur de mesure SSE. `tests/cross_browser.mjs` pilote chaque navigateur avec Playwright. La page publique s’affiche avec une langue de document et un premier titre, sans erreur dans la console. Le formulaire de connexion mène à `/admin` et un `EventSource` reçoit un événement du serveur. Installez Playwright avec `npm install --prefix .zig-cache/playwright playwright`, puis lancez `npx playwright install chromium firefox webkit` depuis ce dossier.

| Navigateur | Version | Résultat (2026-12-18, Windows 11) |
| --- | --- | --- |
| Chromium | 161.0.8219.4 | Réussi |
| Firefox | 162.0.1 | Réussi |
| WebKit | 27.2 (compilation Playwright) | Réussi |

L’essai couvre uniquement Journal et la route SSE. Safari reste à vérifier. Les projets de départ Vue, l’application de démonstration et l’éditeur Tiptap sont testés dans Chromium. Les essais de navigation n’ont pas été exécutés sous Linux ni macOS.

L’essai manuel avec lecteur d’écran a été fait par le mainteneur dans Microsoft Edge sous Windows (2026-12-19). Il porte sur l’accueil de l’application de démonstration, un article, une page de données et le formulaire d’adhésion, et a réussi sans constat signalé.
