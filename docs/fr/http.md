# Guide HTTP/1.1

<!-- source-sha256: 15d7701aa593c34066993013645a3992febc375a5e58f5d5160bbe4f3151e623 -->

## Démarrer une application

```zig
const std = @import("std");
const bazig = @import("bazig");

pub fn main(init: std.process.Init) !void {
    var app = try bazig.Application.init(init.gpa, try bazig.Config.fromEnv(init.environ_map));
    defer app.deinit();
    try app.get("/hello/:name", hello);
    app.finalize();

    const server = try bazig.Server.start(&app, init.io);
    defer server.deinit();
    try bazig.shutdown.wait(init.io, .{ .stdin = true });
}

fn hello(ctx: *bazig.Context) !void {
    try ctx.json(.{ .hello = ctx.param("name").? });
}
```

[L’exemple complet](../../examples/api/main.zig) affiche l’URL d’écoute. Lancez `zig build serve` ou exécutez `zig-out/bin/bazig-api` après `zig build`. Sous Windows, l’exécutable porte l’extension `.exe`. Sur les systèmes POSIX, `bazig.shutdown.wait` revient à la réception de `SIGINT` ou `SIGTERM`. Si `.stdin = true`, il revient aussi à la lecture d’un octet ou de la fin de l’entrée standard. Sous systemd, où l’entrée standard est vide, utilisez `.stdin = false`. Appelez `server.deinit()` depuis le thread propriétaire pour laisser les requêtes actives se terminer.

| Point d’accès | Comportement attendu |
| --- | --- |
| GET / | Renvoie `Hello from Bazig!` |
| GET /hello/Ada | Renvoie `{"hello":"Ada"}` en JSON |
| POST /echo | Renvoie le corps sous forme de texte |
| GET /stream | Écrit trois lignes avec un encodage par morceaux |

Envoyez `X-Demo-Maintenance: 1` à une route connue pour que le middleware intercepte la requête et réponde directement. L’exemple fonctionne sans service externe.

## Démarrage et limites

Passez une structure `Config` ou utilisez `Config.fromEnv`. Les valeurs invalides déclenchent une erreur avant l’ouverture des sockets. La lecture des variables d’environnement passe directement par l’environnement du processus. Utilisez `Config.load(init)` pour charger aussi un fichier `.env` facultatif, comme indiqué dans le [guide de développement](../development.md). Conservez l’état de l’application, les ressources d’allocation et le moteur d’E/S jusqu’à la fin des tâches du serveur.

| Champ | Défaut | Détails |
| --- | --- | --- |
| address | 127.0.0.1:8000 | APP_HOST accepte une adresse IP littérale. APP_PORT accepte 0 à 65535. Obtenez le port réel avec `server.address()`. |
| workers | 8 | BAZIG_WORKERS fixe le nombre maximal de connexions actives (1 à 1024) avec le moteur à threads, ou le nombre de réacteurs `epoll` lorsque `epoll_connections` est non nul. |
| epoll_connections | 4096 sous Linux, 0 ailleurs | Linux uniquement. BAZIG_EPOLL_CONNECTIONS fixe le nombre maximal de connexions réparties entre les réacteurs `epoll` des workers, de `workers` à `1 << 20`. Zéro sélectionne le moteur à threads, avec une connexion par worker. |
| tls | null | Linux avec `-Dtls=openssl` uniquement. Définit `cert_file` et `key_file` au format PEM pour HTTPS direct avec ALPN HTTP/1.1, fermeture `close_notify` et rechargement à chaud des certificats. |
| header_bytes | 8192 | De 256 octets à 1 Mio, y compris la ligne de requête et le délimitage |
| body_bytes | 65536 | De zéro à 64 Mio, après décodage du transfert |
| scratch_bytes | 32768 | De zéro à 64 Mio, bourrage d’alignement compris |
| header_ms | 10000 | BAZIG_HEADER_MS limite l’attente d’un en-tête de requête complet sur une nouvelle connexion ou une connexion persistante. Le serveur ferme les connexions lentes ou inactives, qui occupent chacune un worker. |
| request_ms | 30000 | BAZIG_REQUEST_MS limite le temps consacré au corps, au gestionnaire et à la réponse à compter de l’arrivée de l’en-tête. |
| drain_ms | 5000 | Délai de grâce positif à la désinitialisation, pour les requêtes prises en charge et la fermeture des flux d’événements |
| streams | 256 | BAZIG_STREAMS fixe le nombre maximal de [flux d’événements](#événements-envoyés-par-le-serveur) du serveur, entre 1 et 65535. |
| heartbeat_ms | 15000 | Intervalle positif entre les commentaires de maintien de connexion sur les flux d’événements |
| metrics_addr | null (désactivé) | BAZIG_METRICS_ADDR ouvre un point d’écoute distinct pour `GET /metrics` (`true` donne `127.0.0.1:9090`). Voir [les métriques](../metrics.md). |
| metrics | null | `bazig.metrics.Registry` détenu par l’appelant et partagé avec les pools, les workers et les collecteurs |
| trusted_proxies | vide | BAZIG_TRUSTED_PROXIES accepte jusqu’à 32 adresses ou blocs CIDR séparés par des virgules, par exemple `127.0.0.1, 10.0.0.0/8`. L’en-tête `X-Forwarded-For` de ces proxys est utilisé par [`ctx.clientAddress()`](#durée-de-vie-des-requêtes-et-des-réponses). Une liste vide fait ignorer l’en-tête. |

Chaque worker réserve `2 * header_bytes + body_bytes + 1 + scratch_bytes` octets, auxquels s’ajoutent la tâche, la pile et le coût du transport. Dimensionnez ensemble les limites et le nombre de workers. Les threads utilisent le moteur d’E/S fourni. Prévoyez une tâche de worker par emplacement, un superviseur d’échéances partagé et les tâches de l’application hôte. Avec le moteur à threads, chaque worker sert une connexion à la fois ; une valeur non nulle de `epoll_connections` sous Linux exécute un réacteur `epoll` par worker. Une connexion dont le corps est en cours de réception y occupe jusqu’à `body_bytes` supplémentaires, plus `scratch_bytes` sur une route d’envoi, dont le fichier est écrit directement dans `temp_dir`, et `request_ms` limite aussi le temps dont dispose un client pour lire une réponse. Les octets de réponse que la socket ne peut pas encore accepter attendent en mémoire, jusqu’à 4 Mio par connexion, puis dans un fichier déjà supprimé de `/var/tmp`, jusqu’à 1 Gio par worker ; au-delà, ou si `/var/tmp` n’est pas accessible en écriture, la connexion est fermée. `sendFile` lit les fichiers de plus de 1 Mio au rythme du client, sans recourir à ces réserves : préférez cette méthode pour les gros téléchargements et augmentez `request_ms` pour les clients lents.

## Routes et middlewares

- Utilisez `app.get(pattern, handler)`, `app.route(.POST, pattern, handler)` ou `app.named(method, pattern, name, handler)`. L’enregistrement copie les motifs et les noms. Plusieurs routes de même forme pour une même méthode déclenchent `RouteConflict`. Chaque nom de paramètre doit être unique dans le motif.
- Utilisez `app.operation(contract, handler)` pour enregistrer un [contrat de route typé](../contracts.md) dont les entrées sont décodées et validées avant l’exécution du gestionnaire.
- Utilisez `app.upload(method, pattern, name, .{ .max_bytes = ..., .temp_dir = ... }, handler)` pour envoyer les corps `multipart/form-data` vers un fichier temporaire au fil de la lecture, dans la limite de `max_bytes`. Le corps n’est pas mis en tampon dans `body_bytes`. L’application copie `temp_dir` et `config.body_bytes` doit valoir au moins 4 Kio, car le tampon du worker sert de tampon de flux.
- Utilisez `app.sse(pattern, name, .{ .max_streams = ... }, handler)` pour enregistrer une route GET d’[événements envoyés par le serveur](#événements-envoyés-par-le-serveur).
- Utilisez `app.websocket(pattern, name, .{ .max_sockets = ... }, handler)` pour enregistrer une route GET [WebSocket](../realtime.md#websockets).
- Appelez `app.finalize()` après avoir terminé l’enregistrement. Toute nouvelle tentative d’enregistrement renvoie ensuite `Frozen`. Traitez tous les champs de l’application comme immuables jusqu’à la destruction du dernier serveur.
- `app.lookup(method, path)` parcourt la table triée. Au premier segment différent, les segments littéraux priment sur les paramètres. La casse et les barres obliques finales comptent. Un paramètre capture un seul segment non vide. HEAD se rabat sur GET. Un chemin absent donne 404 et une méthode indisponible donne 405 avec `Allow`.
- Partagez un état détenu par l’appelant avec `try app.provide(&services);` avant `finalize`. Dans les gestionnaires, `try ctx.service(Services)` lit cet état et renvoie `MissingService` pour tout autre type. La valeur doit rester valide pendant la vie de tous les serveurs et permettre un accès concurrent. Voir le [guide de persistance](../persistence.md#share-a-pool-through-application-services).
- Enregistrez les middlewares des routes reconnues avec `try app.use(handler);`. Pour poursuivre la chaîne, appelez `try ctx.next();` une seule fois. Pour l’interrompre, renvoyez directement une réponse. Le code qui suit `next` s’exécute au retour, alors que le gestionnaire peut déjà avoir commencé à envoyer la réponse.

## Durée de vie des requêtes et des réponses

Le contexte expose `ctx.io`, `ctx.method`, `ctx.route.path`, `ctx.query`, `ctx.param(name)`, `ctx.header(name)`, `ctx.body` et `ctx.upload`. La chaîne de requête et les segments de chemin conservent leur encodage d’origine. Appelez `ctx.queryParams()` pour décoder la chaîne dans l’espace de la requête selon les mêmes règles que `ctx.form()`. Une chaîne mal formée ou des clés répétées donnent une réponse 400, puis une valeur nulle. La recherche d’en-têtes ignore la casse. `ctx.clientAddress()` renvoie l’adresse distante de la connexion avec le port zéro. Si le pair figure dans `Config.trusted_proxies`, la méthode renvoie la dernière adresse de `X-Forwarded-For` qui ne correspond pas à un proxy de confiance. Cela empêche l’usurpation d’adresse derrière un proxy qui ajoute les adresses à la fin de l’en-tête. Le serveur ignore `Forwarded` (RFC 7239). L’adresse vaut `null` uniquement en l’absence de socket, comme avec `serveConnection`. Dans les tests, `testing.Client.peer` définit cette adresse (`127.0.0.1` par défaut). Pour les requêtes avec un corps, le worker conserve l’en-tête d’origine avant de lire le corps. Les routes ordinaires mettent en tampon les corps de longueur annoncée ou encodés par morceaux, dans la limite de `body_bytes`.

Pour une route enregistrée avec `app.upload`, le transport choisit la route d’après l’en-tête conservé et lit le flux `multipart/form-data` dans `ctx.upload` (`?*bazig.Upload`), avec une mémoire constante par worker. Les champs texte sont accessibles dans `upload.form`, dans le budget `body_bytes`. Une seule partie fichier peut être écrite, au fil de la lecture, dans un fichier temporaire au nom aléatoire dans `temp_dir`. Sous POSIX, le fichier est créé en mode 0600 et son dossier en mode 0700. `upload.file` l’expose sous forme de `?bazig.Upload.File`. Inspectez les premiers octets avec `file.head(ctx.io, &buf)` et déplacez le fichier sur le même volume vers son emplacement final avec `file.keep(ctx.io, dir, name)`. Le serveur efface automatiquement le fichier temporaire après la réponse si le gestionnaire ne l’a pas conservé, même en cas d’erreur. Les requêtes non multipart reçoivent 415, les corps dépassant `max_bytes` reçoivent 413, et les corps mal formés ou contenant plusieurs fichiers reçoivent 400.

`ctx.allocator()` emprunte un espace temporaire borné, réinitialisé après la chaîne de gestionnaires en cas de réussite comme d’échec. Gardez toutes les tranches dans la durée de vie de la requête. Pour conserver des données plus longtemps, copiez-les avec un allocateur indépendant et libérez-les explicitement. Un allocateur partagé entre workers doit permettre un accès concurrent.

Définissez `ctx.status` avant de répondre. `text` écrit de manière synchrone. `json` met en tampon les réponses jusqu’à 2 Kio pour envoyer `Content-Length`, puis bascule vers l’encodage par morceaux au-delà sans double sérialisation. `streamText` prête un flux d’écriture à une fonction jusqu’à son retour. `sendFile(dir, sub_path, content_type, cache_control)` diffuse un fichier avec `Content-Length`, `Cache-Control` et `x-content-type-options: nosniff`. Si le fichier est absent, la méthode renvoie `false` sans répondre. Validez `sub_path` au préalable, car `sendFile` ne bloque pas la traversée de répertoires. `html` envoie une page complète et `beginHtml` la diffuse en continu. Les deux interdisent la mise en cache, la détection automatique du type MIME et l’affichage dans un cadre, sauf si un [en-tête que vous définissez](#en-têtes-erreurs-et-autres-origines) en décide autrement. Pour ajouter l’en-tête Content-Security-Policy, définissez `ctx.response.content_security_policy` avant de répondre. La chaîne est empruntée jusqu’à l’envoi de la réponse. `setCookie` ajoute un cookie à la réponse ou remplace celui déjà défini sous le même nom, et `redirect` renvoie 303 vers un chemin local. Le [guide de persistance](../persistence.md#browser-forms) et le [guide Journal](../journal.md#sanitized-html-search-and-slugs) couvrent les formulaires, l’échappement et `bazig.html.sanitize`. `Response.beginWithHeaders` et `Response.sendWithHeaders` ajoutent jusqu’à huit en-têtes supplémentaires validés à une réponse diffusée ou complète. `Response.sendNotModified` utilise la comparaison faible `If-None-Match` pour renvoyer `304` lorsque l’ETag correspond encore. Les [flux Atom](../feed.md) utilisent ces mécanismes. `ctx.sendCompressed(status, bytes, content_type)` négocie gzip (via `std.compress.flate`, ou Brotli avec `-Dbrotli=system`) selon `Accept-Encoding` (en respectant les poids `q`), émet toujours `Vary: accept-encoding` sur les corps non vides, et renvoie les octets non compressés si aucun encodage n’est accepté ou si `scratch_bytes` est insuffisant au-delà du tampon thread-local de 128 Kio. `ctx.deferAfter(delay_ms, state, callback)` copie jusqu’à 32 octets de `state` et diffère une réponse sans bloquer le worker sous Linux `epoll` (ou attend de manière coopérative sur `ctx.io` avec le moteur à threads). `ctx.status`, les cookies, les en-têtes et les autres champs de réponse définis auparavant sont conservés ; ne stockez ni tranches empruntées à la requête ni pointeurs alloués dans `state`, car l’espace de la requête est réinitialisé au retour et `callback` n’est pas appelé si le client se déconnecte ou si le serveur s’arrête avant l’échéance. Le transport termine le délimitage des morceaux. Propagez les erreurs avec `try`. Si la réponse n’a pas commencé, une erreur non gérée produit par défaut une réponse générique 500 et un échec d’allocation produit 503. Un gestionnaire qui se termine sans répondre produit 500. Une fois l’envoi commencé, une erreur ferme la connexion sans seconde réponse.

```zig
fn compressed(ctx: *bazig.Context) !void {
    try ctx.sendCompressed(.ok, "{\"status\":\"ok\"}", "application/json");
}

fn finishDelay(ctx: *bazig.Context, ms: u32) !void {
    var buf: [16]u8 = undefined;
    try ctx.text(try std.fmt.bufPrint(&buf, "{d}", .{ms}));
}

fn delayed(ctx: *bazig.Context) !void {
    try ctx.deferAfter(50, @as(u32, 50), finishDelay);
}
```

## En-têtes, erreurs et autres origines

```zig
fn secure(ctx: *bazig.Context) !void {
    try ctx.setHeader("strict-transport-security", "max-age=31536000");
    try ctx.setHeader("referrer-policy", "no-referrer");
    try ctx.next();
}

fn unanswered(ctx: *bazig.Context) !void {
    try bazig.contract.problem(ctx, ctx.status, .{});
}
```

```zig
try app.use(secure);
try app.onError(unanswered);
try app.cors(.{ .origins = &.{ "https://app.example.org", "http://localhost:5173" }, .credentials = true });
```

- **En-têtes.** `ctx.setHeader(name, value)` copie un en-tête et l’ajoute à la réponse qui suit, quelle qu’elle soit : fichier, flux ou erreur. Un middleware peut l’appeler. Un nouvel appel remplace la valeur, tandis que `Vary` et les cookies de noms différents s’accumulent. Un argument de l’appel qui envoie la réponse l’emporte sur cet en-tête, qui l’emporte lui-même sur les valeurs par défaut d’une page HTML : `cache-control` peut donc autoriser la mise en cache d’une page publique. Une réponse qui définit un cookie annonce `no-store`, sauf si son `cache-control` contient `private`. Une réponse accepte 16 de ces en-têtes. `content-type` et les en-têtes qui délimitent le message renvoient `error.InvalidHeader`.
- **Réponses d’erreur.** Bazig répond en texte brut quand aucune route ne correspond (404), quand la route attend une autre méthode (405), quand un gestionnaire échoue (500) ou quand l’espace temporaire est épuisé (503). `app.onError(handler)` remplace ces réponses. Le gestionnaire lit `ctx.status`, et `ctx.route.pattern` vaut `-` sans route. S’il échoue ou n’envoie rien, le texte brut est envoyé. Les middlewares ne s’exécutent pas avant une réponse 404 ou 405. Avec `APP_DEBUG=true` en développement, la page de diagnostic garde la main sur les erreurs 500. Les requêtes qui enfreignent le protocole ou dépassent une limite sont refusées avant cette étape.
- **Autres origines.** `app.cors` permet aux pages des origines indiquées d’appeler toutes les routes, répond à leurs requêtes préliminaires et marque aussi les erreurs, que la page peut ainsi lire. Indiquez des origines exactes sans barre oblique finale, ou `*` seul pour une API publique sans `credentials`. `credentials` leur permet d’envoyer des cookies. Les cookies de session de Bazig sont toutefois en `SameSite=Lax` : les navigateurs ne les envoient qu’entre sous-domaines d’un même site. Ailleurs, utilisez des jetons. La liste est empruntée jusqu’à la libération de l’application. Les [WebSockets](../realtime.md#origins-and-authentication) gardent leur propre liste.
- **Fichiers.** Une réponse 200 de `sendFile` porte une étiquette d’entité formée de la date de modification et de la taille du fichier. Un `If-None-Match` correspondant reçoit 304 et une plage d’octets unique reçoit 206 : les navigateurs peuvent reprendre un téléchargement et se déplacer dans une vidéo. Envoyez `content-disposition` avec `setHeader`.

## Événements envoyés par le serveur

Un gestionnaire enregistré avec `app.sse` appelle `ctx.sse()`. Bazig envoie les en-têtes `text/event-stream` et confie la connexion au pool de flux du serveur. Le worker est libre dès la fin du gestionnaire. Une tâche de boucle d’E/S écrit sur tous les flux, envoie un commentaire de maintien de connexion toutes les `heartbeat_ms` millisecondes et détecte le départ des clients.

```zig
fn notices(ctx: *bazig.Context) !void {
    const hub = try ctx.service(Hub);
    const stream = try ctx.sse() orelse return; // 503 with Retry-After was sent
    if (ctx.header("last-event-id")) |last| try hub.replayAfter(stream, last);
    try hub.add(stream);
}
```

```zig
try app.sse("/notices", "notices", .{ .max_streams = 100 }, notices);
```

- `ctx.sse()` renvoie une poignée `bazig.sse.Stream`, ou `null` si la réponse est terminée. La réponse vaut 503 avec `Retry-After: 1` quand la route atteint `max_streams` ou le serveur `streams`. HEAD reçoit uniquement les en-têtes. Un appel depuis une route ordinaire renvoie `error.NotStreamRoute`.
- `stream.send(.{ .event = "badge", .id = "42", .retry = 5000, .data = "3" })` met un événement en file d’attente depuis n’importe quel thread. `data` accepte plusieurs lignes. `event` et `id` rejettent CR, LF et NUL avec `error.InvalidEvent`. Chaque flux dispose de `bazig.sse.buffer_bytes` (16 Kio) de mémoire tampon. Un événement plus volumineux renvoie `error.EventTooLarge`. `error.BufferFull` signale que des événements précédents attendent encore : le flux reste ouvert, donc ignorez l’événement ou réessayez peu après. Un client qui n’accepte aucune donnée pendant un intervalle de battement complet est déconnecté.
- `send` renvoie `error.StreamClosed` si le client est parti ou a été déconnecté, si `stream.close()` a été appelé ou si le serveur s’arrête. Abandonnez alors la poignée. Les poignées sont des valeurs copiables, valides jusqu’à `server.deinit()`.
- L’application gère ses poignées, par exemple par utilisateur, et leur envoie des événements depuis des [écouteurs](../events.md) ou un [abonné Redis](../redis.md#publish-and-subscribe) pour une diffusion entre processus. Bazig ne tient pas de registre de canaux ni de diffusion. Lisez `Last-Event-ID` avec `ctx.header("last-event-id")`. La retransmission des événements manqués est à la charge de l’application.
- À l’arrêt, les flux se terminent proprement. Les flux dont le client reste connecté sont interrompus après `drain_ms`.
- Le serveur alloue environ `streams * buffer_bytes` (4 Mio par défaut) et lance la boucle uniquement si l’application enregistre une route SSE ou WebSocket. Les événements mis en file sont écrits aussitôt sous Linux et en environ 10 ms ailleurs.
- Les documents OpenAPI et les clients générés omettent les routes SSE. Dans les navigateurs, utilisez `EventSource`.

Les navigateurs autorisent six connexions HTTP/1.1 par origine. Bazig utilise HTTP/1.1. En production, placez SSE derrière un proxy HTTP/2 côté navigateur qui transmet le flux sans mise en tampon. Bazig envoie `X-Accel-Buffering: no` pour nginx et Caddy transmet les événements au fil de l’eau par défaut. Fixez le délai de lecture du proxy à une durée supérieure à `heartbeat_ms`.

## Métriques

Les métriques au format texte Prometheus sont facultatives. Elles sont servies sur un point d’écoute distinct, configuré par `BAZIG_METRICS_ADDR` ou `Config.metrics_addr`. Le port principal ne comporte aucune route de métriques. Passez un `bazig.metrics.Registry` via `Config.metrics` pour partager les métriques HTTP, SSE, base de données et files d’attente. Les familles, étiquettes et collecteurs sont décrits dans le [guide des métriques](../metrics.md).

## Cycle de vie et limites

L’adaptateur accepte les requêtes HTTP/1.1 en forme « origin-form » avec un en-tête Host unique et non vide. Les sockets POSIX acceptés désactivent l’algorithme de Nagle (`TCP_NODELAY`) pour éviter que les acquittements différés ne bloquent les réponses par morceaux. Le serveur renvoie 431 si les en-têtes sont trop gros, 413 si le corps est trop gros, 417 si l’en-tête Expect n’est pas pris en charge et 400 pour une entrée mal formée lorsqu’une réponse est possible. TLS direct sous Linux est facultatif via `-Dtls=openssl` et `Config.tls` (les routes SSE et WebSocket nécessitent le texte clair ou un proxy inverse pour ne jamais écrire en clair sur une socket TLS) ; confiez HTTP/2 au proxy inverse. Voir le [guide de déploiement](deploiement.md).

`bazig.shutdown.wait(io, .{ .stdin = ... })` bloque jusqu’à `SIGINT` ou `SIGTERM` sur POSIX, ou jusqu’à la fin de l’entrée standard lorsque `stdin` vaut `true`. `server.stop()` indique qu’aucune nouvelle requête ne doit être prise en charge. Sous Linux, la méthode ferme d’abord le socket d’écoute. Les nouvelles connexions sont refusées et la dernière réponse des connexions prises en charge porte `connection: close`. Les connexions encore en file d’acceptation dans le noyau sont réinitialisées. Limitez donc le nombre de connexions du proxy vers Bazig à `workers` ou moins. Sous Windows, les workers inactifs peuvent encore accepter une connexion jusqu’à leur annulation par `deinit`. Le propriétaire doit appeler `server.deinit()` pour achever les requêtes, annuler les E/S inactives ou hors délai, attendre les workers et libérer les tampons. L’annulation est coopérative. Les gestionnaires doivent utiliser `ctx.io`, propager l’annulation et éviter les opérations longues impossibles à annuler. Un gestionnaire qui monopolise le processeur peut retarder l’arrêt au-delà du délai de grâce.

Pour exercer le protocole sans socket d’écoute, appelez `bazig.serveConnection(&app, &workspace, io, reader, writer)` avec une application finalisée, un espace de travail exclusif correspondant (`Workspace.init(gpa, app.config)`) et des E/S tamponnées. L’appelant possède l’espace de travail et les objets d’E/S. Voir les [tests HTTP](../../tests/http.zig) pour des exemples. Le serveur avec socket ajoute la gestion de la concurrence et des échéances.
