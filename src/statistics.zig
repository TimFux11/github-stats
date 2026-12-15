const std = @import("std");
const git = @import("git.zig");
const HttpClient = @import("http_client.zig");
const github = @import("github.zig");
const repository_zig = @import("repository.zig");

repositories: []Repository,
user: []const u8,
name: []const u8,
emails: [][]const u8,
/// Unix timestamp (seconds) that the time windows are measured from
generated_at: i64 = 0,

const Statistics = @This();

pub const Period = repository_zig.Period;
const Repository = repository_zig.Repository;

pub const RepoAuthorAlias = struct {
    repo: []const u8,
    email: []const u8,
};

/// Parses comma/whitespace-separated `owner/repo=email` pairs.
pub fn parseRepoAuthorAliases(
    allocator: std.mem.Allocator,
    raw: []const u8,
) ![]RepoAuthorAlias {
    var list: std.ArrayList(RepoAuthorAlias) = .empty;
    errdefer list.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, raw, " ,\t\r\n|\"'\x00");
    while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const repo = std.mem.trim(u8, entry[0..eq], " ");
        const email = std.mem.trim(u8, entry[eq + 1 ..], " ");
        if (repo.len == 0 or email.len == 0) continue;
        try list.append(allocator, .{ .repo = repo, .email = email });
    }
    return try list.toOwnedSlice(allocator);
}

pub fn init(
    client: *HttpClient,
    allocator: std.mem.Allocator,
    io: std.Io,
    max_retries: ?usize,
    exclude_repos: []const []const u8,
    repo_author_aliases: []const RepoAuthorAlias,
) !Statistics {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const now = std.Io.Clock.real.now(io).toSeconds();
    var self: Statistics = try getRepos(
        allocator,
        &arena,
        client,
        now,
        exclude_repos,
    );
    errdefer self.deinit(allocator);
    try self.getLinesChanged(&arena, io, client, max_retries, repo_author_aliases);
    return self;
}

pub fn initFromJson(allocator: std.mem.Allocator, s: []const u8) !Statistics {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const parsed = try std.json.parseFromSliceLeaky(
        Statistics,
        arena.allocator(),
        s,
        .{ .ignore_unknown_fields = true },
    );
    return try deepcopy(allocator, parsed);
}

pub fn deinit(self: Statistics, allocator: std.mem.Allocator) void {
    for (self.repositories) |repository| {
        repository.deinit(allocator);
    }
    allocator.free(self.repositories);
    allocator.free(self.user);
    allocator.free(self.name);
    for (self.emails) |email| {
        allocator.free(email);
    }
    allocator.free(self.emails);
}


fn getRepos(
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    client: *HttpClient,
    now: i64,
    exclude_repos: []const []const u8,
) !Statistics {
    var result: Statistics = .{
        .user = undefined,
        .name = undefined,
        .emails = undefined,
        .repositories = undefined,
        .generated_at = now,
    };
    var repositories: std.ArrayList(Repository) =
        try .initCapacity(allocator, 32);
    errdefer {
        for (repositories.items) |repo| {
            repo.deinit(allocator);
        }
        repositories.deinit(allocator);
    }
    var seen: std.StringHashMap(usize) = .init(arena.allocator());
    defer seen.deinit();

    const info = try github.getBasicInfo(client, arena);
    if (info.name) |n| {
        std.log.info("Getting data for {s} ({s})...", .{ n, info.user });
    } else {
        std.log.info("Getting data for user {s}...", .{info.user});
    }

    result.user = try allocator.dupe(u8, info.user);
    errdefer allocator.free(result.user);
    result.name = try allocator.dupe(u8, info.name orelse info.user);
    errdefer allocator.free(result.name);

    result.emails = try allocator.alloc([]const u8, info.emails.len);
    errdefer allocator.free(result.emails);
    for (result.emails, info.emails, 0..) |*dest, src, i| {
        errdefer {
            for (result.emails[0..i]) |email| {
                allocator.free(email);
            }
        }
        dest.* = try allocator.dupe(u8, src);
    }
    errdefer {
        for (result.emails) |email| {
            allocator.free(email);
        }
    }

    const context: github.Context = .{
        .allocator = allocator,
        .arena = arena,
        .client = client,
        .user = info.user,
        .exclude_repos = exclude_repos,
        .seen = &seen,
        .repositories = &repositories,
    };
    // Query the 12-month and 30-day UTC calendar windows independently.
    // If either hits GitHub's 100-repo cap, getReposInRange splits on
    // disjoint UTC calendar days so no boundary day is ever double-counted.
    const today_end = repository_zig.todayEnd(now);
    try github.getReposInRange(
        context,
        repository_zig.yearStart(now),
        today_end,
        .year,
    );
    try github.getReposInRange(
        context,
        repository_zig.monthStart(now),
        today_end,
        .month,
    );

    result.repositories = try repositories.toOwnedSlice(allocator);
    std.sort.pdq(Repository, result.repositories, {}, struct {
        pub fn lessThanFn(_: void, lhs: Repository, rhs: Repository) bool {
            return rhs.year.commits < lhs.year.commits;
        }
    }.lessThanFn);

    return result;
}

fn getLinesChanged(
    self: *Statistics,
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    client: *HttpClient,
    max_retries: ?usize,
    repo_author_aliases: []const RepoAuthorAlias,
) !void {
    const allocator = arena.allocator();
    const git_since = repository_zig.yearStart(self.generated_at) - repository_zig.day;
    const T = struct {
        repo: *Repository,
        delay: i64,
        timestamp: i64,
        retries: usize,
    };
    var q: std.PriorityQueue(T, void, struct {
        pub fn compareFn(_: void, lhs: T, rhs: T) std.math.Order {
            return std.math.order(lhs.timestamp, rhs.timestamp);
        }
    }.compareFn) = .empty;
    defer q.deinit(allocator);
    for (self.repositories) |*repo| {
        var extra_emails: std.ArrayList([]const u8) = .empty;
        for (repo_author_aliases) |alias| {
            if (std.ascii.eqlIgnoreCase(alias.repo, repo.name)) {
                try extra_emails.append(allocator, alias.email);
            }
        }
        if (extra_emails.items.len > 0) {
            var all_emails: std.ArrayList([]const u8) = .empty;
            try all_emails.appendSlice(allocator, self.emails);
            try all_emails.appendSlice(allocator, extra_emails.items);
            std.log.info(
                "Cloning {s} to count commits and lines with author aliases...",
                .{repo.name},
            );
            const commits = try git.getLinesChanged(
                allocator,
                io,
                self.user,
                client.token,
                repo.name,
                all_emails.items,
                git_since,
            );
            repo.month = .{};
            repo.year = .{};
            for (commits) |commit| {
                repo.addCommitAt(
                    self.generated_at,
                    commit.timestamp,
                    commit.additions,
                    commit.deletions,
                );
            }
            std.log.info(
                "Got {d} commits (+{d}/-{d} lines) in last year for {s}",
                .{ repo.year.commits, repo.year.additions, repo.year.deletions, repo.name },
            );
            continue;
        }
        try q.push(allocator, .{
            .repo = repo,
            .delay = 2,
            .timestamp = std.Io.Clock.real.now(io).toSeconds(),
            .retries = 0,
        });
    }
    while (q.pop()) |_item| {
        var item = _item;
        const now = std.Io.Clock.real.now(io).toSeconds();
        if (item.timestamp > now) {
            const delay = item.timestamp - now;
            std.log.debug("Sleeping for {d}s. Waiting for {d} repo{s}.", .{
                delay,
                q.count() + 1,
                if (q.count() + 1 != 1) "s" else "",
            });
            try io.sleep(.fromSeconds(delay), .real);
        }
        switch (try item.repo.getLinesChanged(
            arena,
            client,
            self.user,
            self.generated_at,
        )) {
            .ok => {},
            .retry => {
                item.retries += 1;
                item.delay = @min(@as(i64, 8), 2 + @as(i64, @intCast(item.retries)));
                item.timestamp =
                    std.Io.Clock.real.now(io).toSeconds() + item.delay;
                if (max_retries) |max| {
                    if (item.retries <= max) {
                        try q.push(allocator, item);
                    } else {
                        std.log.warn(
                            "Falling back to git clone for {s} after {d} retries.",
                            .{ item.repo.logName(), max },
                        );
                        const commits = try git.getLinesChanged(
                            allocator,
                            io,
                            self.user,
                            client.token,
                            item.repo.name,
                            self.emails,
                            git_since,
                        );
                        item.repo.month.additions = 0;
                        item.repo.month.deletions = 0;
                        item.repo.year.additions = 0;
                        item.repo.year.deletions = 0;
                        for (commits) |commit| {
                            item.repo.addAt(
                                self.generated_at,
                                commit.timestamp,
                                commit.additions,
                                commit.deletions,
                            );
                        }
                        std.log.info("Got +{d}/-{d} lines in the last year by {s} in {s}", .{
                            item.repo.year.additions,
                            item.repo.year.deletions,
                            self.user,
                            item.repo.name,
                        });
                    }
                } else {
                    try q.push(allocator, item);
                }
            },
            .failed => return error.RequestFailed,
        }
    }
}

test "parseRepoAuthorAliases parses repo=email entries" {
    const aliases = try parseRepoAuthorAliases(
        std.testing.allocator,
        "TimFux11/claude-plugins=t@x, TimFux11/other=me@example.com badentry",
    );
    defer std.testing.allocator.free(aliases);
    try std.testing.expectEqual(@as(usize, 2), aliases.len);
    try std.testing.expectEqualStrings("TimFux11/claude-plugins", aliases[0].repo);
    try std.testing.expectEqualStrings("t@x", aliases[0].email);
    try std.testing.expectEqualStrings("TimFux11/other", aliases[1].repo);
    try std.testing.expectEqualStrings("me@example.com", aliases[1].email);
}

// May not correctly free memory if there are errors during copying
fn deepcopy(a: std.mem.Allocator, o: anytype) !@TypeOf(o) {
    return switch (@typeInfo(@TypeOf(o))) {
        .pointer => |p| switch (p.size) {
            .slice => v: {
                const result = try a.dupe(p.child, o);
                errdefer a.free(result);
                for (o, result) |src, *dest| {
                    dest.* = try deepcopy(a, src);
                }
                break :v result;
            },
            // Only slices in this struct
            else => comptime unreachable,
        },
        .@"struct" => |s| v: {
            var result = o;
            inline for (s.fields) |field| {
                @field(result, field.name) =
                    try deepcopy(a, @field(o, field.name));
            }
            break :v result;
        },
        .optional => if (o) |v| try deepcopy(a, v) else null,
        else => o,
    };
}
