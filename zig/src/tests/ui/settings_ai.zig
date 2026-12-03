//! P9: Settings › AI — the switch, and a provider chosen from its menu.
const std = @import("std");
const ui = @import("nanoui").ui;
const app = @import("kea");
const Fixture = @import("fixture.zig").Fixture;

const gpa = std.testing.allocator;
const t = std.testing;

fn clickControl(f: *Fixture, role: ui.A11yRole, label: []const u8) !void {
    const c = &f.tester.ctx;
    for (c.a11y_items.items) |item| if (item.role == role and std.mem.eql(u8, item.label, label)) {
        var r = c.rects.get(item.id) orelse return error.NoControl;
        if (c.rects.get(f.browser.settings.scroll_id)) |sr| {
            if (r.y + r.h > sr.y + sr.h) {
                f.tester.scroll(sr.x + sr.w / 2, sr.y + sr.h / 2, -(r.y + r.h - (sr.y + sr.h) + 24));
                r = c.rects.get(item.id) orelse return error.NoControl;
            }
        }
        return f.tester.click(r.x + r.w / 2, r.y + r.h / 2);
    };
    return error.NoControl;
}

test "settings AI page turns AI on and picks a provider" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    b.prefs.set("ai", false);
    app.settings.open(b, .ai);
    f.tester.settle(1);
    try t.expectEqual(app.settings.Page.ai, b.settings.page.?);
    try clickControl(&f, .switch_toggle, "Use AI on pages");
    try t.expect(b.prefs.ai);
    f.tester.settle(1);
    try t.expect(f.tester.hasText("Where it runs"));

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const items = try app.settings_ai.providerItems(arena.allocator(), b, 0);
    try t.expectEqualStrings("Choose…", items[0].label);
    try t.expectEqualStrings("Anthropic", items[1].label);
    const click = items[1].click.?;
    click.func(click.ctx, undefined);
    try t.expectEqualStrings("anthropic", b.prefs.ai_provider.?);
    f.tester.settle(1);
    try t.expect(f.tester.hasText("Paste your API key"));
}

test "settings AI retry stepper defaults to 10 and updates ai_retries" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    b.prefs.set("ai", true);
    app.settings.open(b, .ai);
    f.tester.settle(1);
    try t.expectEqual(@as(u32, 10), b.prefs.aiRetryLimit());
    try t.expect(f.tester.hasText("Retry failed requests"));
    try t.expect(f.tester.hasText("10 times"));

    try clickControl(&f, .button, "Decrease retries");
    f.tester.settle(1);
    try t.expectEqual(@as(u32, 9), b.prefs.aiRetryLimit());
    try t.expect(f.tester.hasText("9 times"));

    try clickControl(&f, .button, "Increase retries");
    f.tester.settle(1);
    try clickControl(&f, .button, "Increase retries");
    f.tester.settle(1);
    try t.expectEqual(@as(u32, 11), b.prefs.aiRetryLimit());
    try t.expect(f.tester.hasText("11 times"));
}

test "settings AI coding-agent switches default safely and toggle prefs" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    try t.expect(b.prefs.agent_api);
    try t.expect(!b.prefs.agent_mutations);
    app.settings.open(b, .ai);
    f.tester.settle(1);
    try t.expect(f.tester.hasText("Local coding-agent API"));
    try t.expect(f.tester.hasText("Allow gated edits from coding agents"));

    try clickControl(&f, .switch_toggle, "Allow gated edits from coding agents");
    f.tester.settle(1);
    try t.expect(b.prefs.agent_mutations);

    try clickControl(&f, .switch_toggle, "Local coding-agent API");
    f.tester.settle(1);
    try t.expect(!b.prefs.agent_api);
    try t.expect(!f.tester.hasText("Allow gated edits from coding agents"));

    try clickControl(&f, .switch_toggle, "Local coding-agent API");
    f.tester.settle(1);
    try t.expect(b.prefs.agent_api);
    try t.expect(f.tester.hasText("Allow gated edits from coding agents"));
}

test "settings AI shopping toggle updates pref and rejects unsafe repo URL" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    b.prefs.set("ai", true);
    app.settings.open(b, .ai);
    f.tester.settle(1);
    try t.expect(b.prefs.ai_shopping);
    try t.expect(f.tester.hasText("Shopping Promo Codes"));

    try clickControl(&f, .switch_toggle, "Shopping Promo Codes");
    f.tester.settle(1);
    try t.expect(!b.prefs.ai_shopping);

    try clickControl(&f, .switch_toggle, "Shopping Promo Codes");
    f.tester.settle(1);
    try t.expect(b.prefs.ai_shopping);

    b.settings.ai.repo_url.set("javascript:alert(1)");
    f.tester.settle(1);
    try clickControl(&f, .button, "Save");
    f.tester.settle(1);
    try t.expectEqualStrings("", b.prefs.shopping_repo_url);
    try t.expect(f.tester.containsText("Use a public https:// JSON URL"));
}
