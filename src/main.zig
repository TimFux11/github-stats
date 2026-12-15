const std = @import("std");
const version = @import("options").version;

const argparse = @import("argparse.zig");
const glob = @import("glob.zig");
const templateFill = @import("template.zig").fill;

const HttpClient = @import("http_client.zig");
const Statistics = @import("statistics.zig");

pub const std_options: std.Options = .{
    .logFn = logFn,
    // Even though we change it later, this is necessary to ensure that debug
    // logs aren't stripped in release builds.
    .log_level = .debug,
};

var log_level: std.log.Level = .warn;

fn logFn(
    comptime message_level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@intFromEnum(message_level) <= @intFromEnum(log_level)) {
        std.log.defaultLog(message_level, scope, format, args);
    }
}

const embedded_overview_template = @embedFile("templates/overview.svg");
const embedded_languages_template = @embedFile("templates/languages.svg");

const Args = struct {
    access_token: ?[]const u8 = null,
    json_input_file: ?[]const u8 = null,
    json_output_file: ?[]const u8 = null,
    silent: bool = false,
    debug: bool = false,
    verbose: bool = false,
    exclude_repos: ?[]const u8 = null,
    exclude_langs: ?[]const u8 = null,
    exclude_private: bool = false,
    repo_author_aliases: ?[]const u8 = null,
    overview_output_file: ?[]const u8 = null,
    languages_output_file: ?[]const u8 = null,
    overview_template: ?[]const u8 = null,
    languages_template: ?[]const u8 = null,
    max_retries: ?usize = 25,
    version: bool = false,
    dump_overview_template: ?[]const u8 = null,
    dump_languages_template: ?[]const u8 = null,

    const Self = @This();

    pub fn init(main_init: std.process.Init) !Self {
        return try argparse.parse(main_init, Self, struct {
            fn errorCheck(a: Self, stderr: *std.Io.Writer) !bool {
                if ((a.access_token == null or a.access_token.?.len == 0) and
                    a.json_input_file == null and !a.version)
                {
                    try stderr.print(
                        "You must pass an input file or a GitHub token.\n",
                        .{},
                    );
                    return false;
                }
                return true;
            }
        }.errorCheck);
    }

    pub fn deinit(self: Self, allocator: std.mem.Allocator) void {
        inline for (@typeInfo(Self).@"struct".fields) |field| {
            switch (@typeInfo(field.type)) {
                .optional => |optional| {
                    switch (@typeInfo(optional.child)) {
                        .pointer => |pointer| switch (pointer.size) {
                            .slice => if (@field(self, field.name)) |p|
                                allocator.free(p),
                            else => comptime unreachable,
                        },
                        .bool, .int => {},
                        else => comptime unreachable,
                    }
                },
                .pointer => |p| switch (p.size) {
                    .slice => allocator.free(@field(self, field.name)),
                    else => comptime unreachable,
                },
                .bool, .int => {},
                else => comptime unreachable,
            }
        }
    }
};

/// Aggregate statistics for one time window
const Window = struct {
    commits: u64 = 0,
    additions: u64 = 0,
    deletions: u64 = 0,
    repos: u64 = 0,
    languages: std.array_hash_map.String(u64),
    languages_total: u64 = 0,

    fn init(allocator: std.mem.Allocator) !Window {
        return .{ .languages = try .init(allocator, &.{}, &.{}) };
    }

    fn deinit(self: *Window, allocator: std.mem.Allocator) void {
        self.languages.deinit(allocator);
    }

    fn add(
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

    fn sortLanguages(self: *Window) void {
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
fn formatDate(a: std.mem.Allocator, t: i64) ![]const u8 {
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
fn xmlEscape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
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

/// Number of languages named in each legend; the rest are grouped as "Other"
const legend_size = 6;

/// Renders the stacked bar and the legend for one window's languages
fn languageBar(
    a: std.mem.Allocator,
    window: Window,
    language_colors: std.array_hash_map.String([]const u8),
    first_delay: usize,
) !struct { bar: []const u8, legend: []const u8 } {
    if (window.languages_total == 0) {
        return .{
            .bar = "",
            .legend = if (window.commits == 0)
                "<li class=\"empty\">No commits in this period</li>"
            else
                "<li class=\"empty\">No language data</li>",
        };
    }
    var bar: std.ArrayList(u8) = .empty;
    var legend: std.ArrayList(u8) = .empty;
    const total: f64 = @floatFromInt(window.languages_total);
    var other: f64 = 0;
    for (window.languages.keys(), window.languages.values(), 0..) |language, size, i| {
        const percent = 100 * @as(f64, @floatFromInt(size)) / total;
        const color = language_colors.get(language) orelse "#8b949e";
        const escaped_lang = try xmlEscape(a, language);
        if (i < legend_size) {
            try bar.print(a,
                \\<span class="segment" style="background-color: {s}; width: {d:.3}%;"></span>
            , .{ color, percent });
            try legend.print(a,
                \\<li style="animation-delay: {d}ms;"><span class="dot" style="background-color: {s};"></span><span class="lang">{s}</span><span class="percent">{d:.1}%</span></li>
                \\
            , .{ first_delay + i * 80, color, escaped_lang, percent });
        } else {
            other += percent;
        }
    }
    if (other > 0) {
        try bar.print(a,
            \\<span class="segment other" style="width: {d:.3}%;"></span>
        , .{other});
        try legend.print(a,
            \\<li style="animation-delay: {d}ms;"><span class="dot other"></span><span class="lang">Other</span><span class="percent">{d:.1}%</span></li>
            \\
        , .{ first_delay + legend_size * 80, other });
    }
    return .{ .bar = bar.items, .legend = legend.items };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const args = try Args.init(init);
    defer args.deinit(allocator);
    if (args.silent) {
        log_level = .err;
    } else if (args.debug) {
        log_level = .debug;
    } else if (args.verbose) {
        log_level = .info;
    }

    if (args.version) {
        const stdout = std.Io.File.stdout();
        var writer = stdout.writer(io, &.{});
        try writer.interface.print(
            \\GitHub Stats version {s}
            \\https://github.com/jstrieb/github-stats
            \\Created by Jacob Strieb
            \\
        , .{version});
        return;
    }

    if (args.dump_overview_template) |path| {
        try writeFile(io, path, embedded_overview_template);
        return;
    }

    if (args.dump_languages_template) |path| {
        try writeFile(io, path, embedded_languages_template);
        return;
    }

    const exclude_repos =
        if (args.exclude_repos) |exclude|
            try splitList(allocator, exclude, " ,\t\r\n|\"'\x00")
        else
            null;
    defer if (exclude_repos) |exclude| allocator.free(exclude);
    const exclude_langs =
        if (args.exclude_langs) |exclude|
            try splitList(allocator, exclude, ",\t\r\n|\"'\x00")
        else
            null;
    defer if (exclude_langs) |exclude| allocator.free(exclude);

    const repo_author_aliases =
        if (args.repo_author_aliases) |raw|
            try Statistics.parseRepoAuthorAliases(allocator, raw)
        else
            null;
    defer if (repo_author_aliases) |aliases| allocator.free(aliases);

    var stats: Statistics = if (args.json_input_file) |path| stats: {
        const data = try readFile(allocator, io, path);
        defer allocator.free(data);
        break :stats try Statistics.initFromJson(allocator, data);
    } else if (args.access_token) |access_token| stats: {
        std.log.info("Collecting statistics from GitHub API", .{});
        var client: HttpClient = try .init(allocator, io, access_token);
        defer client.deinit();
        break :stats try Statistics.init(
            &client,
            allocator,
            io,
            args.max_retries,
            exclude_repos orelse &.{},
            repo_author_aliases orelse &.{},
        );
    } else unreachable;
    defer stats.deinit(allocator);

    if (args.json_output_file) |path| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        try writeFile(
            io,
            path,
            try std.json.Stringify.valueAlloc(
                arena.allocator(),
                stats,
                .{ .whitespace = .indent_2 },
            ),
        );
    }

    var language_colors: std.array_hash_map.String([]const u8) =
        try .init(allocator, &.{}, &.{});
    defer language_colors.deinit(allocator);
    var month: Window = try .init(allocator);
    defer month.deinit(allocator);
    var year: Window = try .init(allocator);
    defer year.deinit(allocator);
    var views: u64 = 0;
    for (stats.repositories) |repository| {
        if (glob.matchAny(exclude_repos orelse &.{}, repository.name) or
            (args.exclude_private and repository.private))
        {
            continue;
        }
        views += repository.views;
        try month.add(allocator, repository.month, repository.languages, exclude_langs orelse &.{}, &language_colors);
        try year.add(allocator, repository.year, repository.languages, exclude_langs orelse &.{}, &language_colors);
    }
    month.sortLanguages();
    year.sortLanguages();

    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const updated = try formatDate(a, stats.generated_at);

        try writeFile(
            io,
            args.overview_output_file orelse "overview.svg",
            try templateFill(
                a,
                if (args.overview_template) |template|
                    try readFile(a, io, template)
                else
                    embedded_overview_template,
                .{
                    .name = try xmlEscape(a, stats.name),
                    .updated = updated,
                    .views = views,
                    .month_commits = month.commits,
                    .month_additions = month.additions,
                    .month_deletions = month.deletions,
                    .month_repos = month.repos,
                    .year_commits = year.commits,
                    .year_additions = year.additions,
                    .year_deletions = year.deletions,
                    .year_repos = year.repos,
                },
            ),
        );

        const month_bar = try languageBar(a, month, language_colors, 200);
        const year_bar = try languageBar(a, year, language_colors, 600);
        try writeFile(
            io,
            args.languages_output_file orelse "languages.svg",
            try templateFill(
                a,
                if (args.languages_template) |template|
                    try readFile(a, io, template)
                else
                    embedded_languages_template,
                .{
                    .updated = updated,
                    .month_bar = month_bar.bar,
                    .month_legend = month_bar.legend,
                    .year_bar = year_bar.bar,
                    .year_legend = year_bar.legend,
                },
            ),
        );
    }
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("git.zig"));
    std.testing.refAllDecls(@import("github.zig"));
    std.testing.refAllDecls(@import("repository.zig"));
    std.testing.refAllDecls(Statistics);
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

fn readFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) ![]const u8 {
    std.log.info("Reading data from '{s}'", .{path});
    const in =
        if (std.mem.eql(u8, path, "-"))
            std.Io.File.stdin()
        else
            try std.Io.Dir.cwd().openFile(io, path, .{});
    defer if (!std.mem.eql(u8, path, "-")) in.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = in.reader(io, &read_buffer);
    return try (&reader.interface).allocRemaining(allocator, .unlimited);
}

fn writeFile(
    io: std.Io,
    path: []const u8,
    data: []const u8,
) !void {
    std.log.info("Writing data to '{s}'", .{path});
    const out =
        if (std.mem.eql(u8, path, "-"))
            std.Io.File.stdout()
        else
            try std.Io.Dir.cwd().createFile(io, path, .{});
    defer if (!std.mem.eql(u8, path, "-")) out.close(io);
    var write_buffer: [64 * 1024]u8 = undefined;
    var writer = out.writer(io, &write_buffer);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

fn splitList(
    allocator: std.mem.Allocator,
    original: []const u8,
    separators: []const u8,
) ![][]const u8 {
    var list = try std.ArrayList([]const u8).initCapacity(allocator, 16);
    errdefer list.deinit(allocator);
    var iterator = std.mem.tokenizeAny(u8, original, separators);
    while (iterator.next()) |pattern| {
        try list.append(allocator, std.mem.trim(u8, pattern, " "));
    }
    return try list.toOwnedSlice(allocator);
}
