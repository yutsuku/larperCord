//! "Channels & Roles": the full-pane view of a server with opt-in channels. The
//! "Browse Channels" tab is the checklist of the server's channels, grouped by
//! category, where each channel (or a whole category, "Follow Category") is
//! followed or not. What is followed is kept in the account's settings, so the
//! official client and every other device show the same list (core/optin.zig).
const std = @import("std");
const c = @import("c");
const kdl = @import("../theme/kdl.zig");
const d = @import("draw.zig");
const qa = @import("qa.zig");
const anim = @import("anim.zig");
const icons = @import("icons.zig");
const i18n = @import("i18n.zig");
const forum = @import("forum.zig");
const emoji_img = @import("emoji_img.zig");
const onboarding = @import("../core/onboarding.zig");
const types = @import("../core/types.zig");
const optin = @import("../core/optin.zig");
const Id = types.Id;

const row_h: f32 = 54;
const head_h: f32 = 48;
/// Height of the sidebar entry (comp_channels adds it to the list).
pub const entry_h: f32 = 40;

var search: [65]u8 = @splat(0);
var search_guild: Id = 0;
var rows: std.ArrayList(optin.Row) = .empty;

/// Channels just clicked and waiting for Discord's answer: the box shows it, dimmed,
/// until the settings change (or a few seconds pass, if the answer never comes).
var pend: [8]struct { id: Id = 0, until_ms: i64 = 0 } = @splat(.{});
var pend_rev: u32 = 0;

fn markPending(id: Id, rev: u32, now_ms: i64) void {
    if (pend_rev != rev) pend = @splat(.{});
    pend_rev = rev;
    for (&pend) |*p| {
        if (p.id == 0 or p.id == id or p.until_ms < now_ms) {
            p.* = .{ .id = id, .until_ms = now_ms + 5000 };
            return;
        }
    }
}

fn isPending(id: Id, rev: u32, now_ms: i64) bool {
    if (pend_rev != rev) return false;
    for (pend) |p| if (p.id == id and p.until_ms >= now_ms) return true;
    return false;
}

/// The channels of the server as the checklist model wants them.
const Src = struct {
    ctx: *d.Ctx,
    ids: []const Id,
    query: []const u8,

    fn info(s: Src, i: usize) ?*const types.Channel {
        const cs = s.ctx.store.channel(s.ids[i]) orelse return null;
        return &cs.info;
    }

    pub fn len(s: Src) usize {
        return s.ids.len;
    }

    pub fn id(s: Src, i: usize) Id {
        return s.ids[i];
    }

    pub fn isCategory(s: Src, i: usize) bool {
        const ch = s.info(i) orelse return false;
        return ch.kind == .category;
    }

    pub fn parent(s: Src, i: usize) Id {
        const ch = s.info(i) orelse return 0;
        return ch.parent orelse 0;
    }

    pub fn viewable(s: Src, i: usize) bool {
        const ch = s.info(i) orelse return false;
        return s.ctx.store.canView(ch);
    }

    /// The search matches a channel's name, or its category's (then all of its channels).
    pub fn matches(s: Src, i: usize) bool {
        if (s.query.len == 0) return true;
        const ch = s.info(i) orelse return false;
        if (containsFold(ch.name, s.query)) return true;
        if (ch.parent) |p| if (s.ctx.store.channel(p)) |pc| return containsFold(pc.info.name, s.query);
        return false;
    }
};

fn containsFold(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// "Active 3 days ago", for a channel with a last message; "" for an empty one.
fn activeText(buf: []u8, last_message: Id, now_ms: i64) []const u8 {
    if (last_message == 0) return "";
    const a = optin.ago(now_ms - types.snowflakeTime(last_message));
    // The unit is a word chosen per language, so both formats take the same arguments.
    const one = a.n == 1;
    return switch (a.unit) {
        .now => i18n.tr("Ativo agora há pouco", "Active just now"),
        .minutes => i18n.fmt(buf, "Ativo há {d} min", "Active {d} min ago", .{a.n}),
        .hours => i18n.fmt(buf, "Ativo há {d} h", "Active {d} h ago", .{a.n}),
        .days => i18n.fmt(buf, "Ativo há {d} {s}", "Active {d} {s} ago", .{ a.n, if (one) i18n.tr("dia", "day") else i18n.tr("dias", "days") }),
        .months => i18n.fmt(buf, "Ativo há {d} {s}", "Active {d} {s} ago", .{ a.n, if (one) i18n.tr("mês", "month") else i18n.tr("meses", "months") }),
        .years => i18n.fmt(buf, "Ativo há {d} {s}", "Active {d} {s} ago", .{ a.n, if (one) i18n.tr("ano", "year") else i18n.tr("anos", "years") }),
    };
}

/// A small "list" glyph: the icon of Channels & Roles.
fn glyph(dl: *c.ImDrawList, cx: f32, cy: f32, col: d.Rgba) void {
    for ([_]f32{ -5, 0, 5 }) |dy| d.line(dl, cx - 7, cy + dy, cx + 7, cy + dy, col, 2);
}

// --- Sidebar entry and header --------------------------------------------------

/// The "Channels & Roles" row on top of the channel list. Returns the next `y`.
pub fn sidebarEntry(ctx: *d.Ctx, dl: *c.ImDrawList, fam: *d.Family, guild: Id, r: d.Rect, y: f32) f32 {
    if (y + entry_h < r.y - 64 or y > r.bottom() + 64) return y + entry_h;
    const rr: d.Rect = .{ .x = r.x + 8, .y = y, .w = r.w - 16, .h = 32 };
    const sel = ctx.st.browse == guild and ctx.st.guild == guild;
    const hb = d.hit(ctx, 0x0B20F5E, rr);
    qa.mark(rr, "channels-and-roles", .{});
    if (hb.clicked) {
        ctx.st.browse = guild;
        ctx.st.browse_tab = 1;
    }
    const k = anim.to(anim.id("cnr", guild), if (sel) 1 else if (hb.hovered) 0.6 else 0, 22);
    if (k > 0.01) d.rect(dl, rr, ctx.col(.hover).alpha(k), ctx.th.radius + 2);
    const ink = if (sel) ctx.col(.text) else ctx.col(.muted);
    glyph(dl, rr.x + 20, rr.y + rr.h / 2, ink);
    _ = d.textClipped(dl, fam.get(if (sel) .semibold else .medium), 15, rr.x + 38, d.centerY(rr, 15), ink, i18n.tr("Canais e cargos", "Channels & Roles"), rr.w - 48);
    return y + entry_h;
}

pub fn header(ctx: *d.Ctx, n: *const kdl.Node, r: d.Rect) void {
    const fam = ctx.familyFor(n);
    const dl = ctx.dl;
    glyph(dl, r.x + 26, r.y + r.h / 2, ctx.col(.muted));
    d.text(dl, fam.get(.semibold), 16, r.x + 44, d.centerY(r, 16), ctx.col(.text), i18n.tr("Canais e cargos", "Channels & Roles"));
    d.line(dl, r.x, r.bottom() - 0.5, r.right(), r.bottom() - 0.5, ctx.col(.border), 1);
}

// --- Controls ------------------------------------------------------------------

fn checkbox(ctx: *d.Ctx, dl: *c.ImDrawList, cx: f32, cy: f32, on: bool, locked: bool, busy: bool) void {
    const rr: d.Rect = .{ .x = cx - 11, .y = cy - 11, .w = 22, .h = 22 };
    const a: f32 = if (busy) 0.5 else 1;
    if (on) {
        const fill = if (locked) ctx.col(.accent).mix(ctx.col(.surface), 0.55) else ctx.col(.accent);
        d.rect(dl, rr, fill.alpha(a), 4);
        const white = d.Rgba.white.alpha(if (locked) 0.7 else 1);
        d.line(dl, cx - 5, cy + 0.5, cx - 1.5, cy + 4, white, 2);
        d.line(dl, cx - 1.5, cy + 4, cx + 5.5, cy - 4, white, 2);
    } else {
        d.border(dl, rr, ctx.col(.muted).alpha(a), 4, 2);
    }
}

fn switchControl(ctx: *d.Ctx, dl: *c.ImDrawList, x: f32, cy: f32, on: bool, busy: bool, key: Id) void {
    const rr: d.Rect = .{ .x = x, .y = cy - 12, .w = 44, .h = 24 };
    const k = anim.to(anim.id("cnr-sw", key), if (on) 1 else 0, 24);
    const off_col = ctx.col(.muted).mix(ctx.col(.surface), 0.4);
    d.rect(dl, rr, off_col.mix(ctx.col(.accent), k).alpha(if (busy) 0.5 else 1), 12);
    d.circle(dl, rr.x + 12 + 20 * k, rr.y + 12, 8.5, d.Rgba.white);
}

/// The same icons as the channel list (comp_channels): a speaker for voice, the
/// forum or media glyph, and a "#" for text. (`icons.voice` is the voice-message
/// microphone, with a scale argument: not a channel icon.)
fn channelIcon(dl: *c.ImDrawList, fam: *d.Family, ch: *const types.Channel, cx: f32, cy: f32, col: d.Rgba) void {
    switch (ch.kind) {
        .voice => icons.speaker(dl, cx, cy, col.u()),
        .forum => (if (ch.media) &icons.media else &icons.forum)(dl, cx, cy, col.u()),
        else => {
            const tw = d.width(fam.get(.medium), 22, "#");
            d.text(dl, fam.get(.medium), 22, cx - tw / 2, cy - 13.5, col, "#");
        },
    }
}

/// A small bubble above a point (the hint of a locked row).
fn bubble(ctx: *d.Ctx, dl: *c.ImDrawList, fam: *d.Family, cx: f32, bottom: f32, text: []const u8) void {
    const w = @min(d.width(fam.get(.semibold), 14, text) + 28, 280);
    const rr: d.Rect = .{ .x = cx - w / 2, .y = bottom - 48, .w = w, .h = 40 };
    d.rect(dl, rr, ctx.col(.rail).mix(ctx.col(.text), 0.06), 8);
    d.border(dl, rr, ctx.col(.border), 8, 1);
    _ = d.textClipped(dl, fam.get(.semibold), 14, rr.x + 14, d.centerY(rr, 14), ctx.col(.text), text, rr.w - 28);
}

// --- The page ------------------------------------------------------------------

pub fn page(ctx: *d.Ctx, n: *const kdl.Node, r: d.Rect) void {
    const fam = ctx.familyFor(n);
    const guild = ctx.st.guild;
    // With a scrollbar (flags 0), like the other scrolling content panes (inbox, emoji
    // grid, rules). The sidebars hide theirs; this page is long and the bar tells where.
    const dl = d.beginRegion(ctx, "##browse", r, 0);
    const o = c.ImGui_GetCursorScreenPos();
    var y = o.y + 8;
    const x = r.x + 24;
    const rw = r.w - 48;
    if (search_guild != guild) {
        search_guild = guild;
        @memset(&search, 0);
    }
    const gs = ctx.st.conta.settings(guild);
    const ids = ctx.store.channelsOf(guild);
    const src: Src = .{ .ctx = ctx, .ids = ids, .query = std.mem.sliceTo(&search, 0) };

    y = tabs(ctx, fam, dl, x, y, rw, optin.viewableCount(src));
    if (ctx.st.browse_tab == 0) {
        y = customise(ctx, fam, dl, x, y, rw, r, ctx.st.conta.rev, ctx.now_ms);
        d.endRegion(ctx, y + 24, r.x);
        return;
    }

    // Search.
    const sr: d.Rect = .{ .x = x, .y = y, .w = rw, .h = 40 };
    _ = forum.textInput(ctx, dl, sr, "##browse-search", i18n.trZ("Buscar canais", "Search Channels"), search[0 .. search.len - 1], 0);
    y += 56;

    rows.clearRetainingCapacity();
    optin.browseRows(std.heap.c_allocator, gs, src, &rows) catch {};
    if (rows.items.len == 0) {
        const msg = if (search[0] != 0) i18n.tr("Nenhum canal com esse nome.", "No channel with that name.") else i18n.tr("Não há canais para mostrar.", "There are no channels to show.");
        d.text(dl, fam.get(.medium), 15, x, y + 12, ctx.col(.faint), msg);
        d.endRegion(ctx, y + 60, r.x);
        return;
    }

    const now_ms = ctx.now_ms;
    const rev = ctx.st.conta.rev;
    var i: usize = 0;
    while (i < rows.items.len) {
        // A group: its heading, then its channels up to the next heading.
        var j = i + 1;
        while (j < rows.items.len and !rows.items[j].category) : (j += 1) {}
        const count: f32 = @floatFromInt(j - i - 1);
        const group_h = head_h + count * row_h + 16;
        if (y + group_h < r.y or y > r.bottom()) {
            y += group_h;
            i = j;
            continue;
        }
        y = group(ctx, fam, dl, rows.items[i .. j], guild, x, y, rw, rev, now_ms, r);
        i = j;
    }
    d.endRegion(ctx, y + 24, r.x);
}

fn tabs(ctx: *d.Ctx, fam: *d.Family, dl: *c.ImDrawList, x: f32, y: f32, rw: f32, total: usize) f32 {
    const labels = [_][]const u8{ i18n.tr("Personalizar", "Customise"), i18n.tr("Procurar canais", "Browse Channels") };
    var tx = x;
    for (labels, 0..) |label, i| {
        const sel = ctx.st.browse_tab == i;
        const font = fam.get(if (sel) .semibold else .medium);
        const tw = d.width(font, 15, label);
        var nb: [16]u8 = undefined;
        const badge = if (i == 1) std.fmt.bufPrint(&nb, "{d}", .{total}) catch "" else "";
        const bw: f32 = if (badge.len > 0) d.width(fam.get(.semibold), 12, badge) + 14 else 0;
        const tr: d.Rect = .{ .x = tx, .y = y, .w = tw + 28 + (if (bw > 0) bw + 8 else 0), .h = 40 };
        const hb = d.hit(ctx, 300 + i, tr);
        qa.mark(tr, "browse-tab:{d}", .{i});
        if (hb.clicked) ctx.st.browse_tab = @intCast(i);
        const ink = if (sel) ctx.col(.accent).mix(ctx.col(.text), 0.2) else if (hb.hovered) ctx.col(.text) else ctx.col(.muted);
        d.text(dl, font, 15, tr.x + 14, d.centerY(tr, 15), ink, label);
        if (bw > 0) {
            const br: d.Rect = .{ .x = tr.x + 14 + tw + 8, .y = tr.y + 10, .w = bw, .h = 20 };
            d.rect(dl, br, ctx.col(.rail).mix(ctx.col(.text), 0.08), 10);
            d.text(dl, fam.get(.semibold), 12, br.x + 7, d.centerY(br, 12), ctx.col(.text), badge);
        }
        if (sel) d.rect(dl, .{ .x = tr.x, .y = tr.bottom() - 2, .w = tr.w, .h = 2 }, ctx.col(.accent), 1);
        tx += tr.w + 4;
    }
    d.line(dl, x, y + 40, x + rw, y + 40, ctx.col(.border), 1);
    return y + 56;
}

/// One heading and the channels under it. Returns the next `y`.
fn group(ctx: *d.Ctx, fam: *d.Family, dl: *c.ImDrawList, items: []const optin.Row, guild: Id, x: f32, y0: f32, rw: f32, rev: u32, now_ms: i64, view: d.Rect) f32 {
    var y = y0;
    const head = items[0];
    // Heading: the category's name, and its "Follow Category" switch.
    const name: []const u8 = if (head.id == 0) i18n.tr("Sem categoria", "Uncategorised") else if (ctx.store.channel(head.id)) |cs| cs.info.name else "";
    d.text(dl, fam.get(.semibold), 20, x, y + 6, ctx.col(.text), name);
    if (head.id != 0) {
        const busy = isPending(head.id, rev, now_ms);
        const sw_x = x + rw - 44;
        const label = i18n.tr("Seguir categoria", "Follow Category");
        const lw = d.width(fam.get(.medium), 15, label);
        const hr: d.Rect = .{ .x = sw_x - lw - 16, .y = y, .w = lw + 16 + 44, .h = 36 };
        const hb = d.hit(ctx, @truncate(head.id), hr);
        qa.mark(hr, "follow-category:{d}", .{head.id});
        d.text(dl, fam.get(.medium), 15, sw_x - lw - 12, d.centerY(.{ .x = 0, .y = y, .w = 0, .h = 36 }, 15), ctx.col(.text), label);
        switchControl(ctx, dl, sw_x, y + 18, head.checked, busy, head.id);
        if (hb.clicked and !busy) toggle(ctx, guild, head.id, !head.checked, rev, now_ms);
    }
    y += head_h;

    // The card with the channels.
    const card: d.Rect = .{ .x = x, .y = y, .w = rw, .h = @as(f32, @floatFromInt(items.len - 1)) * row_h };
    d.rect(dl, card, ctx.col(.rail).mix(ctx.col(.surface), 0.35), 8);
    d.border(dl, card, ctx.col(.border), 8, 1);
    for (items[1..], 0..) |row_item, k| {
        const rr: d.Rect = .{ .x = card.x, .y = card.y + @as(f32, @floatFromInt(k)) * row_h, .w = card.w, .h = row_h };
        if (rr.bottom() < view.y or rr.y > view.bottom()) continue;
        if (k > 0) d.line(dl, rr.x + 1, rr.y, rr.right() - 1, rr.y, ctx.col(.border), 1);
        channelRow(ctx, fam, dl, rr, row_item, guild, rev, now_ms);
    }
    return card.bottom() + 16;
}

fn channelRow(ctx: *d.Ctx, fam: *d.Family, dl: *c.ImDrawList, rr: d.Rect, row_item: optin.Row, guild: Id, rev: u32, now_ms: i64) void {
    const cs = ctx.store.channel(row_item.id) orelse return;
    const ch = &cs.info;
    const busy = isPending(ch.id, rev, now_ms);
    const hb = d.hitUnder(ctx, @truncate(ch.id), rr);
    qa.mark(rr, "browse-channel:{d}", .{ch.id});
    // Is the pointer over the row? Asked of the geometry, not of the row's own hit: the
    // "View" button sits on top of the row and takes its hover as soon as it is drawn,
    // which made the button blink (drawn, hover lost, not drawn, hover back, ...).
    // `AllowWhenBlockedByActiveItem`: while the mouse button is held on "View" an item is
    // active, and plain `IsWindowHovered(0)` then says "not hovered": the button vanished
    // on press and the release could not click it. (Checked against Dear ImGui 1.93 with
    // synthetic mouse frames: press, hold, release on the button now clicks it, and a
    // click on the rest of the row still toggles the row.)
    const mp = ctx.io.*.MousePos;
    const hot = mp.x >= rr.x and mp.x < rr.right() and mp.y >= rr.y and mp.y < rr.bottom() and
        c.ImGui_IsWindowHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem);
    const k = anim.to(anim.id("cnr-row", ch.id), if (hot) 1 else 0, 24);
    if (k > 0.01) d.rect(dl, rr.inset(1, 1), ctx.col(.hover).alpha(k * 0.6), 6);
    // Locked (its category is followed): dimmed, like the official page.
    const dim: f32 = if (row_item.locked) 0.55 else 1;
    channelIcon(dl, fam, ch, rr.x + 28, rr.y + 20, ctx.col(.muted).alpha(dim));
    d.text(dl, fam.get(.semibold), 16, rr.x + 52, rr.y + 9, ctx.col(.text).alpha(dim), ch.name);
    var ab: [48]u8 = undefined;
    const active = activeText(&ab, ch.last_message, now_ms);
    const sub_x = rr.x + 52;
    var sx = sub_x;
    if (active.len > 0) {
        d.text(dl, fam.get(.medium), 12, sx, rr.y + 32, ctx.col(.faint).alpha(dim), active);
        sx += d.width(fam.get(.medium), 12, active) + 18;
    }
    const box_x = rr.right() - 34;
    const view_w: f32 = 72;
    const view_r: d.Rect = .{ .x = box_x - 28 - view_w, .y = rr.y + 11, .w = view_w, .h = 32 };
    if (ch.topic.len > 0) {
        const limit = if (hot) view_r.x - sx - 12 else box_x - 28 - sx;
        if (limit > 40) _ = d.textClipped(dl, fam.get(.regular), 12, sx, rr.y + 32, ctx.col(.muted).alpha(dim), firstLine(ch.topic), limit);
    }
    checkbox(ctx, dl, box_x, rr.y + rr.h / 2, row_item.checked, row_item.locked, busy);

    // "View" on hover: opens the channel without changing what is followed.
    var view_hit = false;
    if (hot) {
        const vb = d.hit(ctx, @truncate(ch.id ^ 0x5EE), view_r);
        view_hit = vb.hovered;
        d.rect(dl, view_r, d.Rgba.white.alpha(if (vb.hovered) 1 else 0.92), 8);
        const label = i18n.tr("Ver", "View");
        const lw = d.width(fam.get(.semibold), 14, label);
        d.text(dl, fam.get(.semibold), 14, view_r.x + (view_r.w - lw) / 2, d.centerY(view_r, 14), d.Rgba.black.alpha(0.85), label);
        qa.mark(view_r, "browse-view:{d}", .{ch.id});
        if (vb.clicked) {
            ctx.st.browse = 0;
            ctx.act(.{ .select_channel = ch.id });
            return;
        }
    }
    if (hot and row_item.locked and !view_hit) {
        bubble(ctx, dl, fam, rr.right() - 120, rr.y + 6, i18n.tr("Deixe de seguir a categoria para mudar canais.", "You must unfollow this category to add or remove specific channels."));
    }
    if (hb.clicked and !view_hit and !row_item.locked and !busy) toggle(ctx, guild, ch.id, !row_item.checked, rev, now_ms);
}

fn firstLine(s: []const u8) []const u8 {
    return std.mem.sliceTo(s, '\n');
}

fn toggle(ctx: *d.Ctx, guild: Id, id: Id, on: bool, rev: u32, now_ms: i64) void {
    markPending(id, rev, now_ms);
    ctx.act(.{ .conta = .{ .optin = .{ .guild = guild, .channel = id, .on = on } } });
}

/// The "Customise" tab: the server's questions. Each answer is kept in the account
/// (and roles come with them, which Discord does); the page shows what Discord confirms.
fn customise(ctx: *d.Ctx, fam: *d.Family, dl: *c.ImDrawList, x: f32, y0: f32, rw: f32, view: d.Rect, rev: u32, now_ms: i64) f32 {
    const guild = ctx.st.guild;
    const cs = &ctx.st.conta;
    const ob = cs.onboardingOf(guild) orelse {
        if (cs.onboarding_failed.contains(guild)) {
            d.text(dl, fam.get(.medium), 15, x, y0 + 12, ctx.col(.muted), i18n.tr("Não deu para carregar as perguntas do servidor.", "Couldn't load the server's questions."));
            const br: d.Rect = .{ .x = x, .y = y0 + 48, .w = 140, .h = 36 };
            if (forum.primary(ctx, dl, fam, 0x0B20F60, br, i18n.tr("Tentar de novo", "Try again"), true)) ctx.act(.{ .conta = .{ .onboarding_retry = guild } });
            return y0 + 100;
        }
        // Asked once (the app ignores a repeat), then it waits for the answer.
        if (!cs.onboarding_asked.contains(guild)) ctx.act(.{ .conta = .{ .onboarding_load = guild } });
        d.text(dl, fam.get(.medium), 15, x, y0 + 12, ctx.col(.faint), i18n.tr("Carregando as perguntas…", "Loading the questions…"));
        return y0 + 60;
    };
    if (ob.prompts.len == 0) {
        d.text(dl, fam.get(.medium), 15, x, y0 + 12, ctx.col(.faint), i18n.tr("Este servidor não tem perguntas.", "This server has no questions."));
        return y0 + 60;
    }
    var y = y0;
    for (ob.prompts) |p| {
        const h = head_h + 12 + @as(f32, @floatFromInt(p.options.len)) * option_h + 16;
        if (y + h < view.y or y > view.bottom()) {
            y += h;
            continue;
        }
        d.text(dl, fam.get(.semibold), 20, x, y + 4, ctx.col(.text), p.title);
        const hint = if (p.required) i18n.tr("Obrigatória", "Required") else if (p.single_select) i18n.tr("Escolha uma", "Choose one") else i18n.tr("Escolha quantas quiser", "Choose any");
        d.text(dl, fam.get(.medium), 13, x, y + 30, ctx.col(.faint), hint);
        y += head_h + 12;
        const card: d.Rect = .{ .x = x, .y = y, .w = rw, .h = @as(f32, @floatFromInt(p.options.len)) * option_h };
        d.rect(dl, card, ctx.col(.rail).mix(ctx.col(.surface), 0.35), 8);
        d.border(dl, card, ctx.col(.border), 8, 1);
        for (p.options, 0..) |opt, k| {
            const rr: d.Rect = .{ .x = card.x, .y = card.y + @as(f32, @floatFromInt(k)) * option_h, .w = card.w, .h = option_h };
            if (k > 0) d.line(dl, rr.x + 1, rr.y, rr.right() - 1, rr.y, ctx.col(.border), 1);
            optionRow(ctx, fam, dl, rr, p, opt, ob.picked(opt.id), guild, rev, now_ms);
        }
        y = card.bottom() + 16;
    }
    return y;
}

const option_h: f32 = 64;

fn optionRow(ctx: *d.Ctx, fam: *d.Family, dl: *c.ImDrawList, rr: d.Rect, p: onboarding.Prompt, opt: onboarding.Option, on: bool, guild: Id, rev: u32, now_ms: i64) void {
    const busy = isPending(opt.id, rev, now_ms);
    const hb = d.hit(ctx, @truncate(opt.id), rr);
    qa.mark(rr, "onboarding-option:{d}", .{opt.id});
    const k = anim.to(anim.id("cnr-opt", opt.id), if (hb.hovered) 1 else 0, 24);
    if (k > 0.01) d.rect(dl, rr.inset(1, 1), ctx.col(.hover).alpha(k * 0.6), 6);
    const dim: f32 = if (busy) 0.55 else 1;
    // Emoji: a Unicode one is text, a custom one an image (initials in data-saver mode).
    const box: d.Rect = .{ .x = rr.x + 16, .y = rr.y + (rr.h - 28) / 2, .w = 28, .h = 28 };
    if (opt.emoji) |em| {
        if (em.id != 0) {
            if (emoji_img.enabled(ctx)) {
                emoji_img.draw(ctx, dl, em.id, em.animated, box, dim, hb.hovered, false);
            } else {
                d.rect(dl, box, ctx.col(.text).alpha(0.08), 6);
                const ini = d.utf8Prefix(em.name, 2);
                const f = fam.get(.semibold);
                d.text(dl, f, 12, box.x + (box.w - d.width(f, 12, ini)) / 2, d.centerY(box, 12), ctx.col(.muted), ini);
            }
        } else if (em.name.len > 0) {
            const f = ctx.ui.get(.regular);
            d.text(dl, f, 24, box.x, box.y, d.Rgba.white.alpha(dim), em.name);
        }
    }
    const tx = rr.x + 60;
    const limit = rr.w - 60 - 56;
    const ty: f32 = if (opt.description.len > 0) rr.y + 11 else d.centerY(rr, 16);
    _ = d.textClipped(dl, fam.get(.semibold), 16, tx, ty, ctx.col(.text).alpha(dim), opt.title, limit);
    if (opt.description.len > 0) _ = d.textClipped(dl, fam.get(.regular), 13, tx, rr.y + 34, ctx.col(.muted).alpha(dim), firstLine(opt.description), limit);
    // A radio for one choice, a checkbox for several.
    const cx = rr.right() - 34;
    const cy = rr.y + rr.h / 2;
    if (p.single_select) {
        if (on) {
            d.circle(dl, cx, cy, 11, ctx.col(.accent).alpha(dim));
            d.circle(dl, cx, cy, 4.5, d.Rgba.white.alpha(dim));
        } else {
            // A ring: the muted disc with the card's own color inside.
            d.circle(dl, cx, cy, 11, ctx.col(.muted).alpha(dim));
            d.circle(dl, cx, cy, 9, ctx.col(.rail).mix(ctx.col(.surface), 0.35));
        }
    } else checkbox(ctx, dl, cx, cy, on, false, busy);
    if (hb.clicked and !busy) {
        markPending(opt.id, rev, now_ms);
        ctx.act(.{ .conta = .{ .onboarding_pick = .{ .guild = guild, .option = opt.id } } });
    }
}
