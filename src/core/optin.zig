//! "Channels & Roles" -> "Browse Channels". In a server with opt-in channels the
//! member chooses which channels (and whole categories) show in the channel list.
//! The choice lives in the account's per-guild user settings, so every client and
//! device agrees:
//!
//!   * the server's own `flags` has OPT_IN_CHANNELS_ON (1 << 14) when the mode is
//!     on (OPT_IN_CHANNELS_OFF, 1 << 13, switches it back off);
//!   * a channel's override carries `flags` 4096 (1 << 12) while it is followed. On
//!     a category that is the "Follow Category" switch, and its channels count as
//!     followed while it is on. Unfollowing sends `flags: 0` and Discord drops the
//!     override entry when nothing else is set on it.
//!
//! Those values and the PATCH below come from the official client's traffic
//! (`PATCH /users/@me/guilds/settings`, one body for any number of servers).
//! Here is only the pure part: the rule, the checklist model, the request body.
const std = @import("std");
const types = @import("types.zig");
const conta = @import("conta.zig");
const Id = types.Id;

pub const guild_opt_in_off: u32 = 1 << 13;
pub const guild_opt_in_on: u32 = 1 << 14;
pub const channel_opt_in: u32 = 1 << 12;

/// Is the server in opt-in mode for this account?
pub fn modeOn(gs: ?*const conta.GuildSettings) bool {
    const s = gs orelse return false;
    return s.flags & guild_opt_in_on != 0 and s.flags & guild_opt_in_off == 0;
}

pub fn flagsOf(gs: ?*const conta.GuildSettings, id: Id) u32 {
    const s = gs orelse return 0;
    return if (s.override(id)) |o| o.flags else 0;
}

/// Followed on its own (a channel) or "Follow Category" on (a category).
pub fn following(gs: ?*const conta.GuildSettings, id: Id) bool {
    return id != 0 and flagsOf(gs, id) & channel_opt_in != 0;
}

/// May the channel show in the list, as far as the opt-in choice goes? Outside
/// opt-in mode everything does. Categories are judged by their channels (see
/// core/channel_filter.zig), not here.
pub fn shows(gs: ?*const conta.GuildSettings, id: Id, parent: ?Id) bool {
    if (!modeOn(gs)) return true;
    if (following(gs, id)) return true;
    return if (parent) |p| following(gs, p) else false;
}

// --- The checklist -------------------------------------------------------------

/// One line of the Browse Channels list.
pub const Row = struct {
    /// A category (or the "Uncategorised" heading, `id` 0) or a channel.
    id: Id,
    category: bool,
    /// Checked: followed itself, or inside a followed category. On a category,
    /// the "Follow Category" switch.
    checked: bool,
    /// Inside a followed category: it can't be changed until the category is unfollowed.
    locked: bool,
};

/// Builds the list for a server. `src` describes the server's channels in list
/// order (a category row, then its channels, up to the next category row; channels
/// with no category come first): `len() usize`, `id(i) Id`, `isCategory(i) bool`,
/// `parent(i) Id` (0 = none), `viewable(i) bool` (the user may see it) and
/// `matches(i) bool` (the search box; true for all when it is empty).
/// A heading is only listed when something under it is.
pub fn browseRows(gpa: std.mem.Allocator, gs: ?*const conta.GuildSettings, src: anytype, out: *std.ArrayList(Row)) !void {
    var header: ?usize = null; // index in `src` of the open category (null: uncategorised)
    var header_listed = false;
    var i: usize = 0;
    while (i < src.len()) : (i += 1) {
        if (src.isCategory(i)) {
            header = i;
            header_listed = false;
            continue;
        }
        if (!src.viewable(i) or !src.matches(i)) continue;
        if (!header_listed) {
            header_listed = true;
            if (header) |h| {
                const cid = src.id(h);
                try out.append(gpa, .{ .id = cid, .category = true, .checked = following(gs, cid), .locked = false });
            } else try out.append(gpa, .{ .id = 0, .category = true, .checked = false, .locked = false });
        }
        const id = src.id(i);
        const parent = src.parent(i);
        const locked = following(gs, parent);
        try out.append(gpa, .{ .id = id, .category = false, .checked = locked or following(gs, id), .locked = locked });
    }
}

/// How many channels the server has for this user (the badge on "Browse Channels").
pub fn viewableCount(src: anytype) usize {
    var n: usize = 0;
    for (0..src.len()) |i| {
        if (!src.isCategory(i) and src.viewable(i)) n += 1;
    }
    return n;
}

/// How long ago, in the unit a label wants ("Active 3 days ago").
pub const Ago = struct {
    n: u64,
    unit: enum { now, minutes, hours, days, months, years },
};

/// `ms`: milliseconds since the channel's last message (negative counts as now).
pub fn ago(ms: i64) Ago {
    const s: u64 = @intCast(@max(ms, 0) / 1000);
    if (s < 60) return .{ .n = 0, .unit = .now };
    if (s < 3600) return .{ .n = s / 60, .unit = .minutes };
    if (s < 86400) return .{ .n = s / 3600, .unit = .hours };
    const days = s / 86400;
    if (days < 30) return .{ .n = days, .unit = .days };
    if (days < 365) return .{ .n = days / 30, .unit = .months };
    return .{ .n = days / 365, .unit = .years };
}

// --- Changing it ---------------------------------------------------------------

/// The `flags` to send for a channel or category when following turns on or off:
/// every other bit it already has stays (unread settings, for one).
pub fn flagsFor(gs: ?*const conta.GuildSettings, id: Id, on: bool) u32 {
    const cur = flagsOf(gs, id);
    return if (on) cur | channel_opt_in else cur & ~channel_opt_in;
}

/// The one endpoint the official client uses for this (any number of servers per body).
pub const patch_path = "/users/@me/guilds/settings";

/// `{"guilds":{"<guild>":{"channel_overrides":{"<id>":{"flags":N}}}}}`. Alocado com `gpa`.
pub fn patchBody(gpa: std.mem.Allocator, guild: Id, id: Id, flags: u32) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"guilds\":{{\"{d}\":{{\"channel_overrides\":{{\"{d}\":{{\"flags\":{d}}}}}}}}}}}", .{ guild, id, flags });
}

/// An override that says nothing (Discord drops such an entry from the settings).
fn plain(o: conta.Override) bool {
    return !o.muted and o.level == .inherit and !o.collapsed and o.flags == 0;
}

/// The server's settings after the change, as Discord answers it (the demo
/// answers with this; the real app waits for the answer). Overrides with `gpa`.
pub fn applied(gpa: std.mem.Allocator, cur: ?*const conta.GuildSettings, guild: Id, id: Id, on: bool) !conta.GuildSettings {
    var gs: conta.GuildSettings = if (cur) |s| s.* else .{ .guild = guild };
    gs.guild = guild;
    var list: std.ArrayList(conta.Override) = .empty;
    errdefer list.deinit(gpa);
    try list.appendSlice(gpa, gs.overrides);
    const flags = flagsFor(cur, id, on);
    var found = false;
    for (list.items, 0..) |*o, k| {
        if (o.channel != id) continue;
        found = true;
        o.flags = flags;
        if (plain(o.*)) _ = list.orderedRemove(k);
        break;
    }
    if (!found and flags != 0) try list.append(gpa, .{ .channel = id, .flags = flags });
    gs.overrides = try list.toOwnedSlice(gpa);
    return gs;
}

// --- Tests ---------------------------------------------------------------------

const testing = std.testing;

fn settings(flags: u32, ovs: []conta.Override) conta.GuildSettings {
    return .{ .guild = 5, .flags = flags, .overrides = ovs };
}

test "the mode is on only with its flag, and off wins" {
    try testing.expect(!modeOn(null));
    var a = settings(0, &.{});
    try testing.expect(!modeOn(&a));
    a.flags = guild_opt_in_on;
    try testing.expect(modeOn(&a));
    a.flags = guild_opt_in_on | guild_opt_in_off;
    try testing.expect(!modeOn(&a));
    // 16384 is what the official client's response showed.
    a.flags = 16384;
    try testing.expect(modeOn(&a));
}

test "a channel shows when followed, or when its category is; always outside the mode" {
    var ovs = [_]conta.Override{
        .{ .channel = 10, .flags = channel_opt_in }, // channel followed
        .{ .channel = 20, .flags = channel_opt_in }, // category followed
        .{ .channel = 30, .flags = 0, .muted = true }, // an override that is not a follow
    };
    var gs = settings(guild_opt_in_on, &ovs);
    try testing.expect(shows(&gs, 10, 99));
    try testing.expect(shows(&gs, 11, 20)); // inside the followed category
    try testing.expect(!shows(&gs, 11, 99));
    try testing.expect(!shows(&gs, 30, null)); // muted is not followed
    try testing.expect(!shows(&gs, 12, null));
    gs.flags = 0;
    try testing.expect(shows(&gs, 12, null));
    try testing.expect(shows(null, 12, 99));
}

/// A server as the list builder sees it.
const Fake = struct {
    /// 'C' category, 'u' uncategorised-or-child channel the user may see, 'h' one they may not.
    rows: []const u8,
    ids: []const Id,
    parents: []const Id,
    query_hits: ?[]const bool = null,
    pub fn len(s: Fake) usize {
        return s.rows.len;
    }
    pub fn id(s: Fake, i: usize) Id {
        return s.ids[i];
    }
    pub fn isCategory(s: Fake, i: usize) bool {
        return s.rows[i] == 'C';
    }
    pub fn parent(s: Fake, i: usize) Id {
        return s.parents[i];
    }
    pub fn viewable(s: Fake, i: usize) bool {
        return s.rows[i] != 'h';
    }
    pub fn matches(s: Fake, i: usize) bool {
        return if (s.query_hits) |h| h[i] else true;
    }
};

test "the checklist: headings, followed categories lock their channels" {
    //            0    1    2    3    4    5    6    7    8
    //            lone  C100  a     b(h)  c   C200   d    e(h)
    const src: Fake = .{
        .rows = "uCuhuCuh",
        .ids = &.{ 1, 100, 2, 3, 4, 200, 5, 6 },
        .parents = &.{ 0, 0, 100, 100, 100, 0, 200, 200 },
    };
    var ovs = [_]conta.Override{
        .{ .channel = 100, .flags = channel_opt_in }, // Follow Category on 100
        .{ .channel = 5, .flags = channel_opt_in }, // channel 5 followed on its own
    };
    const gs = settings(guild_opt_in_on, &ovs);
    var out: std.ArrayList(Row) = .empty;
    defer out.deinit(testing.allocator);
    try browseRows(testing.allocator, &gs, src, &out);
    const want = [_]Row{
        .{ .id = 0, .category = true, .checked = false, .locked = false }, // "Uncategorised"
        .{ .id = 1, .category = false, .checked = false, .locked = false },
        .{ .id = 100, .category = true, .checked = true, .locked = false },
        .{ .id = 2, .category = false, .checked = true, .locked = true },
        .{ .id = 4, .category = false, .checked = true, .locked = true }, // 3 is not viewable
        .{ .id = 200, .category = true, .checked = false, .locked = false },
        .{ .id = 5, .category = false, .checked = true, .locked = false },
    };
    try testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, g| try testing.expectEqualDeep(w, g);
    // Channels 1, 2, 4 and 5; 3 and 6 are hidden from this user, and categories do not count.
    try testing.expectEqual(@as(usize, 4), viewableCount(src));
}

test "the checklist: search drops headings with nothing under them" {
    const hits = [_]bool{ false, true, false, false, false, true, true, false };
    const src: Fake = .{
        .rows = "uCuhuCuh",
        .ids = &.{ 1, 100, 2, 3, 4, 200, 5, 6 },
        .parents = &.{ 0, 0, 100, 100, 100, 0, 200, 200 },
        .query_hits = &hits,
    };
    var out: std.ArrayList(Row) = .empty;
    defer out.deinit(testing.allocator);
    try browseRows(testing.allocator, null, src, &out);
    // Only channel 5 (under 200) matched among the channels the user can see.
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(Id, 200), out.items[0].id);
    try testing.expectEqual(@as(Id, 5), out.items[1].id);
}

test "ago picks the unit and rounds down" {
    const s = 1000;
    try testing.expectEqual(Ago{ .n = 0, .unit = .now }, ago(-5 * s));
    try testing.expectEqual(Ago{ .n = 0, .unit = .now }, ago(59 * s));
    try testing.expectEqual(Ago{ .n = 1, .unit = .minutes }, ago(60 * s));
    try testing.expectEqual(Ago{ .n = 59, .unit = .minutes }, ago(3599 * s));
    try testing.expectEqual(Ago{ .n = 1, .unit = .hours }, ago(3600 * s));
    try testing.expectEqual(Ago{ .n = 23, .unit = .hours }, ago(86399 * s));
    try testing.expectEqual(Ago{ .n = 3, .unit = .days }, ago(3 * 86400 * s));
    try testing.expectEqual(Ago{ .n = 29, .unit = .days }, ago(29 * 86400 * s));
    try testing.expectEqual(Ago{ .n = 1, .unit = .months }, ago(45 * 86400 * s));
    try testing.expectEqual(Ago{ .n = 1, .unit = .years }, ago(400 * 86400 * s));
    try testing.expectEqual(Ago{ .n = 3, .unit = .years }, ago(3 * 366 * 86400 * s));
}

test "the PATCH body is byte for byte what the official client sent" {
    const gpa = testing.allocator;
    // Captured: checking and unchecking a channel.
    const on = try patchBody(gpa, 558322816416743459, 1565076091138216076, channel_opt_in);
    defer gpa.free(on);
    try testing.expectEqualStrings("{\"guilds\":{\"558322816416743459\":{\"channel_overrides\":{\"1565076091138216076\":{\"flags\":4096}}}}}", on);
    const off = try patchBody(gpa, 558322816416743459, 1565076091138216076, 0);
    defer gpa.free(off);
    try testing.expectEqualStrings("{\"guilds\":{\"558322816416743459\":{\"channel_overrides\":{\"1565076091138216076\":{\"flags\":0}}}}}", off);
}

test "following keeps the other bits and unfollowing leaves them" {
    var ovs = [_]conta.Override{.{ .channel = 7, .flags = (1 << 9) | channel_opt_in }};
    const gs = settings(guild_opt_in_on, &ovs);
    try testing.expectEqual(@as(u32, 1 << 9), flagsFor(&gs, 7, false));
    try testing.expectEqual(@as(u32, (1 << 9) | channel_opt_in), flagsFor(&gs, 7, true));
    try testing.expectEqual(channel_opt_in, flagsFor(&gs, 8, true));
    try testing.expectEqual(@as(u32, 0), flagsFor(null, 8, false));
}

test "applied: follow adds the override; unfollow drops it unless it says something else" {
    const gpa = testing.allocator;
    var ovs = [_]conta.Override{
        .{ .channel = 1, .flags = channel_opt_in },
        .{ .channel = 2, .flags = channel_opt_in, .muted = true },
    };
    const gs = settings(guild_opt_in_on, &ovs);
    // Follow a channel with no override yet.
    const a = try applied(gpa, &gs, 5, 3, true);
    defer gpa.free(a.overrides);
    try testing.expectEqual(@as(usize, 3), a.overrides.len);
    try testing.expectEqual(channel_opt_in, a.overrides[2].flags);
    try testing.expectEqual(guild_opt_in_on, a.flags);
    // Unfollow a channel with nothing else on it: the entry goes, as Discord does.
    const b = try applied(gpa, &gs, 5, 1, false);
    defer gpa.free(b.overrides);
    try testing.expectEqual(@as(usize, 1), b.overrides.len);
    try testing.expectEqual(@as(Id, 2), b.overrides[0].channel);
    // Unfollow a muted one: the entry stays, only the flag goes.
    const c = try applied(gpa, &gs, 5, 2, false);
    defer gpa.free(c.overrides);
    try testing.expectEqual(@as(usize, 2), c.overrides.len);
    try testing.expectEqual(@as(u32, 0), c.overrides[1].flags);
    try testing.expect(c.overrides[1].muted);
    // The input was not touched.
    try testing.expectEqual(channel_opt_in, ovs[0].flags);
}
