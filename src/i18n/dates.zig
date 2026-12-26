const std = @import("std");
const Writer = std.Io.Writer;
const time = @import("bazig_services").time;
const Format = @import("format.zig").Format;

pub const Zone = time.Zone;
pub const DateStyle = enum { short, medium, long, full };

const LocaleNames = struct {
    months_long: [12][]const u8,
    months_short: [12][]const u8,
    weekdays: [7][]const u8, // 0 = Sunday .. 6 = Saturday
    just_now: []const u8,
    yesterday: []const u8,
    tomorrow: []const u8,
    past_prefix: []const u8,
    past_suffix: []const u8,
    future_prefix: []const u8,
    future_suffix: []const u8,
    min: []const u8,
    hour: []const u8,
    day_one: []const u8,
    day_many: []const u8,
    week_one: []const u8,
    week_many: []const u8,
    month_one: []const u8,
    month_many: []const u8,
    year_one: []const u8,
    year_many: []const u8,
};

const en_names: LocaleNames = .{
    .months_long = .{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" },
    .months_short = .{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" },
    .weekdays = .{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" },
    .just_now = "just now",
    .yesterday = "yesterday",
    .tomorrow = "tomorrow",
    .past_prefix = "",
    .past_suffix = " ago",
    .future_prefix = "in ",
    .future_suffix = "",
    .min = "min",
    .hour = "h",
    .day_one = "day",
    .day_many = "days",
    .week_one = "week",
    .week_many = "weeks",
    .month_one = "month",
    .month_many = "months",
    .year_one = "year",
    .year_many = "years",
};

const fr_names: LocaleNames = .{
    .months_long = .{ "janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre", "octobre", "novembre", "décembre" },
    .months_short = .{ "janv.", "févr.", "mars", "avr.", "mai", "juin", "juill.", "août", "sept.", "oct.", "nov.", "déc." },
    .weekdays = .{ "dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi" },
    .just_now = "à l'instant",
    .yesterday = "hier",
    .tomorrow = "demain",
    .past_prefix = "il y a ",
    .past_suffix = "",
    .future_prefix = "dans ",
    .future_suffix = "",
    .min = "min",
    .hour = "h",
    .day_one = "jour",
    .day_many = "jours",
    .week_one = "semaine",
    .week_many = "semaines",
    .month_one = "mois",
    .month_many = "mois",
    .year_one = "an",
    .year_many = "ans",
};

const de_names: LocaleNames = .{
    .months_long = .{ "Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September", "Oktober", "November", "Dezember" },
    .months_short = .{ "Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli", "Aug.", "Sep.", "Okt.", "Nov.", "Dez." },
    .weekdays = .{ "Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag" },
    .just_now = "gerade eben",
    .yesterday = "gestern",
    .tomorrow = "morgen",
    .past_prefix = "vor ",
    .past_suffix = "",
    .future_prefix = "in ",
    .future_suffix = "",
    .min = "Min.",
    .hour = "Std.",
    .day_one = "Tag",
    .day_many = "Tagen",
    .week_one = "Woche",
    .week_many = "Wochen",
    .month_one = "Monat",
    .month_many = "Monaten",
    .year_one = "Jahr",
    .year_many = "Jahren",
};

const es_names: LocaleNames = .{
    .months_long = .{ "enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre" },
    .months_short = .{ "ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sept", "oct", "nov", "dic" },
    .weekdays = .{ "domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado" },
    .just_now = "ahora mismo",
    .yesterday = "ayer",
    .tomorrow = "mañana",
    .past_prefix = "hace ",
    .past_suffix = "",
    .future_prefix = "en ",
    .future_suffix = "",
    .min = "min",
    .hour = "h",
    .day_one = "día",
    .day_many = "días",
    .week_one = "semana",
    .week_many = "semanas",
    .month_one = "mes",
    .month_many = "meses",
    .year_one = "año",
    .year_many = "años",
};

const it_names: LocaleNames = .{
    .months_long = .{ "gennaio", "febbraio", "marzo", "aprile", "maggio", "giugno", "luglio", "agosto", "settembre", "ottobre", "novembre", "dicembre" },
    .months_short = .{ "gen", "feb", "mar", "apr", "mag", "giu", "lug", "ago", "set", "ott", "nov", "dic" },
    .weekdays = .{ "domenica", "lunedì", "martedì", "mercoledì", "giovedì", "venerdì", "sabato" },
    .just_now = "proprio ora",
    .yesterday = "ieri",
    .tomorrow = "domani",
    .past_prefix = "",
    .past_suffix = " fa",
    .future_prefix = "tra ",
    .future_suffix = "",
    .min = "min",
    .hour = "h",
    .day_one = "giorno",
    .day_many = "giorni",
    .week_one = "settimana",
    .week_many = "settimane",
    .month_one = "mese",
    .month_many = "mesi",
    .year_one = "anno",
    .year_many = "anni",
};

const pt_names: LocaleNames = .{
    .months_long = .{ "janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro" },
    .months_short = .{ "jan.", "fev.", "mar.", "abr.", "mai.", "jun.", "jul.", "ago.", "set.", "out.", "nov.", "dez." },
    .weekdays = .{ "domingo", "segunda-feira", "terça-feira", "quarta-feira", "quinta-feira", "sexta-feira", "sábado" },
    .just_now = "agora mesmo",
    .yesterday = "ontem",
    .tomorrow = "amanhã",
    .past_prefix = "há ",
    .past_suffix = "",
    .future_prefix = "em ",
    .future_suffix = "",
    .min = "min",
    .hour = "h",
    .day_one = "dia",
    .day_many = "dias",
    .week_one = "semana",
    .week_many = "semanas",
    .month_one = "mês",
    .month_many = "meses",
    .year_one = "ano",
    .year_many = "anos",
};

const nl_names: LocaleNames = .{
    .months_long = .{ "januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september", "oktober", "november", "december" },
    .months_short = .{ "jan", "feb", "mrt", "apr", "mei", "jun", "jul", "aug", "sep", "okt", "nov", "dec" },
    .weekdays = .{ "zondag", "maandag", "dinsdag", "woensdag", "donderdag", "vrijdag", "zaterdag" },
    .just_now = "zojuist",
    .yesterday = "gisteren",
    .tomorrow = "morgen",
    .past_prefix = "",
    .past_suffix = " geleden",
    .future_prefix = "over ",
    .future_suffix = "",
    .min = "min",
    .hour = "u",
    .day_one = "dag",
    .day_many = "dagen",
    .week_one = "week",
    .week_many = "weken",
    .month_one = "maand",
    .month_many = "maanden",
    .year_one = "jaar",
    .year_many = "jaar",
};

const ja_names: LocaleNames = .{
    .months_long = .{ "1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月" },
    .months_short = .{ "1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月" },
    .weekdays = .{ "日曜日", "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日" },
    .just_now = "たった今",
    .yesterday = "昨日",
    .tomorrow = "明日",
    .past_prefix = "",
    .past_suffix = "前",
    .future_prefix = "",
    .future_suffix = "後",
    .min = "分",
    .hour = "時間",
    .day_one = "日",
    .day_many = "日",
    .week_one = "週間",
    .week_many = "週間",
    .month_one = "か月",
    .month_many = "か月",
    .year_one = "年",
    .year_many = "年",
};

const zh_names: LocaleNames = .{
    .months_long = .{ "1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月" },
    .months_short = .{ "1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月" },
    .weekdays = .{ "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六" },
    .just_now = "刚刚",
    .yesterday = "昨天",
    .tomorrow = "明天",
    .past_prefix = "",
    .past_suffix = "前",
    .future_prefix = "",
    .future_suffix = "后",
    .min = "分钟",
    .hour = "小时",
    .day_one = "天",
    .day_many = "天",
    .week_one = "周",
    .week_many = "周",
    .month_one = "个月",
    .month_many = "个月",
    .year_one = "年",
    .year_many = "年",
};

fn namesFor(lang: []const u8) *const LocaleNames {
    if (std.ascii.eqlIgnoreCase(lang, "fr")) return &fr_names;
    if (std.ascii.eqlIgnoreCase(lang, "de")) return &de_names;
    if (std.ascii.eqlIgnoreCase(lang, "es")) return &es_names;
    if (std.ascii.eqlIgnoreCase(lang, "it")) return &it_names;
    if (std.ascii.eqlIgnoreCase(lang, "pt")) return &pt_names;
    if (std.ascii.eqlIgnoreCase(lang, "nl")) return &nl_names;
    if (std.ascii.eqlIgnoreCase(lang, "ja")) return &ja_names;
    if (std.ascii.eqlIgnoreCase(lang, "zh")) return &zh_names;
    return &en_names;
}

pub const LocalParts = struct {
    year: u16,
    month: u8,
    day: u8,
    weekday: u8,
    hour: u8,
    minute: u8,
};

pub fn localParts(unix_sec: i64, zone: ?*const Zone) LocalParts {
    const offset: i64 = if (zone) |z| z.offsetAt(unix_sec) else 0;
    const local = unix_sec + offset;
    const days = @divFloor(local, 86400);
    const sod: u64 = @intCast(@mod(local, 86400));
    const civil = time.civilFromDays(days);
    return .{
        .year = @intCast(@max(0, civil.year)),
        .month = civil.month,
        .day = civil.day,
        .weekday = time.weekday(days),
        .hour = @intCast(sod / 3600),
        .minute = @intCast((sod % 3600) / 60),
    };
}

pub fn formatStyledDate(out: *Writer, c: Format, lang: []const u8, parts: LocalParts, style: DateStyle) Writer.Error!void {
    if (style == .short) {
        switch (c.date) {
            .mdy => return out.print("{d}{c}{d}{c}{d}", .{ parts.month, c.date_separator, parts.day, c.date_separator, parts.year }),
            .dmy => return out.print("{d:0>2}{c}{d:0>2}{c}{d}", .{ parts.day, c.date_separator, parts.month, c.date_separator, parts.year }),
            .ymd => return out.print("{d}{c}{d:0>2}{c}{d:0>2}", .{ parts.year, c.date_separator, parts.month, c.date_separator, parts.day }),
        }
    }
    const n = namesFor(lang);
    const month = if (style == .medium) n.months_short[parts.month - 1] else n.months_long[parts.month - 1];
    const wd = n.weekdays[parts.weekday];
    if (std.ascii.eqlIgnoreCase(lang, "ja") or std.ascii.eqlIgnoreCase(lang, "zh")) {
        try out.print("{d}年{d}月{d}日", .{ parts.year, parts.month, parts.day });
        if (style == .full) try out.writeAll(wd);
        return;
    }
    if (std.ascii.eqlIgnoreCase(lang, "fr")) {
        if (style == .full) try out.print("{s} ", .{wd});
        return out.print("{d} {s} {d}", .{ parts.day, month, parts.year });
    }
    if (std.ascii.eqlIgnoreCase(lang, "de")) {
        if (style == .full) try out.print("{s}, ", .{wd});
        return out.print("{d}. {s} {d}", .{ parts.day, month, parts.year });
    }
    if (std.ascii.eqlIgnoreCase(lang, "es") or std.ascii.eqlIgnoreCase(lang, "pt")) {
        if (style == .full) try out.print("{s}, ", .{wd});
        return out.print("{d} de {s} de {d}", .{ parts.day, month, parts.year });
    }
    if (std.ascii.eqlIgnoreCase(lang, "it") or std.ascii.eqlIgnoreCase(lang, "nl")) {
        if (style == .full) try out.print("{s} ", .{wd});
        return out.print("{d} {s} {d}", .{ parts.day, month, parts.year });
    }
    if (style == .full) try out.print("{s}, ", .{wd});
    try out.print("{s} {d}, {d}", .{ month, parts.day, parts.year });
}

/// Calendar days between two instants in `zone` (or UTC), so 47 hours can be two days ago.
pub fn daysApart(a: i64, b: i64, zone: ?*const Zone) u64 {
    const day_a = @divFloor(a + if (zone) |z| z.offsetAt(a) else 0, 86400);
    const day_b = @divFloor(b + if (zone) |z| z.offsetAt(b) else 0, 86400);
    return @abs(day_a - day_b);
}

/// `calendar_days` is used once the instants are at least 24 hours apart.
pub fn formatRelative(out: *Writer, lang: []const u8, when_sec: i64, now_sec: i64, calendar_days: u64) Writer.Error!void {
    const n = namesFor(lang);
    const diff = now_sec - when_sec;
    const future = diff < 0;
    const secs: u64 = @intCast(@abs(diff));
    if (secs < 45) return out.writeAll(n.just_now);
    const cjk = std.ascii.eqlIgnoreCase(lang, "ja") or std.ascii.eqlIgnoreCase(lang, "zh");
    const sep: []const u8 = if (cjk) "" else " ";
    const prefix = if (future) n.future_prefix else n.past_prefix;
    const suffix = if (future) n.future_suffix else n.past_suffix;

    const mins = (secs + 30) / 60;
    if (mins < 60) {
        return out.print("{s}{d}{s}{s}{s}", .{ prefix, mins, sep, n.min, suffix });
    }
    if (secs < 86400) {
        const hours = @min(23, (secs + 1800) / 3600);
        return out.print("{s}{d}{s}{s}{s}", .{ prefix, hours, sep, n.hour, suffix });
    }
    const days = @max(1, calendar_days);
    if (days == 1) return out.writeAll(if (future) n.tomorrow else n.yesterday);
    if (days < 7) {
        return out.print("{s}{d}{s}{s}{s}", .{ prefix, days, sep, if (days == 1) n.day_one else n.day_many, suffix });
    }
    if (days < 30) {
        const weeks = @max(@as(u64, 1), days / 7);
        return out.print("{s}{d}{s}{s}{s}", .{ prefix, weeks, sep, if (weeks == 1) n.week_one else n.week_many, suffix });
    }
    if (days < 365) {
        const months = @max(@as(u64, 1), days / 30);
        return out.print("{s}{d}{s}{s}{s}", .{ prefix, months, sep, if (months == 1) n.month_one else n.month_many, suffix });
    }
    const years = @max(@as(u64, 1), days / 365);
    return out.print("{s}{d}{s}{s}{s}", .{ prefix, years, sep, if (years == 1) n.year_one else n.year_many, suffix });
}
