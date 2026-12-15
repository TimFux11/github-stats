//! GitHub API queries for user info and per-repository commit counts
const std = @import("std");
const glob = @import("glob.zig");
const HttpClient = @import("http_client.zig");
const repository_zig = @import("repository.zig");
const Repository = repository_zig.Repository;
const Language = repository_zig.Language;

pub const TargetWindow = enum {
    month,
    year,
};

fn splitCalendarRange(from: i64, to: i64) ?struct {
    left_end: i64,
    right_start: i64,
} {
    const from_day = repository_zig.utcDayStart(from);
    const to_day = repository_zig.utcDayStart(to);
    if (to_day <= from_day) return null;
    const span_days = @divExact(to_day - from_day, repository_zig.day);
    const left_end = from_day +
        @divTrunc(span_days, 2) * repository_zig.day +
        repository_zig.day - 1;
    return .{
        .left_end = left_end,
        .right_start = left_end + 1,
    };
}
/// Formats a Unix timestamp as an ISO 8601 date-time for the GraphQL API
fn isoTimestamp(allocator: std.mem.Allocator, t: i64) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(t) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = es.getDaySeconds();
    return std.fmt.allocPrint(
        allocator,
        "{d}-{d:02}-{d:02}T{d:02}:{d:02}:{d:02}Z",
        .{
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        },
    );
}

pub fn getBasicInfo(client: *HttpClient, arena: *std.heap.ArenaAllocator) !struct {
    user: []const u8,
    name: ?[]const u8,
    emails: [][]const u8,
} {
    std.log.info("Getting user info...", .{});
    const response = try client.graphql(
        \\query {
        \\  viewer {
        \\    login
        \\    name
        \\    databaseId
        \\  }
        \\}
    , null);
    defer client.allocator.free(response.body);
    if (response.status != .ok) {
        std.log.err(
            "Failed to get user info ({?s})",
            .{response.status.phrase()},
        );
        return error.RequestFailed;
    }
    const parsed = (try std.json.parseFromSliceLeaky(
        struct { data: struct { viewer: struct {
            login: []const u8,
            name: ?[]const u8,
            databaseId: ?u64 = null,
        } } },
        arena.allocator(),
        response.body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    )).data.viewer;

    std.log.info("Getting contributor emails...", .{});
    const email_response =
        try client.rest("https://api.github.com/user/emails");
    defer client.allocator.free(email_response.body);
    var email_list: std.ArrayList([]const u8) = .empty;
    if (email_response.status == .ok) {
        const parsed_emails = (try std.json.parseFromSliceLeaky(
            []struct { email: []const u8 },
            arena.allocator(),
            email_response.body,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ));
        for (parsed_emails) |src| {
            try appendUniqueEmail(arena.allocator(), &email_list, src.email);
        }
    } else {
        std.log.err("Failed to get user emails. " ++
            "Token may be missing `user:email` permission.", .{});
    }
    // Always include GitHub's standard noreply addresses so git attribution
    // matches web-flow / private-email commits too.
    try appendUniqueEmail(
        arena.allocator(),
        &email_list,
        try std.fmt.allocPrint(
            arena.allocator(),
            "{s}@users.noreply.github.com",
            .{parsed.login},
        ),
    );
    if (parsed.databaseId) |db_id| {
        try appendUniqueEmail(
            arena.allocator(),
            &email_list,
            try std.fmt.allocPrint(
                arena.allocator(),
                "{d}+{s}@users.noreply.github.com",
                .{ db_id, parsed.login },
            ),
        );
    }

    return .{
        .user = parsed.login,
        .name = parsed.name,
        .emails = email_list.items,
    };
}

fn appendUniqueEmail(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    email: []const u8,
) !void {
    for (list.items) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, email)) return;
    }
    try list.append(allocator, email);
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    client: *HttpClient,
    user: []const u8,
    exclude_repos: []const []const u8,
    /// Maps repository name to its index in `repositories`
    seen: *std.StringHashMap(usize),
    repositories: *std.ArrayList(Repository),
};

/// Collects commit counts for repositories the user owns between `from` and
/// `to` into `target`. If GitHub's 100-repository cap is hit, splits into
/// disjoint UTC calendar-day subranges so boundary days are never double-counted.
pub fn getReposInRange(
    context: Context,
    from: i64,
    to: i64,
    target: TargetWindow,
) !void {
    const a = context.arena.allocator();
    const from_s = try isoTimestamp(a, from);
    const to_s = try isoTimestamp(a, to);
    std.log.info("Getting data from {s} to {s}...", .{ from_s, to_s });
    const response = try context.client.graphql(
        \\query ($from: DateTime, $to: DateTime) {
        \\  viewer {
        \\    contributionsCollection(from: $from, to: $to) {
        \\      commitContributionsByRepository(maxRepositories: 100) {
        \\        contributions {
        \\          totalCount
        \\        }
        \\        repository {
        \\          nameWithOwner
        \\          owner {
        \\            login
        \\          }
        \\          isFork
        \\          isPrivate
        \\          languages(
        \\              first: 100,
        \\              orderBy: { direction: DESC, field: SIZE }
        \\          ) {
        \\            edges {
        \\              size
        \\              node {
        \\                name
        \\                color
        \\              }
        \\            }
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\}
    ,
        .{ .from = from_s, .to = to_s },
    );
    defer context.client.allocator.free(response.body);
    if (response.status != .ok) {
        std.log.err(
            "Failed to get data from {s} to {s} ({?s})",
            .{ from_s, to_s, response.status.phrase() },
        );
        return error.RequestFailed;
    }
    const by_repo = (try std.json.parseFromSliceLeaky(
        struct { data: struct { viewer: struct {
            contributionsCollection: struct {
                commitContributionsByRepository: []struct {
                    contributions: struct { totalCount: u32 },
                    repository: struct {
                        nameWithOwner: []const u8,
                        owner: struct { login: []const u8 },
                        isFork: bool,
                        isPrivate: bool,
                        languages: ?struct {
                            edges: ?[]struct {
                                size: u32,
                                node: struct {
                                    name: []const u8,
                                    color: ?[]const u8,
                                },
                            },
                        },
                    },
                },
            },
        } } },
        a,
        response.body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    )).data.viewer.contributionsCollection.commitContributionsByRepository;
    std.log.info("Parsed {d} repositories", .{by_repo.len});
    if (by_repo.len >= 100) {
        if (splitCalendarRange(from, to)) |split| {
            try getReposInRange(context, from, split.left_end, target);
            try getReposInRange(context, split.right_start, to, target);
            return;
        }
        std.log.warn(
            "100 or more repos returned on a single UTC day ({s}..{s}). " ++
                "Some data may be omitted due to GitHub API limitations.",
            .{ from_s, to_s },
        );
    }

    for (by_repo) |x| {
        const raw_repo = x.repository;
        // Only count repositories the user owns, and skip forks, since most
        // of the code in a fork was written by someone else
        if (!std.ascii.eqlIgnoreCase(raw_repo.owner.login, context.user)) {
            std.log.debug("Skipping {s} (not owned)", .{raw_repo.nameWithOwner});
            continue;
        }
        if (raw_repo.isFork) {
            std.log.debug("Skipping {s} (fork)", .{raw_repo.nameWithOwner});
            continue;
        }
        if (glob.matchAny(context.exclude_repos, raw_repo.nameWithOwner)) {
            std.log.debug("Skipping {s} (excluded)", .{raw_repo.nameWithOwner});
            continue;
        }

        const index = context.seen.get(raw_repo.nameWithOwner) orelse index: {
            var repository = Repository{
                .name = try context.allocator.dupe(u8, raw_repo.nameWithOwner),
                .private = raw_repo.isPrivate,
                .languages = null,
                .views = 0,
            };
            errdefer repository.deinit(context.allocator);
            if (raw_repo.languages) |repo_languages| {
                if (repo_languages.edges) |raw_languages| {
                    var languages: std.ArrayList(Language) =
                        try .initCapacity(context.allocator, raw_languages.len);
                    errdefer {
                        for (languages.items) |l| l.deinit(context.allocator);
                        languages.deinit(context.allocator);
                    }
                    for (raw_languages) |raw| {
                        const name = try context.allocator.dupe(u8, raw.node.name);
                        errdefer context.allocator.free(name);
                        const color = if (raw.node.color) |color|
                            try context.allocator.dupe(u8, color)
                        else
                            null;
                        languages.appendAssumeCapacity(.{
                            .name = name,
                            .size = raw.size,
                            .color = color,
                        });
                    }
                    repository.languages =
                        try languages.toOwnedSlice(context.allocator);
                }
            }

            std.log.info("Getting views for {s}...", .{raw_repo.nameWithOwner});
            const views_response = try context.client.rest(
                try std.mem.concat(a, u8, &.{
                    "https://api.github.com/repos/",
                    raw_repo.nameWithOwner,
                    "/traffic/views",
                }),
            );
            defer context.client.allocator.free(views_response.body);
            if (views_response.status == .ok) {
                repository.views = (try std.json.parseFromSliceLeaky(
                    struct { count: u32 },
                    a,
                    views_response.body,
                    .{ .ignore_unknown_fields = true },
                )).count;
            } else {
                std.log.info(
                    "Failed to get views for {s} ({?s})",
                    .{ raw_repo.nameWithOwner, views_response.status.phrase() },
                );
            }

            // Reserve space first so the repository can't be both freed by
            // the errdefer above and owned by the list
            try context.repositories.ensureUnusedCapacity(context.allocator, 1);
            try context.seen.ensureUnusedCapacity(1);
            const i = context.repositories.items.len;
            context.repositories.appendAssumeCapacity(repository);
            context.seen.putAssumeCapacityNoClobber(repository.name, i);
            break :index i;
        };

        const repository = &context.repositories.items[index];
        switch (target) {
            .year => repository.year.commits += x.contributions.totalCount,
            .month => repository.month.commits += x.contributions.totalCount,
        }
    }
}

test "splitCalendarRange produces disjoint contiguous UTC day ranges" {
    const day = repository_zig.day;
    const d0 = repository_zig.utcDayStart(1797313961);
    // 2-day range splits into day 0 and day 1
    const s2 = splitCalendarRange(d0, d0 + 2 * day - 1).?;
    try std.testing.expectEqual(d0 + day - 1, s2.left_end);
    try std.testing.expectEqual(d0 + day, s2.right_start);
    // Single day cannot be split further
    try std.testing.expectEqual(@as(?@TypeOf(s2), null), splitCalendarRange(d0, d0 + day - 1));
    // 365-day range splits into disjoint halves covering all 365 days
    const y_start = repository_zig.yearStart(1797313961);
    const y_end = repository_zig.todayEnd(1797313961);
    const sy = splitCalendarRange(y_start, y_end).?;
    try std.testing.expectEqual(sy.left_end + 1, sy.right_start);
    try std.testing.expect(repository_zig.utcDayStart(sy.left_end) < repository_zig.utcDayStart(sy.right_start));
}
