const std = @import("std");
const version = @import("options").version;

const argparse = @import("argparse.zig");
const glob = @import("glob.zig");
const render = @import("render.zig");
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
const embedded_strip_template = @embedFile("templates/strip.svg");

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
    strip_output_file: ?[]const u8 = null,
    overview_template: ?[]const u8 = null,
    languages_template: ?[]const u8 = null,
    strip_template: ?[]const u8 = null,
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
    var month: render.Window = try .init(allocator);
    defer month.deinit(allocator);
    var year: render.Window = try .init(allocator);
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
        const updated = try render.formatDate(a, stats.generated_at);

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
                    .name = try render.xmlEscape(a, stats.name),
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

        const langs = try render.languageComparison(a, month, year, language_colors);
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
                    .month_bar = langs.month_bar,
                    .year_bar = langs.year_bar,
                    .language_rows = langs.rows,
                },
            ),
        );

        const strip = try render.languageStrip(a, month, language_colors);
        try writeFile(
            io,
            args.strip_output_file orelse "strip.svg",
            try templateFill(
                a,
                if (args.strip_template) |template|
                    try readFile(a, io, template)
                else
                    embedded_strip_template,
                .{
                    .updated = updated,
                    .month_commits = month.commits,
                    .month_repos = month.repos,
                    .strip_bar = strip.bar,
                    .strip_legend = strip.legend,
                },
            ),
        );
    }
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("git.zig"));
    std.testing.refAllDecls(@import("github.zig"));
    std.testing.refAllDecls(@import("render.zig"));
    std.testing.refAllDecls(@import("repository.zig"));
    std.testing.refAllDecls(Statistics);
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
