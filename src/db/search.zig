const std = @import("std");

pub const Config = enum {
    simple,
    french,
    english,

    pub fn fromLocale(locale: []const u8) Config {
        const end = std.mem.findAny(u8, locale, "-_") orelse locale.len;
        const primary = locale[0..end];
        if (std.ascii.eqlIgnoreCase(primary, "fr")) return .french;
        if (std.ascii.eqlIgnoreCase(primary, "en")) return .english;
        return .simple;
    }

    pub fn name(config: Config) []const u8 {
        return @tagName(config);
    }
};

pub const Mode = enum {
    websearch,
    plain,
    phrase,

    pub fn functionName(mode: Mode) []const u8 {
        return switch (mode) {
            .websearch => "websearch_to_tsquery",
            .plain => "plainto_tsquery",
            .phrase => "phraseto_tsquery",
        };
    }
};

pub const Options = struct {
    config: Config = .simple,
    mode: Mode = .websearch,
};

pub const RankWeights = struct {
    d: f32 = 0.1,
    c: f32 = 0.2,
    b: f32 = 0.4,
    a: f32 = 1.0,
};

pub const RankOptions = struct {
    config: Config = .simple,
    mode: Mode = .websearch,
    weights: ?RankWeights = null,
};
