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

/// Returns the lines changed in each commit by the user. The result is
/// allocated with `gpa`, which should be an arena.
pub fn getLinesChanged(
    gpa: std.mem.Allocator,
    io: std.Io,
    login: []const u8,
    token: []const u8,
    repo: []const u8,
    emails: []const []const u8,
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

    const email_args = try allocator.alloc([]const u8, emails.len * 2);
    for (emails, 0..) |email, i| {
        email_args[i * 2] = "--author";
        email_args[i * 2 + 1] = email;
    }
    const log_args = try std.mem.concat(allocator, []const u8, &.{
        &.{
            "git",
            "-C",
            repo_path,
            "log",
            "--numstat",
            "--pretty=tformat:@%ct",
        },
        email_args,
    });
    const log = try std.process.run(allocator, io, .{ .argv = log_args });
    switch (log.term) {
        .exited => |v| if (v != 0) return error.LogFailed,
        else => return error.LogFailed,
    }

    // Output is a "@<commit timestamp>" line for each commit, followed by
    // "<additions>\t<deletions>\t<path>" lines for each file it changed
    var commits: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeScalar(u8, log.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '@') {
            const timestamp = std.fmt.parseInt(
                i64,
                std.mem.trim(u8, line[1..], " \r"),
                10,
            ) catch continue;
            try commits.append(gpa, .{ .timestamp = timestamp });
            continue;
        }
        if (commits.items.len == 0) continue;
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
