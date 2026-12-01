//! Automatic retries with exponential backoff for streaming AI requests.
//! Fast-fails on offline, cancelled, TLS, local-unreachable, and non-transient
//! HTTP errors; clones `client.Ask` into an internal arena so retries never
//! depend on caller-owned buffers.
const std = @import("std");
const objc = @import("nanoui").objc;
const json = @import("../data/json.zig");
const ai = @import("ai.zig");
const client = @import("client.zig");
const sse = @import("client_sse.zig");
const A = std.mem.Allocator;

/// True when the device is offline or data/roaming is disallowed.
pub fn isOffline(f: client.Failure) bool {
    return switch (f) {
        .@"unreachable" => |u| switch (u.code) {
            -1009, -1020, -1018 => true,
            else => false,
        },
        else => false,
    };
}

/// True for transient transport, timeout, rate-limit, server, or unreadable errors.
pub fn isRetryable(f: client.Failure, p: ai.Provider) bool {
    return switch (f) {
        .no_key, .refused_host => false,
        .unreadable => true,
        .http => |h| h.status == 408 or h.status == 429 or (h.status >= 500 and h.status <= 599),
        .@"unreachable" => |u| {
            if (u.code == -999 or isOffline(f) or (u.code <= -1200 and u.code >= -1206)) return false;
            if (u.code == -1004) return !p.isLocal();
            return switch (u.code) {
                -1001, -1005, -1003, -1006, 0 => true,
                else => false,
            };
        },
    };
}

/// Exponential backoff in ms: 500, 1000, 2000, 4000, 8000, 10000...
pub fn backoffMs(attempt: u32) u64 {
    const shift: u6 = @intCast(@min(attempt -| 1, 5));
    return @min(@as(u64, 500) << shift, 10_000);
}

const Timer = struct {
    alive: bool = true,
    asking: ?*Asking = null,
};

fn retryDelayMs(m: *const ai.Ai, attempt: u32) u64 {
    if (m.retry_delay_ms) |d| return d;
    if (m.testing) return 0;
    return backoffMs(attempt);
}

/// One answer asked for and read in, up to `most` characters, retrying
/// transient failures automatically up to `max_retries` (or `prefs.aiRetryLimit()`).
/// `on_end` runs once on completion, exhaustion, cut, or drop — never after `cancel`.
pub const Asking = struct {
    gpa: A,
    owner: *anyopaque,
    /// False: the owner has no use for it any more (dropped).
    on_piece: ?*const fn (*anyopaque, []const u8) bool = null,
    on_tool: ?*const fn (*anyopaque, sse.ToolEvent) void = null,
    /// Called before each retry with `(owner, attempt_1_based, max_retries, why)`.
    on_retry: ?*const fn (*anyopaque, u32, u32, []const u8) void = null,
    /// Optional semantic check on success; returning false treats it as retryable `.unreadable`.
    validate: ?*const fn (*anyopaque, []const u8) bool = null,
    on_end: *const fn (*anyopaque) void,
    most: usize,
    /// `most` counts UTF-8 bytes rather than characters.
    count_bytes: bool = false,
    max_retries: ?u32 = null,
    handle: ?client.Handle = null,
    starting: bool = false,
    over: bool = false,
    dropped: bool = false,
    /// Why it failed, on `gpa`; null when it finished.
    failure: ?[]u8 = null,
    http_status: ?i64 = null,
    text: std.ArrayList(u8) = .empty,
    chars: usize = 0,
    attempt: u32 = 0,
    retry_limit: u32 = 0,

    m: ?*ai.Ai = null,
    ask_arena: ?std.heap.ArenaAllocator = null,
    saved_ask: ?client.Ask = null,
    timer: ?*Timer = null,
    retry_now: bool = false,
    cancelled: bool = false,

    pub fn deinit(s: *Asking) void {
        s.cancel();
        if (s.ask_arena) |*ar| {
            ar.deinit();
            s.ask_arena = null;
        }
        s.saved_ask = null;
        if (s.failure) |f| {
            s.gpa.free(f);
            s.failure = null;
        }
        s.text.deinit(s.gpa);
    }

    pub fn reset(s: *Asking) void {
        s.cancelTimer();
        if (s.handle) |h| {
            s.handle = null;
            s.over = true;
            h.cancel();
        }
        if (s.ask_arena) |*ar| {
            ar.deinit();
            s.ask_arena = null;
        }
        s.saved_ask = null;
        s.m = null;
        if (s.failure) |f| {
            s.gpa.free(f);
            s.failure = null;
        }
        s.text.clearRetainingCapacity();
        s.chars = 0;
        s.attempt = 0;
        s.retry_limit = 0;
        s.http_status = null;
        s.over = false;
        s.dropped = false;
        s.starting = false;
        s.retry_now = false;
        s.cancelled = false;
    }

    /// The tail call of whoever starts it: `on_end` may free the owner.
    pub fn begin(s: *Asking, m: *ai.Ai, q: client.Ask) void {
        s.reset();
        s.m = m;
        s.retry_limit = s.max_retries orelse m.prefs.aiRetryLimit();
        s.ask_arena = .init(s.gpa);
        s.saved_ask = json.clone(s.ask_arena.?.allocator(), q) catch {
            s.ask_arena.?.deinit();
            s.ask_arena = null;
            s.over = true;
            s.failure = (@as(client.Failure, .unreadable)).describe(s.gpa) catch null;
            return s.on_end(s.owner);
        };
        s.runLoop();
    }

    pub fn cancel(s: *Asking) void {
        s.cancelTimer();
        s.cancelled = true;
        if (s.over) return;
        s.over = true;
        s.retry_now = false;
        if (s.handle) |h| {
            s.handle = null;
            h.cancel();
        }
    }

    fn cancelTimer(s: *Asking) void {
        if (s.timer) |t| {
            t.alive = false;
            t.asking = null;
            s.timer = null;
        }
    }

    fn runLoop(s: *Asking) void {
        const m = s.m orelse return;
        while (!s.over) {
            const q = s.saved_ask orelse return;
            s.retry_now = false;
            s.starting = true;
            const h = client.stream(m, q, .{
                .ctx = s,
                .piece = piece,
                .tool = if (s.on_tool != null) tool else null,
                .done = done,
            });
            s.starting = false;
            if (s.over) {
                if (h) |x| x.cancel();
                if (!s.cancelled) s.on_end(s.owner);
                return;
            }
            if (s.retry_now) {
                if (h) |x| x.cancel();
                continue;
            }
            if (s.timer != null) {
                if (h) |x| x.cancel();
                return;
            }
            s.handle = h;
            return;
        }
    }

    fn piece(raw: *anyopaque, text: []const u8) void {
        const s: *Asking = @ptrCast(@alignCast(raw));
        if (s.over) return;
        s.text.appendSlice(s.gpa, text) catch {};
        s.chars += if (s.count_bytes) text.len else std.unicode.utf8CountCodepoints(text) catch text.len;
        if (s.on_piece) |f| if (!f(s.owner, text)) {
            s.dropped = true;
            return s.cut();
        };
        if (s.chars > s.most) s.cut();
    }

    fn tool(raw: *anyopaque, ev: sse.ToolEvent) void {
        const s: *Asking = @ptrCast(@alignCast(raw));
        if (s.over) return;
        if (s.on_tool) |f| f(s.owner, ev);
    }

    /// Read as far as it went: the stream stopped, the answer kept.
    fn cut(s: *Asking) void {
        s.over = true;
        if (s.handle) |h| {
            s.handle = null;
            h.cancel();
        }
        if (!s.starting) s.on_end(s.owner);
    }

    fn finalize(s: *Asking, eff: ?client.Failure) void {
        s.over = true;
        s.handle = null;
        if (eff) |x| {
            if (x == .http) s.http_status = x.http.status;
            if (s.failure) |old| s.gpa.free(old);
            s.failure = x.describe(s.gpa) catch s.gpa.dupe(u8, "") catch null;
        }
        if (!s.starting) s.on_end(s.owner);
    }

    fn done(raw: *anyopaque, f: ?client.Failure) void {
        const s: *Asking = @ptrCast(@alignCast(raw));
        if (s.over) return;
        s.handle = null;
        const eff: ?client.Failure = if (f != null) f else if (s.validate) |v| (if (!v(s.owner, s.text.items)) .unreadable else null) else null;
        const m = s.m;
        const can_retry = eff != null and m != null and s.saved_ask != null and
            isRetryable(eff.?, s.saved_ask.?.provider) and s.attempt < s.retry_limit;
        if (!can_retry) return s.finalize(eff);

        s.attempt += 1;
        s.text.clearRetainingCapacity();
        s.chars = 0;
        s.http_status = null;
        if (s.failure) |old| {
            s.gpa.free(old);
            s.failure = null;
        }
        const gpa = s.gpa;
        const why = eff.?.describe(gpa) catch null;
        defer if (why) |w| gpa.free(w);
        if (s.on_retry) |cb| cb(s.owner, s.attempt, s.retry_limit, why orelse "");
        if (s.over) return;

        const delay_ms = retryDelayMs(m.?, s.attempt);
        if (delay_ms == 0) {
            if (s.starting) {
                s.retry_now = true;
                return;
            }
            return s.runLoop();
        }
        const t = std.heap.c_allocator.create(Timer) catch return s.finalize(eff);
        t.* = .{ .alive = true, .asking = s };
        s.timer = t;
        objc.dispatchAfter(delay_ms * std.time.ns_per_ms, t, timerFired);
    }

    fn timerFired(raw: ?*anyopaque) callconv(.c) void {
        const t: *Timer = @ptrCast(@alignCast(raw orelse return));
        defer std.heap.c_allocator.destroy(t);
        if (!t.alive) return;
        const s = t.asking orelse return;
        if (s.timer == t) s.timer = null;
        if (s.over) return;
        s.runLoop();
    }
};

// MARK: - tests

const testing = std.testing;
const Rig = @import("test_rig.zig").Rig;

test "isOffline, isRetryable, and backoffMs" {
    try testing.expect(isOffline(.{ .@"unreachable" = .{ .why = "offline", .code = -1009 } }));
    try testing.expect(isOffline(.{ .@"unreachable" = .{ .why = "no data", .code = -1020 } }));
    try testing.expect(isOffline(.{ .@"unreachable" = .{ .why = "roaming", .code = -1018 } }));
    try testing.expect(!isOffline(.{ .@"unreachable" = .{ .why = "timeout", .code = -1001 } }));
    try testing.expect(!isOffline(.unreadable));

    try testing.expect(!isRetryable(.no_key, ai.openAI));
    try testing.expect(!isRetryable(.refused_host, ai.openAI));
    try testing.expect(isRetryable(.unreadable, ai.openAI));
    for ([_]i64{ 408, 429, 500, 502, 503, 504, 599 }) |code|
        try testing.expect(isRetryable(.{ .http = .{ .status = code, .said = "" } }, ai.openAI));
    for ([_]i64{ 400, 401, 403, 404, 422 }) |code|
        try testing.expect(!isRetryable(.{ .http = .{ .status = code, .said = "" } }, ai.openAI));
    for ([_]i64{ -999, -1009, -1020, -1018, -1200, -1202, -1206, -1000 }) |code|
        try testing.expect(!isRetryable(.{ .@"unreachable" = .{ .why = "", .code = code } }, ai.openAI));
    for ([_]i64{ -1001, -1005, -1003, -1006, 0 }) |code|
        try testing.expect(isRetryable(.{ .@"unreachable" = .{ .why = "", .code = code } }, ai.openAI));
    try testing.expect(!isRetryable(.{ .@"unreachable" = .{ .why = "", .code = -1004 } }, ai.ollama));
    try testing.expect(isRetryable(.{ .@"unreachable" = .{ .why = "", .code = -1004 } }, ai.openAI));

    try testing.expectEqual(@as(u64, 500), backoffMs(1));
    try testing.expectEqual(@as(u64, 1000), backoffMs(2));
    try testing.expectEqual(@as(u64, 2000), backoffMs(3));
    try testing.expectEqual(@as(u64, 4000), backoffMs(4));
    try testing.expectEqual(@as(u64, 8000), backoffMs(5));
    try testing.expectEqual(@as(u64, 10_000), backoffMs(6));
    try testing.expectEqual(@as(u64, 10_000), backoffMs(10));
}

test "Asking retries transient failures, validates output, and clones Ask" {
    var rig: Rig = undefined;
    try rig.init(testing.allocator);
    defer rig.deinit();

    const Mock = struct {
        calls: u32 = 0,
        fail_until: u32 = 0,
        failure: client.Failure = .{ .http = .{ .status = 503, .said = "busy" } },
        reply: []const u8 = "ok",
        last_model: [32]u8 = @splat(0),
        last_model_len: usize = 0,

        fn stream(raw: ?*anyopaque, _: *ai.Ai, q: client.Ask, sink: client.Sink) ?client.Handle {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            const n = @min(q.model.len, self.last_model.len);
            @memcpy(self.last_model[0..n], q.model[0..n]);
            self.last_model_len = n;
            if (self.calls <= self.fail_until) {
                sink.done(sink.ctx, self.failure);
            } else {
                sink.piece(sink.ctx, self.reply);
                sink.done(sink.ctx, null);
            }
            return null;
        }
    };

    const Owner = struct {
        asking: Asking = undefined,
        retries: u32 = 0,
        ended: u32 = 0,
        cancel_on_retry: bool = false,
        accept_after: u32 = 0,
        valid_calls: u32 = 0,

        fn onRetry(raw: *anyopaque, _: u32, _: u32, _: []const u8) void {
            const o: *@This() = @ptrCast(@alignCast(raw));
            o.retries += 1;
            if (o.cancel_on_retry) o.asking.cancel();
        }
        fn onValidate(raw: *anyopaque, text: []const u8) bool {
            const o: *@This() = @ptrCast(@alignCast(raw));
            o.valid_calls += 1;
            return o.valid_calls > o.accept_after and text.len > 0;
        }
        fn onEnd(raw: *anyopaque) void {
            const o: *@This() = @ptrCast(@alignCast(raw));
            o.ended += 1;
        }
    };

    // 1. Retries transient 503 three times then succeeds.
    var mock: Mock = .{ .fail_until = 3 };
    rig.ai.client = .{ .ctx = &mock, .stream = Mock.stream };
    var o: Owner = .{};
    o.asking = .{ .gpa = testing.allocator, .owner = &o, .on_retry = Owner.onRetry, .on_end = Owner.onEnd, .most = 1024 };
    defer o.asking.deinit();
    var model_buf = [_]u8{ 'g', 'p', 't', '-', '5' };
    o.asking.begin(rig.ai, .{ .provider = ai.openAI, .model = &model_buf, .system = "sys", .messages = &.{.{ .role = .user, .text = "hi" }}, .key = "k" });
    try testing.expectEqual(@as(u32, 4), mock.calls);
    try testing.expectEqual(@as(u32, 3), o.retries);
    try testing.expectEqual(@as(u32, 1), o.ended);
    try testing.expect(o.asking.failure == null);
    try testing.expectEqualStrings("ok", o.asking.text.items);
    try testing.expectEqualStrings("gpt-5", mock.last_model[0..mock.last_model_len]);

    // 2. Non-retryable 400 fails immediately without retrying.
    mock = .{ .fail_until = 99, .failure = .{ .http = .{ .status = 400, .said = "bad" } } };
    o.retries = 0;
    o.ended = 0;
    o.asking.begin(rig.ai, .{ .provider = ai.openAI, .model = "m", .system = "", .messages = &.{}, .key = "k" });
    try testing.expectEqual(@as(u32, 1), mock.calls);
    try testing.expectEqual(@as(u32, 0), o.retries);
    try testing.expectEqual(@as(u32, 1), o.ended);
    try testing.expectEqual(@as(?i64, 400), o.asking.http_status);

    // 3. Validate returning false retries as unreadable until valid.
    mock = .{ .fail_until = 0, .reply = "good" };
    o.retries = 0;
    o.ended = 0;
    o.accept_after = 2;
    o.valid_calls = 0;
    o.asking.validate = Owner.onValidate;
    o.asking.begin(rig.ai, .{ .provider = ai.openAI, .model = "m", .system = "", .messages = &.{}, .key = "k" });
    try testing.expectEqual(@as(u32, 3), mock.calls);
    try testing.expectEqual(@as(u32, 2), o.retries);
    try testing.expectEqual(@as(u32, 1), o.ended);
    try testing.expect(o.asking.failure == null);

    // 4. Cancelling inside on_retry stops retries and suppresses on_end.
    mock = .{ .fail_until = 99 };
    o.retries = 0;
    o.ended = 0;
    o.asking.validate = null;
    o.cancel_on_retry = true;
    o.asking.begin(rig.ai, .{ .provider = ai.openAI, .model = "m", .system = "", .messages = &.{}, .key = "k" });
    try testing.expectEqual(@as(u32, 1), mock.calls);
    try testing.expectEqual(@as(u32, 1), o.retries);
    try testing.expectEqual(@as(u32, 0), o.ended);
}

test "Ai timeout constants match extended budgets" {
    try testing.expectEqual(@as(f64, 180), ai.request_timeout_s);
    try testing.expectEqual(@as(f64, 600), ai.resource_timeout_s);
}

test "Asking transient limits, partial reset, permanent fast-fail, and cancel during backoff" {
    var rig: Rig = undefined;
    try rig.init(testing.allocator);
    defer rig.deinit();

    const Probe = struct {
        calls: u32 = 0,
        fail_until: u32 = 0,
        failure: client.Failure = .{ .http = .{ .status = 503, .said = "busy" } },
        partial_before_fail: []const u8 = "",
        reply: []const u8 = "clean",

        fn stream(raw: ?*anyopaque, _: *ai.Ai, _: client.Ask, sink: client.Sink) ?client.Handle {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls <= self.fail_until) {
                if (self.partial_before_fail.len > 0) sink.piece(sink.ctx, self.partial_before_fail);
                sink.done(sink.ctx, self.failure);
            } else {
                sink.piece(sink.ctx, self.reply);
                sink.done(sink.ctx, null);
            }
            return null;
        }
    };
    const SinkOwner = struct {
        asking: Asking = undefined,
        retries: u32 = 0,
        ended: u32 = 0,
        fn onRetry(raw: *anyopaque, _: u32, _: u32, _: []const u8) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).retries += 1;
        }
        fn onEnd(raw: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).ended += 1;
        }
    };

    var probe: Probe = .{};
    rig.ai.client = .{ .ctx = &probe, .stream = Probe.stream };
    var o: SinkOwner = .{};
    o.asking = .{ .gpa = testing.allocator, .owner = &o, .on_retry = SinkOwner.onRetry, .on_end = SinkOwner.onEnd, .most = 1024 };
    defer o.asking.deinit();
    const base_ask: client.Ask = .{ .provider = ai.openAI, .model = "m", .system = "", .messages = &.{}, .key = "k" };

    // 1. Default ai_retries (10) exhausts at 11 total attempts.
    probe = .{ .fail_until = 99, .failure = .{ .@"unreachable" = .{ .why = "timed out", .code = -1001 } } };
    o.asking.begin(rig.ai, base_ask);
    try testing.expectEqual(@as(u32, 11), probe.calls);
    try testing.expectEqual(@as(u32, 10), o.retries);
    try testing.expectEqual(@as(u32, 1), o.ended);
    try testing.expect(o.asking.failure != null);

    // 2. Custom ai_retries (3) exhausts at 4 total attempts.
    rig.prefs.set("ai_retries", 3);
    probe = .{ .fail_until = 99, .failure = .{ .http = .{ .status = 429, .said = "limit" } } };
    o.retries = 0;
    o.ended = 0;
    o.asking.begin(rig.ai, base_ask);
    try testing.expectEqual(@as(u32, 4), probe.calls);
    try testing.expectEqual(@as(u32, 3), o.retries);
    try testing.expectEqual(@as(u32, 1), o.ended);
    try testing.expectEqual(@as(?i64, 429), o.asking.http_status);
    rig.prefs.set("ai_retries", 10);

    // 3. Transient failures recover without duplicating partial text emitted before drop.
    const transients = [_]struct { f: client.Failure, partial: []const u8 }{
        .{ .f = .{ .@"unreachable" = .{ .why = "timeout", .code = -1001 } }, .partial = "" },
        .{ .f = .{ .http = .{ .status = 429, .said = "rate" } }, .partial = "" },
        .{ .f = .{ .http = .{ .status = 503, .said = "down" } }, .partial = "" },
        .{ .f = .{ .@"unreachable" = .{ .why = "connect", .code = -1004 } }, .partial = "" },
        .{ .f = .{ .@"unreachable" = .{ .why = "lost", .code = -1005 } }, .partial = "partial" },
    };
    for (transients) |case| {
        probe = .{ .fail_until = 1, .failure = case.f, .partial_before_fail = case.partial, .reply = "clean" };
        o.retries = 0;
        o.ended = 0;
        o.asking.begin(rig.ai, base_ask);
        try testing.expectEqual(@as(u32, 2), probe.calls);
        try testing.expectEqual(@as(u32, 1), o.retries);
        try testing.expectEqual(@as(u32, 1), o.ended);
        try testing.expect(o.asking.failure == null);
        try testing.expectEqualStrings("clean", o.asking.text.items);
    }

    // 4. Permanent and offline failures stop after 1 attempt with 0 retries.
    const permanents = [_]struct { p: ai.Provider, f: client.Failure }{
        .{ .p = ai.openAI, .f = .{ .@"unreachable" = .{ .why = "offline", .code = -1009 } } },
        .{ .p = ai.openAI, .f = .{ .@"unreachable" = .{ .why = "no data", .code = -1020 } } },
        .{ .p = ai.openAI, .f = .{ .@"unreachable" = .{ .why = "cert", .code = -1202 } } },
        .{ .p = ai.openAI, .f = .no_key },
        .{ .p = ai.openAI, .f = .refused_host },
        .{ .p = ai.ollama, .f = .{ .@"unreachable" = .{ .why = "local", .code = -1004 } } },
        .{ .p = ai.openAI, .f = .{ .http = .{ .status = 401, .said = "unauth" } } },
        .{ .p = ai.openAI, .f = .{ .http = .{ .status = 403, .said = "denied" } } },
    };
    for (permanents) |case| {
        probe = .{ .fail_until = 99, .failure = case.f };
        o.retries = 0;
        o.ended = 0;
        var q = base_ask;
        q.provider = case.p;
        o.asking.begin(rig.ai, q);
        try testing.expectEqual(@as(u32, 1), probe.calls);
        try testing.expectEqual(@as(u32, 0), o.retries);
        try testing.expectEqual(@as(u32, 1), o.ended);
        try testing.expect(o.asking.failure != null);
    }

    // 5. Cancelling during async backoff leaks 0 bytes and suppresses on_end.
    rig.ai.retry_delay_ms = 5000;
    defer rig.ai.retry_delay_ms = null;
    probe = .{ .fail_until = 99, .failure = .{ .http = .{ .status = 503, .said = "busy" } } };
    o.retries = 0;
    o.ended = 0;
    o.asking.begin(rig.ai, base_ask);
    try testing.expectEqual(@as(u32, 1), probe.calls);
    try testing.expectEqual(@as(u32, 1), o.retries);
    try testing.expectEqual(@as(u32, 0), o.ended);
    try testing.expect(o.asking.timer != null);
    o.asking.cancel();
    try testing.expect(o.asking.timer == null);
    try testing.expectEqual(@as(u32, 0), o.ended);
}
