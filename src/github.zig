//! GitHub API queries for user info and per-repository commit counts
const std = @import("std");
const HttpClient = @import("http_client.zig");
const repository_zig = @import("repository.zig");
const Repository = repository_zig.Repository;
const Language = repository_zig.Language;
const month_seconds = repository_zig.month_seconds;
const year_seconds = repository_zig.year_seconds;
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
        } } },
        arena.allocator(),
        response.body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    )).data.viewer;

    std.log.info("Getting contributor emails...", .{});
    const email_response =
        try client.rest("https://api.github.com/user/emails");
    defer client.allocator.free(email_response.body);
    var emails: [][]const u8 = &.{};
    if (email_response.status == .ok) {
        const parsed_emails = (try std.json.parseFromSliceLeaky(
            []struct { email: []const u8 },
            arena.allocator(),
            email_response.body,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ));
        if (parsed_emails.len > 0) {
            emails = try arena.allocator().alloc([]const u8, parsed_emails.len);
            for (parsed_emails, emails) |src, *dest| {
                dest.* = src.email;
            }
        }
    } else {
        std.log.err("Failed to get user emails. " ++
            "Token may be missing `user:email` permission.", .{});
    }
    if (emails.len == 0) {
        emails = try arena.allocator().alloc([]const u8, 1);
        emails[0] = try std.fmt.allocPrint(
            arena.allocator(),
            "{s}@users.noreply.github.com",
            .{parsed.login},
        );
    }

    return .{
        .user = parsed.login,
        .name = parsed.name,
        .emails = emails,
    };
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    client: *HttpClient,
    user: []const u8,
    /// Maps repository name to its index in `repositories`
    seen: *std.StringHashMap(usize),
    repositories: *std.ArrayList(Repository),
};

/// Collects commit counts for repositories the user owns between `from` and
/// `to`. Commits are always counted towards the yearly window, and also
/// towards the monthly window if `in_month` is set.
pub fn getReposInRange(
    context: Context,
    from: i64,
    to: i64,
    in_month: bool,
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
        std.log.warn(
            "100 or more repos returned between {s} and {s}. " ++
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
        repository.year.commits += x.contributions.totalCount;
        if (in_month) {
            repository.month.commits += x.contributions.totalCount;
        }
    }
}
