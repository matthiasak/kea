//! Ubi Chat's turns and composer: "Ask anything." stays over the composer
//! with the model's follow-ups, a question and an answer copy as written,
//! Retry answers again, and ↑/↓ walk the chat's own inputs.
const std = @import("std");
const app = @import("kea");
const Fixture = @import("fixture.zig").Fixture;
const chat = @import("chat.zig");
const md = @import("markdown.zig");

const gpa = std.testing.allocator;
const t = std.testing;
const prompt = "Ask, or type / or @…";

/// The `n`th text drawn that is exactly `s`, clicked.
fn clickNth(f: *Fixture, s: []const u8, n: usize) !void {
    var seen: usize = 0;
    for (f.tester.ctx.nodes.items) |node| switch (node.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, s)) {
            if (seen == n) return f.tester.click(node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2);
            seen += 1;
        },
        else => {},
    };
    return error.TextNotFound;
}

fn send(f: *Fixture, text: []const u8) void {
    f.tester.typeText(text);
    f.tester.key(.enter);
    f.tester.settle(1);
}

test "ask anything stays with follow-ups; copy, Markdown copy and retry" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);
    chat.reply = "**Bold** and `code` here.";
    defer chat.reply = chat.answer;
    chat.answered = 0;
    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try t.expect(f.tester.hasText("Ask anything."));
    try f.tester.clickText(prompt);
    send(&f, "What is a kea?");
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    // Still there once the chat began, with the model's follow-ups.
    try t.expect(f.tester.hasText("Ask anything."));
    for (chat.followups) |q| try t.expect(f.tester.hasText(q));

    // The question's Copy, then the answer's: the Markdown as written.
    try clickNth(&f, "Copy", 0);
    f.tester.settle(0.1);
    try t.expectEqualStrings("What is a kea?", f.tester.clipboard.items);
    try t.expect(f.tester.hasText("Copied"));
    try clickNth(&f, "Copy", 0);
    f.tester.settle(0.1);
    try t.expectEqualStrings("**Bold** and `code` here.", f.tester.clipboard.items);

    // Retry answers the same question again, in its place.
    const first_id = a.chat.turns[0].id;
    try f.tester.clickText("Retry");
    f.tester.settle(1);
    try t.expectEqual(@as(usize, 2), chat.answered);
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    try t.expect(!a.chat.turns[0].id.eql(first_id));
    try t.expectEqualStrings("What is a kea?", a.chat.turns[0].question);

    // A follow-up asks itself.
    try f.tester.clickText(chat.followups[1]);
    f.tester.settle(1);
    try t.expectEqual(@as(usize, 2), a.chat.turns.len);
    try t.expectEqualStrings(chat.followups[1], a.chat.turns[1].question);
}

test "up and down walk this chat's inputs while the composer is untouched" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);
    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try f.tester.clickText(prompt);
    send(&f, "First prompt");
    f.tester.typeText("Second");
    f.tester.setMods(.{ .shift = true });
    f.tester.key(.enter);
    f.tester.setMods(.{});
    send(&f, "multiline");
    try t.expectEqual(@as(usize, 2), a.chat.turns.len);
    const chat_a = a.chat.id;

    f.tester.key(.up);
    try t.expectEqualStrings("Second\nmultiline", a.draft.items);
    f.tester.key(.up);
    try t.expectEqualStrings("First prompt", b.chat.draft.text());
    f.tester.key(.down);
    try t.expectEqualStrings("Second\nmultiline", a.draft.items);
    f.tester.key(.down);
    try t.expectEqualStrings("", a.draft.items);

    // Typed text is never replaced.
    f.tester.typeText("Edited");
    f.tester.key(.up);
    try t.expectEqualStrings("Edited", a.draft.items);

    // Another chat has its own.
    a.new(false);
    f.tester.settle(1);
    try f.tester.clickText(prompt);
    f.tester.key(.up);
    try t.expectEqualStrings("", a.draft.items);
    send(&f, "Chat B question");
    f.tester.key(.up);
    try t.expectEqualStrings("Chat B question", a.draft.items);
    f.tester.key(.down);
    try t.expectEqualStrings("", a.draft.items);

    a.open(chat_a);
    f.tester.settle(1);
    try f.tester.clickText(prompt);
    f.tester.key(.up);
    try t.expectEqualStrings("Second\nmultiline", a.draft.items);
}

test "edit a question in place: escape and cancel keep it, send asks it again" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);
    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try f.tester.clickText(prompt);
    send(&f, "First question");
    send(&f, "Second question");
    try t.expectEqual(@as(usize, 2), a.chat.turns.len);
    const ui = @import("nanoui").ui;

    // Escape leaves both turns as they were.
    try clickNth(&f, "Edit", 0);
    f.tester.settle(1);
    try t.expectEqualStrings("First question", b.chat.edit_buf.text());
    try t.expect(b.chat.editing_turn.?.eql(a.chat.turns[0].id));
    _ = f.tester.shortcut(.{ .key = ui.Shortcut.escape });
    f.tester.settle(1);
    try t.expect(b.chat.editing_turn == null);
    try t.expectEqual(@as(usize, 2), a.chat.turns.len);

    // So does Cancel.
    try clickNth(&f, "Edit", 0);
    f.tester.settle(1);
    try f.tester.clickText("Cancel");
    f.tester.settle(1);
    try t.expect(b.chat.editing_turn == null);
    try t.expectEqual(@as(usize, 2), a.chat.turns.len);
    try t.expectEqualStrings("Second question", a.chat.turns[1].question);

    // Send: the later turn goes, the edited question is answered afresh.
    const before = chat.answered;
    try clickNth(&f, "Edit", 0);
    f.tester.settle(1);
    f.tester.typeText(", edited");
    try f.tester.clickText("Send");
    f.tester.settle(1);
    try t.expect(b.chat.editing_turn == null);
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    try t.expectEqualStrings("First question, edited", a.chat.turns[0].question);
    try t.expectEqual(before + 1, chat.answered);
    try t.expectEqualStrings(chat.answer, a.chat.turns[0].answer);

    // Return sends too.
    try clickNth(&f, "Edit", 0);
    f.tester.settle(1);
    f.tester.typeText(" again");
    f.tester.key(.enter);
    f.tester.settle(1);
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    try t.expectEqualStrings("First question, edited again", a.chat.turns[0].question);
}

test "a question's bubble draws its Markdown and math, a selection in it copies as written" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);
    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try f.tester.clickText(prompt);
    send(&f, "Check **this** $x_1$ please");
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    // The composer holds focus, its own text selected.
    f.tester.typeText("draft");
    f.tester.textOps(&.{.{ .command = .select_all }});
    f.tester.frame();
    try t.expect(f.tester.ctx.focused_text != null);

    try md.dragToCanvas(&f, "Check this ", 6, "$x_1$");
    try t.expectEqualStrings("**this** $x_1$", f.tester.clipboard.items);
}

fn clickButton(f: *Fixture, label: []const u8) !void {
    const c = &f.tester.ctx;
    for (c.a11y_items.items) |item| if (item.role == .button and std.mem.eql(u8, item.label, label)) {
        const r = c.rects.get(item.id) orelse return error.NotLaidOut;
        return f.tester.click(r.x + r.w / 2, r.y + r.h / 2);
    };
    return error.ButtonNotFound;
}

fn clickLastText(f: *Fixture, s: []const u8) !void {
    var rect: ?@import("nanoui").ui.Rect = null;
    for (f.tester.ctx.nodes.items) |node| switch (node.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, s)) {
            rect = node.rect;
        },
        else => {},
    };
    const r = rect orelse return error.TextNotFound;
    f.tester.click(r.x + r.w / 2, r.y + r.h / 2);
}

test "failed turn shows inline error and Retry button recovers" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);

    const Mock = struct {
        calls: u32 = 0,
        fn stream(raw: ?*anyopaque, _: *app.ai_core.Ai, q: app.ai_client.Ask, sink: app.ai_client.Sink) ?app.ai_client.Handle {
            if (std.mem.startsWith(u8, q.system, "Name this chat") or std.mem.startsWith(u8, q.system, "Suggest 3")) {
                sink.done(sink.ctx, null);
                return null;
            }
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == 1) {
                sink.done(sink.ctx, .{ .http = .{ .status = 401, .said = "Invalid key" } });
            } else {
                sink.piece(sink.ctx, "Recovered answer");
                sink.done(sink.ctx, null);
            }
            return null;
        }
    };
    var mock: Mock = .{};
    b.kea.ai.client = .{ .ctx = &mock, .stream = Mock.stream };
    defer b.kea.ai.client = app.ai_client.real;

    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try f.tester.clickText(prompt);
    send(&f, "Will this recover?");

    try t.expectEqual(@as(u32, 1), mock.calls);
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    try t.expect(a.chat.turns[0].failed != null);
    try t.expect(f.tester.containsText("Invalid key (401)"));
    try t.expect(f.tester.hasText("Retry"));

    try f.tester.clickText("Retry");
    f.tester.settle(1);
    try t.expectEqual(@as(u32, 2), mock.calls);
    try t.expectEqual(@as(usize, 1), a.chat.turns.len);
    try t.expect(a.chat.turns[0].failed == null);
    try t.expect(f.tester.containsText("Recovered answer"));
}

test "retrying turn shows live retry status and Stop cancels cleanly" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);
    b.kea.ai.retry_delay_ms = 5000;
    defer b.kea.ai.retry_delay_ms = null;

    const Mock = struct {
        fn stream(_: ?*anyopaque, _: *app.ai_core.Ai, _: app.ai_client.Ask, sink: app.ai_client.Sink) ?app.ai_client.Handle {
            sink.done(sink.ctx, .{ .http = .{ .status = 503, .said = "Busy" } });
            return null;
        }
    };
    b.kea.ai.client = .{ .ctx = null, .stream = Mock.stream };
    defer b.kea.ai.client = app.ai_client.real;

    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try f.tester.clickText(prompt);
    f.tester.typeText("Still trying?");
    f.tester.key(.enter);
    f.tester.advance(0.1);

    try t.expect(a.busy());
    try t.expect(f.tester.hasText("Retrying (1/10)…"));

    try clickButton(&f, "Stop");
    f.tester.advance(0.1);
    try t.expect(!a.busy());
}

test "compaction shows spinner/Stop, inline error on failure, and Retry recovers" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);

    const Mock = struct {
        fail: bool = true,
        fn stream(raw: ?*anyopaque, _: *app.ai_core.Ai, _: app.ai_client.Ask, sink: app.ai_client.Sink) ?app.ai_client.Handle {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail) {
                sink.done(sink.ctx, .{ .http = .{ .status = 503, .said = "Busy" } });
            } else {
                sink.piece(sink.ctx, "Folded summary");
                sink.done(sink.ctx, null);
            }
            return null;
        }
    };
    var mock: Mock = .{ .fail = true };
    b.kea.ai.client = .{ .ctx = &mock, .stream = Mock.stream };
    defer b.kea.ai.client = app.ai_client.real;
    defer b.kea.ai.retry_delay_ms = null;

    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    a.mutate({}, struct {
        fn seed(_: void, al: std.mem.Allocator, c: *@TypeOf(a.chat)) error{OutOfMemory}!void {
            const Turn = std.meta.Elem(@TypeOf(c.turns));
            const list = try al.alloc(Turn, 4);
            for (list, 0..) |*turn, i| {
                turn.* = .{
                    .id = app.json.Uuid.random(),
                    .question = try std.fmt.allocPrint(al, "Question {d}", .{i}),
                    .answer = try std.fmt.allocPrint(al, "Answer {d}", .{i}),
                    .done = true,
                };
            }
            c.turns = list;
        }
    }.seed);
    f.tester.settle(1);

    b.prefs.set("ai_retries", 1);
    b.kea.ai.retry_delay_ms = 5000;
    a.compact();
    f.tester.advance(0.1);
    try t.expect(a.compacting);
    try t.expect(f.tester.hasText("Compacting · Retrying (1/1)…"));
    try t.expect(f.tester.hasText("Stop"));
    try f.tester.clickText("Stop");
    f.tester.advance(0.1);
    try t.expect(!a.compacting);

    b.kea.ai.retry_delay_ms = null;
    b.prefs.set("ai_retries", 0);
    a.compact();
    f.tester.settle(1);
    try t.expect(!a.compacting);
    try t.expect(a.compact_error != null);
    try t.expect(f.tester.hasText("Retry"));
    try t.expect(f.tester.hasText("Dismiss"));

    mock.fail = false;
    try clickLastText(&f, "Retry");
    f.tester.settle(1);
    try t.expect(a.compact_error == null);
    try t.expect(a.chat.compacted != null);
    try t.expectEqualStrings("Folded summary", a.chat.summary.?);
}

fn assertCleanTextNodes(f: *Fixture, headings: []const []const u8) !void {
    for (f.tester.ctx.nodes.items) |node| switch (node.content) {
        .text => |tx| {
            try t.expect(!std.mem.eql(u8, tx.str, "?"));
            try t.expect(std.unicode.utf8ValidateSlice(tx.str));
        },
        else => {},
    };
    for (headings) |heading| {
        var found = false;
        for (f.tester.ctx.nodes.items) |node| switch (node.content) {
            .text => |tx| if (std.mem.eql(u8, tx.str, heading)) {
                found = true;
                const lay = f.tester.text.layout(tx.str, tx.style);
                const q_lay = f.tester.text.layout("?", tx.style);
                try t.expect(lay.glyphs.len > 1);
                if (q_lay.glyphs.len == 1) for (lay.glyphs) |g| {
                    try t.expect(g.glyph != q_lay.glyphs[0].glyph or g.font != q_lay.glyphs[0].font);
                };
            },
            else => {},
        };
        try t.expect(found);
    }
}

test "finished answer headings and tables survive streaming growth and post-answer chat mutation" {
    var f: Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const b = f.browser;
    chat.ready(b);

    const Mock = struct {
        sink: ?app.ai_client.Sink = null,
        fn stream(raw: ?*anyopaque, _: *app.ai_core.Ai, q: app.ai_client.Ask, sink: app.ai_client.Sink) ?app.ai_client.Handle {
            if (std.mem.startsWith(u8, q.system, "Name this chat") or std.mem.startsWith(u8, q.system, "Suggest 3")) {
                sink.done(sink.ctx, null);
                return null;
            }
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.sink = sink;
            return null;
        }
    };
    var mock: Mock = .{};
    b.kea.ai.client = .{ .ctx = &mock, .stream = Mock.stream };
    defer b.kea.ai.client = app.ai_client.real;

    b.toggleChat();
    f.tester.settle(1);
    const a = b.assisting orelse return error.NoChat;
    try t.expect(a.ask("Summarize"));
    const sink = mock.sink orelse return error.NoStream;

    const chunk1 =
        "# Big Picture\n\nOpening summary paragraph.\n\n" ++
        "## Core Claims\n\n" ++
        "| Metric | Result |\n|---|---|\n| Zeta | Valid |\n\n";
    sink.piece(sink.ctx, chunk1);
    f.tester.advance(0.4);
    // Settle the table into `blocks_cache` before forcing `live.answer` reallocation.
    sink.piece(sink.ctx, "Lead note: ");
    f.tester.advance(0.2);

    const filler = "Extended analytical commentary verifying convergence and spectral stability across critical strip regions. ";
    const chunk2 =
        filler ++ filler ++ filler ++ filler ++ filler ++ filler ++
        filler ++ filler ++ filler ++ filler ++ filler ++ filler ++
        filler ++ filler ++ filler ++ filler ++
        "\n\n### First-Principles Breakdown\n\nDetails with [Paper](https://example.com/paper) and $\\zeta(s) = \\sum_{n=1}^\\infty n^{-s}$.\n";
    sink.piece(sink.ctx, chunk2);
    // Frame immediately after `live.answer` reallocates while the cached settled prefix is reused.
    f.tester.frame();
    for ([_][]const u8{ "Big Picture", "Core Claims", "Metric", "Zeta" }) |s| try t.expect(f.tester.hasText(s));
    try assertCleanTextNodes(&f, &.{ "Big Picture", "Core Claims" });

    f.tester.advance(0.5);
    for ([_][]const u8{ "Big Picture", "Core Claims", "Metric", "Zeta" }) |s| try t.expect(f.tester.hasText(s));
    try assertCleanTextNodes(&f, &.{ "Big Picture", "Core Claims" });

    // Finish stream so the completed turn is rendered and cached from `chat_arena` #1.
    sink.done(sink.ctx, null);
    f.tester.settle(1);

    // Simulate post-answer title + follow-ups mutating the chat (`chat_arena.deinit()` with same `chat.id`).
    a.mutate({}, struct {
        fn postAnswer(_: void, al: std.mem.Allocator, c: *@TypeOf(a.chat)) error{OutOfMemory}!void {
            c.title = try al.dupe(u8, "Riemann Summary");
            const qs = [_][]const u8{ "How does continuation work?", "What is the functional equation?", "Where are nontrivial zeros?" };
            const list = try al.alloc([]const u8, qs.len);
            for (qs, 0..) |q, i| list[i] = try al.dupe(u8, q);
            c.followups = list;
        }
    }.postAnswer);
    for (0..8) |_| {
        const junk = try gpa.alloc(u8, 4096);
        @memset(junk, 0xFF);
        gpa.free(junk);
    }
    f.tester.settle(0.5);

    for ([_][]const u8{ "Big Picture", "Core Claims", "First-Principles Breakdown", "Metric", "Result", "Zeta", "Valid" }) |s| {
        try t.expect(f.tester.hasText(s));
    }
    try assertCleanTextNodes(&f, &.{ "Big Picture", "Core Claims", "First-Principles Breakdown" });

    const pixels = try f.tester.render(gpa);
    defer pixels.deinit(gpa);
    try t.expect(pixels.bytes.len > 0);
}
