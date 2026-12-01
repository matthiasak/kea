//! `BookmarksSidebar` (Bookmarks.swift 1505-1580): the bookmarks in a column
//! of their own beside the page — the dropdown's tree, a click opening a
//! page, a drag putting it in order. The frame, its edge and its header's
//! doors are the side panels' (`side_panels.zig`); this is what is in it.
const ui = @import("nanoui").ui;
const Browser = @import("../../model/browser.zig").Browser;
const Palette = @import("../../design/palette.zig").Palette;
const plate = @import("../controls_plate.zig");
const sheet = @import("../sheet.zig");
const state = @import("state.zig");
const outline = @import("outline.zig");
const controls = @import("../controls.zig");
const spinner = @import("../spinner.zig").spinner;
const organize_auto = @import("../../ai/organize_auto.zig");

/// The header's lead: its name, and Manage.
pub fn headerLead(b: *Browser, c: *ui.Context, p: *const Palette) void {
    // Narrow, the name gives way first, as SwiftUI shrinks a Text.
    ui.text(c, "Bookmarks", .{ .size = 12, .weight = .semibold, .color = p.muted, .truncate = .ellipsis });
    _ = c.leaf(.{ .grow = 1, .min_width = 0 }, .none, null);
    if (plate.quick(c, p, "Manage", null).clicked) sheet.show(b, .bookmarking);
}

/// Under the header, filling the rest: the tree, or a word when there is none.
pub fn content(b: *Browser, c: *ui.Context, p: *const Palette) void {
    const s = &b.marks_ui;
    // Opened as the list first shows (`@State` initial value).
    if (!s.sidebar_ready) {
        s.sidebar_ready = true;
        state.opening(b.gpa, &s.sidebar, b.bookmarks.roots);
    }
    if (b.bookmarks.isEmpty()) {
        ui.column(c, .{ .width = .fill, .padding = .all(12) });
        ui.text(c, "No bookmarks yet. Pocket this page with \u{21E7}\u{2318}B.", .{ .size = 12, .color = p.muted, .wrap = true });
        ui.end(c);
        return;
    }
    autoBar(b, c, p);
    ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(6) });
    outline.view(b, c, p, .{ .list = .sidebar });
    ui.end(c);
}

fn autoBar(b: *Browser, c: *ui.Context, p: *const Palette) void {
    switch (organize_auto.activeStatus(b.kea.ai)) {
        .categorizing => {
            ui.row(c, .{ .width = .fill, .gap = 6, .padding = .xy(10, 6), .align_items = .center });
            defer ui.end(c);
            spinner(c);
            ui.text(c, "Categorizing\u{2026}", .{ .size = 11.5, .color = p.muted, .truncate = .ellipsis });
            return;
        },
        .retrying => |r| {
            ui.row(c, .{ .width = .fill, .gap = 6, .padding = .xy(10, 6), .align_items = .center });
            defer ui.end(c);
            spinner(c);
            ui.text(c, c.print("Retrying ({d}/{d})\u{2026}", .{ r.attempt, r.max }), .{ .size = 11.5, .color = p.muted, .truncate = .ellipsis });
            return;
        },
        else => {},
    }
    const fail = organize_auto.firstFailed(b.kea.ai) orelse return;
    const bar_i = c.open(.{ .direction = .row, .width = .fill, .gap = 6, .padding = .xy(10, 6), .align_items = .center }, null);
    defer c.end();
    c.help(bar_i, fail.why);
    ui.icon(c, "exclamationmark.triangle", .{ .size = 10.5, .color = p.red });
    ui.column(c, .{ .grow = 1, .min_width = 0 });
    ui.text(c, "Categorize failed", .{ .size = 11.5, .color = p.muted, .truncate = .ellipsis });
    ui.end(c);
    if (controls.pill(c, p, "Retry", .{}).clicked) {
        const shy = if (b.activeTab()) |t| t.shy else false;
        organize_auto.retry(b.kea.ai, b.bookmarks, fail.id, shy);
        b.redraw();
    }
    const clr = c.open(.{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .radius = 9, .align_items = .center, .justify = .center, .control = true }, null);
    const cit = c.interact(clr, .{});
    c.help(clr, "Dismiss");
    c.addA11y(clr, .button, "Dismiss", "", false, true);
    ui.icon(c, "xmark", .{ .size = 8.5, .weight = .semibold, .color = if (cit.hovered) p.ink else p.muted });
    c.end();
    if (cit.clicked) {
        organize_auto.clearFailed(b.kea.ai, fail.id);
        b.redraw();
    }
}
