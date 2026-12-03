//! Floating shopping promo-code pill and expandable checkout card over a page
//! (evaluator.zig): zero collision with the find bar or Researcher overlay,
//! 100% iOS-safe, and compact enough for narrow split panes.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Browser = @import("../model/browser.zig").Browser;
const Tab = @import("../web/tab.zig").Tab;
const Palette = @import("../design/palette.zig").Palette;
const card = @import("../design/card.zig");
const controls = @import("../chrome/controls.zig");
const presence = @import("../chrome/presence.zig");
const spinner = @import("../chrome/spinner.zig").spinner;
const motion = @import("../design/motion.zig");
const researcher = @import("../ai/researcher.zig");
const store = @import("store.zig");
const evaluator = @import("evaluator.zig");
const Session = evaluator.Session;

const px = struct {
    fn v(n: f32) ui.Length {
        return .{ .px = n };
    }
}.v;

/// Draws the checkout promo-code pill or card at the top right of pane `at`.
pub fn draw(b: *Browser, c: *ui.Context, p: *const Palette, t: *Tab, at: ui.Rect, focused: bool) void {
    const s = evaluator.sessionFor(t) orelse return;
    const id = std.hash.Wyhash.hash(t.serial, "kea.shopping");
    const shown = !s.dismissed;
    const v = std.math.clamp(presence.presence(c, id, shown, motion.settle, motion.settle) orelse return, 0, 1);

    var top_target: f32 = if (focused and b.finder.finding) 54 else 12;
    var right_target: f32 = 14;
    if (researcher.entryFor(t)) |re| if (!re.dismissed and re.status != .checking) {
        if (re.minimized) top_target += 38 else if (at.w > 760) right_target = @min(@as(f32, 380), @max(@as(f32, 260), at.w * 0.36)) + 26 else top_target += researcherCardHeight(c);
    };
    const top = motion.glideTo(c, id, 0x746f70, top_target);
    const right_pad = motion.glideTo(c, id, 0x726967, right_target);
    const ex = std.math.clamp(motion.settleTo(c, id, 0x657870, if (s.expanded) 1 else 0), 0, 1);

    if (ex > 0.001) {
        layer(c, top, right_pad, v, ex);
        defer ui.end(c);
        expanded(b, c, p, t, s, at, top, right_pad, shown and s.expanded);
    }
    if (ex < 0.999) {
        layer(c, top, right_pad, v, 1 - ex);
        defer ui.end(c);
        pill(b, c, p, t, s, shown and !s.expanded);
    }
}

fn researcherCardHeight(c: *ui.Context) f32 {
    const none_node = std.math.maxInt(u32);
    if (c.stack.items.len == 0) return 220;
    var cur = c.node(c.stack.items[c.stack.items.len - 1]).first_child;
    while (cur != none_node) : (cur = c.node(cur).next) {
        const n = c.node(cur);
        if (n.style.absolute and n.style.scale_anchor.x == 1 and n.style.scale_anchor.y == 0 and n.first_child != none_node) {
            if (c.rects.get(c.node(n.first_child).id)) |r| if (r.h > 40) return r.h + 10;
        }
    }
    return 220;
}

fn layer(c: *ui.Context, top: f32, right_pad: f32, v: f32, k: f32) void {
    ui.column(c, .{ .absolute = true, .width = .fill, .align_items = .end, .padding = .{ .top = top, .right = right_pad }, .opacity = (0.02 + 0.98 * v) * k, .scale = (0.94 + 0.06 * v) * (0.92 + 0.08 * k), .scale_anchor = .{ .x = 0.5, .y = 0 }, .offset = .{ .y = -(1 - v) * 10 }, .group = true });
}

fn set(c: *ui.Context, field: *bool, val: bool) void {
    field.* = val;
    c.changed = true;
}

fn pill(b: *Browser, c: *ui.Context, p: *const Palette, t: *Tab, s: *Session, on: bool) void {
    const i = c.open(.{ .direction = .row, .gap = 6, .padding = .{ .left = 10, .right = 3, .top = 3, .bottom = 3 }, .radius = controls.capsule, .background = p.ground, .border = p.hairline, .shadow = card.swiftShadow(0.10, 14, 4), .align_items = .center }, "kea.shopping.pill");
    defer c.end();
    if (on) _ = c.interact(i, .{});

    if (s.phase == .searching or s.phase == .testing) spinner(c) else ui.icon(c, "tag", .{ .size = 11, .weight = .medium, .color = if (s.best_idx != null) p.safe else p.muted });

    var mbuf: [32]u8 = undefined;
    const label: []const u8 = if (s.best_idx) |bi|
        (if (bi < s.trials.items.len) c.print("{s} · -{s}", .{ s.trials.items[bi].code, store.formatMoney(&mbuf, s.best_savings_cents, s.currency) }) else "Promo codes")
    else if (s.phase == .searching)
        "Searching codes…"
    else if (s.phase == .testing)
        (if (s.status_note.len > 0) s.status_note else "Testing codes…")
    else if (s.page_codes.items.len > 0)
        c.print("Promo codes · {d}", .{s.page_codes.items.len})
    else
        "Promo codes";
    ui.text(c, label, .{ .size = 11.5, .color = p.ink });

    if (s.phase == .detected or s.phase == .stopped or s.phase == .failed or s.phase == .needs_consent) {
        if (controls.pill(c, p, "Find & Test", .{ .filled = true }).clicked and on) {
            evaluator.start(b, t);
            c.changed = true;
        }
    } else if (controls.pill(c, p, "Open", .{}).clicked and on) {
        set(c, &s.expanded, true);
    }
    if (controls.door(c, p, "xmark", .{ .help = "Dismiss" }).clicked and on) dismiss(c, t, s);
}

fn expanded(b: *Browser, c: *ui.Context, p: *const Palette, t: *Tab, s: *Session, at: ui.Rect, top: f32, right_pad: f32, on: bool) void {
    const w = @min(@as(f32, 340), @max(@as(f32, 220), at.w - right_pad - 14));
    const h = @min(@as(f32, 460), @max(@as(f32, 180), at.h - top - 16));
    const i = c.open(.{ .direction = .column, .width = px(w), .radius = 14, .background = p.ground.alpha(0.96), .border = p.hairline, .shadow = card.swiftShadow(0.12, 20, 6), .clip = true }, "kea.shopping.card");
    defer c.end();
    if (on) _ = c.interact(i, .{});

    header(c, p, t, s, on);

    ui.column(c, .{ .scroll = true, .gap = 8, .width = .fill, .max_height = h - 46, .padding = .{ .left = 12, .right = 12, .bottom = 12 } });
    defer ui.end(c);

    const sub = if (s.ai_note.len > 0) s.ai_note else if (s.is_private) "Private tab · on-device only" else if (s.used_web_search) "AI Web Search · Open Repo · Page" else "On-device · Open Repo · Page";
    ui.text(c, sub, .{ .size = 10.5, .color = p.muted, .wrap = true });

    if (s.phase == .needs_consent) consentBox(b, c, p, t, s, on);
    if (s.phase == .searching or s.phase == .testing) liveBar(c, p, t, s, on);
    if (s.phase == .done) if (s.best_idx) |bi| if (bi < s.trials.items.len) winnerBanner(c, p, s, bi);

    if (s.error_msg) |em| {
        ui.row(c, .{ .gap = 6, .width = .fill, .padding = .xy(10, 8), .radius = 8, .background = p.wash, .border = p.red.alpha(0.35), .align_items = .center });
        ui.icon(c, "exclamationmark.triangle", .{ .size = 11, .weight = .medium, .color = p.red });
        ui.text(c, em, .{ .size = 11.5, .color = p.ink, .wrap = true });
        ui.end(c);
    } else if ((s.phase == .done or s.phase == .stopped) and s.best_idx == null and s.status_note.len > 0) {
        ui.text(c, s.status_note, .{ .size = 11.5, .color = p.muted, .wrap = true });
    }

    if (s.trials.items.len > 0) {
        for (s.trials.items, 0..) |tr, idx| trialRow(b, c, p, t, s, tr, idx, on);
    } else for (s.page_codes.items, 0..) |ce, idx| {
        trialRow(b, c, p, t, s, .{ .code = ce.code, .label = ce.label, .source = ce.source }, idx, on);
    }

    if (s.phase == .detected or s.phase == .done or s.phase == .stopped or s.phase == .failed) {
        ui.row(c, .{ .width = .fill, .justify = .end, .padding = .{ .top = 2 } });
        if (controls.pill(c, p, if (s.phase == .detected) "Find & Test Codes" else "Test Again", .{ .filled = true }).clicked and on) {
            evaluator.start(b, t);
            c.changed = true;
        }
        ui.end(c);
    }
}

fn dismiss(c: *ui.Context, t: *Tab, s: *Session) void {
    if (s.phase == .searching or s.phase == .testing) evaluator.stop(t);
    set(c, &s.dismissed, true);
}

fn header(c: *ui.Context, p: *const Palette, t: *Tab, s: *Session, on: bool) void {
    ui.row(c, .{ .gap = 2, .width = .fill, .align_items = .center, .padding = .{ .left = 12, .right = 6, .top = 8, .bottom = 6 } });
    defer ui.end(c);
    if (s.phase == .searching or s.phase == .testing) spinner(c) else ui.icon(c, "tag", .{ .size = 12, .weight = .semibold, .color = if (s.best_idx != null) p.safe else p.muted });
    {
        ui.column(c, .{ .grow = 1, .min_width = 0, .padding = .{ .left = 6 } });
        defer ui.end(c);
        ui.text(c, "Shopping Codes", .{ .size = 12.5, .weight = .semibold, .color = p.ink, .truncate = .ellipsis });
        if (s.host.len > 0) ui.text(c, s.host, .{ .size = 10.5, .color = p.muted, .truncate = .ellipsis });
    }
    if (controls.door(c, p, "minus", .{ .help = "Minimize" }).clicked and on) set(c, &s.expanded, false);
    if (controls.door(c, p, "xmark", .{ .help = "Dismiss" }).clicked and on) dismiss(c, t, s);
}
fn consentBox(b: *Browser, c: *ui.Context, p: *const Palette, t: *Tab, s: *Session, on: bool) void {
    ui.column(c, .{ .gap = 8, .width = .fill, .padding = .xy(10, 9), .radius = 10, .background = p.wash.alpha(0.75), .border = p.hairline });
    defer ui.end(c);
    const prov = if (s.provider_name.len > 0) s.provider_name else "AI";
    ui.text(c, c.print("Allow {s} to search active codes for {s} and future checkouts? Only the store domain, currency, and rounded subtotal are shared.", .{ prov, s.host }), .{ .size = 11.5, .color = p.ink, .wrap = true });
    ui.row(c, .{ .gap = 6, .align_items = .center });
    if (controls.pill(c, p, "Allow & Search", .{ .filled = true }).clicked and on) {
        evaluator.consentAndStart(b, t);
        c.changed = true;
    }
    if (controls.pill(c, p, "Local Only", .{}).clicked and on) {
        evaluator.startLocalOnly(b, t);
        c.changed = true;
    }
    ui.end(c);
}

fn liveBar(c: *ui.Context, p: *const Palette, t: *Tab, s: *Session, on: bool) void {
    ui.row(c, .{ .gap = 8, .width = .fill, .padding = .xy(10, 7), .radius = 9, .background = p.wash.alpha(0.6), .align_items = .center });
    defer ui.end(c);
    spinner(c);
    ui.column(c, .{ .grow = 1, .min_width = 0 });
    ui.text(c, if (s.status_note.len > 0) s.status_note else if (s.phase == .searching) "Searching codes…" else "Testing codes…", .{ .size = 11.5, .color = p.ink, .truncate = .ellipsis });
    ui.end(c);
    if (controls.pill(c, p, "Stop", .{ .tint = p.red }).clicked and on) {
        evaluator.stop(t);
        c.changed = true;
    }
}

fn winnerBanner(c: *ui.Context, p: *const Palette, s: *const Session, bi: usize) void {
    var mbuf: [32]u8 = undefined;
    const money = store.formatMoney(&mbuf, s.best_savings_cents, s.currency);
    ui.row(c, .{ .gap = 6, .width = .fill, .padding = .xy(10, 8), .radius = 9, .background = p.safe.alpha(0.14), .border = p.safe.alpha(0.45), .align_items = .center });
    defer ui.end(c);
    ui.icon(c, "checkmark.circle.fill", .{ .size = 12, .weight = .semibold, .color = p.safe });
    const applied = s.last_applied_idx == bi;
    const verb = if (applied) "Best applied" else "Best found";
    ui.text(c, c.print("{s}: {s} saves {s}", .{ verb, s.trials.items[bi].code, money }), .{ .size = 11.5, .weight = .semibold, .color = p.safe, .wrap = true });
}

fn sourceLabel(src: store.Source) []const u8 {
    return switch (src) {
        .page => "Page",
        .repo => "Repo",
        .ai_web => "AI",
        .local => "Saved",
        .user => "Custom",
    };
}

fn trialRow(b: *Browser, c: *ui.Context, p: *const Palette, t: *Tab, s: *const Session, tr: evaluator.Trial, idx: usize, on: bool) void {
    _ = c.open(.{ .direction = .column, .gap = 4, .width = .fill, .padding = .xy(9, 7), .radius = 9, .background = p.wash.alpha(0.45) }, c.print("kea.shopping.row.{d}", .{idx}));
    defer c.end();

    ui.row(c, .{ .gap = 6, .width = .fill, .align_items = .center });
    ui.text(c, tr.code, .{ .size = 12, .weight = .semibold, .color = p.ink, .truncate = .ellipsis });
    ui.row(c, .{ .padding = .xy(5, 1.5), .radius = 5, .background = p.ground, .border = p.hairline });
    ui.text(c, sourceLabel(tr.source), .{ .size = 9.5, .color = p.muted });
    ui.end(c);
    ui.column(c, .{ .grow = 1 });
    ui.end(c);
    if (controls.pill(c, p, "Copy", .{ .help = "Copy code" }).clicked and on) {
        b.kea.writeClipboard(tr.code);
        c.changed = true;
    }
    if (controls.pill(c, p, "Apply", .{ .help = "Apply code" }).clicked and on) {
        evaluator.applyOne(t, tr.code);
        c.changed = true;
    }
    ui.end(c);

    var mbuf: [32]u8 = undefined;
    const status_text: ?[]const u8 = switch (tr.status) {
        .pending => null,
        .testing => "Testing…",
        .applied => if (tr.savings_cents > 0) c.print("-{s}", .{store.formatMoney(&mbuf, tr.savings_cents, s.currency)}) else "Applied",
        .rejected => "Rejected",
        .no_change => "No change",
        .failed => "Failed",
    };
    const status_color: ui.Color = switch (tr.status) {
        .applied => p.safe,
        .rejected, .failed => p.red,
        .testing => p.sunset,
        .pending, .no_change => p.muted,
    };
    const note = if (tr.site_message.len > 0) tr.site_message else tr.label;
    if (status_text != null or note.len > 0) {
        ui.row(c, .{ .gap = 6, .width = .fill, .align_items = .center });
        if (status_text) |st| ui.text(c, st, .{ .size = 10.5, .weight = .medium, .color = status_color });
        if (note.len > 0) ui.text(c, note, .{ .size = 10.5, .color = p.muted, .truncate = .ellipsis });
        ui.end(c);
    }
}
