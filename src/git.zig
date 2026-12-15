const std = @import("std");

var is_installed: ?bool = null;

pub fn isInstalled(gpa: std.mem.Allocator, io: std.Io) bool {
    if (is_installed) |v| {
        return v;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = std.process.run(arena.allocator(), io, .{
        .argv = &.{ "git", "--version" },
    }) catch {
        is_installed = false;
        return is_installed.?;
    };
    is_installed = switch (run.term) {
        .exited => |v| v == 0,
        else => false,
    };
    return is_installed.?;
}

pub fn currentCommit(gpa: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (!isInstalled(gpa, io)) return error.GitNotInstalled;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = try std.process.run(arena.allocator(), io, .{
        .argv = &.{ "git", "rev-parse", "HEAD" },
    });
    return try gpa.dupe(u8, run.stdout[0..8]);
}

pub const Commit = struct {
    timestamp: i64,
    additions: u64 = 0,
    deletions: u64 = 0,
};

/// Returns the commits and lines changed by exact author email match since
/// `since` (Unix timestamp). The result is allocated with `gpa`, which should
/// be an arena.
pub fn getLinesChanged(
    gpa: std.mem.Allocator,
    io: std.Io,
    login: []const u8,
    token: []const u8,
    repo: []const u8,
    emails: []const []const u8,
    since: i64,
) ![]Commit {
    if (!isInstalled(gpa, io)) return error.GitNotInstalled;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const repo_path = try std.mem.replaceOwned(u8, allocator, repo, "/", "_");
    const repo_url = try std.fmt.allocPrint(
        allocator,
        "https://{s}:{s}@github.com/{s}.git",
        .{ login, token, repo },
    );
    const clone = try std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "clone",
            "--bare",
            "--filter=blob:limit=1m",
            "--no-tags",
            "--single-branch",
            repo_url,
            repo_path,
        },
    });
    switch (clone.term) {
        .exited => |v| if (v != 0) return error.CloneFailed,
        else => return error.CloneFailed,
    }
    defer std.Io.Dir.cwd().deleteTree(io, repo_path) catch {};

    const since_arg = try std.fmt.allocPrint(allocator, "--since=@{d}", .{since});
    const log = try std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "-C",
            repo_path,
            "log",
            since_arg,
            "--numstat",
            "--pretty=tformat:@%at%x09%ae",
        },
    });
    switch (log.term) {
        .exited => |v| if (v != 0) return error.LogFailed,
        else => return error.LogFailed,
    }

    return try parseGitLog(gpa, log.stdout, emails);
}

fn emailMatches(emails: []const []const u8, candidate: []const u8) bool {
    for (emails) |email| {
        if (std.ascii.eqlIgnoreCase(email, candidate)) return true;
    }
    return false;
}

/// Parses `git log --numstat --pretty=tformat:@%at%x09%ae` output, keeping only
/// commits whose author email exactly matches (case-insensitively) one of
/// `emails`.
pub fn parseGitLog(
    gpa: std.mem.Allocator,
    stdout: []const u8,
    emails: []const []const u8,
) ![]Commit {
    var commits: std.ArrayList(Commit) = .empty;
    var include_current = false;
    var lines = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (line[0] == '@') {
            include_current = false;
            const tab = std.mem.indexOfScalar(u8, line[1..], '\t') orelse continue;
            const ts_str = std.mem.trim(u8, line[1 .. 1 + tab], " ");
            const email = std.mem.trim(u8, line[2 + tab ..], " ");
            if (!emailMatches(emails, email)) continue;
            const timestamp = std.fmt.parseInt(i64, ts_str, 10) catch continue;
            try commits.append(gpa, .{ .timestamp = timestamp });
            include_current = true;
            continue;
        }
        if (!include_current or commits.items.len == 0) continue;
        const commit = &commits.items[commits.items.len - 1];
        var parts = std.mem.tokenizeAny(u8, line, " \t");
        // Binary files show "-" instead of a number
        commit.additions +=
            std.fmt.parseUnsigned(u64, parts.next() orelse "0", 10) catch 0;
        commit.deletions +=
            std.fmt.parseUnsigned(u64, parts.next() orelse "0", 10) catch 0;
    }
    return try commits.toOwnedSlice(gpa);
}

test "parseGitLog matches exact author emails and ignores substring matches" {
    const sample =
        "@1797300000\tt@x\n" ++
        "10\t2\tsrc/a.zig\n" ++
        "-\t-\tassets/img.png\n" ++
        "@1797300100\tcat@xyz.com\n" ++
        "999\t888\tsrc/other.zig\n" ++
        "@1797300200\tTIM@Example.com\n" ++
        "@1797300300\ttim@example.com\n" ++
        "5\t1\tsrc/b.zig\n";
    const commits = try parseGitLog(
        std.testing.allocator,
        sample,
        &.{ "t@x", "tim@example.com" },
    );
    defer std.testing.allocator.free(commits);
    try std.testing.expectEqual(@as(usize, 3), commits.len);
    try std.testing.expectEqual(@as(i64, 1797300000), commits[0].timestamp);
    try std.testing.expectEqual(@as(u64, 10), commits[0].additions);
    try std.testing.expectEqual(@as(u64, 2), commits[0].deletions);
    // Merge commit with no numstat lines still counts with 0/0 lines
    try std.testing.expectEqual(@as(i64, 1797300200), commits[1].timestamp);
    try std.testing.expectEqual(@as(u64, 0), commits[1].additions);
    try std.testing.expectEqual(@as(u64, 0), commits[1].deletions);
    try std.testing.expectEqual(@as(i64, 1797300300), commits[2].timestamp);
    try std.testing.expectEqual(@as(u64, 5), commits[2].additions);
    try std.testing.expectEqual(@as(u64, 1), commits[2].deletions);
}
