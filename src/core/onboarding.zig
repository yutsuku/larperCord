//! A server's onboarding questions: the "Customise" tab of Channels & Roles. Each
//! prompt has options; picking one can give roles and show channels (the server
//! does that, from what we send). The shapes come from the official client's
//! traffic: `GET /guilds/{id}/onboarding` and `PUT /guilds/{id}/onboarding-responses`.
const std = @import("std");
const types = @import("types.zig");
const Id = types.Id;

pub const Emoji = struct {
    /// 0 = a Unicode emoji, written in `name`.
    id: Id = 0,
    name: []const u8 = "",
    animated: bool = false,
};

pub const Option = struct {
    id: Id,
    title: []const u8,
    description: []const u8 = "",
    emoji: ?Emoji = null,
    role_ids: []const Id = &.{},
    channel_ids: []const Id = &.{},
};

pub const Prompt = struct {
    id: Id,
    title: []const u8,
    single_select: bool = false,
    required: bool = false,
    /// Shown while joining (false: only in Customise).
    in_onboarding: bool = false,
    options: []const Option = &.{},
};

pub const Onboarding = struct {
    guild: Id,
    enabled: bool = false,
    prompts: []const Prompt = &.{},
    default_channels: []const Id = &.{},
    /// The options picked, across all the prompts.
    responses: []const Id = &.{},
    /// Owns every slice and string above.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(o: *Onboarding) void {
        o.arena.deinit();
    }

    pub fn picked(o: *const Onboarding, option: Id) bool {
        for (o.responses) |r| if (r == option) return true;
        return false;
    }

    /// Replaces the picks (copied into the arena; the old ones stay there until `deinit`).
    pub fn setPicked(o: *Onboarding, ids: []const Id) void {
        o.responses = o.arena.allocator().dupe(Id, ids) catch return;
    }
};

/// How many of a prompt's options are picked.
fn pickedIn(o: *const Onboarding, p: Prompt) usize {
    var n: usize = 0;
    for (p.options) |opt| {
        if (o.picked(opt.id)) n += 1;
    }
    return n;
}

/// The picks after tapping `option`, or null when the tap changes nothing: an
/// unknown option, or taking away the last pick of a required prompt. A single-choice
/// prompt swaps its pick; a multiple-choice one toggles. Allocated with `gpa`.
pub fn toggled(gpa: std.mem.Allocator, o: *const Onboarding, option: Id) !?[]Id {
    const prompt: Prompt = blk: {
        for (o.prompts) |p| {
            for (p.options) |opt| if (opt.id == option) break :blk p;
        }
        return null;
    };
    const on = o.picked(option);
    if (on and prompt.required and (prompt.single_select or pickedIn(o, prompt) == 1)) return null;
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    for (o.responses) |r| {
        if (r == option) continue;
        if (!on and prompt.single_select) {
            // Another option of the same single-choice prompt: replaced.
            const other = for (prompt.options) |opt| {
                if (opt.id == r) break true;
            } else false;
            if (other) continue;
        }
        try out.append(gpa, r);
    }
    if (!on) try out.append(gpa, option);
    return try out.toOwnedSlice(gpa);
}

/// The body of the PUT, as the official client sends it: the picks, and every prompt
/// and option marked as seen now. Compact JSON, ids as strings.
pub fn responsesBody(gpa: std.mem.Allocator, o: *const Onboarding, picks: []const Id, now_ms: i64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"onboarding_responses\":[");
    for (picks, 0..) |id, i| try out.print(gpa, "{s}\"{d}\"", .{ if (i > 0) "," else "", id });
    try out.appendSlice(gpa, "],\"onboarding_prompts_seen\":{");
    for (o.prompts, 0..) |p, i| try out.print(gpa, "{s}\"{d}\":{d}", .{ if (i > 0) "," else "", p.id, now_ms });
    try out.appendSlice(gpa, "},\"onboarding_responses_seen\":{");
    var first = true;
    for (o.prompts) |p| {
        for (p.options) |opt| {
            try out.print(gpa, "{s}\"{d}\":{d}", .{ if (first) "" else ",", opt.id, now_ms });
            first = false;
        }
    }
    try out.appendSlice(gpa, "}}");
    return out.toOwnedSlice(gpa);
}

// --- Tests ---------------------------------------------------------------------

const testing = std.testing;

/// Two prompts: a required single-choice (options 1, 2) and an optional
/// multiple-choice (options 10, 11, 12), with option 1 picked and 11 picked.
fn fixture(a: std.mem.Allocator) !Onboarding {
    var o: Onboarding = .{ .guild = 5, .enabled = true, .arena = std.heap.ArenaAllocator.init(a) };
    const al = o.arena.allocator();
    const p1 = try al.dupe(Option, &.{ .{ .id = 1, .title = "Hey!" }, .{ .id = 2, .title = "Hello" } });
    const p2 = try al.dupe(Option, &.{ .{ .id = 10, .title = "A" }, .{ .id = 11, .title = "B" }, .{ .id = 12, .title = "C" } });
    o.prompts = try al.dupe(Prompt, &.{
        .{ .id = 100, .title = "Welcome", .single_select = true, .required = true, .in_onboarding = true, .options = p1 },
        .{ .id = 200, .title = "Pick", .options = p2 },
    });
    o.responses = try al.dupe(Id, &.{ 1, 11 });
    return o;
}

test "tapping: single choice swaps, multiple toggles, a required last pick stays" {
    const gpa = testing.allocator;
    var o = try fixture(gpa);
    defer o.deinit();
    // Single choice: 2 replaces 1; the other prompt's pick is untouched.
    const a = (try toggled(gpa, &o, 2)).?;
    defer gpa.free(a);
    try testing.expectEqualSlices(Id, &.{ 11, 2 }, a);
    // Multiple choice: add 12, remove 11.
    const b = (try toggled(gpa, &o, 12)).?;
    defer gpa.free(b);
    try testing.expectEqualSlices(Id, &.{ 1, 11, 12 }, b);
    const c = (try toggled(gpa, &o, 11)).?;
    defer gpa.free(c);
    try testing.expectEqualSlices(Id, &.{1}, c);
    // The required prompt keeps its one pick; an unknown option does nothing.
    try testing.expect((try toggled(gpa, &o, 1)) == null);
    try testing.expect((try toggled(gpa, &o, 999)) == null);
}

test "a required multiple-choice prompt can drop a pick while another stays" {
    const gpa = testing.allocator;
    var o = try fixture(gpa);
    defer o.deinit();
    const al = o.arena.allocator();
    var prompts = try al.dupe(Prompt, o.prompts);
    prompts[1].required = true;
    o.prompts = prompts;
    o.setPicked(&.{ 1, 10, 11 });
    const a = (try toggled(gpa, &o, 10)).?;
    defer gpa.free(a);
    try testing.expectEqualSlices(Id, &.{ 1, 11 }, a);
    o.setPicked(&.{ 1, 11 });
    try testing.expect((try toggled(gpa, &o, 11)) == null); // the last one of a required prompt
}

test "the PUT body has the shape of the official client's" {
    const gpa = testing.allocator;
    var o = try fixture(gpa);
    defer o.deinit();
    const body = try responsesBody(gpa, &o, &.{ 2, 11 }, 1794859012193);
    defer gpa.free(body);
    try testing.expectEqualStrings(
        "{\"onboarding_responses\":[\"2\",\"11\"],\"onboarding_prompts_seen\":{\"100\":1794859012193,\"200\":1794859012193}," ++
            "\"onboarding_responses_seen\":{\"1\":1794859012193,\"2\":1794859012193,\"10\":1794859012193,\"11\":1794859012193,\"12\":1794859012193}}",
        body,
    );
    // No picks at all is a valid body too.
    const empty = try responsesBody(gpa, &o, &.{}, 5);
    defer gpa.free(empty);
    try testing.expect(std.mem.startsWith(u8, empty, "{\"onboarding_responses\":[],"));
}

test "setPicked replaces the picks" {
    var o = try fixture(testing.allocator);
    defer o.deinit();
    try testing.expect(o.picked(11));
    o.setPicked(&.{2});
    try testing.expect(!o.picked(11) and o.picked(2));
}
