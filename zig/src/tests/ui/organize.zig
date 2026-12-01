//! P9: Organize with AI in the bookmarks manager — the proposal shown in
//! place of the list, and Apply putting it in.
const std = @import("std");
const app = @import("kea");
const Fixture = @import("fixture.zig").Fixture;
const client = app.ai_client;

const gpa = std.testing.allocator;

/// Every answer: the two sites, swapped, in a folder of their own.
pub fn stream(_: ?*anyopaque, _: *app.ai_core.Ai, _: client.Ask, sink: client.Sink) ?client.Handle {
    sink.piece(sink.ctx, "{\"tree\":[{\"folder\":\"Sites\",\"items\":[2,1]}]}");
    sink.done(sink.ctx, null);
    return null;
}

/// AI on, run by Ollama with a model, answered by `stream`.
pub fn ready(b: *app.Browser) void {
    const m = b.kea.ai;
    m.client = .{ .ctx = null, .stream = stream };
    m.prefs.set("ai", true);
    m.prefs.set("ai_provider", "ollama");
    m.prefs.setAIModel("m", "ollama");
}

test "organize with AI shows the proposal and Apply reorganises" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .sidebar = false });
    defer f.deinit();
    const b = f.browser;
    _ = b.bookmarks.add("https://a.example/", "Alpha");
    _ = b.bookmarks.add("https://b.example/", "Beta");
    ready(b);
    app.sheet.show(b, .bookmarking);
    f.tester.settle(1);
    // Headless, the instruction isn't asked; the checks pass and nothing is said.
    app.bookmarks_proposal.organizeBookmarks(b);
    try std.testing.expect(b.bookmarking);
    app.bookmarks_proposal.send(b, "");
    f.tester.settle(1);
    try std.testing.expect(b.marks_ui.picks.proposal != null);
    try std.testing.expect(f.tester.hasText("2 bookmarks in 1 folder"));
    try std.testing.expect(f.tester.hasText("Apply"));
    try f.tester.clickText("Apply");
    f.tester.settle(1);
    try std.testing.expect(b.marks_ui.picks.proposal == null);
    try std.testing.expectEqual(@as(usize, 1), b.bookmarks.roots.len);
    try std.testing.expectEqualStrings("Sites", b.bookmarks.roots[0].title);
    try std.testing.expectEqualStrings("Beta", b.bookmarks.roots[0].children.?[0].title);
}

fn flatStream(_: ?*anyopaque, _: *app.ai_core.Ai, _: client.Ask, sink: client.Sink) ?client.Handle {
    sink.piece(sink.ctx, "{\"groups\":[{\"category\":\"AI & ML Research\",\"items\":[1]},{\"category\":\"EE & Chip Design\",\"items\":[3]},{\"category\":\"Housing Search\",\"items\":[2,4]}],\"remove\":[]}");
    sink.done(sink.ctx, null);
    return null;
}

test "organize with AI defaults to flat semantic-neighbor categories and Apply renders headers" {
    var f: Fixture = undefined;
    try f.init(gpa, .{ .sidebar = false });
    defer f.deinit();
    const b = f.browser;
    _ = b.bookmarks.add("https://arxiv.org/", "arXiv");
    _ = b.bookmarks.add("https://zillow.com/", "Zillow");
    _ = b.bookmarks.add("https://digikey.com/", "DigiKey");
    _ = b.bookmarks.add("https://redfin.com/", "Redfin");
    ready(b);
    b.kea.ai.client = .{ .ctx = null, .stream = flatStream };
    app.sheet.show(b, .bookmarking);
    f.tester.settle(1);
    app.bookmarks_proposal.send(b, "");
    f.tester.settle(1);
    try std.testing.expect(f.tester.hasText("4 bookmarks in 3 categories"));
    try std.testing.expect(f.tester.hasText("AI & ML Research"));
    try std.testing.expect(f.tester.hasText("EE & Chip Design"));
    try std.testing.expect(f.tester.hasText("Housing Search"));
    try f.tester.clickText("Apply");
    f.tester.settle(1);
    try std.testing.expectEqual(@as(usize, 4), b.bookmarks.roots.len);
    for (b.bookmarks.roots) |r| try std.testing.expect(!r.isFolder());
    try std.testing.expectEqualStrings("AI & ML Research", b.bookmarks.roots[0].category.?);
    try std.testing.expectEqualStrings("EE & Chip Design", b.bookmarks.roots[1].category.?);
    try std.testing.expectEqualStrings("Housing Search", b.bookmarks.roots[2].category.?);
    try std.testing.expectEqualStrings("Housing Search", b.bookmarks.roots[3].category.?);
}

test "organize with AI shows live retry status and Stop cancels cleanly" {
    const Fail503 = struct {
        fn stream(_: ?*anyopaque, _: *app.ai_core.Ai, _: client.Ask, sink: client.Sink) ?client.Handle {
            sink.done(sink.ctx, .{ .http = .{ .status = 503, .said = "Service Unavailable" } });
            return null;
        }
    };
    var f: Fixture = undefined;
    try f.init(gpa, .{ .sidebar = false });
    defer f.deinit();
    const b = f.browser;
    _ = b.bookmarks.add("https://a.example/", "Alpha");
    _ = b.bookmarks.add("https://b.example/", "Beta");
    ready(b);
    b.kea.ai.client = .{ .ctx = null, .stream = Fail503.stream };
    b.kea.ai.retry_delay_ms = 5000;
    defer b.kea.ai.retry_delay_ms = null;
    app.sheet.show(b, .bookmarking);
    f.tester.settle(1);
    app.bookmarks_proposal.send(b, "group by topic");
    f.tester.advance(0.2);
    try std.testing.expect(b.marks_ui.picks.organizing != null);
    try std.testing.expect(b.marks_ui.picks.organize_task != null);
    try std.testing.expect(f.tester.hasText("Retrying Ollama (1/10)\u{2026}"));
    try std.testing.expect(f.tester.hasText("Stop"));
    try f.tester.clickText("Stop");
    f.tester.settle(1);
    try std.testing.expect(b.marks_ui.picks.organizing == null);
    try std.testing.expect(b.marks_ui.picks.organize_task == null);
}

test "organize with AI retains error and Retry button recovers with saved instruction" {
    const Mock = struct {
        calls: u32 = 0,
        recorded: [2][64]u8 = undefined,
        recorded_len: [2]usize = .{ 0, 0 },

        fn instr(self: *const @This(), idx: usize) []const u8 {
            return self.recorded[idx][0..self.recorded_len[idx]];
        }

        fn stream(ctx: ?*anyopaque, _: *app.ai_core.Ai, q: client.Ask, sink: client.Sink) ?client.Handle {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const slot: usize = @intCast(@min(self.calls, 1));
            self.calls += 1;
            if (q.messages.len > 0) {
                const marker = "My instruction: ";
                if (std.mem.lastIndexOf(u8, q.messages[0].text, marker)) |pos| {
                    const tail = q.messages[0].text[pos + marker.len ..];
                    const n = @min(tail.len, self.recorded[slot].len);
                    @memcpy(self.recorded[slot][0..n], tail[0..n]);
                    self.recorded_len[slot] = n;
                }
            }
            if (self.calls == 1) {
                sink.done(sink.ctx, .{ .http = .{ .status = 401, .said = "Unauthorized" } });
                return null;
            }
            sink.piece(sink.ctx, "{\"groups\":[{\"category\":\"Topics\",\"items\":[1,2]}],\"remove\":[]}");
            sink.done(sink.ctx, null);
            return null;
        }
    };
    var mock = Mock{};
    var f: Fixture = undefined;
    try f.init(gpa, .{ .sidebar = false });
    defer f.deinit();
    const b = f.browser;
    _ = b.bookmarks.add("https://a.example/", "Alpha");
    _ = b.bookmarks.add("https://b.example/", "Beta");
    ready(b);
    b.kea.ai.client = .{ .ctx = &mock, .stream = Mock.stream };
    app.sheet.show(b, .bookmarking);
    f.tester.settle(1);
    app.bookmarks_proposal.send(b, "group by topic");
    f.tester.settle(1);
    try std.testing.expectEqual(@as(u32, 1), mock.calls);
    try std.testing.expectEqualStrings("group by topic", mock.instr(0));
    try std.testing.expect(b.marks_ui.picks.organize_error != null);
    try std.testing.expect(f.tester.hasText("Retry"));
    try std.testing.expect(f.tester.hasText("Dismiss"));
    try f.tester.clickText("Retry");
    f.tester.settle(1);
    try std.testing.expectEqual(@as(u32, 2), mock.calls);
    try std.testing.expectEqualStrings("group by topic", mock.instr(1));
    try std.testing.expect(b.marks_ui.picks.organize_error == null);
    try std.testing.expect(b.marks_ui.picks.proposal != null);
}
