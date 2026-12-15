const std = @import("std");
const glob = @import("glob.zig");
const Statistics = @import("statistics.zig");

/// Aggregate statistics for one time window
pub const Window = struct {
    commits: u64 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
    repos: u64 = 0,
    languages: std.array_hash_map.String(u64),
    languages_total: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) !Window {
        return .{ .languages = try .init(allocator, &.{}, &.{}) };
    }

    pub fn deinit(self: *Window, allocator: std.mem.Allocator) void {
        self.languages.deinit(allocator);
    }

    pub fn add(
        self: *Window,
        allocator: std.mem.Allocator,
        period: Statistics.Period,
        repository_languages: anytype,
        exclude_langs: []const []const u8,
        language_colors: *std.array_hash_map.String([]const u8),
    ) !void {
        // Only repositories with commits in this window count towards it
        if (period.commits == 0) return;
        self.commits += period.commits;
        self.additions += period.additions;
        self.deletions += period.deletions;
        self.repos += 1;
        const langs = repository_languages orelse return;
        for (langs) |language| {
            if (glob.matchAny(exclude_langs, language.name)) continue;
            if (language.color) |color| {
                try language_colors.put(allocator, language.name, color);
            }
            const total = self.languages.get(language.name) orelse 0;
            try self.languages.put(allocator, language.name, total + language.size);
            self.languages_total += language.size;
        }
    }

    pub fn sortLanguages(self: *Window) void {
        self.languages.sort(struct {
            values: []u64,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                // Sort in reverse order
                return ctx.values[a] > ctx.values[b];
            }
        }{ .values = self.languages.values() });
    }
};

const month_names = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// Formats a Unix timestamp like "Dec 15, 2026"
pub fn formatDate(a: std.mem.Allocator, t: i64) ![]const u8 {
    if (t <= 0) return "unknown date";
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(t) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.allocPrint(a, "{s} {d}, {d}", .{
        month_names[month_day.month.numeric() - 1],
        month_day.day_index + 1,
        year_day.year,
    });
}

/// Escapes XML special characters for safe interpolation inside SVG/XHTML
pub fn xmlEscape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            '\'' => try out.appendSlice(a, "&#39;"),
            else => try out.append(a, c),
        }
    }
    return out.items;
}

/// Number of named languages in the comparison table; the rest are grouped as "Other"
const legend_size = 5;

pub const LanguageComparison = struct {
    month_bar: []const u8,
    year_bar: []const u8,
    rows: []const u8,
};

fn formatPercent(a: std.mem.Allocator, size: u64, total: u64) !struct { text: []const u8, empty: bool } {
    if (size == 0 or total == 0) {
        return .{ .text = "—", .empty = true };
    }
    const percent = 100.0 * @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(total));
    return .{ .text = try std.fmt.allocPrint(a, "{d:.1}%", .{percent}), .empty = false };
}

/// Renders aligned 30-day and 12-month stacked bars and a shared comparison table
pub fn languageComparison(
    a: std.mem.Allocator,
    month: Window,
    year: Window,
    language_colors: std.array_hash_map.String([]const u8),
) !LanguageComparison {
    if (month.languages_total == 0 and year.languages_total == 0) {
        return .{
            .month_bar = "",
            .year_bar = "",
            .rows = if (month.commits == 0 and year.commits == 0)
                "<div class=\"empty\">No commits in this period</div>"
            else
                "<div class=\"empty\">No language data</div>",
        };
    }

    var top_langs: std.ArrayList([]const u8) = .empty;
    for (month.languages.keys()) |lang| {
        if (top_langs.items.len >= legend_size) break;
        try top_langs.append(a, lang);
    }
    if (top_langs.items.len < legend_size) {
        for (year.languages.keys()) |lang| {
            if (top_langs.items.len >= legend_size) break;
            var exists = false;
            for (top_langs.items) |existing| {
                if (std.mem.eql(u8, existing, lang)) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try top_langs.append(a, lang);
        }
    }

    var month_top_sum: u64 = 0;
    var year_top_sum: u64 = 0;
    for (top_langs.items) |lang| {
        month_top_sum += month.languages.get(lang) orelse 0;
        year_top_sum += year.languages.get(lang) orelse 0;
    }
    const month_other = month.languages_total - month_top_sum;
    const year_other = year.languages_total - year_top_sum;
    const has_other = month_other > 0 or year_other > 0;
    const total_rows = top_langs.items.len + @as(usize, if (has_other) 1 else 0);

    var month_bar: std.ArrayList(u8) = .empty;
    var year_bar: std.ArrayList(u8) = .empty;
    var rows: std.ArrayList(u8) = .empty;

    const month_total_f: f64 = @floatFromInt(month.languages_total);
    const year_total_f: f64 = @floatFromInt(year.languages_total);

    for (top_langs.items, 0..) |lang, i| {
        const is_last = (i + 1 == total_rows);
        const color = language_colors.get(lang) orelse "#8b949e";
        const escaped_lang = try xmlEscape(a, lang);
        const m_size = month.languages.get(lang) orelse 0;
        const y_size = year.languages.get(lang) orelse 0;

        if (m_size > 0 and month.languages_total > 0) {
            const pct = 100.0 * @as(f64, @floatFromInt(m_size)) / month_total_f;
            try month_bar.print(a,
                \\<span class="segment" style="background-color: {s}; width: {d:.3}%;"></span>
            , .{ color, pct });
        }
        if (y_size > 0 and year.languages_total > 0) {
            const pct = 100.0 * @as(f64, @floatFromInt(y_size)) / year_total_f;
            try year_bar.print(a,
                \\<span class="segment" style="background-color: {s}; width: {d:.3}%;"></span>
            , .{ color, pct });
        }

        const m_fmt = try formatPercent(a, m_size, month.languages_total);
        const y_fmt = try formatPercent(a, y_size, year.languages_total);
        try rows.print(a,
            \\<div class="lang-cell"><span class="dot" style="background-color: {s};"></span><span class="lang">{s}</span></div>
            \\<div class="val col-30{s}{s}">{s}</div>
            \\<div class="val col-12{s}">{s}</div>
            \\
        , .{
            color,
            escaped_lang,
            if (is_last) " last" else "",
            if (m_fmt.empty) " muted" else "",
            m_fmt.text,
            if (y_fmt.empty) " muted" else "",
            y_fmt.text,
        });
    }

    if (has_other) {
        if (month_other > 0 and month.languages_total > 0) {
            const pct = 100.0 * @as(f64, @floatFromInt(month_other)) / month_total_f;
            try month_bar.print(a,
                \\<span class="segment other" style="width: {d:.3}%;"></span>
            , .{pct});
        }
        if (year_other > 0 and year.languages_total > 0) {
            const pct = 100.0 * @as(f64, @floatFromInt(year_other)) / year_total_f;
            try year_bar.print(a,
                \\<span class="segment other" style="width: {d:.3}%;"></span>
            , .{pct});
        }
        const m_fmt = try formatPercent(a, month_other, month.languages_total);
        const y_fmt = try formatPercent(a, year_other, year.languages_total);
        try rows.print(a,
            \\<div class="lang-cell"><span class="dot other"></span><span class="lang other">Other</span></div>
            \\<div class="val col-30 last muted">{s}</div>
            \\<div class="val col-12 muted">{s}</div>
            \\
        , .{ m_fmt.text, y_fmt.text });
    }

    return .{
        .month_bar = month_bar.items,
        .year_bar = year_bar.items,
        .rows = rows.items,
    };
}

test "xmlEscape escapes SVG special characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const escaped = try xmlEscape(arena.allocator(), "C++ & <C#> \"'\"");
    try std.testing.expectEqualStrings(
        "C++ &amp; &lt;C#&gt; &quot;&#39;&quot;",
        escaped,
    );
}

test "languageComparison aligns top languages and groups other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var colors: std.array_hash_map.String([]const u8) = try .init(a, &.{}, &.{});
    try colors.put(a, "TypeScript", "#3178c6");
    try colors.put(a, "Python", "#3572A5");
    try colors.put(a, "Rust", "#dea584");

    var month: Window = try .init(a);
    try month.languages.put(a, "TypeScript", 60);
    try month.languages.put(a, "Python", 40);
    month.languages_total = 100;
    month.commits = 5;

    var year: Window = try .init(a);
    try year.languages.put(a, "TypeScript", 50);
    try year.languages.put(a, "Python", 25);
    try year.languages.put(a, "Rust", 25);
    year.languages_total = 100;
    year.commits = 20;

    const cmp = try languageComparison(a, month, year, colors);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "TypeScript") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "60.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "50.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "Rust") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "—") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.rows, "Other") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.month_bar, "#dea584") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmp.year_bar, "#dea584") != null);
}
