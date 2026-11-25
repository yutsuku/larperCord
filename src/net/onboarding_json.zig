//! The onboarding JSON of Discord (`GET /guilds/{id}/onboarding` and the answer of
//! `PUT /guilds/{id}/onboarding-responses`) as core/onboarding.zig types.
const std = @import("std");
const types = @import("../core/types.zig");
const onboarding = @import("../core/onboarding.zig");
const j = @import("jsonx.zig");
const Value = std.json.Value;
const Id = types.Id;

fn boolOf(v: ?Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .bool => |b| b,
        else => false,
    };
}

/// A list of ids ("123" strings); anything that is not one is skipped.
fn ids(a: std.mem.Allocator, v: ?Value) ![]const Id {
    const items = j.array(v);
    var out: std.ArrayList(Id) = .empty;
    for (items) |it| if (j.id(it)) |x| try out.append(a, x);
    return out.toOwnedSlice(a);
}

fn text(a: std.mem.Allocator, v: ?Value) ![]const u8 {
    return a.dupe(u8, j.str(v) orelse "");
}

/// The answer to GET. The result owns its arena (allocated from `gpa`).
pub fn parse(gpa: std.mem.Allocator, v: Value, guild: Id) !onboarding.Onboarding {
    var o: onboarding.Onboarding = .{ .guild = guild, .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer o.deinit();
    const a = o.arena.allocator();
    o.guild = j.id(j.get(v, "guild_id")) orelse guild;
    o.enabled = boolOf(j.get(v, "enabled"));
    o.default_channels = try ids(a, j.get(v, "default_channel_ids"));
    o.responses = try ids(a, j.get(v, "responses"));
    var prompts: std.ArrayList(onboarding.Prompt) = .empty;
    for (j.array(j.get(v, "prompts"))) |pv| {
        const pid = j.id(j.get(pv, "id")) orelse continue;
        var opts: std.ArrayList(onboarding.Option) = .empty;
        for (j.array(j.get(pv, "options"))) |ov| {
            const oid = j.id(j.get(ov, "id")) orelse continue;
            var emoji: ?onboarding.Emoji = null;
            if (j.get(ov, "emoji")) |ev| if (ev == .object) {
                emoji = .{
                    .id = j.id(j.get(ev, "id")) orelse 0,
                    .name = try text(a, j.get(ev, "name")),
                    .animated = boolOf(j.get(ev, "animated")),
                };
            };
            try opts.append(a, .{
                .id = oid,
                .title = try text(a, j.get(ov, "title")),
                .description = try text(a, j.get(ov, "description")),
                .emoji = emoji,
                .role_ids = try ids(a, j.get(ov, "role_ids")),
                .channel_ids = try ids(a, j.get(ov, "channel_ids")),
            });
        }
        try prompts.append(a, .{
            .id = pid,
            .title = try text(a, j.get(pv, "title")),
            .single_select = boolOf(j.get(pv, "single_select")),
            .required = boolOf(j.get(pv, "required")),
            .in_onboarding = boolOf(j.get(pv, "in_onboarding")),
            .options = try opts.toOwnedSlice(a),
        });
    }
    o.prompts = try prompts.toOwnedSlice(a);
    return o;
}

/// The options in the answer to PUT. Allocated with `gpa`.
pub fn answers(gpa: std.mem.Allocator, v: Value) ![]Id {
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    for (j.array(j.get(v, "onboarding_responses"))) |it| if (j.id(it)) |x| try out.append(gpa, x);
    return out.toOwnedSlice(gpa);
}

test "the GET answer, in the shape the official client got" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    // Trimmed from a real answer (ids changed): a required single-choice prompt with a
    // Unicode emoji, an optional one with roles, and the lists the answer carries.
    const v = try std.json.parseFromSliceLeaky(Value, ar,
        \\{"guild_id":"7","enabled":true,"mode":1,"below_requirements":false,
        \\ "default_channel_ids":["70","71"],
        \\ "responses":["701"],
        \\ "prompts_seen":{"700":1740755656659},"responses_seen":{"701":1740755656659},
        \\ "prompts":[
        \\  {"id":"700","title":"Welcome to the server!","type":0,"single_select":true,"required":true,"in_onboarding":true,
        \\   "options":[{"id":"701","title":"Hey!","description":"","emoji":{"id":null,"name":"\ud83d\udc4b","animated":false},"role_ids":[],"channel_ids":[]}]},
        \\  {"id":"710","title":"Pick your updates","type":0,"single_select":false,"required":false,"in_onboarding":false,
        \\   "options":[{"id":"711","title":"Ticketing","description":"Ticket news.","emoji":{"id":"99","name":"tix","animated":true},"role_ids":["5001"],"channel_ids":["72"]},
        \\              {"id":"712","title":"No emoji","role_ids":[],"channel_ids":[]}]}]}
    , .{});
    var o = try parse(gpa, v, 7);
    defer o.deinit();
    try std.testing.expectEqual(@as(Id, 7), o.guild);
    try std.testing.expect(o.enabled);
    try std.testing.expectEqualSlices(Id, &.{ 70, 71 }, o.default_channels);
    try std.testing.expectEqualSlices(Id, &.{701}, o.responses);
    try std.testing.expectEqual(@as(usize, 2), o.prompts.len);
    const p0 = o.prompts[0];
    try std.testing.expect(p0.single_select and p0.required and p0.in_onboarding);
    try std.testing.expectEqualStrings("Hey!", p0.options[0].title);
    try std.testing.expectEqual(@as(Id, 0), p0.options[0].emoji.?.id);
    try std.testing.expectEqualStrings("\u{1F44B}", p0.options[0].emoji.?.name);
    const p1 = o.prompts[1];
    try std.testing.expect(!p1.single_select and !p1.required and !p1.in_onboarding);
    try std.testing.expectEqual(@as(Id, 99), p1.options[0].emoji.?.id);
    try std.testing.expect(p1.options[0].emoji.?.animated);
    try std.testing.expectEqualSlices(Id, &.{5001}, p1.options[0].role_ids);
    try std.testing.expectEqualSlices(Id, &.{72}, p1.options[0].channel_ids);
    try std.testing.expect(p1.options[1].emoji == null); // an option with no emoji key at all
    try std.testing.expectEqualStrings("", p1.options[1].description);
}

test "a malformed or empty answer yields an empty onboarding, not a crash" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(), "{\"prompts\":[{\"title\":\"no id\"},{\"id\":\"1\",\"options\":[{\"title\":\"no id\"}]}]}", .{});
    var o = try parse(gpa, v, 9);
    defer o.deinit();
    try std.testing.expectEqual(@as(Id, 9), o.guild);
    try std.testing.expect(!o.enabled);
    try std.testing.expectEqual(@as(usize, 1), o.prompts.len); // the one with an id
    try std.testing.expectEqual(@as(usize, 0), o.prompts[0].options.len);
}

test "the answer of PUT lists the picked options" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"guild_id":"7","user_id":"1","onboarding_responses":["701","711"],"onboarding_prompts_seen":{},"onboarding_responses_seen":{}}
    , .{});
    const a = try answers(gpa, v);
    defer gpa.free(a);
    try std.testing.expectEqualSlices(Id, &.{ 701, 711 }, a);
}
