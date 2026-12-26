# Identity

<!-- source-sha256: ec86cc97e4f76d89239c0970d74638b5dc85ea9aa4da823f71b4490cc1a76b5a -->

Le module facultatif `bazig_auth` dépend uniquement de `bazig` et de [`bazig_db`](donnees.md). Identity emprunte un `db.Conn` SQLite, PostgreSQL ou MySQL/MariaDB.

## Essayer le modèle en local

```sh
bazig new accounts --auth
cd accounts
bazig migrate
bazig test
bazig serve
```

Depuis une copie du dépôt du framework, `zig build auth -- migrate` et `zig build auth` lancent le même modèle avec `zig-out/auth.sqlite`. Ouvrez `/register`, créez un compte et collez dans `/verify` le code de développement affiché dans le terminal. Connectez-vous sur `/login`. La page du compte permet aux utilisateurs vérifiés de créer et de révoquer leurs jetons. Demandez un code de réinitialisation sur `/forgot`, puis collez-le dans `/reset`.

Par défaut, le modèle utilise SQLite et laisse les visiteurs s’inscrire. Passez `--db=sqlite|postgres|mysql` pour choisir le moteur. PostgreSQL et MySQL lisent `DB_URL` dans `.env`. Avec `--registration=closed`, seules les routes d’inscription sont retirées. La connexion, la vérification du courriel et la récupération restent disponibles. Ce mode ajoute `bazig admin:create NAME`, qui lit la phrase de passe sur l’entrée standard et crée un compte vérifié. Avec `AUTH_RBAC=true`, il attribue aussi le rôle et la permission `admin`. Les modèles `--mvc --auth` et `--vue [--spa] --auth` acceptent les mêmes options. Modifiez les [contrôleurs](../../cli/templates/auth/src/controllers.zig), les [vues](../../cli/templates/auth/src/views.zig), la [liste des migrations](../../cli/templates/auth/database/root.zig) et les [tests HTTP](../../cli/templates/auth/src/tests.zig) de votre projet généré. Définissez `AUTH_RBAC=true` et lancez `bazig migrate` pour ajouter les rôles. Laissez la migration activée une fois appliquée. Aucun compte, jeton ni rôle n’est créé par les données initiales.

**En développement uniquement.** LogNotifier affiche le destinataire et le code à usage unique dans le terminal. Le modèle refuse de démarrer avec ce service hors développement. Configurez `MAIL_MAILER=smtp` pour envoyer les codes par courriel et ajoutez `MAIL_QUEUE_KEY` pour une livraison durable via des enregistrements scellés dans la file d’attente. Voir les [courriels d’Identity](../notifications.md#identity-mail). Limitez le trafic de développement à l’adresse de bouclage. En production, utilisez HTTPS avec `SESSION_SECURE_COOKIE=true`.

## Brancher le service

Importez `dep.module("bazig_auth")` et `dep.module("bazig_db")` dans la configuration de compilation. Ajoutez `auth.schema` à la liste de migrations de l’application. Ce schéma gère `users`, `sessions`, `auth_tokens` et `api_tokens`. Les applications Journal et `--web` existantes continuent d’utiliser `bazig_sqlite.auth`. Leurs tables diffèrent. Prévoyez une migration explicite des données avant de convertir une installation existante. Appliquez un seul schéma d’identité à un même ensemble de tables.

```zig
const auth = @import("bazig_auth");
const store = auth.Store{
    .conn = raw.db(),
    .io = ctx.io,
    .gpa = app.pool.gpa,
    .notifier = app.notifier,
};
const browser = auth.Browser{ .secure = true };
const visitor = try browser.visitor(ctx, store);
const form = try ctx.form() orelse return;
if (!try auth.Browser.verifyCsrf(ctx, visitor, form)) return;
```

Empruntez une connexion en exclusivité jusqu’à la fin de l’opération. Fermez tous les curseurs avant de rendre la connexion. L’inscription, l’émission et l’utilisation des codes, et la rotation des sessions ouvrent leurs propres transactions. Utilisez des secondes Unix pour tous les horodatages du service. Les sessions, messages, autorisations d’accès et secrets renvoyés possèdent leurs octets. `Message.email()` et `Credential.value()` empruntent leurs octets à l’objet qui les expose. Conservez la cible du service de notification pendant toute la vie de l’application et synchronisez les implémentations partagées. Pour Argon2id, utilisez un allocateur d’application utilisable depuis plusieurs threads. Chaque hachage ou vérification simultané demande environ 19 Mio. Réservez l’espace temporaire de la requête aux formulaires et à la mise en forme des réponses.

## Cycle de vie du compte

- `store.register(name, email, password, now)` convertit les deux identifiants en minuscules. Les noms d’utilisateur comptent de 3 à 40 caractères, avec des lettres ASCII, chiffres, traits de soulignement et traits d’union. Le modèle accepte une syntaxe de courriel ASCII limitée, sur 254 octets au maximum. Les mots de passe font de 12 à 256 octets. Le hachage utilise Argon2id avec les paramètres OWASP de la bibliothèque standard. Une tentative de connexion avec une adresse inconnue déclenche une vérification factice.
- Le service de notification reçoit un `Message` par valeur après validation de la transaction. Utilisez `FakeNotifier` dans les tests à un seul thread. Si la livraison échoue, l’enregistrement reste validé. Un utilisateur connecté peut appeler `resendVerification` depuis sa page de compte. Un nouveau code invalide les codes précédents du même type.
- `verifyEmail` accepte un code pendant 24 heures. `requestPasswordReset` envoie un code valable une heure à une adresse existante. Les deux stockent uniquement l’empreinte SHA-256. Le formulaire de récupération renvoie la même réponse pour les comptes connus et inconnus, même si la livraison échoue. `requestPasswordReset` dure au moins `Store.recovery_floor` (deux secondes par défaut), afin de masquer la durée de livraison synchrone. Augmentez ce délai si la livraison dure plus longtemps. Cette attente bloque le worker : avec `epoll`, appelez plutôt `requestPasswordResetDeferred(ctx, email, now, state, callback)`, comme le font les modèles. Cette méthode attend sans bloquer, journalise un échec de livraison et répond depuis `callback`. Les modèles fixent le délai à zéro quand `MAIL_QUEUE_KEY` met le code en file d’attente, car la livraison a alors lieu hors requête.
- `resetPassword` consomme le code, remplace l’empreinte et révoque toutes les sessions et tous les jetons API du compte dans la même transaction. Il annule aussi un changement d’adresse en attente, tout comme `changePassword`. `confirmEmailChange` annule les codes de réinitialisation envoyés à l’ancienne adresse.

## Sessions et limites

Utilisez `browser.visitor` pour afficher les formulaires, `browser.current` pour lire une session existante et `auth.Browser.verifyCsrf` pour chaque formulaire navigateur qui modifie l’état. Placez le jeton de session dans un champ masqué `_csrf`. La connexion renouvelle le jeton et le secret CSRF. La déconnexion supprime la session et efface le cookie. Une session ordinaire dure deux heures. Avec l’option « Se souvenir de moi », chaque accès renouvelle pour 30 jours la date d’expiration côté serveur et le `Max-Age` du cookie. Par défaut, le cookie utilise `HttpOnly`, `SameSite=Lax`, `Path=/` et `Secure`. Avec `Secure`, il s’appelle `__Host-bazig_session` et un sous-domaine voisin ne peut pas le définir. Avec `secure = false`, il s’appelle `bazig_session`. Une requête qui contient deux fois ce cookie est traitée comme non authentifiée.

`auth.RateLimiter(512)` stocke jusqu’à 512 compteurs à fenêtre fixe par processus. Le modèle autorise cinq tentatives par minute, par point d’accès et par adresse normalisée. Il utilise une clé de session pour la saisie d’un code et l’identifiant de l’utilisateur pour le renvoi. Un second limiteur autorise 20 tentatives par minute par point d’accès et par `ctx.clientAddress()`. Changer d’adresse de courriel ne suffit donc pas à déclencher un nombre illimité de calculs Argon2id. Derrière un proxy inverse, inscrivez-le dans `BAZIG_TRUSTED_PROXIES` pour éviter que les visiteurs partagent l’adresse et la limite du proxy. Les clés sont hachées avec SipHash sous une clé aléatoire propre à chaque limiteur, afin d’empêcher les collisions délibérées. Quand tous les compteurs sont occupés, une nouvelle clé remplace un compteur expiré ou, à défaut, celui qui compte le moins de tentatives. Un grand nombre de clés distinctes ne bloque donc pas les autres utilisateurs et ne réinitialise pas une clé déjà limitée. Retournez immédiatement quand `allow(ctx, key)` renvoie `false`. La méthode a déjà envoyé HTTP 429 avec `Retry-After` en secondes. Les compteurs repartent à zéro au redémarrage et sont propres à chaque processus.

### Requêtes JSON depuis le navigateur

Dans un gestionnaire GET de même origine tel que `/session`, appelez `try browser.bootstrap(ctx, store);`. La méthode réutilise la session actuelle ou émet un cookie invité. Elle envoie `Cache-Control: no-store` et un objet JSON qui contient `csrf`, une chaîne de 64 caractères, et `user_id`, un nombre, ou `null` pour les invités. Le secret de session reste dans le cookie HttpOnly.

Gardez `csrf` en mémoire et envoyez-le dans `X-CSRF-Token` pour toute requête qui modifie l’état, y compris la connexion et la déconnexion. Relisez la session après toute modification de celle-ci. Dans un gestionnaire JSON, validez l’en-tête avant d’appliquer les modifications.

```zig
const session = try browser.visitor(ctx, store);
if (!try auth.Browser.verifyCsrf(ctx, session, null)) return;
```

Pour les requêtes encodées au format URL, passez le formulaire analysé comme dans l’exemple. Quand il est présent, l’en-tête prime sur `_csrf`. Les deux utilisent la même comparaison liée à la session. Un jeton manquant ou périmé déclenche une réponse HTTP 403.

## Jetons API et politiques d’autorisation

`store.createToken(uid, "profile:read", expires_at)` renvoie le secret d’accès une seule fois. Copiez sa valeur avant que la structure qui la possède ne sorte de la portée. Seule l’empreinte SHA-256 du secret aléatoire est conservée, avec l’identifiant du jeton, le propriétaire, les portées facultatives, la date d’expiration et celle de la dernière utilisation. Une liste de portées nulle donne tous les accès. Une liste vide n’en donne aucun. Les portées sont séparées par des espaces et la comparaison est exacte, casse comprise.

```zig
const token = try auth.bearer(store, ctx, "profile:read") orelse return;
try ctx.json(.{ .user_id = token.user_id });
```

Le modèle accorde 30 jours d’accès en lecture à `/api/me`. `/api/export` exige `profile:export`. Un secret d’accès invalide ou expiré déclenche une réponse HTTP 401 avec une demande d’authentification Bearer. Une portée manquante donne une réponse 403. Seul le propriétaire peut révoquer un jeton par son identifiant. Chaque authentification réussie met à jour `last_used_at`, même si la portée est insuffisante.

```zig
const PostPolicy = struct {
    pub const Action = enum { read, edit };

    pub fn allow(actor: i64, action: Action, owner: i64) bool {
        return action == .read or actor == owner;
    }
};
if (!try auth.authorize(PostPolicy, ctx, uid, .edit, post.author_id)) return;
```

Utilisez `auth.can` pour obtenir uniquement le résultat booléen. La fonction facultative `before(actor, action, resource) ?bool` décide en premier. Si elle renvoie `null`, la décision revient à `allow`. En cas de refus, l’autorisation écrit une réponse 403. Les politiques fonctionnent sans table.

Pour un contrôle d’accès fondé sur les rôles, ajoutez `auth.rbac.schema` après `auth.schema`. Associez les utilisateurs aux rôles dans `user_roles` et les rôles aux permissions dans `role_permissions`. `var set = try auth.rbac.loadPermissions(conn, alloc, uid)` lit les noms distincts en une requête. Appelez `defer set.deinit()` et utilisez `set.has("admin")`. Cet ensemble possède ses données et reste valide après restitution de la connexion. Rechargez-le après toute modification des autorisations.
