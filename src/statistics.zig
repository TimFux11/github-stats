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
const month_seconds = repository_zig.month_seconds;
const year_seconds = repository_zig.year_seconds;

pub fn init(
    client: *HttpClient,
    allocator: std.mem.Allocator,
    io: std.Io,
    max_retries: ?usize,
) !Statistics {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const now = std.Io.Clock.real.now(io).toSeconds();
    var self: Statistics = try getRepos(allocator, &arena, client, now);
    errdefer self.deinit(allocator);
    try self.getLinesChanged(&arena, io, client, max_retries);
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
        .seen = &seen,
        .repositories = &repositories,
    };
    // The last month is its own request. The rest of the year is split into
    // smaller chunks so that no request hits the 100 repository limit.
    const month_start = now - month_seconds;
    try github.getReposInRange(context, month_start, now, true);
    const chunks = 5;
    const year_start = now - year_seconds;
    const chunk_seconds = @divTrunc(month_start - year_start, chunks);
    for (0..chunks) |i| {
        const from = year_start + chunk_seconds * @as(i64, @intCast(i));
        const to = if (i == chunks - 1) month_start else from + chunk_seconds;
        try github.getReposInRange(context, from, to, false);
    }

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
) !void {
    const allocator = arena.allocator();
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
        try q.push(allocator, .{
            .repo = repo,
            .delay = 0,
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
            // If we're hitting rate limits on this API, just clone the repo
            // locally to compute lines changed
            // https://docs.github.com/en/rest/using-the-rest-api/troubleshooting-the-rest-api?apiVersion=2026-03-10#rate-limit-errors
            .accepted, .forbidden, .too_many_requests => {
                item.timestamp =
                    std.Io.Clock.real.now(io).toSeconds() + item.delay;
                // Note: this actually works way better with a very short delay,
                // hence no exponential backoff
                const random: std.Random.IoSource = .{ .io = io };
                item.delay = random.interface().intRangeAtMost(i64, 0, 4);
                item.retries += 1;
                if (max_retries) |max| {
                    if (item.retries <= max) {
                        try q.push(allocator, item);
                    } else {
                        std.log.info(
                            "Cloning {s} to get lines changed...",
                            .{item.repo.name},
                        );
                        const commits = git.getLinesChanged(
                            arena.allocator(),
                            io,
                            self.user,
                            client.token,
                            item.repo.name,
                            self.emails,
                        ) catch |e| switch (e) {
                            error.GitNotInstalled => &.{},
                            else => return e,
                        };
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
            else => |status| {
                std.log.info(
                    "Failed to get contribution data for {s} ({?s})",
                    .{ item.repo.name, status.phrase() },
                );
                std.log.err(
                    "Request failed with response {?s}",
                    .{status.phrase()},
                );
                return error.RequestFailed;
            },
        }
    }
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
