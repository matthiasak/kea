//! The AI add-on's requests, and nothing else's (AIClient.swift): a session
//! of its own, with no cookies, no cache and nothing remembered, that speaks
//! only to the provider chosen — https, or plain http to this Mac alone — and
//! follows no redirect, so a key never goes anywhere but the host it was kept for.
//!
//! Three ways of writing a request cover every provider: OpenAI's chat
//! completions, Anthropic's messages and Gemini's generateContent. Each
//! answer comes back a piece at a time, as server-sent events.
//!
//! Nothing of a request is logged.
const std = @import("std");
const json = @import("../data/json.zig");
const url = @import("../data/url.zig");
const local = @import("../web/local_network.zig");
const urlsession = @import("../sys/urlsession.zig");
const ai = @import("ai.zig");
const sse = @import("client_sse.zig");

pub const Failure = sse.Failure;
const client_messages = @import("client_messages.zig");
pub const Role = enum { user, assistant, tool };
pub const Image = struct { media_type: []const u8, b64: []const u8 };
pub const Call = struct { id: []const u8, name: []const u8, args: []const u8, thought_sig: ?[]const u8 = null };
pub const Message = struct {
    role: Role,
    text: []const u8,
    images: []const Image = &.{},
    calls: []const Call = &.{},
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
};

/// One question: what is asked of `provider`. Borrowed for the call.
pub const Ask = struct {
    provider: ai.Provider,
    model: []const u8,
    /// What the model is for and how to treat the page.
    system: []const u8,
    messages: []const Message,
    key: ?[]const u8,
    max_tokens: u32 = 2048,
    /// Caps how many tokens Gemini thinks in first; null leaves it to the model.
    thinking: ?u32 = null,
    effort: ?@import("../data/prefs.zig").AiEffort = null,
    tools: bool = false,
    web_search: bool = false,
};

fn isReasoningModel(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "o1") or std.mem.startsWith(u8, model, "o3") or
        std.mem.startsWith(u8, model, "o4") or std.mem.startsWith(u8, model, "gpt-5");
}

fn isOpenRouterThinking(model: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(model, "google/gemini-2.5") or
        std.ascii.startsWithIgnoreCase(model, "google/gemini-3") or
        std.ascii.startsWithIgnoreCase(model, "google/gemini-4") or
        std.ascii.startsWithIgnoreCase(model, "openai/o") or
        std.ascii.startsWithIgnoreCase(model, "openai/gpt-5");
}

const GeminiFamily = enum { level_no_minimal, level_with_minimal, budget, legacy };
const GeminiThinking = struct { thinkingLevel: ?[]const u8 = null, thinkingBudget: ?u32 = null };

fn geminiName(raw: []const u8) []const u8 {
    return if (std.ascii.startsWithIgnoreCase(raw, "models/")) raw[7..] else raw;
}

fn geminiFamily(raw: []const u8) GeminiFamily {
    const m = geminiName(raw);
    if (std.ascii.startsWithIgnoreCase(m, "gemini-4") or std.ascii.startsWithIgnoreCase(m, "gemini-5")) return .level_no_minimal;
    if (std.ascii.startsWithIgnoreCase(m, "gemini-3")) {
        if (std.ascii.startsWithIgnoreCase(m, "gemini-3.6") or
            std.ascii.startsWithIgnoreCase(m, "gemini-3.5") or
            std.ascii.startsWithIgnoreCase(m, "gemini-3.1-flash") or
            std.ascii.startsWithIgnoreCase(m, "gemini-3-flash"))
            return .level_with_minimal;
        return .level_no_minimal;
    }
    if (std.ascii.startsWithIgnoreCase(m, "gemini-robotics-er-2")) return .level_with_minimal;
    if (std.ascii.startsWithIgnoreCase(m, "gemini-2.5")) return .budget;
    if (std.ascii.startsWithIgnoreCase(m, "gemini-") and std.ascii.endsWithIgnoreCase(m, "-latest")) return .level_no_minimal;
    return .legacy;
}

fn geminiSupportsUrlContext(raw: []const u8, fam: GeminiFamily) bool {
    const m = geminiName(raw);
    return switch (fam) {
        .legacy => false,
        .level_no_minimal => !std.ascii.startsWithIgnoreCase(m, "gemini-3-pro"),
        .level_with_minimal, .budget => true,
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    return false;
}

fn geminiThinking(raw: []const u8, fam: GeminiFamily, thinking: ?u32, effort: ?@import("../data/prefs.zig").AiEffort) ?GeminiThinking {
    const m = geminiName(raw);
    switch (fam) {
        .legacy => return null,
        .budget => {
            const want = thinking orelse (if (effort) |e| e.budget() else return null);
            const is_pro = containsIgnoreCase(m, "pro");
            const is_lite = containsIgnoreCase(m, "flash-lite");
            const budget: u32 = if (want == 0)
                (if (is_pro) 128 else 0)
            else if (is_lite)
                @max(want, 512)
            else
                want;
            return .{ .thinkingBudget = budget };
        },
        .level_no_minimal, .level_with_minimal => {
            if (thinking) |t| if (t == 0) {
                return .{ .thinkingLevel = if (fam == .level_with_minimal) "minimal" else "low" };
            };
            const Effort = @import("../data/prefs.zig").AiEffort;
            const eff: Effort = effort orelse blk: {
                const t = thinking orelse return null;
                break :blk if (t <= 2048) Effort.low else if (t <= 6144) Effort.medium else if (t <= 12288) Effort.high else Effort.max;
            };
            const supports_xhigh = std.ascii.startsWithIgnoreCase(m, "gemini-4-neon") or
                std.ascii.startsWithIgnoreCase(m, "gemini-4-hydrogen");
            const no_medium = std.ascii.startsWithIgnoreCase(m, "gemini-3-pro");
            const level: []const u8 = switch (eff) {
                .low => "low",
                .medium => if (no_medium) "high" else "medium",
                .high => "high",
                .max => if (supports_xhigh) "xhigh" else "high",
            };
            return .{ .thinkingLevel = level };
        },
    }
}

fn geminiMaxOutputTokens(fam: GeminiFamily, max_tokens: u32, cfg: ?GeminiThinking) u32 {
    return switch (fam) {
        .legacy => max_tokens,
        .level_no_minimal, .level_with_minimal => @max(max_tokens, 65536),
        .budget => if (cfg != null and cfg.?.thinkingBudget == 0) max_tokens else @max(max_tokens, 65536),
    };
}

/// Where the answer goes. `done` comes once, last — unless the stream is
/// cancelled first, when nothing more comes at all. Strings are borrowed
/// for the call.
pub const Sink = struct {
    ctx: *anyopaque,
    piece: *const fn (*anyopaque, []const u8) void,
    done: *const fn (*anyopaque, ?Failure) void,
    tool: ?*const fn (*anyopaque, sse.ToolEvent) void = null,
};

/// A stream under way.
pub const Handle = struct {
    ctx: *anyopaque,
    stop: *const fn (*anyopaque) void,

    /// Stopped: the sink hears nothing more.
    pub fn cancel(h: Handle) void {
        h.stop(h.ctx);
    }
};

/// How an answer is asked for: `real`, or a test's stand-in. `stream` may
/// finish before it returns, and returns null then.
pub const Client = struct {
    ctx: ?*anyopaque = null,
    stream: *const fn (?*anyopaque, *ai.Ai, Ask, Sink) ?Handle,
};

pub const real: Client = .{ .stream = realStream };

/// Where a provider's requests may go: its own host, over https, or this
/// Mac over plain http for the apps that run on it.
pub fn allowed(m: *const ai.Ai, address: []const u8, p: ai.Provider) bool {
    const parts = url.Parts.parse(address) orelse return false;
    const scheme = parts.scheme orelse return false;
    const host_raw = parts.hostName() orelse return false;
    if (parts.user != null or parts.password != null) return false;
    var hb: [256]u8 = undefined;
    if (host_raw.len > hb.len) return false;
    const host = std.ascii.lowerString(&hb, host_raw);
    const theirs = m.host(m.gpa, p) catch return false;
    defer m.gpa.free(theirs);
    const web = std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
    const loopback = std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "localhost");
    if (p.is("custom")) return web and std.mem.eql(u8, host, theirs) and local.contains(host);
    if (p.isLocal() or (m.testing and m.mock != null)) return web and loopback and std.mem.eql(u8, host, theirs);
    return std.ascii.eqlIgnoreCase(scheme, "https") and std.mem.eql(u8, host, theirs);
}

/// `base` with `path` after it, as `appendingPathComponent`; on `a`.
fn join(a: std.mem.Allocator, base: []const u8, path: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, base, "/")) return std.mem.concat(a, u8, &.{ base, path });
    return std.mem.concat(a, u8, &.{ base, "/", path });
}

pub const Built = struct {
    url: []const u8,
    headers: []const [2][]const u8,
    body: []const u8,
};

const Text = struct { text: []const u8 };
const Parts = struct { parts: []const Text };
/// The request as the provider wants it, with the key in a header — never
/// in the address, which ends up in errors and logs — and only once the
/// address is known to be the provider's own. On `a`.
pub fn request(m: *const ai.Ai, a: std.mem.Allocator, q: Ask) (error{ RefusedHost, NoKey } || std.mem.Allocator.Error)!Built {
    const p = q.provider;
    const base = try m.base(a, p);
    var address: []const u8 = undefined;
    var body: []const u8 = undefined;
    switch (p.wire) {
        .openAI => {
            address = try join(a, base, "chat/completions");
            const said = try client_messages.openAI(a, q.system, q.messages);
            const out_tokens: u32 = if ((p.is("openAI") and isReasoningModel(q.model)) or
                (p.is("openRouter") and isOpenRouterThinking(q.model)))
                @max(q.max_tokens, 16384)
            else
                q.max_tokens;
            body = try json.encode(a, .{
                .model = q.model,
                .stream = true,
                .messages = said,
                .tools = try client_messages.toolsForWithPlugins(a, .openAI, q.tools, false, false),
                .plugins = if (p.is("openRouter") and q.web_search) @as(?[]const struct { id: []const u8 }, &.{.{ .id = "web" }}) else null,
                .reasoning = if (p.is("openRouter") and q.effort != null) @as(?struct { effort: []const u8 }, .{ .effort = q.effort.?.apiName() }) else null,
                .reasoning_effort = if (p.is("openAI") and q.effort != null and isReasoningModel(q.model)) @as(?[]const u8, q.effort.?.apiName()) else null,
                // Only providers that keep nothing of the request.
                .provider = if (p.is("openRouter")) @as(?struct { zdr: bool }, .{ .zdr = true }) else null,
                // A limit on the answer, for every one: OpenAI's own models
                // take it under its newer name.
                .max_completion_tokens = if (p.is("openAI")) @as(?u32, out_tokens) else null,
                .max_tokens = if (p.is("openAI")) null else @as(?u32, out_tokens),
            });
        },
        .anthropic => {
            address = try join(a, base, "messages");
            const said = try client_messages.anthropic(a, q.messages);
            body = try json.encode(a, .{
                .model = q.model,
                .stream = true,
                .max_tokens = q.max_tokens,
                .system = q.system,
                .messages = said,
                .tools = try client_messages.toolsForWithPlugins(a, .anthropic, q.tools, q.web_search, false),
            });
        },
        .gemini => {
            // The model's name is part of the path; nothing of the key is.
            var name: std.ArrayList(u8) = .empty;
            // ponytail: ASCII alphanumerics; Swift's set takes other letters too.
            for (q.model) |ch| {
                if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_') try name.append(a, ch) else try name.print(a, "%{X:0>2}", .{ch});
            }
            const path = try std.fmt.allocPrint(a, "models/{s}:streamGenerateContent", .{name.items});
            address = try std.mem.concat(a, u8, &.{ try join(a, base, path), "?alt=sse" });
            const contents = try client_messages.gemini(a, q.messages);
            const sys = try a.alloc(Text, 1);
            sys[0] = .{ .text = q.system };
            // Gemini 2.5/3/4 count thinking against maxOutputTokens (65,536 cap).
            // Low caps starve reasoning (MAX_TOKENS); control effort via thinkingLevel
            // on Gemini 3/4 and thinkingBudget on Gemini 2.5.
            const fam = geminiFamily(q.model);
            const tcfg = geminiThinking(q.model, fam, q.thinking, q.effort);
            body = try json.encode(a, .{
                .systemInstruction = Parts{ .parts = sys },
                .contents = contents,
                .tools = try client_messages.toolsForWithPlugins(a, .gemini, q.tools, q.web_search, geminiSupportsUrlContext(q.model, fam)),
                .generationConfig = .{
                    .maxOutputTokens = geminiMaxOutputTokens(fam, q.max_tokens, tcfg),
                    .thinkingConfig = tcfg,
                },
            });
        },
    }
    if (!allowed(m, address, p)) return error.RefusedHost;
    var headers: std.ArrayList([2][]const u8) = .empty;
    try headers.append(a, .{ "Content-Type", "application/json" });
    try headers.append(a, .{ "Accept", "text/event-stream" });
    try keyHeaders(a, &headers, p, q.key);
    return .{ .url = address, .headers = headers.items, .body = body };
}

/// The key's headers, for each way of writing; `error.NoKey` when a
/// provider off this Mac has none.
fn keyHeaders(a: std.mem.Allocator, headers: *std.ArrayList([2][]const u8), p: ai.Provider, key: ?[]const u8) !void {
    if (!p.takesKey()) return;
    const k = key orelse "";
    if (k.len == 0) return if (!p.isLocal()) error.NoKey;
    switch (p.wire) {
        .anthropic => {
            try headers.append(a, .{ "x-api-key", k });
            try headers.append(a, .{ "anthropic-version", "2023-06-01" });
        },
        .gemini => try headers.append(a, .{ "x-goog-api-key", k }),
        .openAI => try headers.append(a, .{ "Authorization", try std.mem.concat(a, u8, &.{ "Bearer ", k }) }),
    }
}

/// What went wrong reaching a provider, without its address.
pub fn reason(a: std.mem.Allocator, m: *const ai.Ai, code: i64, p: ai.Provider) ![]u8 {
    return switch (code) {
        // NSURLErrorCannotConnectToHost
        -1004 => if (p.is("custom"))
            std.fmt.allocPrint(a, "Nothing answered at {s}.", .{try m.host(a, p)})
        else if (p.isLocal())
            std.fmt.allocPrint(a, "{s} isn't running on this Mac.", .{p.name})
        else
            std.fmt.allocPrint(a, "{s} couldn't be reached.", .{p.name}),
        -1009 => a.dupe(u8, "This Mac is offline."),
        -1001 => std.fmt.allocPrint(a, "{s} took too long to answer.", .{p.name}),
        // Certificate untrusted, bad date, not yet valid, unknown root; secure connection failed.
        -1202, -1201, -1204, -1203, -1200 => std.fmt.allocPrint(a, "The connection to {s} isn't secure.", .{p.name}),
        else => std.fmt.allocPrint(a, "{s} couldn't be reached.", .{p.name}),
    };
}

/// `urlsession` failures as `AIError`s, on `a`; null for a cancelled task,
/// which finishes quietly.
fn failed(a: std.mem.Allocator, m: *const ai.Ai, f: urlsession.Failure, p: ai.Provider) ?Failure {
    if (!f.url_error) return .unreadable;
    if (f.code == urlsession.cancelled) return null;
    return .{ .@"unreachable" = .{ .why = reason(a, m, f.code, p) catch return .unreadable, .code = f.code } };
}

// MARK: - asking

const Live = struct {
    gpa: std.mem.Allocator,
    /// Owns the copies below and every failure's words.
    arena: std.heap.ArenaAllocator,
    m: *ai.Ai,
    provider: ai.Provider,
    key: ?[]const u8,
    sink: Sink,
    reader: sse.Reader,
    task: ?*urlsession.Task = null,
    status: i64 = -1,
    /// A refusal's body, read up to 4 KiB.
    body: std.ArrayList(u8) = .empty,

    fn ok(l: *const Live) bool {
        return l.status >= 200 and l.status < 300;
    }

    fn free(l: *Live) void {
        l.reader.deinit();
        l.body.deinit(l.gpa);
        l.arena.deinit();
        l.gpa.destroy(l);
    }

    /// The sink told, and everything let go.
    fn end(l: *Live, f: ?Failure) void {
        if (l.task) |t| t.cancel();
        const sink = l.sink;
        sink.done(sink.ctx, f);
        l.free();
    }

    fn stop(raw: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(raw));
        if (l.task) |t| t.cancel();
        l.free();
    }

    fn response(raw: *anyopaque, status: i64) void {
        const l: *Live = @ptrCast(@alignCast(raw));
        l.status = status;
    }

    fn data(raw: *anyopaque, bytes: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(raw));
        if (l.status == 0) return l.end(.unreadable);
        if (!l.ok()) {
            l.body.appendSlice(l.gpa, bytes) catch {};
            if (l.body.items.len > 4096) l.refused();
            return;
        }
        switch (l.reader.feed(bytes, l.sink.ctx, l.sink.piece)) {
            .more => {},
            .done => l.end(null),
            .failed => |f| l.end(f),
        }
    }

    fn refused(l: *Live) void {
        const a = l.arena.allocator();
        l.end(.{ .http = .{ .status = l.status, .said = sse.said(a, l.body.items, l.key) } });
    }

    fn done(raw: *anyopaque, f: ?urlsession.Failure) void {
        const l: *Live = @ptrCast(@alignCast(raw));
        // The session lets the task go after this.
        l.task = null;
        if (f) |x| return l.end(failed(l.arena.allocator(), l.m, x, l.provider));
        if (l.status <= 0) return l.end(.unreadable);
        if (!l.ok()) return l.refused();
        switch (l.reader.finish(l.sink.ctx, l.sink.piece)) {
            .more, .done => l.end(null),
            .failed => |x| l.end(x),
        }
    }
};

fn realStream(_: ?*anyopaque, m: *ai.Ai, q: Ask, sink: Sink) ?Handle {
    const l = m.gpa.create(Live) catch {
        sink.done(sink.ctx, .unreadable);
        return null;
    };
    l.* = .{ .gpa = m.gpa, .arena = .init(m.gpa), .m = m, .provider = q.provider, .key = null, .sink = sink, .reader = undefined };
    const a = l.arena.allocator();
    l.key = if (q.key) |k| a.dupe(u8, k) catch null else null;
    l.reader = .{ .a = m.gpa, .keep = a, .wire = q.provider.wire, .key = l.key, .on_tool = sink.tool };
    const built = request(m, a, q) catch |e| {
        l.end(switch (e) {
            error.RefusedHost => .refused_host,
            error.NoKey => .no_key,
            error.OutOfMemory => .unreadable,
        });
        return null;
    };
    const session = m.sessionFor() orelse {
        l.end(.unreadable);
        return null;
    };
    l.task = session.start(.{ .method = "POST", .url = built.url, .headers = built.headers, .body = built.body }, .{
        .ctx = l,
        .response = Live.response,
        .data = Live.data,
        .done = Live.done,
    }) orelse {
        l.end(.refused_host);
        return null;
    };
    return .{ .ctx = l, .stop = Live.stop };
}

/// The answer to `q`, a piece at a time, through `m.client`.
pub fn stream(m: *ai.Ai, q: Ask, sink: Sink) ?Handle {
    return m.client.stream(m.client.ctx, m, q, sink);
}

test {
    _ = @import("client_more.zig");
}
