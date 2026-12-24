const std = @import("std");
const t = std.testing;
const i18n = @import("bazig_i18n");
const tags = i18n.tags;
const Lang = i18n.Translator(@import("lang").catalog);
const page = @import("page");

fn expectTag(expected: ?[]const u8, input: []const u8) !void {
    const tag = tags.canonical(input);
    if (expected) |e| try t.expectEqualStrings(e, tag.?.slice()) else try t.expect(tag == null);
}

test "language tags are canonical and truncate toward the language" {
    try expectTag("fr-CA", "FR_ca");
    try expectTag("zh-Hant-TW", "zh-hant-tw");
    try expectTag("sr-Latn-RS", "sr-latn-rs");
    try expectTag("es-419", "es-419");
    try expectTag("de-CH-1996", "de-ch-1996");
    try expectTag("en-US", "en-US-u-ca-gregory");
    for ([_][]const u8{ "", "e", "en-", "en--US", "1en", "en-US-Latn", "en_US!", "abcd", "en-x", "en-" ++ @as([40]u8, @splat('a')) }) |bad| try expectTag(null, bad);
    try t.expectEqualStrings("zh-Hant", tags.parent("zh-Hant-TW").?);
    try t.expect(tags.parent("fr") == null);
}

test "direction follows script first, then language" {
    for ([_][]const u8{ "ar", "he", "fa-IR", "ur", "az-Arab", "yi" }) |rtl| try t.expectEqual(tags.Direction.rtl, tags.direction(rtl));
    for ([_][]const u8{ "en", "fr-CA", "ar-Latn", "sd-Deva", "ku", "zh-Hant" }) |ltr| try t.expectEqual(tags.Direction.ltr, tags.direction(ltr));
}

test "Accept-Language ranges sort by quality and skip invalid entries" {
    var buf: [8]tags.Range = undefined;
    const ranges = tags.acceptLanguage("de;q=0.5, fr-CA, *, en;q=0.8, bad!, ja;q=0, it;q=1.5, nl;q=0.80", &buf);
    try t.expectEqual(@as(usize, 4), ranges.len);
    for ([_][]const u8{ "fr-CA", "en", "nl", "de" }, ranges) |expected, range| try t.expectEqualStrings(expected, range.tag.slice());
    try t.expectEqual(@as(usize, 2), tags.acceptLanguage("en, fr, de", buf[0..2]).len);
}

test "plural rules give exact CLDR categories for whole numbers" {
    const P = i18n.plural.Category;
    const cases = .{
        .{ "en", [_]u64{ 0, 1, 2, 1_000_000 }, [_]P{ .other, .one, .other, .other } },
        .{ "fr", [_]u64{ 0, 1, 2, 1_000_000 }, [_]P{ .one, .one, .other, .many } },
        .{ "ar", [_]u64{ 0, 1, 2, 3, 11, 100 }, [_]P{ .zero, .one, .two, .few, .many, .other } },
        .{ "ru", [_]u64{ 1, 2, 5, 11, 21, 22, 112 }, [_]P{ .one, .few, .many, .many, .one, .few, .many } },
        .{ "pl", [_]u64{ 1, 2, 5, 21, 22 }, [_]P{ .one, .few, .many, .many, .few } },
        .{ "ja", [_]u64{ 1, 2 }, [_]P{ .other, .other } },
    };
    inline for (cases) |case| for (case[1], case[2]) |n, expected| try t.expectEqual(expected, i18n.plural.rule(case[0])(n));
}

fn expectFormat(expected: []const u8, value: anytype) !void {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{value}));
}

test "numbers, currency, dates and times follow locale conventions" {
    const lang: Lang = .{};
    const en = lang.resolve("en");
    const fr = lang.resolve("fr");
    try expectFormat("1,234,567.89", lang.number(en, 123456789, 2));
    try expectFormat("-0.05", lang.number(en, -5, 2));
    try expectFormat("999", lang.number(en, 999, 0));
    try expectFormat("1\u{202F}234,50", lang.number(fr, 123450, 2));
    try expectFormat("$1,050.00", lang.currency(en, 105000, "USD"));
    try expectFormat("-12,34\u{A0}€", lang.currency(fr, -1234, "EUR"));
    try expectFormat("¥1,050", lang.currency(en, 1050, "JPY"));
    try expectFormat("CAD\u{A0}5.00", lang.currency(en, 500, "CAD"));
    try expectFormat("12/6/2026", lang.date(en, 2026, 12, 6));
    try expectFormat("06/12/2026", lang.date(fr, 2026, 12, 6));
    try expectFormat("3:04\u{A0}PM", lang.time(en, 15, 4));
    try expectFormat("12:00\u{A0}AM", lang.time(en, 0, 0));
    try expectFormat("15:04", lang.time(fr, 15, 4));
    const ca = lang.resolve("fr-CA");
    try expectFormat("2026-12-06", lang.date(ca, 2026, 12, 6));
    const custom: Lang = .{ .formats = &.{.{ "en", .{ .date = .ymd, .date_separator = '.' } }} };
    try expectFormat("2026.12.06", custom.date(custom.resolve("en"), 2026, 12, 6));
}

test "regional locales fall back through their parents to the default" {
    const lang: Lang = .{};
    const ca = lang.locale("fr-ca").?;
    try t.expectEqualStrings("fr-CA", ca.tag());
    try expectFormat("Allô, Ana!", lang.t(ca, "common.hello", .{ .name = "Ana" }));
    try expectFormat("Conditions d’utilisation", lang.t(ca, "common.title", .{}));
    try expectFormat("English only", lang.t(ca, "common.only_en", .{}));
    const be = lang.locale("fr-BE").?;
    try t.expectEqualStrings("fr", be.tag());
    try t.expect(lang.locale("de-CH") == null);
    try t.expect(lang.locale("not a tag") == null);
    try t.expectEqualStrings("en", lang.resolve("de").tag());
    const custom: Lang = .{ .fallbacks = &.{.{ "fr-BE", "fr-CA" }} };
    try expectFormat("Allô, Ana!", custom.t(custom.locale("fr-BE").?, "common.hello", .{ .name = "Ana" }));
    try t.expectEqualStrings("fr-CA", custom.negotiate("de, fr-BE;q=0.9, en;q=0.8").?.tag());
    try t.expectEqualStrings("en", lang.negotiate("de, en;q=0.1").?.tag());
    try t.expect(lang.negotiate("de, ja") == null);
}

test "plural messages use exact overrides, then the source language's category" {
    const lang: Lang = .{};
    const en = lang.resolve("en");
    const fr = lang.resolve("fr");
    const ar = lang.resolve("ar");
    const cases = .{
        .{ en, 0, "No items" },                     .{ en, 1, "1 item" },    .{ en, 2, "2 items" },
        .{ fr, 0, "Aucun article" },                .{ fr, 1, "1 article" }, .{ fr, 2, "2 articles" },
        .{ fr, 1_000_000, "1000000 d’articles" },
        .{ ar, 0, "لا عناصر" },
        .{ ar, 2, "عنصران" },
        .{ ar, 3, "3 عناصر" },
        .{ ar, 11, "11 عنصرًا" },
        .{ ar, 100, "100 عنصر" },
        .{ lang.resolve("fr-CA"), 1, "1 article" },
    };
    inline for (cases) |case| try expectFormat(case[2], lang.t(case[0], "common.items", .{ .count = case[1] }));
    try t.expectEqual(i18n.tags.Direction.rtl, ar.direction());
    const custom: Lang = .{ .plurals = &.{.{ "en", struct {
        fn rule(_: u64) i18n.plural.Category {
            return .one;
        }
    }.rule }} };
    try expectFormat("5 item", custom.t(custom.resolve("en"), "common.items", .{ .count = 5 }));
}

test "runtime keys report missing keys and placeholders" {
    const lang: Lang = .{};
    const fr = lang.resolve("fr");
    try expectFormat("Bonjour, Léa !", try lang.lookup(fr, "common.hello", &.{
        .{ .name = "extra", .value = .{ .int = 1 } },
        .{ .name = "name", .value = .{ .text = "Léa" } },
    }));
    try t.expectError(error.MissingKey, lang.lookup(fr, "common.nope", &.{}));
    try t.expectError(error.MissingPlaceholder, lang.lookup(fr, "common.hello", &.{}));
    try t.expectError(error.MissingPlaceholder, lang.lookup(fr, "common.items", &.{}));
    try t.expectError(error.InvalidCount, lang.lookup(fr, "common.items", &.{.{ .name = "count", .value = .{ .text = "2" } }}));
}

test "messages escape for HTML only when asked and keep literal braces" {
    const lang: Lang = .{};
    const en = lang.resolve("en");
    const hello = lang.t(en, "common.hello", .{ .name = "<b>&" });
    try expectFormat("Hello, <b>&!", hello);
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try hello.writeEscaped(&w);
    try t.expectEqualStrings("Hello, &lt;b&gt;&amp;!", w.buffered());
    try expectFormat("Use {name} literally", lang.t(en, "common.braces", .{}));
    try expectFormat("Total : 1\u{202F}234,50\u{A0}€", lang.t(lang.resolve("fr"), "common.total", .{ .amount = lang.currency(lang.resolve("fr"), 123450, "EUR") }));
}

test "templates translate, pluralize, format and mark language and direction" {
    const lang: Lang = .{};
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try page.render(&w, .{ .t = lang.bind(lang.resolve("fr")), .name = "<Léa>", .count = @as(usize, 0), .cents = @as(i64, 990) });
    try t.expectEqualStrings(
        "<div lang=\"fr\" dir=\"ltr\" title=\"Conditions d’utilisation\"><h1>Bonjour, &lt;Léa&gt; !</h1><p>Aucun article</p><p>9,90\u{A0}€</p></div>\n",
        w.buffered(),
    );
    w = .fixed(&buf);
    try page.render(&w, .{ .t = lang.bind(lang.resolve("ar")), .name = "x", .count = @as(usize, 2), .cents = @as(i64, 5) });
    try t.expect(std.mem.startsWith(u8, w.buffered(), "<div lang=\"ar\" dir=\"rtl\" title=\"الشروط والأحكام\"><h1>Hello, x!</h1><p>عنصران</p>"));
}

test "shipped English and French catalogs are complete" {
    const Shipped = i18n.Translator(@import("shipped").catalog);
    const lang: Shipped = .{};
    try expectFormat("Le champ email est obligatoire.", lang.t(lang.resolve("fr"), "validation.required", .{ .field = "email" }));
    try expectFormat("1000000 de résultats", lang.t(lang.resolve("fr"), "common.results", .{ .count = 1_000_000 }));
}
