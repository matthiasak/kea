//! Headless UI tests for Shopping Promo Codes overlay (`shopping/view.zig`).
const std = @import("std");
const ui = @import("nanoui").ui;
const app = @import("kea");
const Fixture = @import("fixture.zig").Fixture;

const gpa = std.testing.allocator;
const t = std.testing;

fn clickButton(f: *Fixture, label: []const u8) !void {
    const c = &f.tester.ctx;
    for (c.a11y_items.items) |item| if (item.role == .button and std.mem.eql(u8, item.label, label)) {
        const r = c.rects.get(item.id) orelse return error.NotLaidOut;
        f.tester.click(r.x + r.w / 2, r.y + r.h / 2);
        return f.tester.settle(1);
    };
    return error.NoButton;
}

test "shopping detected pill renders and dismisses" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .tabs = 1 });
    defer f.deinit();
    defer app.shopping.forgetAll();
    const tab = f.browser.activeTab() orelse return error.NoTab;
    const s = app.shopping.seedForUiTest(tab, "shop.example", "USD", 10000) orelse return error.NoSession;
    f.tester.settle(1);
    try t.expect(f.tester.containsText("Promo codes"));
    try t.expect(f.tester.hasText("Find & Test"));
    try clickButton(&f, "Dismiss");
    try t.expect(s.dismissed);
    try t.expect(!f.tester.hasText("Find & Test"));
}

test "shopping unconsented cloud AI shows inline consent prompt" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .tabs = 1 });
    defer f.deinit();
    defer app.shopping.forgetAll();
    const b = f.browser;
    b.prefs.set("ai", true);
    b.prefs.set("ai_provider", "anthropic");
    _ = b.kea.ai.keys.save(b.kea.ai, "sk-ant-test", app.ai_core.anthropic);
    const tab = b.activeTab() orelse return error.NoTab;
    const s = app.shopping.seedForUiTest(tab, "shop.example", "USD", 10000) orelse return error.NoSession;
    s.phase = .needs_consent;
    s.expanded = true;
    f.tester.settle(1);
    try t.expect(f.tester.hasText("Allow & Search"));
    try t.expect(f.tester.hasText("Local Only"));
}

test "shopping completed winner banner copies code via Kea clipboard" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .tabs = 1 });
    defer f.deinit();
    defer app.shopping.forgetAll();
    const b = f.browser;
    const tab = b.activeTab() orelse return error.NoTab;
    const s = app.shopping.seedForUiTest(tab, "shop.example", "USD", 10000) orelse return error.NoSession;
    const ra = s.run_arena.allocator();
    try s.trials.append(s.gpa, .{
        .code = try ra.dupe(u8, "SAVE25"),
        .label = try ra.dupe(u8, "25% off"),
        .source = .repo,
        .status = .applied,
        .savings_cents = 2500,
    });
    s.best_idx = 0;
    s.best_savings_cents = 2500;
    s.phase = .done;
    s.expanded = true;
    f.tester.settle(1);
    try t.expect(f.tester.containsText("SAVE25"));
    try t.expect(f.tester.containsText("$25.00"));
    try clickButton(&f, "Copy");
    const clip = b.kea.readClipboard(gpa) orelse return error.NoClipboard;
    defer gpa.free(clip);
    try t.expectEqualStrings("SAVE25", clip);
}

test "shopping overlay renders alongside researcher without colliding scale_anchor nodes" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .tabs = 1 });
    defer f.deinit();
    defer app.shopping.forgetAll();
    const tab = f.browser.activeTab() orelse return error.NoTab;
    const e = app.researcher.track(tab, false) orelse return error.NoEntry;
    app.researcher.feed(e, "## [1] Abstract\nKea test.\n");
    e.status = .done;
    _ = app.shopping.seedForUiTest(tab, "shop.example", "USD", 10000) orelse return error.NoSession;
    f.tester.settle(1);
    var corner_layers: usize = 0;
    for (f.tester.ctx.nodes.items) |node| {
        if (node.style.absolute and node.style.scale_anchor.x == 1 and node.style.scale_anchor.y == 0) {
            corner_layers += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), corner_layers);
    try t.expect(f.tester.hasText("Feynman Researcher"));
    try t.expect(f.tester.containsText("Promo codes"));
}
