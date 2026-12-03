//! E2E shopping promo codes over real WebKit: passive checkout detection,
//! page + open-repo + AI web-search gathering, safe best-code application,
//! PII/DOM preservation, persistence, and private-tab isolation.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const app = @import("kea");
const client = app.ai_client;
const Case = @import("main.zig").Case;
const Harness = @import("main.zig").Harness;
const web = @import("web.zig");

pub const cases = [_]Case{
    .{ .name = "shopping codes detects checkout, gathers page+repo+AI codes, applies best discount safely, and isolates private tabs", .run = shoppingCodes },
};

const checkout_html =
    \\<!doctype html><html><head><meta charset="utf-8"><title>Checkout</title></head><body>
    \\<h1>Checkout</h1>
    \\<div class="promo-banner">Spring Sale: Use promo code BANNER10 for 10% off!</div>
    \\<form id="checkout-form" onsubmit="return false;">
    \\  <input id="pw" type="password" value="hunter2">
    \\  <input id="cc" autocomplete="cc-number" value="4111111111111111">
    \\  <input id="cvv" autocomplete="cc-csc" value="999">
    \\  <input id="em" type="email" value="alice@example.com">
    \\  <input id="zip" name="postal_code" value="94107">
    \\  <input id="otp" name="otp" value="654321">
    \\  <input id="postcode" name="post_code" value="SW1A1AA">
    \\  <input id="sortcode" name="sort_code" value="12-34-56">
    \\  <button id="remove-item" type="button" onclick="window.__itemRemoved=1">Remove</button>
    \\  <button id="reveal-promo" type="button" onclick="document.getElementById('promo-box').style.display='block'">Have a promo code?</button>
    \\  <div id="promo-box" style="display:none">
    \\    <input id="promo-input" name="promo_code" placeholder="Enter promo code">
    \\    <button id="apply-promo" type="button" onclick="applyPromo()">Apply</button>
    \\    <button id="remove-promo" type="button" style="display:none" onclick="removePromo()">Remove</button>
    \\    <div id="promo-msg" role="alert"></div>
    \\  </div>
    \\  <div class="order-summary">
    \\    <div>Subtotal: <span id="subtotal">$100.00</span></div>
    \\    <div>Discount: <span id="discount">$0.00</span></div>
    \\    <div>Order Total: <span id="order-total">$100.00</span></div>
    \\  </div>
    \\  <button id="place-order" type="submit" onclick="window.__orderPlaced = (window.__orderPlaced||0)+1; return false;">Place Order</button>
    \\  <button id="confirm-order" type="submit" onclick="window.__orderPlaced = (window.__orderPlaced||0)+1; return false;">Confirm</button>
    \\</form>
    \\<script>
    \\function applyPromo() {
    \\  var code = (document.getElementById('promo-input').value || '').trim().toUpperCase();
    \\  var disc = document.getElementById('discount');
    \\  var tot = document.getElementById('order-total');
    \\  var msg = document.getElementById('promo-msg');
    \\  var rem = document.getElementById('remove-promo');
    \\  if (code === 'BANNER10') { disc.textContent = '$10.00'; tot.textContent = '$90.00'; msg.textContent = 'Promo applied'; rem.style.display = 'inline-block'; }
    \\  else if (code === 'SAVE25') { disc.textContent = '$25.00'; tot.textContent = '$75.00'; msg.textContent = 'Promo applied'; rem.style.display = 'inline-block'; }
    \\  else if (code === 'TINY5') { disc.textContent = '$5.00'; tot.textContent = '$95.00'; msg.textContent = 'Promo applied'; rem.style.display = 'inline-block'; }
    \\  else if (code === 'EXPIRED5') { disc.textContent = '$0.00'; tot.textContent = '$100.00'; msg.textContent = 'Code expired'; rem.style.display = 'none'; }
    \\  else { disc.textContent = '$0.00'; tot.textContent = '$100.00'; msg.textContent = 'Invalid code'; rem.style.display = 'none'; }
    \\}
    \\function removePromo() {
    \\  document.getElementById('discount').textContent = '$0.00';
    \\  document.getElementById('order-total').textContent = '$100.00';
    \\  document.getElementById('promo-msg').textContent = '';
    \\  document.getElementById('promo-input').value = '';
    \\  document.getElementById('remove-promo').style.display = 'none';
    \\}
    \\</script></body></html>
;

const repo_json =
    \\{"version":1,"stores":{"127.0.0.1":[{"code":"SAVE25","label":"25% off from open repo"},{"code":"EXPIRED5","label":"Old expired code"},{"code":"OLD99","label":"Expired 2020","expires":1577836800}]}}
;

const sock = struct {
    const SockaddrIn = extern struct { len: u8 = 16, family: u8 = 2, port: u16 = 0, addr: u32 = 0, zero: [8]u8 = @splat(0) };
    extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
    extern "c" fn bind(fd: c_int, addr: *const SockaddrIn, len: u32) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
    extern "c" fn getsockname(fd: c_int, addr: *SockaddrIn, len: *u32) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
};

fn startServer() !struct { fd: c_int, port: u16 } {
    const fd = sock.socket(2, 1, 0);
    if (fd < 0) return error.Socket;
    var addr: sock.SockaddrIn = .{ .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (sock.bind(fd, &addr, @sizeOf(sock.SockaddrIn)) != 0 or sock.listen(fd, 16) != 0) {
        _ = sock.close(fd);
        return error.Bind;
    }
    var len: u32 = @sizeOf(sock.SockaddrIn);
    if (sock.getsockname(fd, &addr, &len) != 0) {
        _ = sock.close(fd);
        return error.Bind;
    }
    const th = try std.Thread.spawn(.{}, serveLoop, .{fd});
    th.detach();
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.port) };
}

fn serveLoop(fd: c_int) void {
    while (true) {
        const c = sock.accept(fd, null, null);
        if (c < 0) return;
        const th = std.Thread.spawn(.{}, handleConn, .{c}) catch {
            _ = sock.close(c);
            continue;
        };
        th.detach();
    }
}

fn handleConn(c: c_int) void {
    defer _ = sock.close(c);
    var req: [2048]u8 = undefined;
    const n = sock.read(c, &req, req.len);
    if (n <= 0) return;
    var parts = std.mem.splitScalar(u8, req[0..@intCast(n)], ' ');
    _ = parts.next();
    const path = parts.next() orelse "/";
    const is_repo = std.mem.eql(u8, path, "/repo/codes.json");
    const body = if (is_repo) repo_json else checkout_html;
    const ctype = if (is_repo) "application/json" else "text/html; charset=utf-8";
    var hdr: [256]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ ctype, body.len }) catch return;
    _ = sock.write(c, h.ptr, h.len);
    _ = sock.write(c, body.ptr, body.len);
}

const Mock = struct {
    calls: usize = 0,
    bad_flags: bool = false,
    bad_prompt: bool = false,
    leaked_pii: bool = false,
};

var mock: Mock = .{};

const forbidden_pii = [_][]const u8{
    "4111", "999", "alice@example.com", "hunter2", "94107", "654321", "SW1A1AA", "12-34-56", "BANNER10", "Spring Sale",
};

fn hasPii(text: []const u8) bool {
    for (forbidden_pii) |needle| {
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

fn mockStream(_: ?*anyopaque, _: *app.ai_core.Ai, q: client.Ask, sink: client.Sink) ?client.Handle {
    mock.calls += 1;
    if (!q.web_search or q.tools) mock.bad_flags = true;
    if (q.messages.len != 1 or
        std.mem.indexOf(u8, q.messages[0].text, "127.0.0.1") == null or
        std.mem.indexOf(u8, q.messages[0].text, "USD") == null or
        std.mem.indexOf(u8, q.messages[0].text, "100") == null) mock.bad_prompt = true;
    if (hasPii(q.system)) mock.leaked_pii = true;
    for (q.messages) |m| if (hasPii(m.text)) {
        mock.leaked_pii = true;
    };
    sink.piece(sink.ctx, "[{\"code\":\"TINY5\",\"label\":\"5% off\",\"confidence\":0.95},{\"code\":\"ZZZBAD\",\"label\":\"Rejected after winner\",\"confidence\":0.1},{\"code\":\"BAD');alert(1)//\",\"label\":\"Injected\",\"confidence\":0.99}]");
    sink.done(sink.ctx, null);
    return null;
}

fn detected(t: *app.Tab) bool {
    return app.shopping.sessionFor(t) != null;
}

fn finished(t: *app.Tab) bool {
    const s = app.shopping.sessionFor(t) orelse return false;
    return (s.phase == .done or s.phase == .failed or s.phase == .stopped) and !s.finalizing_best and !s.clearing_failed;
}

fn tabLoaded(t: *app.Tab) bool {
    const wv = t.web orelse return false;
    return !t.loading and !objc.msg(objc.BOOL, wv, "isLoading", .{}) and objc.msg(f64, wv, "estimatedProgress", .{}) >= 1;
}

fn shoppingCodes(h: *Harness) !void {
    mock = .{};
    const srv = try startServer();
    defer _ = sock.close(srv.fd);

    const b = try h.start();
    const k = b.kea;
    const m = k.ai;
    m.client = .{ .stream = mockStream };
    k.prefs.set("ai", true);
    k.prefs.set("ai_provider", "anthropic");
    k.prefs.setAIModel("claude-sonnet-4-20250514", "anthropic");
    k.prefs.set("ai_shopping", true);
    _ = m.keys.save(m, "sk-ant-test", app.ai_core.anthropic);
    // Consent starts unset: verify shopping consent does not escalate to chat.told.<id>.

    var repo_buf: [128]u8 = undefined;
    const repo_url = try std.fmt.bufPrint(&repo_buf, "http://127.0.0.1:{d}/repo/codes.json", .{srv.port});
    k.prefs.set("shopping_repo_url", repo_url);

    var url_buf: [128]u8 = undefined;
    const checkout_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/checkout", .{srv.port});

    // 1. Passive detection on normal tab: zero network traffic before user asks.
    const tab = try web.open(h, b, checkout_url);
    try h.waitFor(tab, detected, 10, "passive checkout detection");
    const sess = app.shopping.sessionFor(tab).?;
    try h.expect(sess.baseline_total_cents == 10000, "baseline {d} != 10000", .{sess.baseline_total_cents});
    var saw_banner = false;
    for (sess.page_codes.items) |c| if (std.mem.eql(u8, c.code, "BANNER10")) {
        saw_banner = true;
    };
    try h.expect(saw_banner, "BANNER10 not detected in page_codes", .{});
    try h.expect(mock.calls == 0, "AI called before user asked ({d})", .{mock.calls});

    // 2. User initiates Find & Test -> inline consent gate -> shopping-only consent (no chat.told escalation).
    app.shopping.start(b, tab);
    try h.expect(sess.phase == .needs_consent, "expected needs_consent, got {s}", .{@tagName(sess.phase)});
    try h.expect(mock.calls == 0, "AI called before consent ({d})", .{mock.calls});
    app.shopping.consentAndStart(b, tab);
    try h.expect(k.store.@"bool"("shopping.told.anthropic") == true, "shopping.told.anthropic not saved", .{});
    try h.expect(k.store.@"bool"("chat.told.anthropic") == null, "chat.told.anthropic was escalated!", .{});
    try h.waitFor(tab, finished, 15, "shopping evaluation done");
    try h.expect(sess.phase == .done, "phase {s}: {s}", .{ @tagName(sess.phase), sess.error_msg orelse "" });
    // 3. Verify AI flags, zero PII, winner SAVE25, filtered expired/invalid, final DOM total.
    try h.expect(mock.calls == 1, "mock.calls {d} != 1", .{mock.calls});
    try h.expect(!mock.bad_flags, "AI request must have web_search=true and tools=false", .{});
    try h.expect(!mock.bad_prompt, "AI prompt missing host/currency/subtotal", .{});
    try h.expect(!mock.leaked_pii, "PII leaked into AI prompt", .{});
    try h.expect(sess.best_idx != null, "no winning promo code", .{});
    const best = sess.trials.items[sess.best_idx.?];
    try h.expect(std.mem.eql(u8, best.code, "SAVE25"), "winner '{s}' != SAVE25", .{best.code});
    try h.expect(sess.best_savings_cents == 2500, "savings {d} != 2500", .{sess.best_savings_cents});
    var saw_zzzbad_after_best = false;
    for (sess.trials.items, 0..) |tr, idx| {
        if (idx > sess.best_idx.?) {
            try h.expect(tr.status != .applied, "trial '{s}' applied after best_idx", .{tr.code});
            if (std.mem.eql(u8, tr.code, "ZZZBAD") and tr.status == .rejected) saw_zzzbad_after_best = true;
        }
        try h.expect(!std.mem.eql(u8, tr.code, "OLD99"), "expired OLD99 was tested", .{});
        try h.expect(std.mem.indexOf(u8, tr.code, "alert") == null, "invalid injected code was tested", .{});
    }
    try h.expect(saw_zzzbad_after_best, "post-winner rejected code ZZZBAD did not run after SAVE25", .{});
    const dom_total = try web.eval(h, tab, "document.getElementById('order-total').textContent");
    try h.expect(std.mem.eql(u8, dom_total, "$75.00"), "final DOM total '{s}' != $75.00", .{dom_total});

    // 4. Dangerous buttons never clicked; all 8 sensitive inputs untouched.
    const placed = try web.eval(h, tab, "String(window.__orderPlaced || 0)");
    try h.expect(std.mem.eql(u8, placed, "0"), "place/confirm-order was clicked ({s})", .{placed});
    const removed = try web.eval(h, tab, "String(window.__itemRemoved || 0)");
    try h.expect(std.mem.eql(u8, removed, "0"), "cart remove-item was clicked ({s})", .{removed});
    const pii_ok = try web.eval(h, tab,
        \\(document.getElementById('pw').value === 'hunter2' &&
        \\ document.getElementById('cc').value === '4111111111111111' &&
        \\ document.getElementById('cvv').value === '999' &&
        \\ document.getElementById('em').value === 'alice@example.com' &&
        \\ document.getElementById('zip').value === '94107' &&
        \\ document.getElementById('otp').value === '654321' &&
        \\ document.getElementById('postcode').value === 'SW1A1AA' &&
        \\ document.getElementById('sortcode').value === '12-34-56') ? 'ok' : 'mutated'
    );
    try h.expect(std.mem.eql(u8, pii_ok, "ok"), "sensitive inputs were mutated", .{});

    // 5. Persistence in shopping_store.
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const stored = try k.shopping_store.codesForHost(arena.allocator(), "127.0.0.1");
    var persisted = false;
    for (stored) |e| {
        if (std.mem.eql(u8, e.code, "SAVE25") and e.success_count >= 1 and e.best_savings_cents == 2500) {
            persisted = true;
        }
    }
    try h.expect(persisted, "SAVE25 not persisted with success_count>=1 and savings=2500", .{});

    // 6. Private tab isolation: zero cloud AI calls, local on-page BANNER10 still works.
    const shy_tab = b.open(checkout_url, .{ .foreground = true, .shy = true });
    try h.waitFor(shy_tab, tabLoaded, 10, "private checkout load");
    try h.waitFor(shy_tab, detected, 10, "private passive detection");
    app.shopping.start(b, shy_tab);
    try h.waitFor(shy_tab, finished, 15, "private shopping done");
    try h.expect(mock.calls == 1, "cloud AI called on private tab ({d})", .{mock.calls});
    const shy_total = try web.eval(h, shy_tab, "document.getElementById('order-total').textContent");
    try h.expect(std.mem.eql(u8, shy_total, "$90.00"), "private DOM total '{s}' != $90.00", .{shy_total});
    const shy_placed = try web.eval(h, shy_tab, "String(window.__orderPlaced || 0)");
    try h.expect(std.mem.eql(u8, shy_placed, "0"), "private place-order was clicked ({s})", .{shy_placed});
}
