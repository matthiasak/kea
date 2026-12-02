//! Security and privacy policy for the local coding-agent API:
//! private-tab filtering, navigation URL allowlisting, URL secret scrubbing,
//! and mutation authorization gating.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const platform = @import("../sys/platform.zig");
const url = @import("../data/url.zig");
const Tab = @import("../web/tab.zig").Tab;
const Kea = @import("../app/kea.zig").Kea;

pub const GateFn = *const fn (ctx: ?*anyopaque, peer_pid: i32, action: []const u8, detail: []const u8) bool;
pub const Gate = struct { ctx: ?*anyopaque = null, func: GateFn };
pub const GateResult = enum { allowed, mutations_disabled, denied };

const sensitive_params = [_][]const u8{
    "token",
    "access_token",
    "id_token",
    "refresh_token",
    "auth",
    "authorization",
    "code",
    "state",
    "sig",
    "signature",
    "key",
    "api_key",
    "apikey",
    "secret",
    "password",
    "passwd",
    "pwd",
    "session",
    "session_id",
    "sid",
    "jwt",
    "x-amz-signature",
    "x-amz-credential",
    "x-amz-security-token",
    "x-goog-signature",
    "x-goog-credential",
};

fn isSensitiveParam(key: []const u8) bool {
    for (sensitive_params) |s| {
        if (std.ascii.eqlIgnoreCase(key, s)) return true;
    }
    return false;
}

/// Returns true if `t` is a private (shy) tab or backed by a non-persistent
/// WebKit data store in a normal (non-`opts.root`) profile.
pub fn isPrivateTab(t: *const Tab) bool {
    if (t.shy) return true;
    if (t.kea.opts.root == null) if (t.web) |wv| {
        const pool = objc.Pool.push();
        defer pool.pop();
        const conf = objc.msg(objc.Object, wv, "configuration", .{});
        const store = objc.msg(objc.Object, conf, "websiteDataStore", .{});
        return !objc.msg(objc.BOOL, store, "isPersistent", .{});
    };
    return false;
}

/// Only absolute `http://` and `https://` URLs with a non-empty host and no
/// leading/trailing whitespace or ASCII control characters are allowed for
/// agent-initiated navigation.
pub fn isAllowedNavUrl(raw: []const u8) bool {
    if (raw.len == 0) return false;
    if (std.ascii.isWhitespace(raw[0]) or std.ascii.isWhitespace(raw[raw.len - 1])) return false;
    for (raw) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    const p = url.Parts.parse(raw) orelse return false;
    if (!p.isWeb()) return false;
    if (p.user != null or p.password != null) return false;
    const host = p.hostName() orelse return false;
    return host.len > 0;
}

/// Strips userinfo, fragments, and sensitive query parameters from `raw`.
/// On unparseable URLs containing `@`, fails closed by returning `""`;
/// otherwise strips any `?query` or `#fragment`.
pub fn sanitizeUrl(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return "";
    const parsed = url.Parts.parse(raw);
    if (parsed == null or parsed.?.host == null or parsed.?.host.?.len == 0) {
        if (std.mem.indexOfScalar(u8, raw, '@') != null) return "";
        if (std.mem.indexOfAny(u8, raw, "?#")) |cut| return try a.dupe(u8, raw[0..cut]);
        return try a.dupe(u8, raw);
    }
    var p = parsed.?;
    p.user = null;
    p.password = null;
    p.fragment = null;

    var filtered_query: ?[]u8 = null;
    defer if (filtered_query) |fq| a.free(fq);
    if (p.query) |q| {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(a);
        var it = std.mem.splitScalar(u8, q, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const key = if (eq) |i| pair[0..i] else pair;
            if (isSensitiveParam(key)) continue;
            if (buf.items.len > 0) try buf.append(a, '&');
            try buf.appendSlice(a, pair);
        }
        if (buf.items.len > 0) {
            filtered_query = try buf.toOwnedSlice(a);
            p.query = filtered_query;
        } else {
            buf.deinit(a);
            p.query = null;
        }
    }
    return try p.string(a);
}

/// Sanitizes a tab or document title so raw URL fallbacks (e.g. PDFs without
/// `/Title` metadata) never leak credentials, tokens, or fragments.
pub fn sanitizeTitle(a: std.mem.Allocator, title: []const u8, clean_url: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, title, &std.ascii.whitespace);
    if (trimmed.len == 0) return clean_url;
    if (std.mem.indexOf(u8, trimmed, "://") != null) {
        const clean = try sanitizeUrl(a, trimmed);
        return if (clean.len > 0) clean else clean_url;
    }
    const has_space = std.mem.indexOfScalar(u8, trimmed, ' ') != null;
    if (!has_space and std.mem.indexOfScalar(u8, trimmed, '@') != null and
        (std.mem.indexOfScalar(u8, trimmed, ':') != null or std.mem.indexOfAny(u8, trimmed, "?#") != null))
    {
        return clean_url;
    }
    if (!has_space and std.mem.indexOfAny(u8, trimmed, "?#") != null and std.mem.indexOfScalar(u8, trimmed, '.') != null) {
        const prefixed = try std.mem.concat(a, u8, &.{ "https://", trimmed });
        defer a.free(prefixed);
        const clean = try sanitizeUrl(a, prefixed);
        if (clean.len == 0) return clean_url;
        defer a.free(clean);
        if (std.mem.startsWith(u8, clean, "https://")) {
            const stripped = clean["https://".len..];
            return if (stripped.len > 0) try a.dupe(u8, stripped) else clean_url;
        }
        return try a.dupe(u8, clean);
    }
    return try a.dupe(u8, trimmed);
}

/// Authorizes a mutating agent request. Fails closed when `agent_mutations` is
/// disabled, on iOS, or in headless/hidden runs without an explicit test gate.
pub fn authorizeMutation(kea: *Kea, peer_pid: i32, action: []const u8, detail: []const u8) GateResult {
    if (!kea.prefs.agent_mutations) return .mutations_disabled;
    if (kea.agent_gate) |g| {
        return if (g.func(g.ctx, peer_pid, action, detail)) .allowed else .denied;
    }
    if (comptime platform.is_ios) return .denied;
    if (kea.opts.headless or kea.opts.hidden) return .denied;
    return if (confirmDesktop(peer_pid, action, detail)) .allowed else .denied;
}

fn bytePrefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var n = max_bytes;
    while (n > 0 and (s[n] & 0xC0) == 0x80) : (n -= 1) {}
    return s[0..n];
}

fn confirmDesktop(peer_pid: i32, action: []const u8, detail: []const u8) bool {
    const State = struct {
        var modal_active: bool = false;
    };
    if (State.modal_active) return false;
    State.modal_active = true;
    defer State.modal_active = false;

    const LibProc = struct {
        extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: u32) c_int;
    };
    var path_buf: [4096]u8 = undefined;
    const proc_name: []const u8 = if (peer_pid > 0) blk: {
        const n = LibProc.proc_pidpath(@intCast(peer_pid), &path_buf, path_buf.len);
        if (n > 0 and n <= path_buf.len) {
            break :blk std.fs.path.basename(path_buf[0..@intCast(n)]);
        }
        break :blk "unknown";
    } else "unknown";

    var msg_buf: [1024]u8 = undefined;
    const info = std.fmt.bufPrint(&msg_buf, "Process: {s} (PID {d})\nAction: {s}\nDetail: {s}", .{
        bytePrefix(proc_name, 128),
        peer_pid,
        bytePrefix(action, 128),
        bytePrefix(detail, 512),
    }) catch "A local coding agent requested a browser action.";

    const pool = objc.Pool.push();
    defer pool.pop();
    const alert = objc.new("NSAlert");
    defer objc.release(alert);
    objc.msg(void, alert, "setMessageText:", .{objc.nsString("Allow coding agent action?")});
    objc.msg(void, alert, "setInformativeText:", .{objc.nsString(info)});
    _ = objc.msg(objc.Object, alert, "addButtonWithTitle:", .{objc.nsString("Deny")});
    _ = objc.msg(objc.Object, alert, "addButtonWithTitle:", .{objc.nsString("Allow")});
    return objc.msg(objc.NSInteger, alert, "runModal", .{}) == 1001;
}

const testing = std.testing;

test "isAllowedNavUrl permits only clean http/https URLs with host" {
    try testing.expect(isAllowedNavUrl("http://example.com"));
    try testing.expect(isAllowedNavUrl("https://example.com/path?q=1#frag"));
    try testing.expect(isAllowedNavUrl("HTTPS://EXAMPLE.COM:8443/a"));
    try testing.expect(isAllowedNavUrl("http://[::1]:8080/test"));

    try testing.expect(!isAllowedNavUrl(""));
    try testing.expect(!isAllowedNavUrl(" https://example.com"));
    try testing.expect(!isAllowedNavUrl("https://example.com "));
    try testing.expect(!isAllowedNavUrl("https://example.com/\nfoo"));
    try testing.expect(!isAllowedNavUrl("https://example.com/\tfoo"));
    try testing.expect(!isAllowedNavUrl("https://example.com/\x00"));
    try testing.expect(!isAllowedNavUrl("https://example.com/\x7f"));
    try testing.expect(!isAllowedNavUrl("https://"));
    try testing.expect(!isAllowedNavUrl("https:///path"));
    try testing.expect(!isAllowedNavUrl("http://[]/"));
    try testing.expect(!isAllowedNavUrl("http:example.com"));
    try testing.expect(!isAllowedNavUrl("https://user:pass@example.com/"));
    try testing.expect(!isAllowedNavUrl("https://user@example.com/"));
    try testing.expect(!isAllowedNavUrl("https://:pass@example.com/"));
    try testing.expect(!isAllowedNavUrl("file:///etc/passwd"));
    try testing.expect(!isAllowedNavUrl("javascript:alert(1)"));
    try testing.expect(!isAllowedNavUrl("data:text/html,hi"));
    try testing.expect(!isAllowedNavUrl("chrome-extension://abcdef/popup.html"));
    try testing.expect(!isAllowedNavUrl("webkit-extension://abcdef/popup.html"));
    try testing.expect(!isAllowedNavUrl("about:blank"));
}

test "sanitizeUrl strips credentials, fragments, sensitive params, and fails closed on unparseable @" {
    const a = testing.allocator;

    try testing.expectEqualStrings("", try sanitizeUrl(a, ""));

    {
        const out = try sanitizeUrl(a, "https://alice:hunter2@example.com:8443/p?keep=1&token=abc&API_KEY=xyz&page=2#sec");
        defer a.free(out);
        try testing.expectEqualStrings("https://example.com:8443/p?keep=1&page=2", out);
    }
    {
        const out = try sanitizeUrl(a, "https://example.com/cb?code=123&state=456&access_token=789&id_token=a&refresh_token=b&jwt=c");
        defer a.free(out);
        try testing.expectEqualStrings("https://example.com/cb", out);
    }
    {
        const out = try sanitizeUrl(a, "https://s3.example.com/obj?X-Amz-Signature=1&X-Amz-Credential=2&X-Amz-Security-Token=3&X-Goog-Signature=4&X-Goog-Credential=5&v=9");
        defer a.free(out);
        try testing.expectEqualStrings("https://s3.example.com/obj?v=9", out);
    }
    {
        const out = try sanitizeUrl(a, "https://example.com/login?auth=1&authorization=2&sig=3&signature=4&key=5&apikey=6&secret=7&password=8&passwd=9&pwd=10&session=11&session_id=12&sid=13&ok=yes");
        defer a.free(out);
        try testing.expectEqualStrings("https://example.com/login?ok=yes", out);
    }
    {
        // Unparseable URL containing '@' fails closed.
        const out = try sanitizeUrl(a, "https://user:pass@example.com:notaport/secret");
        try testing.expectEqualStrings("", out);
    }
    {
        // Unparseable URL without '@' is returned as-is.
        const out = try sanitizeUrl(a, "http://[::1");
        defer a.free(out);
        try testing.expectEqualStrings("http://[::1", out);
    }
    {
        // Unparseable URL without '@' still strips query and fragment.
        const out = try sanitizeUrl(a, "https://example.com:bad/cb?token=secret#frag");
        defer a.free(out);
        try testing.expectEqualStrings("https://example.com:bad/cb", out);
    }
    {
        // Leading whitespace before scheme fails closed when '@' is present.
        const out = try sanitizeUrl(a, " https://alice:hunter2@example.com/");
        defer if (out.len > 0) a.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "hunter2") == null);
        try testing.expectEqualStrings("", out);
    }
}

test "sanitizeTitle strips secrets from raw URL fallbacks and preserves normal titles" {
    const a = testing.allocator;
    const fallback = "https://example.com/doc.pdf";

    try testing.expectEqualStrings(fallback, try sanitizeTitle(a, "", fallback));
    {
        const out = try sanitizeTitle(a, "https://alice:hunter2@example.com/doc.pdf?token=secret&page=2#sec", fallback);
        defer a.free(out);
        try testing.expectEqualStrings("https://example.com/doc.pdf?page=2", out);
    }
    {
        const out = try sanitizeTitle(a, "https://user:pass@example.com:bad/doc.pdf?token=secret#frag", fallback);
        try testing.expectEqualStrings(fallback, out);
    }
    {
        const out = try sanitizeTitle(a, "user:pass@example.com/doc", fallback);
        try testing.expectEqualStrings(fallback, out);
    }
    {
        const out = try sanitizeTitle(a, "example.com/cb?token=secret#frag", fallback);
        defer a.free(out);
        try testing.expectEqualStrings("example.com/cb", out);
    }
    {
        const out = try sanitizeTitle(a, "example.com/cb?keep=1&token=secret#frag", fallback);
        defer a.free(out);
        try testing.expectEqualStrings("example.com/cb?keep=1", out);
    }
    {
        const out = try sanitizeTitle(a, "Quarterly Report", fallback);
        defer a.free(out);
        try testing.expectEqualStrings("Quarterly Report", out);
    }
    {
        const out = try sanitizeTitle(a, "PDF: https://alice:hunter2@example.com/doc.pdf?token=secret#frag", fallback);
        defer if (out.ptr != fallback.ptr) a.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "hunter2") == null);
        try testing.expect(std.mem.indexOf(u8, out, "secret") == null);
        try testing.expect(std.mem.indexOf(u8, out, "#frag") == null);
        try testing.expectEqualStrings(fallback, out);
    }
}

test "authorizeMutation enforces prefs, gate callbacks, and headless fail-closed" {
    const Temp = @import("../tests/temp.zig").Temp;
    var tmp = try Temp.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const k = try Kea.create(testing.allocator, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();

    const Probe = struct {
        allow: bool,
        calls: usize = 0,
        last_pid: i32 = 0,
        last_action: []const u8 = "",
        last_detail: []const u8 = "",

        fn gate(ctx: ?*anyopaque, peer_pid: i32, action: []const u8, detail: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_pid = peer_pid;
            self.last_action = action;
            self.last_detail = detail;
            return self.allow;
        }
    };

    // Disabled by default, even if a gate is installed.
    var probe: Probe = .{ .allow = true };
    k.agent_gate = .{ .ctx = &probe, .func = Probe.gate };
    try testing.expectEqual(GateResult.mutations_disabled, authorizeMutation(k, 42, "open_tab", "https://example.com"));
    try testing.expectEqual(@as(usize, 0), probe.calls);

    // Enabled + approving gate -> allowed.
    k.prefs.agent_mutations = true;
    try testing.expectEqual(GateResult.allowed, authorizeMutation(k, 42, "open_tab", "https://example.com"));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(i32, 42), probe.last_pid);
    try testing.expectEqualStrings("open_tab", probe.last_action);
    try testing.expectEqualStrings("https://example.com", probe.last_detail);

    // Enabled + denying gate -> denied.
    probe.allow = false;
    try testing.expectEqual(GateResult.denied, authorizeMutation(k, 99, "close_tab", "7"));
    try testing.expectEqual(@as(usize, 2), probe.calls);

    // Enabled + no gate + headless -> fail closed (denied).
    k.agent_gate = null;
    try testing.expectEqual(GateResult.denied, authorizeMutation(k, 99, "open_tab", "https://example.com"));
}

test "bytePrefix cuts multi-byte UTF-8 on valid codepoint boundaries within max_bytes" {
    const emojis = "😀😀😀"; // 12 bytes (3 x 4-byte UTF-8)
    for (0..emojis.len + 2) |max_bytes| {
        const out = bytePrefix(emojis, max_bytes);
        try testing.expect(out.len <= max_bytes);
        try testing.expect(std.unicode.utf8ValidateSlice(out));
    }
    try testing.expectEqualStrings("", bytePrefix(emojis, 3));
    try testing.expectEqualStrings("😀", bytePrefix(emojis, 4));
    try testing.expectEqualStrings("😀", bytePrefix(emojis, 7));
    try testing.expectEqualStrings("😀😀", bytePrefix(emojis, 8));
    try testing.expectEqualStrings(emojis, bytePrefix(emojis, 12));
}
