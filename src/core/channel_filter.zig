//! Which rows of a server's channel list show, when channels the user may not see
//! are hidden. The list is flat: a category row is followed by its channels, up to
//! the next category row. A channel shows when the user may see it. A category
//! shows only when at least one channel under it does, so a category whose
//! channels are all hidden (or that has none) leaves no empty label behind.

/// Fills `vis` (one entry per row). `src` provides `isCategory(i) bool` and
/// `canSee(i) bool` (the latter is only asked about channels, not categories).
pub fn fill(vis: []bool, src: anytype) void {
    var any = false;
    var i = vis.len;
    // Backwards, so that when a category comes up, `any` already says whether one of
    // the channels under it is visible.
    while (i > 0) {
        i -= 1;
        if (src.isCategory(i)) {
            vis[i] = any;
            any = false;
        } else {
            vis[i] = src.canSee(i);
            any = any or vis[i];
        }
    }
}

const std = @import("std");

const Fake = struct {
    /// 'C' category, '+' a channel the user may see, '-' one they may not.
    rows: []const u8,
    pub fn isCategory(s: Fake, i: usize) bool {
        return s.rows[i] == 'C';
    }
    pub fn canSee(s: Fake, i: usize) bool {
        return s.rows[i] == '+';
    }
};

fn expectShown(rows: []const u8, want: []const u8) !void {
    var vis: [32]bool = undefined;
    const v = vis[0..rows.len];
    fill(v, Fake{ .rows = rows });
    var got: [32]u8 = undefined;
    for (v, 0..) |b, i| got[i] = if (b) 'x' else '.';
    try std.testing.expectEqualStrings(want, got[0..rows.len]);
}

test "hidden channels go, and so does a category with nothing left under it" {
    //                  uncategorized, then:  cat with one readable | all hidden | empty | readable
    try expectShown("+C+-C--CC+", "xxx.....xx");
}

test "a category stays while any one of its channels is visible" {
    try expectShown("C--+--", "x..x..");
    try expectShown("C-+", "x.x");
}

test "everything hidden leaves no category; nothing hidden changes nothing" {
    try expectShown("C-C--", ".....");
    try expectShown("C+C++", "xxxxx");
    try expectShown("", "");
}

test "uncategorized channels are judged on their own" {
    try expectShown("-+-C+", ".x.xx");
}
