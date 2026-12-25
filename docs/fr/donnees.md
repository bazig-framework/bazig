# Couche de données multi-base, schémas, requêtes et ORM

<!-- source-sha256: 33d4b1cbdcb2696d5d515c54134c5cbcbc15514bfec2fe0ecc502ec2e6b13996 -->

Bazig fournit des pilotes PostgreSQL et MySQL/MariaDB en Zig pur en plus de SQLite. Le module `bazig_db` les relie sans dépendre d’un pilote. Chaque couche s’utilise directement, qu’il s’agisse du SQL paramétré, des constructeurs de requêtes libres ou vérifiées à la compilation, du constructeur de schémas typé, de l’ORM Data Mapper, du chargement explicite des relations par lots, du diagnostic des requêtes N+1, de l’isolation des tests ou des fabriques déterministes.

L’application de référence est dans [examples/data](../../examples/data/main.zig).

## Modules et dépendances

Le cœur `bazig` ne lie aucun pilote de base de données. Importez les modules utilisés par votre exécutable.

| Module | Rôle | Dépendances natives ou C |
| --- | --- | --- |
| `bazig_db` | `Conn`, `Dialect`, `Value`, `Rows`, `Pool`, `Schema`, `Query`, Data Mapper, relations par lots, `Tracker`, `Migration` unifiée, `Sandbox`, `Factory` | Aucune |
| `bazig_sqlite` | SQLite 3.55.0 embarqué (ou `-Dsqlite=system`), adaptateur `Connection.db()` | Source C amalgamée de SQLite ou bibliothèque système |
| `bazig_postgres` | Pilote PostgreSQL v3 en Zig pur (`SCRAM-SHA-256`, protocole Extended Query, TLS facultatif) | Aucune (Zig pur via `std.Io.net`) |
| `bazig_mysql` | Pilote MySQL 8/9 et MariaDB en Zig pur (`caching_sha2_password`, `mysql_native_password`, requêtes préparées binaires, TLS facultatif) | Aucune (Zig pur via `std.Io.net`) |

## Connexions et pool

Chaque pilote expose `Connection`, `Pool` et `conn.db()`. Cette dernière méthode renvoie un `bazig_db.Conn`, représenté par un pointeur avec table de fonctions comme `std.mem.Allocator`.

```zig
const db = @import("bazig_db");
const pg = @import("bazig_postgres");

var cfg = try pg.Config.parseUrl(gpa, "postgres://alice:secret@127.0.0.1:5432/app?sslmode=require");
defer cfg.deinit(gpa);
var pool = try pg.Pool.init(gpa, io, cfg, .{ .size = 16, .acquire_timeout_ms = 5000 });
defer pool.deinit();

const raw = try pool.acquire();
defer pool.release(raw);
const conn: db.Conn = raw.db();
```

- **TLS (`sslmode`)**. Choisissez `.disable`, `.require` (chiffrement sans vérification du certificat) ou `.verify_full` (vérification avec les autorités de certification du système). Utilisez `sslmode=verify-full` pour tout serveur distant. Les pilotes ne peuvent pas présenter de certificat client : un serveur qui en exige un les refuse.
- **Protection des mots de passe.** PostgreSQL peut demander le mot de passe en clair. Avec MySQL 8/9, l’authentification complète `caching_sha2_password` l’envoie sous TLS ou le chiffre avec une clé publique RSA fournie par le serveur (RFC 8017 OAEP-SHA1). Ces modes exigent un serveur vérifié pour protéger le mot de passe d’une interception. Les pilotes autorisent donc cet envoi uniquement si `sslmode` vaut `verify_full`, si l’hôte est `localhost` ou une adresse de bouclage, ou si l’URL fixe `allow_insecure_auth=true` (`Config.allow_insecure_auth`). Dans les autres cas, `connect` renvoie `error.InsecureAuth` avant tout envoi de secret. Le contrôle porte sur l’hôte configuré. Un nom qui se résout en adresse de bouclage compte donc comme distant. PostgreSQL SCRAM-SHA-256 ne transmet jamais le mot de passe et fonctionne avec tous les modes `sslmode`.
- **Pool.** Si toutes les connexions sont occupées, `acquire()` attend jusqu’à `acquire_timeout_ms`. L’attente peut être annulée via `std.Io`. Avec `0`, la méthode renvoie aussitôt `error.PoolExhausted`. `release()` annule toute transaction non validée et ferme les connexions inutilisables avant de rendre la place au pool. Avec SQLite, si vous ne pouvez pas rétablir un réglage de la connexion, appelez `pool.discard(raw)` à la place de `pool.release(raw)` pour fermer la connexion et libérer sa place. Définissez `Options.name` et `Options.metrics` (ou `sqlite.Pool.Options.name` et `.metrics`) pour mesurer le pool et la durée des appels à `Conn.query` et `Conn.exec`. Voir [les métriques](../metrics.md#wire-pools-workers-and-queue-depth).
- **SQL direct.** Utilisez les marqueurs natifs (`$1`, `$2` sous PostgreSQL, `?` sous SQLite et MySQL). `conn.begin()` renvoie une `Transaction` (`defer tx.deinit()` annule la transaction en cas d’erreur). `conn.savepoint("name")` renvoie un `Savepoint` imbriqué.
- **Un résultat à la fois.** Lisez toutes les lignes ou appelez `rows.deinit()` avant l’instruction suivante sur la même connexion. Sinon, cette instruction renvoie `error.RowsOpen` et ne s’exécute pas, quelle que soit la base de données. Copiez d’abord les valeurs utiles, puis écrivez :

  ```zig
  var ids: std.ArrayList(i64) = .empty;
  {
      var rows = try conn.query("SELECT id FROM users", &.{});
      defer rows.deinit();
      while (try rows.next()) try ids.append(alloc, try rows.int(0));
  }
  for (ids.items) |id| try greet(conn, id);
  ```

  `Transaction.rollback` fonctionne même si des lignes restent à lire. SQLite ne détecte les lignes ouvertes qu’après le premier `rows.next()`. Les noms de colonnes restent valides jusqu’à `rows.deinit()`, même si vous lancez une autre requête après avoir lu toutes les lignes. Appelez `rows.deinit()` avant de rendre la connexion au pool. La restitution invalide toutes les lignes et les tranches empruntées.

## Constructeur de schémas typé et migrations unifiées

Une même liste ordonnée de `db.Migration` peut contenir des scripts SQL directs (`.sql`) et des fonctions Zig portables qui reçoivent un `Schema` (`.schema`).

```zig
fn up(s: *db.Schema) !void {
    try s.createTable("authors", &.{
        .id("id"),
        .string("name", 120, .{ .unique = true }),
    });
    try s.createTable("posts", &.{
        .id("id"),
        .bigInt("author_id", .{ .references = .{ .table = "authors", .column = "id", .on_delete = .cascade } }),
        .string("slug", 80, .{ .unique = true }),
        .boolean("published", .{ .default = .{ .bool = false } }),
    });
    try s.createIndex("idx_posts_published", "posts", &.{"published"}, false);
}
```

- Les clés étrangères produisent des clauses de table `FOREIGN KEY (...) REFERENCES ... ON DELETE ...`, appliquées par InnoDB comme par SQLite et PostgreSQL.
- Les sommes de contrôle hachent les opérations canoniques du schéma, indépendamment du dialecte, pour les migrations `.schema`, et la paire `(up, down)` pour les migrations `.sql`.
- Une nouvelle migration peut se placer avant des migrations déjà appliquées. Voir [les migrations](../persistence.md#migrations-and-seeders) (en anglais).
- Les instructions de définition du schéma s’exécutent dans une transaction sous SQLite et PostgreSQL. Sous MySQL/MariaDB, où elles valident implicitement la transaction, elles s’exécutent une par une.

## Constructeurs de requêtes et Data Mapper

Les modèles sont de simples structures Zig qui représentent uniquement les colonnes des tables.

```zig
pub const Post = struct {
    id: i64 = 0,
    author_id: i64,
    slug: []const u8,
    title: []const u8,
    published: bool = false,

    pub const table = "posts";
    pub const relations = .{
        .author = db.belongsTo(Author, .author_id),
        .tags = db.manyToMany(Tag, "post_tags", "post_id", "tag_id"),
    };
};
```

- **Constructeur typé (`db.from(Post, alloc)`).** Vérifie à la compilation les colonnes, représentées par des champs d’énumération, et les types des paramètres liés (`where`, `orWhere`, `whereIn`, `whereNull`, `whereNotNull`, `whereSearch`, `orderBy`, `orderByRank`, `limit`, `offset`, `count`, `exists`, `delete`, `first`, `all`). Un `whereIn(&.{})` vide produit `1 = 0`.
- **Constructeur libre (`db.table(alloc, "posts")`).** Accepte des noms de colonnes sous forme de chaînes, `join`, `leftJoin`, `groupBy`, `having`, les agrégats et les lignes brutes `Rows`.
- **Data Mapper.** `db.find(Post, conn, alloc, id)`, `db.insert(Post, conn, post)` (`RETURNING` sous SQLite et PostgreSQL, `lastInsertRowId` sous MySQL), `db.update(Post, conn, post)` et `db.delete(Post, conn, id)`.
- **Durée de vie des données.** Tous les appels qui construisent des modèles allouent leurs tranches via `alloc`. Dans les gestionnaires, passez `ctx.allocator()`, réinitialisé automatiquement après chaque requête. Avec un allocateur généraliste, appelez `res.deinit(gpa)` ou `list.deinit(gpa)`.
- **Recherche plein texte sous PostgreSQL.** `Schema.addSearchColumn(table, column, .{ .config, .fields })` crée une colonne générée et stockée `tsvector`. Elle utilise un poids par champ (`A` à `D`, les valeurs nulles deviennent des chaînes vides) et un index GIN nommé `<table>_<column>_gin`. Déclarez les colonnes générées dans le modèle avec `pub const generated = .{"search_fr"};`. Le Data Mapper les renseigne à la lecture et les ignore lors de `insert` et `update`. `db.SearchConfig.fromLocale("fr-CA")` associe `fr-*` à `french`, `en-*` à `english` et les autres locales à `simple`.

  ```zig
  const config = db.SearchConfig.fromLocale("fr");
  var q = db.from(Article, alloc);
  defer q.deinit();
  try q.whereSearch(.search_fr, term, .{ .config = config, .mode = .websearch });
  try q.orderByRank(.search_fr, term, .{
      .config = config,
      .weights = .{ .a = 1.0, .b = 0.4, .c = 0.2, .d = 0.1 },
  });
  const hits = try q.all(conn, alloc);
  ```

  `whereSearch` lie la configuration et le terme aux paramètres de `websearch_to_tsquery($n, $m)`. `.mode` accepte aussi `.plain` (`plainto_tsquery`) et `.phrase` (`phraseto_tsquery`). `orderByRank` trie par `ts_rank` décroissant et utilise les poids de PostgreSQL si `.weights` est omis. Les termes doivent rester valides jusqu’à la libération de la requête compilée. SQLite et MySQL renvoient `error.Unsupported` lors de la compilation d’une clause de recherche ou d’un tri par pertinence. Pour gérer les accents au-delà des réglages de recherche textuelle de PostgreSQL, utilisez votre propre expression ou fonction.

## Chargement des relations par lots et diagnostic N+1

Accéder à un champ de structure ne déclenche aucune requête. Chargez les relations explicitement en une requête `IN (...)` qui déduplique les clés. Une liste vide ne lance aucune requête.

```zig
const posts = try q.all(conn, ctx.allocator());
const authors = try db.load(conn, ctx.allocator(), posts.items, .author); // 1 query
const tags = try db.load(conn, ctx.allocator(), posts.items, .tags);       // 1 query
for (posts.items) |post| {
    const author_name = if (authors.get(post)) |a| a.name else "Unknown";
    const post_tags = tags.get(post);
    _ = .{ author_name, post_tags };
}
```

En développement ou en test, encapsulez un `db.Conn` dans un `db.Tracker` pour signaler les requêtes N+1 au-delà d’un seuil, ou vérifiez le comportement avec `tracker.expectQueryCount(3)` et `tracker.expectNoRepeatedQueries(1)`. Le suivi n’ajoute aucun surcoût si vous ne l’utilisez pas en production.

## Isolation des tests avec Sandbox et fabriques déterministes

- `db.testing.Sandbox.begin(conn)` ouvre une transaction externe que `deinit()` annule systématiquement. Via `sandbox.conn()`, les appels à `begin()`, `commit()` et `rollback()` se traduisent en points de sauvegarde `SAVEPOINT` sous SQLite, PostgreSQL et MySQL.
- `db.Factory(Model, defaultsFn)` fournit des compteurs de séquence déterministes pour `make`, `create` et `createMany` et permet de remplacer certains champs.
- `bazig.testing.sweep(Case, .{})` fait échouer tour à tour chaque appel à la base de données d’une opération, puis vérifie les données après chaque échec. Voir [Faire échouer chaque appel à la base de données](../development.md#fail-every-database-call) (en anglais).

## Essayer examples/data

```sh
zig build data -- migrate:fresh --seed
zig build data
```

Définissez `DB_DRIVER=postgres` ou `DB_DRIVER=mysql` avec `DB_URL=...` pour lancer le même binaire avec PostgreSQL ou MySQL/MariaDB. Le guide [Performance de la couche de données](../engineering/data-performance.md) compare l’ORM et le SQL direct et mesure le coût des requêtes N+1.
