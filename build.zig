const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("build.zig.zon");

comptime {
    if (!std.mem.eql(u8, builtin.zig_version_string, manifest.minimum_zig_version))
        @compileError("Bazig requires Zig " ++ manifest.minimum_zig_version);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tls_backend = b.option(TlsBackend, "tls", "Optional Linux TLS library: none (default) or openssl") orelse .none;
    const brotli_backend = b.option(BrotliBackend, "brotli", "Optional Linux Brotli library: none (default) or system") orelse .none;
    const tls_lib_dir = b.option([]const u8, "tls-lib-dir", "Optional directory containing optional system libraries");
    const tls_openssl = tls_backend == .openssl and target.result.os.tag == .linux;
    const brotli_system = brotli_backend == .system and target.result.os.tag == .linux;
    const bazig = b.addModule("bazig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    options.addOption(bool, "tls_openssl", tls_openssl);
    options.addOption(bool, "brotli", brotli_system);
    bazig.addOptions("build_options", options);
    if (tls_openssl or brotli_system) {
        bazig.link_libc = true;
        if (tls_lib_dir) |dir| bazig.addLibraryPath(.{ .cwd_relative = dir });
    }
    if (tls_openssl) {
        bazig.linkSystemLibrary("ssl", .{ .preferred_link_mode = .dynamic });
        bazig.linkSystemLibrary("crypto", .{ .preferred_link_mode = .dynamic });
    }
    if (brotli_system) {
        bazig.linkSystemLibrary("brotlienc", .{ .preferred_link_mode = .dynamic });
    }

    const host_options = b.addOptions();
    host_options.addOption([]const u8, "version", manifest.version);
    host_options.addOption(bool, "tls_openssl", false);
    host_options.addOption(bool, "brotli", false);
    const host_bazig = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = b.graph.host });
    host_bazig.addOptions("build_options", host_options);
    const host_typescript = b.createModule(.{ .root_source_file = b.path("src/typescript/root.zig"), .target = b.graph.host });
    const host_openapi = b.createModule(.{
        .root_source_file = b.path("src/openapi/root.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "bazig", .module = host_bazig },
            .{ .name = "bazig_typescript", .module = host_typescript },
        },
    });

    const assets_module = b.addModule("bazig_assets", .{
        .root_source_file = b.path("src/assets/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    });

    const i18n = b.addModule("bazig_i18n", .{
        .root_source_file = b.path("src/i18n/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    });
    const typescript_module = b.addModule("bazig_typescript", .{
        .root_source_file = b.path("src/typescript/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const openapi_module = b.addModule("bazig_openapi", .{
        .root_source_file = b.path("src/openapi/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_typescript", .module = typescript_module },
        },
    });
    const inertia_module = b.addModule("bazig_inertia", .{
        .root_source_file = b.path("src/inertia/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    });
    const scalar_module = if (b.pkg_hash.len == 0) scalarModule(b, bazig, openapi_module) else null;
    const i18n_catalog = b.createModule(.{
        .root_source_file = b.path("src/i18n/catalog.zig"),
        .target = target,
        .optimize = optimize,
    });
    const feed = b.addModule("bazig_feed", .{
        .root_source_file = b.path("src/feed/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    });

    const view = b.addModule("bazig_view", .{
        .root_source_file = b.path("src/view/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    });
    const compiler = viewCompiler(b, b.path("src/view/main.zig"), view);
    const fixture: ?std.Build.LazyPath = if (b.option([]const u8, "view-fixture", "Override the page in test-view")) |path|
        .{ .cwd_relative = path }
    else
        null;
    const test_views = compiler.folder("tests/views");
    const view_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/view.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_view", .module = view },
        },
    }) });
    test_views.addTo(view_tests.root_module);
    if (fixture) |override| {
        view_tests.root_module.addImport("page", compiler.compile(override));
    }
    const compiler_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/view/compiler.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }) });
    const test_view = b.step("test-view", "Compile and render native template fixtures");
    test_view.dependOn(&b.addRunArtifact(view_tests).step);
    test_view.dependOn(&b.addRunArtifact(compiler_tests).step);

    const services = b.addModule("bazig_services", .{
        .root_source_file = b.path("src/services/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{},
    });
    bazig.addImport("bazig_services", services);
    i18n.addImport("bazig_services", services);
    const db = b.addModule("bazig_db", .{
        .root_source_file = b.path("src/db/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_services", .module = services } },
    });

    const postgres = b.addModule("bazig_postgres", .{
        .root_source_file = b.path("src/postgres/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = db }, .{ .name = "bazig", .module = bazig } },
    });
    const pg_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/postgres.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_postgres", .module = postgres } },
    }) });
    const run_pg = b.addRunArtifact(pg_tests);
    b.step("test-postgres", "Test the PostgreSQL driver (including live server when configured)").dependOn(&run_pg.step);

    const mysql = b.addModule("bazig_mysql", .{
        .root_source_file = b.path("src/mysql/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = db }, .{ .name = "bazig", .module = bazig } },
    });
    const mysql_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/mysql.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_mysql", .module = mysql } },
    }) });
    const run_mysql = b.addRunArtifact(mysql_tests);
    b.step("test-mysql", "Test the MySQL/MariaDB driver (including live server when configured)").dependOn(&run_mysql.step);

    const sqlite = b.addModule("bazig_sqlite", .{
        .root_source_file = b.path("src/sqlite/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db } },
    });
    linkSqlite(b, sqlite, target, b.option(SqliteSource, "sqlite", "SQLite library: bundled (default, pinned 3.55.0) or system") orelse .bundled);
    const db_core_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/db.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_sqlite", .module = sqlite } },
    }) });
    const run_db_core = b.addRunArtifact(db_core_tests);
    b.step("test-db", "Test the core database abstraction").dependOn(&run_db_core.step);
    const auth = b.addModule("bazig_auth", .{
        .root_source_file = b.path("src/auth/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db } },
    });
    const identity_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/identity.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_auth", .module = auth }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_sqlite", .module = sqlite }, .{ .name = "bazig_postgres", .module = postgres }, .{ .name = "bazig_mysql", .module = mysql } },
    }) });
    const run_identity = b.addRunArtifact(identity_tests);
    const test_auth = b.step("test-auth", "Exercise identity and the auth starter");
    test_auth.dependOn(&run_identity.step);
    const schema_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/schema.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
        },
    }) });
    const run_schema = b.addRunArtifact(schema_tests);
    b.step("test-schema", "Test the typed schema builder and multi-dialect migrations").dependOn(&run_schema.step);
    const query_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/query.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
        },
    }) });
    const run_query = b.addRunArtifact(query_tests);
    b.step("test-query", "Test the typed and ad-hoc SQL query builders").dependOn(&run_query.step);
    const mapper_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/mapper.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
        },
    }) });
    const run_mapper = b.addRunArtifact(mapper_tests);
    b.step("test-mapper", "Test the Data Mapper ORM across SQLite, PostgreSQL and MySQL").dependOn(&run_mapper.step);
    const relations_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/relations.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_sqlite", .module = sqlite } },
    }) });
    const run_relations = b.addRunArtifact(relations_tests);
    b.step("test-relations", "Test batched relation loading and N+1 diagnostics").dependOn(&run_relations.step);
    const factory_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/factory.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
        },
    }) });
    const run_factory = b.addRunArtifact(factory_tests);
    // Zig's cache does not see BAZIG_TEST_*_URL and would reuse a pass from another server.
    for ([_]*std.Build.Step.Run{ run_pg, run_mysql, run_identity, run_schema, run_query, run_mapper, run_factory }) |run| run.has_side_effects = true;
    b.step("test-factory", "Test database sandbox isolation and deterministic factories").dependOn(&run_factory.step);
    const db_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sqlite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_sqlite", .module = sqlite } },
    }) });
    const run_db = b.addRunArtifact(db_tests);
    b.step("test-sqlite", "Test the optional SQLite module").dependOn(&run_db.step);

    const services_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/services.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
        },
    }) });
    const run_services = b.addRunArtifact(services_tests);
    const tls_client_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/tls_client.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const tls_chain_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/tls_client.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig_services", .module = services }},
    }) });
    const test_services = b.step("test-services", "Test services");
    test_services.dependOn(&run_services.step);
    test_services.dependOn(&b.addRunArtifact(tls_client_tests).step);
    test_services.dependOn(&b.addRunArtifact(tls_chain_tests).step);

    const storage = b.addModule("bazig_storage", .{
        .root_source_file = b.path("src/storage/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
        },
    });
    const storage_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/storage.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_storage", .module = storage },
        },
    }) });
    const run_storage = b.addRunArtifact(storage_tests);
    run_storage.has_side_effects = b.option(bool, "live-minio", "Run storage tests against a disposable MinIO server") orelse false;
    b.step("test-storage", "Test storage").dependOn(&run_storage.step);

    const cache = b.addModule("bazig_cache", .{
        .root_source_file = b.path("src/cache/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_services", .module = services },
        },
    });
    const cache_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/cache.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_cache", .module = cache },
        },
    }) });
    const run_cache = b.addRunArtifact(cache_tests);
    run_cache.has_side_effects = b.option(bool, "live-cache", "Run SQL lease tests on configured databases") orelse false;
    b.step("test-cache", "Test cache").dependOn(&run_cache.step);

    const redis = b.addModule("bazig_redis", .{
        .root_source_file = b.path("src/redis/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_cache", .module = cache },
        },
    });
    const redis_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/redis.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_cache", .module = cache },
            .{ .name = "bazig_redis", .module = redis },
        },
    }) });
    const run_redis = b.addRunArtifact(redis_tests);
    run_redis.has_side_effects = b.option(bool, "live-redis", "Run Redis tests against a disposable server") orelse false;
    b.step("test-redis", "Test redis").dependOn(&run_redis.step);

    const queue = b.addModule("bazig_queue", .{
        .root_source_file = b.path("src/queue/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_services", .module = services },
        },
    });
    const queue_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/queue.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_storage", .module = storage },
        },
    }) });
    const run_queue = b.addRunArtifact(queue_tests);
    run_queue.has_side_effects = b.option(bool, "live-queue", "Run queue tests on configured databases") orelse false;
    b.step("test-queue", "Test queue").dependOn(&run_queue.step);

    const recovery = b.addExecutable(.{
        .name = "worker-recovery",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/worker_recovery.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig_db", .module = db },
                .{ .name = "bazig_sqlite", .module = sqlite },
                .{ .name = "bazig_services", .module = services },
                .{ .name = "bazig_queue", .module = queue },
            },
        }),
    });
    const crash_test = b.addSystemCommand(&.{if (builtin.os.tag == .windows) "python" else "python3"});
    crash_test.addFileArg(b.path("tests/worker_recovery.py"));
    crash_test.addArtifactArg(recovery);
    b.step("test-worker-recovery", "Interrupt and resume a durable chain").dependOn(&crash_test.step);

    const events = b.addModule("bazig_events", .{
        .root_source_file = b.path("src/events/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
        },
    });
    const events_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/events.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_events", .module = events },
        },
    }) });
    const run_events = b.addRunArtifact(events_tests);
    run_events.has_side_effects = b.option(bool, "live-events", "Run events tests on configured databases") orelse false;
    b.step("test-events", "Test events").dependOn(&run_events.step);

    const mail = b.addModule("bazig_mail", .{
        .root_source_file = b.path("src/mail/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_services", .module = services },
        },
    });
    view_tests.root_module.addImport("bazig_mail", mail);
    const mail_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/mail.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_mail", .module = mail },
        },
    }) });
    const run_mail = b.addRunArtifact(mail_tests);
    run_mail.has_side_effects = b.option(bool, "live-mail", "Run mail tests against disposable Mailpit servers") orelse false;
    b.step("test-mail", "Test mail").dependOn(&run_mail.step);

    const notifications = b.addModule("bazig_notifications", .{
        .root_source_file = b.path("src/notifications/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_i18n", .module = i18n },
            .{ .name = "bazig_auth", .module = auth },
        },
    });
    const notifications_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/notifications.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_auth", .module = auth },
            .{ .name = "bazig_notifications", .module = notifications },
        },
    }) });
    const run_notifications = b.addRunArtifact(notifications_tests);
    run_notifications.has_side_effects = b.option(bool, "live-notifications", "Run notification tests on configured databases") orelse false;
    b.step("test-notifications", "Test notifications").dependOn(&run_notifications.step);

    const scheduler = b.addModule("bazig_scheduler", .{
        .root_source_file = b.path("src/scheduler/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
        },
    });
    const scheduler_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/scheduler.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_scheduler", .module = scheduler },
        },
    }) });
    const scheduler_unit = b.addTest(.{ .root_module = scheduler });
    const run_scheduler = b.addRunArtifact(scheduler_tests);
    run_scheduler.has_side_effects = b.option(bool, "live-scheduler", "Run scheduler tests on configured databases") orelse false;
    const test_scheduler = b.step("test-scheduler", "Test scheduler");
    test_scheduler.dependOn(&run_scheduler.step);
    test_scheduler.dependOn(&b.addRunArtifact(scheduler_unit).step);
    const make_unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("cli/make.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const make_templates = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("cli/make_templates.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_events", .module = events },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_notifications", .module = notifications },
            .{ .name = "bazig_scheduler", .module = scheduler },
        },
    }) });
    const test_make = b.step("test-make", "Test the make generators and their templates");
    test_make.dependOn(&b.addRunArtifact(make_unit).step);
    test_make.dependOn(&b.addRunArtifact(make_templates).step);
    const test_deploy = b.step("test-deploy", "Test deploy:check");
    test_deploy.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("cli/deploy_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db } },
    }) })).step);
    const imports: []const std.Build.Module.Import = &.{.{ .name = "bazig", .module = bazig }};
    const cli = b.addExecutable(.{
        .name = "bazig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    cli.root_module.addImport("i18n_catalog", i18n_catalog);
    cli.root_module.addImport("bazig_db", db);
    cli.root_module.addImport("bazig_assets", assets_module);
    inline for (.{ "en", "fr" }) |locale| {
        cli.root_module.addAnonymousImport(locale ++ "_auth", .{ .root_source_file = b.path("src/i18n/lang/" ++ locale ++ "/auth.json") });
    }
    b.installArtifact(cli);
    b.step("install-cli", "Install only the Bazig CLI").dependOn(&b.addInstallArtifact(cli, .{}).step);

    const example = b.addExecutable(.{
        .name = "hello-bazig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/hello-world/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.installArtifact(example);
    b.step("run", "Run the minimal example").dependOn(&b.addRunArtifact(example).step);

    const api = b.addExecutable(.{
        .name = "bazig-api",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/api/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    api.root_module.addImport("bazig_openapi", openapi_module);
    if (scalar_module) |module| api.root_module.addImport("bazig_scalar", module);
    b.installArtifact(api);
    b.step("serve", "Serve the example API until Enter or EOF").dependOn(&b.addRunArtifact(api).step);

    const chat = b.addExecutable(.{
        .name = "bazig-chat",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/chat/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.installArtifact(chat);
    b.step("chat", "Serve the WebSocket chat example until Enter or EOF").dependOn(&b.addRunArtifact(chat).step);

    // Its sources are compiled and tested here exactly as `bazig new --web` copies them.
    const web_database = b.createModule(.{
        .root_source_file = b.path("cli/templates/web/database/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig_sqlite", .module = sqlite }},
    });
    const web_module = b.createModule(.{
        .root_source_file = b.path("cli/templates/web/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "database", .module = web_database },
        },
    });
    const langs = langCompiler(b, b.path("src/i18n/main.zig"), i18n);
    web_module.addImport("bazig_view", view);
    web_module.addImport("bazig_i18n", i18n);
    web_module.addImport("lang", langs.compile(b.path("cli/templates/web/resources/lang"), "en"));
    inline for (.{ "layout", "login", "notes" }) |page| {
        web_module.addImport(page, compiler.compile(b.path("cli/templates/web/resources/views/" ++ page ++ ".bz.html")));
    }
    const web = b.addExecutable(.{ .name = "bazig-web", .root_module = web_module });
    b.installArtifact(web);
    const web_run = b.addRunArtifact(web);
    web_run.step.dependOn(b.getInstallStep());
    web_run.setEnvironmentVariable("DB_DATABASE", "zig-out/web-example.sqlite");
    web_run.addPassthruArgs();
    b.step("web", "Serve the web example, or pass a command such as -- migrate:fresh --seed").dependOn(&web_run.step);
    const web_tests = b.addTest(.{ .root_module = web_module });

    const auth_driver = b.createModule(.{
        .root_source_file = b.path("cli/templates/db/sqlite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_sqlite", .module = sqlite } },
    });
    const auth_database = b.createModule(.{
        .root_source_file = b.path("cli/templates/auth/database/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_auth", .module = auth }, .{ .name = "driver", .module = auth_driver } },
    });
    const starter = b.createModule(.{
        .root_source_file = b.path("cli/templates/auth/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "bazig", .module = bazig }, .{ .name = "bazig_sqlite", .module = sqlite }, .{ .name = "bazig_db", .module = db }, .{ .name = "bazig_auth", .module = auth }, .{ .name = "database", .module = auth_database }, .{ .name = "bazig_mail", .module = mail }, .{ .name = "bazig_queue", .module = queue }, .{ .name = "bazig_services", .module = services }, .{ .name = "bazig_notifications", .module = notifications } },
    });
    const auth_lang = b.addWriteFiles();
    inline for (.{ "en", "fr" }) |locale| {
        _ = auth_lang.addCopyFile(b.path("src/i18n/lang/" ++ locale ++ "/auth.json"), locale ++ "/auth.json");
        _ = auth_lang.addCopyFile(b.path("cli/templates/auth/resources/lang/" ++ locale ++ "/identity.json"), locale ++ "/identity.json");
    }
    starter.addImport("bazig_view", view);
    starter.addImport("bazig_i18n", i18n);
    starter.addImport("lang", langs.compile(auth_lang.getDirectory(), "en"));
    inline for (.{ "layout", "form", "problem", "issued", "account" }) |page| {
        starter.addImport("auth_" ++ page, compiler.compile(b.path("cli/templates/auth/resources/views/" ++ page ++ ".bz.html")));
    }
    const auth_exe = b.addExecutable(.{ .name = "bazig-auth", .root_module = starter });
    b.installArtifact(auth_exe);
    const auth_run = b.addRunArtifact(auth_exe);
    auth_run.step.dependOn(b.getInstallStep());
    auth_run.setEnvironmentVariable("DB_DATABASE", "zig-out/auth.sqlite");
    auth_run.setEnvironmentVariable("APP_ENV", "development");
    auth_run.setEnvironmentVariable("SESSION_SECURE_COOKIE", "false");
    auth_run.addPassthruArgs();
    b.step("auth", "Run the development identity starter or pass -- migrate").dependOn(&auth_run.step);
    const starter_tests = b.addTest(.{ .root_module = starter });
    test_auth.dependOn(&b.addRunArtifact(starter_tests).step);

    const journal_summary = compiler.compile(b.path("examples/journal/resources/views/summary.bz.html"));
    const journal_hit = compiler.compile(b.path("examples/journal/resources/views/hit.bz.html"));
    const journal_home = compiler.compile(b.path("examples/journal/resources/views/home.bz.html"));
    journal_home.addImport("summary", journal_summary);
    const journal_category = compiler.compile(b.path("examples/journal/resources/views/category.bz.html"));
    journal_category.addImport("summary", journal_summary);
    const journal_search = compiler.compile(b.path("examples/journal/resources/views/search.bz.html"));
    journal_search.addImport("hit", journal_hit);
    const journal_module = b.createModule(.{
        .root_source_file = b.path("examples/journal/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_assets", .module = assets_module },
            .{ .name = "bazig_i18n", .module = i18n },
            .{ .name = "bazig_view", .module = view },
            .{ .name = "lang", .module = langs.compile(b.path("examples/journal/resources/lang"), "en") },
            .{ .name = "journal_layout", .module = compiler.compile(b.path("examples/journal/resources/views/layout.bz.html")) },
            .{ .name = "journal_not_found", .module = compiler.compile(b.path("examples/journal/resources/views/not_found.bz.html")) },
            .{ .name = "journal_home", .module = journal_home },
            .{ .name = "journal_summary", .module = journal_summary },
            .{ .name = "journal_article", .module = compiler.compile(b.path("examples/journal/resources/views/article.bz.html")) },
            .{ .name = "journal_category", .module = journal_category },
            .{ .name = "journal_search", .module = journal_search },
            .{ .name = "journal_hit", .module = journal_hit },
            .{ .name = "journal_login", .module = compiler.compile(b.path("examples/journal/resources/views/login.bz.html")) },
            .{ .name = "journal_admin_index", .module = compiler.compile(b.path("examples/journal/resources/views/admin_index.bz.html")) },
            .{ .name = "journal_admin_form", .module = compiler.compile(b.path("examples/journal/resources/views/admin_form.bz.html")) },
            .{ .name = "journal_admin_categories", .module = compiler.compile(b.path("examples/journal/resources/views/admin_categories.bz.html")) },
            .{ .name = "journal_admin_media", .module = compiler.compile(b.path("examples/journal/resources/views/admin_media.bz.html")) },
        },
    });
    const journal = b.addExecutable(.{ .name = "bazig-journal", .root_module = journal_module });
    b.installArtifact(journal);
    const journal_run = b.addRunArtifact(journal);
    journal_run.step.dependOn(b.getInstallStep());
    journal_run.setEnvironmentVariable("DB_DATABASE", "zig-out/journal.sqlite");
    journal_run.setEnvironmentVariable("MEDIA_DIR", "zig-out/journal-media");
    journal_run.setEnvironmentVariable("JOURNAL_ASSETS_DIR", "examples/journal/public/build");
    journal_run.addPassthruArgs();
    b.step("journal", "Serve Journal, or pass a command such as -- migrate:fresh --seed").dependOn(&journal_run.step);
    const journal_tests = b.addTest(.{ .root_module = journal_module });
    b.step("test-journal", "Test the Journal example").dependOn(&b.addRunArtifact(journal_tests).step);

    const data_module = b.createModule(.{
        .root_source_file = b.path("examples/data/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_mysql", .module = mysql },
        },
    });
    const data_exe = b.addExecutable(.{ .name = "bazig-data", .root_module = data_module });
    b.installArtifact(data_exe);
    const data_run = b.addRunArtifact(data_exe);
    data_run.step.dependOn(b.getInstallStep());
    data_run.setEnvironmentVariable("DB_DATABASE", "zig-out/data.sqlite");
    data_run.addPassthruArgs();
    b.step("data", "Serve the multi-driver data example, or pass a command such as -- migrate:fresh --seed").dependOn(&data_run.step);
    const data_tests = b.addTest(.{ .root_module = data_module });

    const services_example = b.createModule(.{
        .root_source_file = b.path("examples/services/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_postgres", .module = postgres },
            .{ .name = "bazig_storage", .module = storage },
            .{ .name = "bazig_cache", .module = cache },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_events", .module = events },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_notifications", .module = notifications },
            .{ .name = "bazig_scheduler", .module = scheduler },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_redis", .module = redis },
        },
    });
    const services_exe = b.addExecutable(.{ .name = "bazig-services", .root_module = services_example });
    b.installArtifact(services_exe);
    const services_run = b.addRunArtifact(services_exe);
    services_run.step.dependOn(b.getInstallStep());
    services_run.setEnvironmentVariable("DB_DATABASE", "zig-out/services.sqlite");
    services_run.setEnvironmentVariable("STORAGE_DIR", "zig-out/services-assets");
    services_run.setEnvironmentVariable("UPLOAD_TMP", "zig-out/services-uploads");
    services_run.addPassthruArgs();
    b.step("services", "Serve the services example, or pass a command such as -- migrate").dependOn(&services_run.step);
    const services_example_tests = b.addTest(.{ .root_module = services_example });
    const services_contracts_host = b.createModule(.{
        .root_source_file = b.path("examples/services/contracts.zig"),
        .imports = &.{.{ .name = "bazig", .module = host_bazig }},
    });
    const services_openapi_tool = b.addExecutable(.{ .name = "bazig-services-openapi", .root_module = b.createModule(.{
        .root_source_file = b.path("src/openapi/main.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "contracts", .module = services_contracts_host },
            .{ .name = "bazig_openapi", .module = host_openapi },
        },
    }) });
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "services-openapi", "Write examples/services/openapi.json", &.{ "openapi", "write", "examples/services/openapi.json" } },
        .{ "services-openapi-check", "Fail if examples/services/openapi.json is stale", &.{ "openapi", "check", "examples/services/openapi.json" } },
        .{ "services-client", "Write examples/services/client.ts", &.{ "client", "write", "examples/services/client.ts" } },
        .{ "services-client-check", "Fail if examples/services/client.ts is stale", &.{ "client", "check", "examples/services/client.ts" } },
    }) |entry| {
        const run = b.addRunArtifact(services_openapi_tool);
        run.setCwd(b.path("."));
        run.addArgs(entry[2]);
        run.has_side_effects = true;
        b.step(entry[0], entry[1]).dependOn(&run.step);
    }
    const test_services_example = b.step("test-services-example", "Test the services example");
    test_services_example.dependOn(&b.addRunArtifact(services_example_tests).step);
    const services_snapshot_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/services/openapi_tests.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "contracts", .module = services_contracts_host },
            .{ .name = "bazig_openapi", .module = host_openapi },
        },
    }) });
    test_services_example.dependOn(&b.addRunArtifact(services_snapshot_tests).step);

    const fullstack_contracts_host = b.createModule(.{
        .root_source_file = b.path("examples/fullstack/src/contracts.zig"),
        .imports = &.{.{ .name = "bazig", .module = host_bazig }},
    });
    const fullstack_openapi_tool = b.addExecutable(.{ .name = "bazig-fullstack-openapi", .root_module = b.createModule(.{
        .root_source_file = b.path("src/openapi/main.zig"),
        .target = b.graph.host,
        .imports = &.{
            .{ .name = "contracts", .module = fullstack_contracts_host },
            .{ .name = "bazig_openapi", .module = host_openapi },
        },
    }) });
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "fullstack-openapi", "Write examples/fullstack/openapi.json", &.{ "openapi", "write", "examples/fullstack/openapi.json" } },
        .{ "fullstack-openapi-check", "Fail if examples/fullstack/openapi.json is stale", &.{ "openapi", "check", "examples/fullstack/openapi.json" } },
        .{ "fullstack-client", "Write examples/fullstack/resources/js/generated/api.ts", &.{ "client", "write", "examples/fullstack/resources/js/generated/api.ts" } },
        .{ "fullstack-client-check", "Fail if examples/fullstack/resources/js/generated/api.ts is stale", &.{ "client", "check", "examples/fullstack/resources/js/generated/api.ts" } },
    }) |entry| {
        const run = b.addRunArtifact(fullstack_openapi_tool);
        run.setCwd(b.path("."));
        run.addArgs(entry[2]);
        run.has_side_effects = true;
        b.step(entry[0], entry[1]).dependOn(&run.step);
    }
    const fullstack_pages_host = b.createModule(.{ .root_source_file = b.path("examples/fullstack/src/pages.zig") });
    const fullstack_pages_ts = (TypeScriptGenerator{ .b = b, .main = b.path("src/typescript/main.zig"), .root = b.path("src/typescript/root.zig") }).generate(fullstack_pages_host);
    const fullstack_lang_ts = langs.typescript(b.path("examples/fullstack/resources/lang"), "en", &.{"common"});
    const update_fullstack_types = b.addUpdateSourceFiles();
    update_fullstack_types.addCopyFileToSource(fullstack_pages_ts, "examples/fullstack/resources/js/generated/pages.ts");
    update_fullstack_types.addCopyFileToSource(fullstack_lang_ts, "examples/fullstack/resources/js/generated/lang.ts");
    b.step("fullstack-types", "Regenerate examples/fullstack generated page and catalog types").dependOn(&update_fullstack_types.step);
    const fullstack_module = b.createModule(.{
        .root_source_file = b.path("examples/fullstack/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_auth", .module = auth },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_notifications", .module = notifications },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_assets", .module = assets_module },
            .{ .name = "bazig_i18n", .module = i18n },
            .{ .name = "bazig_inertia", .module = inertia_module },
            .{ .name = "lang", .module = langs.compile(b.path("examples/fullstack/resources/lang"), "en") },
        },
    });
    const fullstack_exe = b.addExecutable(.{ .name = "bazig-fullstack", .root_module = fullstack_module });
    b.installArtifact(fullstack_exe);
    const fullstack_run = b.addRunArtifact(fullstack_exe);
    fullstack_run.step.dependOn(b.getInstallStep());
    fullstack_run.setCwd(b.path("examples/fullstack"));
    fullstack_run.setEnvironmentVariable("DB_DATABASE", "zig-out/fullstack.sqlite");
    fullstack_run.setEnvironmentVariable("APP_ENV", "development");
    fullstack_run.setEnvironmentVariable("SESSION_SECURE_COOKIE", "false");
    fullstack_run.addPassthruArgs();
    b.step("fullstack", "Serve the full-stack example, or pass a command such as -- migrate:fresh --seed").dependOn(&fullstack_run.step);
    const fullstack_tests = b.addTest(.{ .root_module = fullstack_module });
    const test_fullstack = b.step("test-fullstack", "Test the full-stack example");
    test_fullstack.dependOn(&b.addRunArtifact(fullstack_tests).step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/package.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    const test_step = b.step("test", "Run package tests");
    test_step.dependOn(test_deploy);
    test_step.dependOn(test_view);
    const test_http = b.step("test-http", "Run core package and HTTP tests");
    test_http.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(test_http);
    test_step.dependOn(&run_db_core.step);
    test_step.dependOn(test_services);
    test_step.dependOn(&run_storage.step);
    test_step.dependOn(&run_cache.step);
    test_step.dependOn(&run_redis.step);
    test_step.dependOn(&run_queue.step);
    test_step.dependOn(&run_events.step);
    test_step.dependOn(&run_mail.step);
    test_step.dependOn(&run_notifications.step);
    test_step.dependOn(test_scheduler);
    test_step.dependOn(test_make);
    test_step.dependOn(&run_pg.step);
    test_step.dependOn(test_auth);
    test_step.dependOn(&run_mysql.step);
    test_step.dependOn(&run_schema.step);
    test_step.dependOn(&run_query.step);
    test_step.dependOn(&run_mapper.step);
    test_step.dependOn(&run_relations.step);
    test_step.dependOn(&run_factory.step);
    test_step.dependOn(&run_db.step);
    test_step.dependOn(&b.addRunArtifact(web_tests).step);
    test_step.dependOn(&b.addRunArtifact(journal_tests).step);
    test_step.dependOn(&b.addRunArtifact(data_tests).step);
    test_step.dependOn(&b.addRunArtifact(services_example_tests).step);
    test_step.dependOn(&b.addRunArtifact(services_snapshot_tests).step);
    test_step.dependOn(&b.addRunArtifact(fullstack_tests).step);
    const smoke = b.addRunArtifact(example);
    smoke.expectExitCode(0);
    smoke.expectStdOutEqual("{\"framework\":\"Bazig\",\"version\":\"" ++ manifest.version ++ "\"}\n");
    test_step.dependOn(&smoke.step);

    const bench = b.addExecutable(.{
        .name = "bazig-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.step("bench", "Measure the standard library JSON baseline").dependOn(&b.addRunArtifact(bench).step);

    const bench_http = b.addExecutable(.{
        .name = "bazig-bench-http",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/http.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.step("bench-http", "Measure in-process HTTP handling without sockets").dependOn(&b.addRunArtifact(bench_http).step);

    const arena = b.addExecutable(.{
        .name = "bazig-bench-arena",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/arena.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    b.step("bench-arena", "Install the HTTP Arena baseline example").dependOn(&b.addInstallArtifact(arena, .{}).step);

    const bench_data = b.addExecutable(.{
        .name = "bazig-bench-data",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/data.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig", .module = bazig },
                .{ .name = "bazig_db", .module = db },
                .{ .name = "bazig_sqlite", .module = sqlite },
                .{ .name = "bazig_postgres", .module = postgres },
                .{ .name = "bazig_mysql", .module = mysql },
            },
        }),
    });
    const bench_services = b.addExecutable(.{ .name = "bazig-bench-services", .root_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/services.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_storage", .module = storage },
            .{ .name = "bazig_cache", .module = cache },
            .{ .name = "bazig_queue", .module = queue },
            .{ .name = "bazig_events", .module = events },
            .{ .name = "bazig_mail", .module = mail },
            .{ .name = "bazig_scheduler", .module = scheduler },
            .{ .name = "bazig_services", .module = services },
        },
    }) });
    b.step("bench-services", "Measure services against lower-level baselines and HTTP under worker load").dependOn(&b.addRunArtifact(bench_services).step);
    const bench_redis = b.addExecutable(.{ .name = "bazig-bench-redis", .root_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/redis.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig_redis", .module = redis }},
    }) });
    b.step("bench-redis", "Measure the Redis store against raw RESP (needs tests/redis.py --bench)").dependOn(&b.addRunArtifact(bench_redis).step);
    const bench_sse = b.addExecutable(.{ .name = "bazig-bench-sse", .root_module = b.createModule(.{
        .root_source_file = b.path("benchmarks/sse.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    }) });
    b.installArtifact(bench_sse);
    b.step("bench-data", "Measure Data Mapper + batched relations vs raw SQL and N+1").dependOn(&b.addRunArtifact(bench_data).step);

    const check = b.step("check", "Compile all targets without running them");
    const test_assets = b.step("test-assets", "Build, resolve and serve native assets");
    test_step.dependOn(test_assets);
    for ([_][]const u8{ "tests/assets.zig", "tests/assets_manifest.zig", "tests/assets_files.zig", "tests/assets_http.zig", "tests/assets_vite.zig", "tests/assets_reload.zig" }) |path| {
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig_assets", .module = assets_module },
                .{ .name = "bazig", .module = bazig },
            },
        }) });
        test_assets.dependOn(&b.addRunArtifact(suite).step);
        check.dependOn(&suite.step);
    }
    const test_metrics = b.step("test-metrics", "Serve Prometheus text metrics");
    test_step.dependOn(test_metrics);
    const metrics_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/metrics.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_db", .module = db },
            .{ .name = "bazig_sqlite", .module = sqlite },
            .{ .name = "bazig_services", .module = services },
            .{ .name = "bazig_queue", .module = queue },
        },
    }) });
    test_metrics.dependOn(&b.addRunArtifact(metrics_tests).step);
    check.dependOn(&metrics_tests.step);
    const test_keys = b.step("test-keys", "Sign and verify values, cookies and URLs across key rotation");
    test_step.dependOn(test_keys);
    const keys_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/keys.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig", .module = bazig }},
    }) });
    test_keys.dependOn(&b.addRunArtifact(keys_tests).step);
    check.dependOn(&keys_tests.step);
    const test_feed = b.step("test-feed", "Test Atom feeds");
    test_step.dependOn(test_feed);
    const feed_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/feed.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_feed", .module = feed },
        },
    }) });
    test_feed.dependOn(&b.addRunArtifact(feed_tests).step);
    check.dependOn(&feed_tests.step);
    const fuzz_step = b.step("fuzz", "Fuzz every parser once; -Dfuzz-seconds=N mutates random inputs for N seconds each");
    test_step.dependOn(fuzz_step);
    const fuzz_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_feed", .module = feed },
        },
    }) });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    if (b.option(u32, "fuzz-seconds", "Seconds each fuzz target mutates random inputs (zig build fuzz)")) |seconds| {
        run_fuzz.setEnvironmentVariable("BAZIG_FUZZ_SECONDS", b.fmt("{d}", .{seconds}));
    }
    fuzz_step.dependOn(&run_fuzz.step);
    check.dependOn(&fuzz_tests.step);
    const test_contract = b.step("test-contract", "Decode and check typed route contracts");
    test_step.dependOn(test_contract);
    const contract_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/contract.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    test_contract.dependOn(&b.addRunArtifact(contract_tests).step);
    check.dependOn(&contract_tests.step);
    const test_typescript = b.step("test-typescript", "Map Zig declarations to TypeScript");
    test_step.dependOn(test_typescript);
    const typescript_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/typescript.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bazig_typescript", .module = typescript_module }},
    }) });
    test_typescript.dependOn(&b.addRunArtifact(typescript_tests).step);
    check.dependOn(&typescript_tests.step);
    const test_openapi = b.step("test-openapi", "Export OpenAPI 3.1 from typed route contracts");
    test_step.dependOn(test_openapi);
    const openapi_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/openapi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_openapi", .module = openapi_module },
        },
    }) });
    test_openapi.dependOn(&b.addRunArtifact(openapi_tests).step);
    check.dependOn(&openapi_tests.step);
    if (scalar_module) |module| {
        const scalar_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tests/openapi_scalar.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig", .module = bazig },
                .{ .name = "bazig_scalar", .module = module },
            },
        }) });
        test_openapi.dependOn(&b.addRunArtifact(scalar_tests).step);
        check.dependOn(&scalar_tests.step);
    }
    const test_i18n = b.step("test-i18n", "Compile catalogs and localize messages, formats and views");
    test_step.dependOn(test_i18n);
    const i18n_page = compiler.compile(b.path("tests/views/i18n.bz.html"));
    const lang_fixture = langs.compile(b.path("tests/lang"), "en");
    const lang_shipped = langs.compile(b.path("src/i18n/lang"), "en");
    notifications_tests.root_module.addImport("shipped", lang_shipped);
    notifications_tests.root_module.addImport("bazig_i18n", i18n);
    for ([_][]const u8{ "tests/i18n.zig", "tests/i18n_http.zig", "tests/i18n_catalog.zig" }) |path| {
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig_i18n", .module = i18n },
                .{ .name = "bazig", .module = bazig },
                .{ .name = "catalog", .module = i18n_catalog },
                .{ .name = "lang", .module = lang_fixture },
                .{ .name = "shipped", .module = lang_shipped },
                .{ .name = "page", .module = i18n_page },
            },
        }) });
        test_i18n.dependOn(&b.addRunArtifact(suite).step);
        check.dependOn(&suite.step);
    }
    check.dependOn(&view_tests.step);
    check.dependOn(&compiler_tests.step);
    for ([_][]const u8{ "tests/view_values.zig", "tests/view_http.zig" }) |path| {
        const suite = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bazig_view", .module = view },
                .{ .name = "bazig", .module = bazig },
            },
        }) });
        test_view.dependOn(&b.addRunArtifact(suite).step);
        check.dependOn(&suite.step);
    }
    const vue_spa_lang = langs.compile(b.path("cli/templates/vue_spa/resources/lang"), "en");
    const vue_spa_module = b.createModule(.{
        .root_source_file = b.path("cli/templates/vue_spa/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_assets", .module = assets_module },
            .{ .name = "bazig_i18n", .module = i18n },
            .{ .name = "lang", .module = vue_spa_lang },
        },
    });
    const vue_spa_exe = b.addExecutable(.{ .name = "bazig-vue-spa", .root_module = vue_spa_module });
    const vue_spa_tests = b.addTest(.{ .root_module = vue_spa_module });
    const cli_new_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("cli/new.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_inertia = b.step("test-inertia", "Test the optional Inertia server adapter");
    test_step.dependOn(test_inertia);
    const inertia_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/inertia.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_inertia", .module = inertia_module },
        },
    }) });
    test_inertia.dependOn(&b.addRunArtifact(inertia_tests).step);
    check.dependOn(&inertia_tests.step);
    const vue_inertia_lang = langs.compile(b.path("cli/templates/vue/resources/lang"), "en");
    const vue_inertia_module = b.createModule(.{
        .root_source_file = b.path("cli/templates/vue/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "bazig", .module = bazig },
            .{ .name = "bazig_assets", .module = assets_module },
            .{ .name = "bazig_i18n", .module = i18n },
            .{ .name = "bazig_inertia", .module = inertia_module },
            .{ .name = "lang", .module = vue_inertia_lang },
        },
    });
    const vue_inertia_exe = b.addExecutable(.{ .name = "bazig-vue", .root_module = vue_inertia_module });
    const vue_inertia_tests = b.addTest(.{ .root_module = vue_inertia_module });
    test_inertia.dependOn(&b.addRunArtifact(vue_inertia_tests).step);
    check.dependOn(&vue_inertia_exe.step);
    check.dependOn(&vue_inertia_tests.step);
    const test_vue_spa = b.step("test-vue-spa", "Test the Vue SPA starter backend and CLI flags");
    test_vue_spa.dependOn(&b.addRunArtifact(vue_spa_tests).step);
    test_vue_spa.dependOn(&b.addRunArtifact(cli_new_tests).step);
    test_step.dependOn(test_vue_spa);
    check.dependOn(&vue_spa_exe.step);
    check.dependOn(&vue_spa_tests.step);
    check.dependOn(&cli_new_tests.step);
    check.dependOn(&example.step);
    check.dependOn(&api.step);
    check.dependOn(&cli.step);
    check.dependOn(&tests.step);
    check.dependOn(&db_core_tests.step);
    check.dependOn(&services_tests.step);
    check.dependOn(&storage_tests.step);
    check.dependOn(&cache_tests.step);
    check.dependOn(&redis_tests.step);
    check.dependOn(&queue_tests.step);
    check.dependOn(&events_tests.step);
    check.dependOn(&mail_tests.step);
    check.dependOn(&notifications_tests.step);
    check.dependOn(&scheduler_tests.step);
    check.dependOn(&pg_tests.step);
    check.dependOn(&identity_tests.step);
    check.dependOn(&mysql_tests.step);
    check.dependOn(&schema_tests.step);
    check.dependOn(&query_tests.step);
    check.dependOn(&mapper_tests.step);
    check.dependOn(&relations_tests.step);
    check.dependOn(&factory_tests.step);
    check.dependOn(&db_tests.step);
    check.dependOn(&auth_exe.step);
    check.dependOn(&starter_tests.step);
    check.dependOn(&web.step);
    check.dependOn(&web_tests.step);
    check.dependOn(&journal.step);
    check.dependOn(&journal_tests.step);
    check.dependOn(&services_snapshot_tests.step);
    check.dependOn(&fullstack_exe.step);
    check.dependOn(&fullstack_tests.step);
    check.dependOn(&data_exe.step);
    check.dependOn(&data_tests.step);
    check.dependOn(&bench.step);
    check.dependOn(&bench_http.step);
    check.dependOn(&arena.step);
    check.dependOn(&bench_data.step);
}

pub fn views(b: *std.Build, dep: *std.Build.Dependency) ViewCompiler {
    return viewCompiler(b, dep.path("src/view/main.zig"), dep.module("bazig_view"));
}

pub fn assets(b: *std.Build, dep: *std.Build.Dependency) AssetBundler {
    return .{ .b = b, .assets_mod = dep.module("bazig_assets") };
}

pub const AssetFolderOptions = struct {
    fingerprint: bool = true,
    exclude: []const []const u8 = &.{},
    unfingerprinted: []const []const u8 = &.{},
};

pub const AssetBundler = struct {
    b: *std.Build,
    assets_mod: *std.Build.Module,

    /// Recursively embed static files under `dir_path` (relative to the build root, including
    /// folders outside `src/`) into a Zig module exporting `pub const inputs: []const bazig_assets.Input`.
    pub fn folder(self: AssetBundler, dir_path: []const u8, options: AssetFolderOptions) *std.Build.Module {
        const b = self.b;
        const gpa = b.allocator;
        const io = b.graph.io;
        var root_dir = b.root.openDir(io, dir_path, .{ .iterate = true }) catch |err|
            std.debug.panic("cannot open assets folder '{s}': {t}", .{ dir_path, err });
        defer root_dir.close(io);

        const Discovered = struct { name: []const u8, full: []const u8 };
        var found: std.ArrayList(Discovered) = .empty;
        collectAssets(b, root_dir, dir_path, "", options.exclude, &found);
        std.mem.sort(Discovered, found.items, {}, struct {
            fn less(_: void, lhs: Discovered, rhs: Discovered) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.less);
        if (found.items.len > 4096) std.debug.panic("assets folder '{s}' exceeds 4096 files", .{dir_path});

        var src: std.ArrayList(u8) = .empty;
        src.appendSlice(gpa, "const bazig_assets = @import(\"bazig_assets\");\n") catch @panic("OOM");
        src.appendSlice(gpa, "pub const inputs: []const bazig_assets.Input = &.{\n") catch @panic("OOM");
        for (found.items, 0..) |item, i| {
            var fp = options.fingerprint;
            if (fp) {
                for (options.unfingerprinted) |plain| {
                    if (std.mem.eql(u8, item.name, plain)) {
                        fp = false;
                        break;
                    }
                }
            }
            const line = std.fmt.allocPrint(
                gpa,
                "    .{{ .name = \"{f}\", .bytes = @embedFile(\"a{d}\"), .fingerprint = {} }},\n",
                .{ std.zig.fmtString(item.name), i, fp },
            ) catch @panic("OOM");
            src.appendSlice(gpa, line) catch @panic("OOM");
        }
        src.appendSlice(gpa, "};\n") catch @panic("OOM");

        const wf = b.addWriteFiles();
        const generated = wf.add("assets.zig", src.items);
        const mod = b.createModule(.{
            .root_source_file = generated,
            .imports = &.{.{ .name = "bazig_assets", .module = self.assets_mod }},
        });
        for (found.items, 0..) |item, i| {
            const import_name = std.fmt.allocPrint(gpa, "a{d}", .{i}) catch @panic("OOM");
            mod.addAnonymousImport(import_name, .{ .root_source_file = b.path(item.full) });
        }
        return mod;
    }

    fn isExcluded(rel: []const u8, exclude: []const []const u8) bool {
        for (exclude) |raw| {
            const prefix = std.mem.trimEnd(u8, raw, "/");
            if (prefix.len == 0) continue;
            if (std.mem.eql(u8, rel, prefix)) return true;
            if (rel.len > prefix.len and std.mem.startsWith(u8, rel, prefix) and rel[prefix.len] == '/') return true;
        }
        return false;
    }

    fn collectAssets(b: *std.Build, dir: std.Io.Dir, base: []const u8, sub: []const u8, exclude: []const []const u8, out: anytype) void {
        const gpa = b.allocator;
        const io = b.graph.io;
        b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ base, sub })));
        var it = dir.iterate();
        while (it.next(io) catch |err| std.debug.panic("cannot read assets directory: {t}", .{err})) |entry| {
            if (entry.name[0] == '.') continue;
            const rel = if (sub.len == 0)
                gpa.dupe(u8, entry.name) catch @panic("OOM")
            else
                std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub, entry.name }) catch @panic("OOM");
            if (isExcluded(rel, exclude)) continue;
            const linked = entry.kind == .sym_link;
            const kind = if (linked) (dir.statFile(io, entry.name, .{}) catch |err|
                std.debug.panic("cannot read linked asset '{s}': {t}", .{ rel, err })).kind else entry.kind;
            if (linked and kind == .directory)
                std.debug.panic("asset '{s}' is a linked folder; exclude it or copy its files", .{rel});
            if (kind == .directory) {
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err|
                    std.debug.panic("cannot open assets subdirectory '{s}': {t}", .{ rel, err });
                defer child.close(io);
                collectAssets(b, child, base, rel, exclude, out);
            } else if (kind == .file) {
                if (!@import("src/assets/paths.zig").valid(rel))
                    std.debug.panic("asset file '{s}' is not a valid portable asset path", .{rel});
                const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, rel }) catch @panic("OOM");
                out.append(gpa, .{ .name = rel, .full = full }) catch @panic("OOM");
            }
        }
    }
};

fn viewCompiler(b: *std.Build, source: std.Build.LazyPath, view: *std.Build.Module) ViewCompiler {
    return .{
        .b = b,
        .view = view,
        .exe = b.addExecutable(.{ .name = "bazig-viewc", .root_module = b.createModule(.{
            .root_source_file = source,
            .target = b.graph.host,
        }) }),
    };
}

pub const ViewFolder = struct {
    pub const Entry = struct {
        name: []const u8,
        module: *std.Build.Module,
    };

    entries: []const Entry,

    pub fn get(self: ViewFolder, name: []const u8) *std.Build.Module {
        for (self.entries) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.module;
        std.debug.panic("unknown view '{s}' in folder", .{name});
    }

    pub fn addTo(self: ViewFolder, mod: *std.Build.Module) void {
        for (self.entries) |entry| mod.addImport(entry.name, entry.module);
    }
};

pub const ViewCompiler = struct {
    b: *std.Build,
    view: *std.Build.Module,
    exe: *std.Build.Step.Compile,

    pub fn compile(self: ViewCompiler, input: std.Build.LazyPath) *std.Build.Module {
        const run = self.b.addRunArtifact(self.exe);
        run.addFileArg(input);
        return self.b.createModule(.{
            .root_source_file = run.addOutputFileArg("view.zig"),
            .imports = &.{.{ .name = "bazig_view", .module = self.view }},
        });
    }

    /// Recursively compile every `*.bz.html` file under `dir_path` (relative to the build root)
    /// and wire `@include(partial, ...)` imports automatically in any order.
    pub fn folder(self: ViewCompiler, dir_path: []const u8) ViewFolder {
        const b = self.b;
        const gpa = b.allocator;
        const io = b.graph.io;
        var root_dir = b.root.openDir(io, dir_path, .{ .iterate = true }) catch |err|
            std.debug.panic("cannot open views folder '{s}': {t}", .{ dir_path, err });
        defer root_dir.close(io);

        const Discovered = struct { name: []const u8, rel: []const u8, full: []const u8 };
        var found: std.ArrayList(Discovered) = .empty;
        collectViews(b, root_dir, dir_path, "", &found);
        std.mem.sort(Discovered, found.items, {}, struct {
            fn less(_: void, a: Discovered, c: Discovered) bool {
                return std.mem.lessThan(u8, a.name, c.name);
            }
        }.less);
        for (found.items, 0..) |item, i| {
            if (i != 0 and std.mem.eql(u8, item.name, found.items[i - 1].name)) {
                std.debug.panic("duplicate view name '{s}' ({s} and {s})", .{ item.name, found.items[i - 1].full, item.full });
            }
        }

        const entries = gpa.alloc(ViewFolder.Entry, found.items.len) catch @panic("OOM");
        for (found.items, entries) |item, *entry| {
            entry.* = .{ .name = item.name, .module = self.compile(b.path(item.full)) };
        }
        const deps = gpa.alloc([]const usize, found.items.len) catch @panic("OOM");
        for (found.items, deps, entries) |item, *dep_list, entry| {
            b.dependOnFileContents(b.path(item.full)); // Its @include list wires the modules.
            const src = root_dir.readFileAlloc(io, item.rel, gpa, .limited(1024 * 1024)) catch |err|
                std.debug.panic("cannot read view '{s}': {t}", .{ item.full, err });
            var refs: std.ArrayList(usize) = .empty;
            var pos: usize = 0;
            while (std.mem.findPos(u8, src, pos, "@include")) |at| {
                pos = at + "@include".len;
                if (at > 0 and src[at - 1] == '@') continue;
                while (pos < src.len and std.ascii.isWhitespace(src[pos])) pos += 1;
                if (pos >= src.len or src[pos] != '(') continue;
                pos += 1;
                const comma = std.mem.findScalarPos(u8, src, pos, ',') orelse continue;
                const target = std.mem.trim(u8, src[pos..comma], &std.ascii.whitespace);
                if (!std.zig.isValidId(target)) continue;
                const idx = for (entries, 0..) |candidate, ci| {
                    if (std.mem.eql(u8, candidate.name, target)) break ci;
                } else std.debug.panic("view '{s}' includes unknown partial '{s}'", .{ item.full, target });
                var seen = false;
                for (refs.items) |prev| if (prev == idx) {
                    seen = true;
                    break;
                };
                if (!seen) {
                    refs.append(gpa, idx) catch @panic("OOM");
                    entry.module.addImport(target, entries[idx].module);
                }
            }
            dep_list.* = refs.items;
        }
        const marks = gpa.alloc(u8, found.items.len) catch @panic("OOM");
        @memset(marks, 0);
        for (0..found.items.len) |i| {
            if (marks[i] == 0) checkViewCycle(i, deps, marks, entries);
        }
        return .{ .entries = entries };
    }

    fn checkViewCycle(idx: usize, deps: []const []const usize, marks: []u8, entries: []const ViewFolder.Entry) void {
        marks[idx] = 1;
        for (deps[idx]) |next| {
            if (marks[next] == 1) std.debug.panic("circular @include involving '{s}' and '{s}'", .{ entries[idx].name, entries[next].name });
            if (marks[next] == 0) checkViewCycle(next, deps, marks, entries);
        }
        marks[idx] = 2;
    }

    fn collectViews(b: *std.Build, dir: std.Io.Dir, base: []const u8, sub: []const u8, out: anytype) void {
        const gpa = b.allocator;
        const io = b.graph.io;
        // Zig caches this configuration, so a new view must invalidate it.
        b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ base, sub })));
        var it = dir.iterate();
        while (it.next(io) catch |err| std.debug.panic("cannot read views directory: {t}", .{err})) |entry| {
            if (entry.name[0] == '.') continue;
            const rel = if (sub.len == 0)
                gpa.dupe(u8, entry.name) catch @panic("OOM")
            else
                std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub, entry.name }) catch @panic("OOM");
            if (entry.kind == .directory) {
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err|
                    std.debug.panic("cannot open views subdirectory '{s}': {t}", .{ rel, err });
                defer child.close(io);
                collectViews(b, child, base, rel, out);
            } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".bz.html")) {
                const stem = rel[0 .. rel.len - ".bz.html".len];
                const name = gpa.dupe(u8, stem) catch @panic("OOM");
                for (name) |*c| {
                    if (c.* == '/' or c.* == '\\' or c.* == '-') c.* = '_';
                }
                if (!std.zig.isValidId(name)) std.debug.panic("view file '{s}' does not map to a valid Zig identifier ('{s}')", .{ rel, name });
                const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, rel }) catch @panic("OOM");
                out.append(gpa, .{ .name = name, .rel = rel, .full = full }) catch @panic("OOM");
            }
        }
    }
};

pub fn lang(b: *std.Build, dep: *std.Build.Dependency) LangCompiler {
    return langCompiler(b, dep.path("src/i18n/main.zig"), dep.module("bazig_i18n"));
}

fn langCompiler(b: *std.Build, source: std.Build.LazyPath, i18n: *std.Build.Module) LangCompiler {
    return .{
        .b = b,
        .i18n = i18n,
        .exe = b.addExecutable(.{ .name = "bazig-langc", .root_module = b.createModule(.{
            .root_source_file = source,
            .target = b.graph.host,
        }) }),
    };
}

pub const LangCompiler = struct {
    b: *std.Build,
    i18n: *std.Build.Module,
    exe: *std.Build.Step.Compile,

    pub fn compile(self: LangCompiler, dir: std.Build.LazyPath, default: []const u8) *std.Build.Module {
        const run = self.b.addRunArtifact(self.exe);
        // Zig 0.17 does not hash directory contents, so always regenerate.
        run.has_side_effects = true;
        run.addDirectoryArg(dir);
        run.addArg(default);
        return self.b.createModule(.{
            .root_source_file = run.addOutputFileArg("lang.zig"),
            .imports = &.{.{ .name = "bazig_i18n", .module = self.i18n }},
        });
    }

    pub fn typescript(self: LangCompiler, dir: std.Build.LazyPath, default: []const u8, client: []const []const u8) std.Build.LazyPath {
        const run = self.b.addRunArtifact(self.exe);
        run.has_side_effects = true;
        run.addDirectoryArg(dir);
        run.addArg(default);
        const out = run.addOutputFileArg("lang.ts");
        run.addArgs(client);
        return out;
    }
};

pub fn typescript(b: *std.Build, dep: *std.Build.Dependency) TypeScriptGenerator {
    return .{ .b = b, .main = dep.path("src/typescript/main.zig"), .root = dep.path("src/typescript/root.zig") };
}

pub const TypeScriptGenerator = struct {
    b: *std.Build,
    main: std.Build.LazyPath,
    root: std.Build.LazyPath,

    pub fn generate(self: TypeScriptGenerator, types: *std.Build.Module) std.Build.LazyPath {
        const exe = self.b.addExecutable(.{ .name = "bazig-tsgen", .root_module = self.b.createModule(.{
            .root_source_file = self.main,
            .target = self.b.graph.host,
            .imports = &.{
                .{ .name = "bazig_typescript", .module = self.b.createModule(.{ .root_source_file = self.root }) },
                .{ .name = "types", .module = types },
            },
        }) });
        return self.b.addRunArtifact(exe).addOutputFileArg("types.ts");
    }
};

pub fn openapi(b: *std.Build, dep: *std.Build.Dependency) OpenApiGenerator {
    return .{ .b = b, .dep = dep };
}

pub const OpenApiGenerator = struct {
    b: *std.Build,
    dep: *std.Build.Dependency,

    /// Create `contracts` without a target and without a `bazig` import: it is compiled
    /// for the host with a host build of `bazig`, so contract types match the exporter's.
    pub fn exe(self: OpenApiGenerator, contracts: *std.Build.Module) *std.Build.Step.Compile {
        const d = self.dep.builder;
        const host = self.b.graph.host;
        // Every generator built from `contracts` must share its host `bazig`.
        const core = contracts.import_table.get("bazig") orelse core: {
            const core = d.createModule(.{ .root_source_file = d.path("src/root.zig"), .target = host });
            const options = d.addOptions();
            options.addOption([]const u8, "version", manifest.version);
            options.addOption(bool, "tls_openssl", false);
            options.addOption(bool, "brotli", false);
            core.addOptions("build_options", options);
            contracts.addImport("bazig", core);
            break :core core;
        };
        return self.b.addExecutable(.{ .name = "bazig-openapi", .root_module = self.b.createModule(.{
            .root_source_file = d.path("src/openapi/main.zig"),
            .target = host,
            .imports = &.{
                .{ .name = "contracts", .module = contracts },
                .{ .name = "bazig_openapi", .module = d.createModule(.{
                    .root_source_file = d.path("src/openapi/root.zig"),
                    .imports = &.{
                        .{ .name = "bazig", .module = core },
                        .{ .name = "bazig_typescript", .module = d.createModule(.{ .root_source_file = d.path("src/typescript/root.zig") }) },
                    },
                }) },
            },
        }) });
    }

    pub fn generate(self: OpenApiGenerator, contracts: *std.Build.Module) std.Build.LazyPath {
        const run = self.b.addRunArtifact(self.exe(contracts));
        run.addArgs(&.{ "openapi", "write" });
        return run.addOutputFileArg("openapi.json");
    }

    pub fn client(self: OpenApiGenerator, contracts: *std.Build.Module) std.Build.LazyPath {
        const run = self.b.addRunArtifact(self.exe(contracts));
        run.addArgs(&.{ "client", "write" });
        return run.addOutputFileArg("api.ts");
    }

    pub fn steps(self: OpenApiGenerator, contracts: *std.Build.Module, path: []const u8) void {
        const out = self.b.option([]const u8, "openapi-output", "OpenAPI document path") orelse path;
        self.add(contracts, &.{
            .{ "openapi", "Write the OpenAPI document", &.{ "openapi", "write", out } },
            .{ "openapi-check", "Fail if the OpenAPI document is stale", &.{ "openapi", "check", out } },
            .{ "openapi-diff", "Fail if the contracts break the OpenAPI document", &.{ "diff", out } },
        });
    }

    pub fn clientSteps(self: OpenApiGenerator, contracts: *std.Build.Module, path: []const u8) void {
        const out = self.b.option([]const u8, "client-output", "Typed Fetch client path") orelse path;
        self.add(contracts, &.{
            .{ "client", "Write the typed Fetch client", &.{ "client", "write", out } },
            .{ "client-check", "Fail if the typed Fetch client is stale", &.{ "client", "check", out } },
        });
    }

    fn add(self: OpenApiGenerator, contracts: *std.Build.Module, list: []const struct { []const u8, []const u8, []const []const u8 }) void {
        const generator = self.exe(contracts);
        for (list) |entry| {
            const run = self.b.addRunArtifact(generator);
            run.addArgs(entry[2]);
            run.setCwd(self.b.path("."));
            run.has_side_effects = true;
            self.b.step(entry[0], entry[1]).dependOn(&run.step);
        }
    }
};

pub fn scalar(b: *std.Build, dep: *std.Build.Dependency) ?*std.Build.Module {
    _ = b;
    return scalarModule(dep.builder, dep.module("bazig"), dep.module("bazig_openapi"));
}

fn scalarModule(b: *std.Build, core: *std.Build.Module, openapi_module: *std.Build.Module) ?*std.Build.Module {
    const pkg = b.lazyDependency("scalar", .{}) orelse return null;
    const module = b.createModule(.{
        .root_source_file = b.path("src/openapi/scalar.zig"),
        .imports = &.{
            .{ .name = "bazig", .module = core },
            .{ .name = "bazig_openapi", .module = openapi_module },
        },
    });
    module.addAnonymousImport("scalar.js", .{ .root_source_file = pkg.path("dist/browser/standalone.js") });
    return module;
}

const TlsBackend = enum { none, openssl };
const BrotliBackend = enum { none, system };
const SqliteSource = enum { bundled, system };

/// System builds use winsqlite3.dll on Windows or the host's libsqlite3 elsewhere.
fn linkSqlite(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, source: SqliteSource) void {
    switch (source) {
        .bundled => if (b.lazyDependency("sqlite", .{})) |dep| {
            module.link_libc = true;
            // Safe builds would otherwise pay for a check on most of SQLite's own arithmetic.
            module.addCSourceFile(.{ .file = dep.path("sqlite3.c"), .flags = &.{
                "-DSQLITE_THREADSAFE=1",
                "-DSQLITE_DQS=0",
                "-DSQLITE_OMIT_LOAD_EXTENSION",
                "-DSQLITE_ENABLE_FTS5",
                "-DSQLITE_DEFAULT_MEMSTATUS=0",
                "-fno-sanitize=undefined",
            } });
        },
        .system => if (target.result.os.tag == .windows) {
            // winsqlite3.dll ships with Windows 10 and later.
            const lib = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", if (target.result.cpu.arch == .aarch64) "arm64" else "i386:x86-64", "-d" });
            lib.addFileArg(b.path("src/sqlite/winsqlite3.def"));
            lib.addArg("-l");
            module.addObjectFile(lib.addOutputFileArg("winsqlite3.lib"));
        } else {
            module.link_libc = true;
            module.linkSystemLibrary("sqlite3", .{});
        },
    }
}
