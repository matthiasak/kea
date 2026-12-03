//! Live checkout promo-code evaluator: passive detection from `js/checkout.js`
//! in WebKit's `.kea` world, user-initiated discovery (inline cloud-AI consent
//! & private-tab isolation), sequential live testing, and verified persistence.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const json = @import("../data/json.zig");
const Tab = @import("../web/tab.zig").Tab;
const Browser = @import("../model/browser.zig").Browser;
const ai = @import("../ai/ai.zig");
const ubi = @import("../ai/ubi_chat.zig");
const store = @import("store.zig");
const ai_search = @import("ai_search.zig");
const A = std.mem.Allocator;

comptime {
    if (@sizeOf(usize) < 8) @compileError("shopping evaluator requires 64-bit usize");
}

pub const name = "keaShopping";
pub const script = @embedFile("js/checkout.js");
pub const off_script = "if (window.__keaShopping && window.__keaShopping.disable) window.__keaShopping.disable();";

pub const Phase = enum { detected, needs_consent, searching, testing, done, stopped, failed };
pub const TrialStatus = enum { pending, testing, applied, rejected, no_change, failed };
pub const Trial = struct {
    code: []const u8,
    label: []const u8 = "",
    source: store.Source = .local,
    status: TrialStatus = .pending,
    savings_cents: i64 = 0,
    site_message: []const u8 = "",
};

pub const Session = struct {
    gpa: A,
    arena: std.heap.ArenaAllocator,
    run_arena: std.heap.ArenaAllocator,
    id: u64,
    tab: u64,
    url: []const u8 = "",
    host: []const u8 = "",
    currency: []const u8 = "USD",
    baseline_total_cents: i64 = -1,
    baseline_subtotal_cents: i64 = -1,
    baseline_discount_cents: i64 = 0,
    pre_trial_total_cents: i64 = -1,
    pre_trial_discount_cents: i64 = 0,
    trial_removed_prior: bool = false,
    has_input: bool = false,
    has_toggle: bool = false,
    is_private: bool = false,
    phase: Phase = .detected,
    expanded: bool = false,
    dismissed: bool = false,
    used_web_search: bool = false,
    ai_note: []const u8 = "",
    status_note: []const u8 = "",
    error_msg: ?[]const u8 = null,
    provider_name: []const u8 = "",
    trials: std.ArrayList(Trial) = .empty,
    current_idx: usize = 0,
    best_idx: ?usize = null,
    best_savings_cents: i64 = 0,
    page_codes: std.ArrayList(store.CodeEntry) = .empty,
    used: u64 = 0,
    run_gen: u32 = 1,
    expected_href: []const u8 = "",
    pending_provider_id: []const u8 = "",
    launching: bool = false,
    repo_pending: bool = false,
    ai_pending: bool = false,
    repo_fetch: ?store.FetchHandle = null,
    ai_run: ?*ai_search.SearchRun = null,
    local_codes: []const store.CodeEntry = &.{},
    fetched_codes: std.ArrayList(store.CodeEntry) = .empty,
    last_applied_idx: ?usize = null,
    poll_attempt: u8 = 0,
    finalizing_best: bool = false,
    clearing_failed: bool = false,
};

var slots: [16]?*Session = @splat(null);
var clock: u64 = 0;
var next_id: u32 = 1;

fn stripFragment(u: []const u8) []const u8 { return u[0..(std.mem.indexOfScalar(u8, u, '#') orelse u.len)]; }
fn unixNow() i64 { return @intFromFloat(json.toUnix(json.now())); }
fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}
fn pack(id: u64, gen: u32) usize { return (@as(usize, @truncate(id)) << 32) | @as(usize, gen); }
fn activeSession(arg: usize) ?struct { s: *Session, t: *Tab } {
    const id: u64 = arg >> 32;
    const gen: u32 = @truncate(arg & 0xFFFF_FFFF);
    for (slots) |slot| if (slot) |s| if (s.id == id) {
        if (s.run_gen != gen) return null;
        return .{ .s = s, .t = Tab.alive(s.tab) orelse return null };
    };
    return null;
}
fn sessionForUrl(serial: u64, key_url: []const u8) ?*Session {
    for (slots) |slot| if (slot) |s| if (s.tab == serial and std.mem.eql(u8, s.url, key_url)) {
        clock += 1;
        s.used = clock;
        return s;
    };
    return null;
}
pub fn sessionFor(t: *const Tab) ?*Session { return sessionForUrl(t.serial, stripFragment(t.url())); }
fn allocSlot(t: *Tab, key_url: []const u8) ?*Session {
    var at: ?usize = null;
    var oldest: usize = 0;
    for (slots, 0..) |slot, i| {
        const s = slot orelse {
            at = i;
            break;
        };
        if (s.used < slots[oldest].?.used) oldest = i;
    }
    if (at == null) {
        drop(slots[oldest].?);
        at = oldest;
    }
    const s = t.gpa.create(Session) catch return null;
    clock += 1;
    const id = next_id;
    next_id +%= 1;
    if (next_id == 0) next_id = 1;
    s.* = .{ .gpa = t.gpa, .arena = .init(t.gpa), .run_arena = .init(t.gpa), .id = id, .tab = t.serial, .used = clock, .is_private = ubi.isPrivatePage(t) };
    s.url = s.arena.allocator().dupe(u8, key_url) catch "";
    slots[at.?] = s;
    return s;
}
fn cancelActive(s: *Session) void {
    s.run_gen +%= 1;
    if (s.run_gen == 0) s.run_gen = 1;
    s.launching = false; s.repo_pending = false; s.ai_pending = false; s.finalizing_best = false; s.clearing_failed = false;
    if (s.repo_fetch) |h| { s.repo_fetch = null; h.cancel(); }
    if (s.ai_run) |r| { s.ai_run = null; r.cancel(); }
}
fn drop(s: *Session) void {
    for (&slots) |*slot| if (slot.* == s) { slot.* = null; };
    cancelActive(s);
    s.trials.deinit(s.gpa); s.page_codes.deinit(s.gpa); s.fetched_codes.deinit(s.gpa);
    s.run_arena.deinit(); s.arena.deinit();
    s.gpa.destroy(s);
}
pub fn forget(serial: u64) void {
    for (slots) |slot| if (slot) |s| if (s.tab == serial) drop(s);
}
pub fn forgetAll() void {
    for (slots) |slot| if (slot) |s| drop(s);
}
fn redraw(s: *const Session) void {
    if (Tab.alive(s.tab)) |t| if (t.browser) |b| b.redraw();
}
pub fn seedForUiTest(t: *Tab, host: []const u8, currency: []const u8, baseline_cents: i64) ?*Session {
    const key_url = stripFragment(t.url());
    if (sessionForUrl(t.serial, key_url)) |old| drop(old);
    const s = allocSlot(t, key_url) orelse return null;
    const a = s.arena.allocator();
    var hbuf: [256]u8 = undefined;
    s.host = a.dupe(u8, store.normalizeHost(&hbuf, host) orelse host) catch "";
    s.currency = a.dupe(u8, if (currency.len > 0) currency else "USD") catch "USD";
    s.baseline_total_cents = baseline_cents;
    s.baseline_subtotal_cents = baseline_cents;
    s.has_input = true;
    return s;
}

// MARK: - ObjC & JSON helpers
fn isKind(o: objc.Object, comptime class: [:0]const u8) bool {
    return objc.msg(objc.BOOL, o, "isKindOfClass:", .{objc.class(class)});
}
fn valueAt(d: objc.Object, key: []const u8) ?objc.Object {
    return objc.msg(?objc.Object, d, "objectForKey:", .{objc.nsString(key)});
}
fn stringAt(d: objc.Object, key: []const u8) []const u8 {
    const v = valueAt(d, key) orelse return "";
    return if (isKind(v, "NSString")) objc.fromNSString(v) else "";
}
fn boolAt(d: objc.Object, key: []const u8) bool {
    const v = valueAt(d, key) orelse return false;
    return if (isKind(v, "NSNumber")) objc.msg(objc.BOOL, v, "boolValue", .{}) else false;
}
fn intAt(d: objc.Object, key: []const u8, fallback: i64) i64 {
    const v = valueAt(d, key) orelse return fallback;
    return if (isKind(v, "NSNumber")) objc.msg(i64, v, "longLongValue", .{}) else fallback;
}
fn parseJs(comptime T: type, gpa: A, value: ?objc.Object) ?std.json.Parsed(T) {
    const v = value orelse return null;
    if (!isKind(v, "NSString")) return null;
    const raw = objc.fromNSString(v);
    if (raw.len == 0 or std.mem.eql(u8, raw, "null")) return null;
    return std.json.parseFromSlice(T, gpa, raw, .{ .ignore_unknown_fields = true }) catch null;
}
const SnapRes = struct { url: []const u8 = "", total_cents: i64 = -1, subtotal_cents: i64 = -1, discount_cents: i64 = -1 };
const TryRes = struct { ok: bool = false, url_changed: bool = false, removed: bool = false, message: []const u8 = "", reason: []const u8 = "" };
const PollRes = struct { url_changed: bool = false, total_cents: i64 = -1, discount_cents: i64 = -1, applied: bool = false, rejected: bool = false, status_text: []const u8 = "", message: []const u8 = "", site_message: []const u8 = "" };

// MARK: - passive detection from checkout.js
pub fn received(t: *Tab, body: objc.Object) void {
    if (!t.kea.prefs.ai or !t.kea.prefs.ai_shopping or !isKind(body, "NSDictionary")) return;
    const kind = stringAt(body, "kind");
    const raw_url = stringAt(body, "url");
    const key_url = stripFragment(if (raw_url.len > 0) raw_url else t.url());
    if (std.mem.eql(u8, kind, "gone")) {
        const s = sessionForUrl(t.serial, key_url) orelse sessionFor(t) orelse return;
        if (s.phase == .searching or s.phase == .testing) return halt(s, "Stopped");
        drop(s);
        if (t.browser) |b| b.redraw();
        return;
    }
    if (!std.mem.eql(u8, kind, "detected")) return;
    var hbuf: [256]u8 = undefined;
    const raw_host = stringAt(body, "host");
    const norm_host = store.normalizeHost(&hbuf, if (raw_host.len > 0) raw_host else key_url) orelse return;
    const existing = sessionForUrl(t.serial, key_url);
    const s = existing orelse (allocSlot(t, key_url) orelse return);
    const a = s.arena.allocator();
    if (s.host.len == 0) s.host = a.dupe(u8, norm_host) catch "";
    if (raw_url.len > 0 and s.expected_href.len == 0) s.expected_href = a.dupe(u8, raw_url) catch "";
    s.has_input = boolAt(body, "has_input");
    s.has_toggle = boolAt(body, "has_toggle");
    s.is_private = isPrivate(t);
    if (existing == null or s.phase == .detected) {
        const tot = intAt(body, "total_cents", -1);
        const sub = intAt(body, "subtotal_cents", -1);
        const disc = intAt(body, "discount_cents", 0);
        if (tot >= 0) s.baseline_total_cents = tot;
        if (sub >= 0) s.baseline_subtotal_cents = sub;
        if (disc >= 0) s.baseline_discount_cents = disc;
        const cur = stringAt(body, "currency");
        if (cur.len > 0 and cur.len <= 8) s.currency = a.dupe(u8, cur) catch s.currency;
        parsePageCodes(s, body);
    }
    if (t.browser) |b| b.redraw();
}

fn parsePageCodes(s: *Session, body: objc.Object) void {
    const arr = valueAt(body, "page_codes") orelse return;
    if (!isKind(arr, "NSArray")) return;
    const n = @min(objc.msg(objc.NSUInteger, arr, "count", .{}), 20);
    const a = s.arena.allocator();
    for (0..n) |i| {
        const item = objc.msg(objc.Object, arr, "objectAtIndex:", .{i});
        if (!isKind(item, "NSDictionary")) continue;
        var cbuf: [40]u8 = undefined;
        const norm = store.normalizeCode(&cbuf, stringAt(item, "code")) orelse continue;
        const dup = for (s.page_codes.items) |ex| {
            if (std.mem.eql(u8, ex.code, norm)) break true;
        } else false;
        if (dup) continue;
        var lbuf: [80]u8 = undefined;
        const lbl = store.CodeEntry.sanitizeLabel(&lbuf, stringAt(item, "label"));
        s.page_codes.append(s.gpa, .{ .code = a.dupe(u8, norm) catch continue, .label = if (lbl.len > 0) (a.dupe(u8, lbl) catch "") else "", .source = .page, .currency = s.currency, .confidence = 0.75 }) catch {};
    }
}

// MARK: - user-initiated discovery & consent
fn isPrivate(t: *const Tab) bool { return t.shy or (t.kea.opts.root == null and ubi.isPrivatePage(t)); }
fn shoppingConsentKey(buf: *[96]u8, id: []const u8) ?[]const u8 { return std.fmt.bufPrint(buf, "shopping.told.{s}", .{id}) catch null; }
fn chatConsentKey(buf: *[96]u8, id: []const u8) ?[]const u8 { return std.fmt.bufPrint(buf, "chat.told.{s}", .{id}) catch null; }
fn hasConsent(m: *ai.Ai, id: []const u8) bool {
    var buf: [96]u8 = undefined;
    if (shoppingConsentKey(&buf, id)) |k| if (m.store.@"bool"(k) orelse false) return true;
    if (chatConsentKey(&buf, id)) |k| if (m.store.@"bool"(k) orelse false) return true;
    return false;
}
pub fn start(b: *Browser, t: *Tab) void {
    const s = sessionFor(t) orelse return;
    s.expanded = true;
    s.dismissed = false;
    s.is_private = isPrivate(t);
    if (ubi.quiet(t.kea.ai)) |r| {
        if (!t.kea.ai.staysOnThisMac(r.provider) and !s.is_private and !hasConsent(t.kea.ai, r.provider.id)) {
            const a = s.arena.allocator();
            s.phase = .needs_consent;
            s.provider_name = a.dupe(u8, r.provider.name) catch r.provider.name;
            s.pending_provider_id = a.dupe(u8, r.provider.id) catch "";
            return b.redraw();
        }
    }
    beginSearch(b, t, s, true);
}
pub fn consentAndStart(b: *Browser, t: *Tab) void {
    const s = sessionFor(t) orelse return;
    const pid = if (s.pending_provider_id.len > 0) s.pending_provider_id else if (ubi.quiet(t.kea.ai)) |r| r.provider.id else "";
    var buf: [96]u8 = undefined;
    if (pid.len > 0) if (shoppingConsentKey(&buf, pid)) |k| t.kea.store.setBool(k, true);
    beginSearch(b, t, s, true);
}
pub fn startLocalOnly(b: *Browser, t: *Tab) void {
    const s = sessionFor(t) orelse return;
    s.expanded = true;
    s.dismissed = false;
    beginSearch(b, t, s, false);
}
fn halt(s: *Session, note: []const u8) void {
    cancelActive(s);
    s.phase = .stopped;
    s.status_note = note;
    for (s.trials.items) |*tr| if (tr.status == .testing) {
        tr.status = .pending;
    };
    redraw(s);
}
pub fn stop(t: *Tab) void {
    if (sessionFor(t)) |s| halt(s, "Stopped");
}

fn beginSearch(b: *Browser, t: *Tab, s: *Session, allow_network: bool) void {
    cancelActive(s);
    s.trials.clearRetainingCapacity(); s.fetched_codes.clearRetainingCapacity();
    s.local_codes = &.{}; s.ai_note = ""; s.status_note = "Searching codes…"; s.error_msg = null;
    s.best_idx = null; s.best_savings_cents = 0; s.last_applied_idx = null;
    s.pre_trial_total_cents = -1; s.pre_trial_discount_cents = 0; s.trial_removed_prior = false;
    s.current_idx = 0; s.used_web_search = false; s.is_private = isPrivate(t);
    _ = s.run_arena.reset(.retain_capacity);
    s.phase = .searching; s.launching = true;
    const gen = s.run_gen;
    const run_a = s.run_arena.allocator();
    s.local_codes = if (!s.is_private) (t.kea.shopping_store.codesForHost(run_a, s.host) catch &.{}) else &.{};
    const ctx: *anyopaque = @ptrFromInt(pack(s.id, gen));
    if (allow_network and !s.is_private and t.kea.prefs.shopping_repo_url.len > 0) {
        s.repo_pending = true;
        const h = t.kea.shopping_store.fetchRepo(t.kea.prefs.shopping_repo_url, t.kea.opts.root != null, ctx, repoFetchDone);
        if (h == null) s.repo_pending = false else if (s.run_gen == gen and s.repo_pending) s.repo_fetch = h;
    }

    var launched_ai = false;
    if (allow_network and s.run_gen == gen) if (ubi.quiet(t.kea.ai)) |r| {
        const local_ai = t.kea.ai.staysOnThisMac(r.provider);
        if ((!s.is_private or local_ai) and (local_ai or hasConsent(t.kea.ai, r.provider.id))) {
            s.provider_name = s.arena.allocator().dupe(u8, r.provider.name) catch r.provider.name;
            s.ai_note = if (!ai_search.supportsWebSearch(r.provider))
                "AI ranking (web search needs Gemini, Claude, or OpenRouter)"
            else
                (std.fmt.allocPrint(run_a, "Searching with {s} web search…", .{r.provider.name}) catch "Searching with AI web search…");
            const sub = if (s.baseline_subtotal_cents > 0) s.baseline_subtotal_cents else @max(@as(i64, 0), s.baseline_total_cents);
            s.ai_pending = true;
            launched_ai = true;
            const run = ai_search.start(s.gpa, t.kea.ai, r.provider, r.model, .{ .merchant_host = s.host, .currency = s.currency, .subtotal_cents = sub }, ctx, aiSearchDone);
            if (run == null) {
                if (s.ai_pending) { s.ai_pending = false; launched_ai = false; }
            } else if (s.run_gen == gen and s.ai_pending) s.ai_run = run;
        }
    };
    if (!launched_ai and s.run_gen == gen) {
        s.ai_note = if (s.is_private) "Private tab · on-device only" else if (!allow_network) "Local & page codes only" else "Page & saved codes (configure AI in Settings for web search)";
    }
    b.redraw();
    if (s.run_gen != gen) return;
    s.launching = false;
    maybeBeginTrials(t, s);
}

fn repoFetchDone(ctx: ?*anyopaque, bytes: ?[]const u8, _: ?[]const u8) void {
    const act = activeSession(@intFromPtr(ctx orelse return)) orelse return;
    act.s.repo_pending = false;
    act.s.repo_fetch = null;
    if (bytes) |b| if (store.parseRepoJson(act.s.run_arena.allocator(), b, act.s.host, unixNow())) |entries| {
        act.s.fetched_codes.appendSlice(act.s.gpa, entries) catch {};
    } else |_| {};
    maybeBeginTrials(act.t, act.s);
}

fn aiSearchDone(ctx: ?*anyopaque, codes: []const store.CodeEntry, used_web_search: bool, err_msg: ?[]const u8) void {
    const act = activeSession(@intFromPtr(ctx orelse return)) orelse return;
    const s = act.s;
    s.ai_pending = false;
    s.ai_run = null;
    s.used_web_search = used_web_search;
    const run_a = s.run_arena.allocator();
    var added: usize = 0;
    for (codes) |ce| {
        var cbuf: [40]u8 = undefined;
        const norm = store.normalizeCode(&cbuf, ce.code) orelse continue;
        s.fetched_codes.append(s.gpa, .{ .code = run_a.dupe(u8, norm) catch continue, .label = if (ce.label.len > 0) (run_a.dupe(u8, utf8Prefix(ce.label, 80)) catch "") else "", .source = .ai_web, .min_spend_cents = ce.min_spend_cents, .expires_unix = ce.expires_unix, .currency = s.currency, .confidence = ce.confidence }) catch continue;
        added += 1;
    }
    if (err_msg) |em| {
        s.ai_note = run_a.dupe(u8, utf8Prefix(em, 140)) catch s.ai_note;
    } else {
        const prov = if (s.provider_name.len > 0) s.provider_name else "AI";
        const kind = if (used_web_search) " web search" else "";
        s.ai_note = std.fmt.allocPrint(run_a, "{s}{s} · {d} code{s}", .{ prov, kind, added, if (added == 1) "" else "s" }) catch s.ai_note;
    }
    maybeBeginTrials(act.t, s);
}

fn maybeBeginTrials(t: *Tab, s: *Session) void {
    if (!s.launching and !s.repo_pending and !s.ai_pending) beginTrials(t, s);
}

// MARK: - live checkout trial loop
fn beginTrials(t: *Tab, s: *Session) void {
    const sources = [_][]const store.CodeEntry{ s.page_codes.items, s.local_codes, s.fetched_codes.items };
    const sub = if (s.baseline_subtotal_cents > 0) s.baseline_subtotal_cents else @max(@as(i64, 0), s.baseline_total_cents);
    const ranked = store.rankCandidates(s.run_arena.allocator(), &sources, sub, unixNow(), 12) catch &.{};
    s.trials.clearRetainingCapacity();
    for (ranked) |ce| s.trials.append(s.gpa, .{ .code = ce.code, .label = ce.label, .source = ce.source }) catch break;
    if (s.trials.items.len == 0) {
        s.phase = .done;
        s.status_note = "No active codes found";
        return redraw(s);
    }
    s.phase = .testing;
    s.current_idx = 0;
    s.status_note = "Reading checkout totals…";
    redraw(s);
    t.evaluate("JSON.stringify(window.__keaShopping ? window.__keaShopping.snapshot() : null)", .kea, snapshotDone, pack(s.id, s.run_gen));
}

fn snapshotDone(t: *Tab, value: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    if (s.phase != .testing) return;
    if (parseJs(SnapRes, s.gpa, value)) |parsed| {
        defer parsed.deinit();
        const r = parsed.value;
        if (r.url.len > 0) {
            if (s.url.len > 0 and !std.mem.eql(u8, stripFragment(r.url), s.url)) return halt(s, "Stopped: page navigated");
            s.expected_href = s.arena.allocator().dupe(u8, r.url) catch s.expected_href;
        }
        if (r.total_cents >= 0) s.baseline_total_cents = r.total_cents;
        if (r.subtotal_cents >= 0) s.baseline_subtotal_cents = r.subtotal_cents;
        if (r.discount_cents >= 0) s.baseline_discount_cents = r.discount_cents;
    }
    s.pre_trial_total_cents = s.baseline_total_cents; s.pre_trial_discount_cents = s.baseline_discount_cents; s.trial_removed_prior = false;
    runNextTrial(t, s);
}

fn expectedUrl(s: *const Session) []const u8 {
    return if (s.expected_href.len > 0) s.expected_href else s.url;
}
fn evalTryCode(t: *Tab, s: *const Session, code: []const u8, then: Tab.Then) bool {
    const code_js = std.json.Stringify.valueAlloc(s.gpa, code, .{}) catch return false;
    defer s.gpa.free(code_js);
    const url_js = std.json.Stringify.valueAlloc(s.gpa, expectedUrl(s), .{}) catch return false;
    defer s.gpa.free(url_js);
    const js = std.fmt.allocPrint(s.gpa, "JSON.stringify(window.__keaShopping ? window.__keaShopping.tryCode({s}, {s}) : {{ok:false}})", .{ code_js, url_js }) catch return false;
    defer s.gpa.free(js);
    t.evaluate(js, .kea, then, pack(s.id, s.run_gen));
    return true;
}

fn runNextTrial(t: *Tab, s: *Session) void {
    if (s.phase != .testing) return;
    if (s.current_idx >= s.trials.items.len) return finishTrials(t, s);
    const tr = &s.trials.items[s.current_idx];
    tr.status = .testing;
    s.poll_attempt = 0;
    s.last_applied_idx = null;
    s.trial_removed_prior = false;
    s.status_note = std.fmt.allocPrint(s.run_arena.allocator(), "Testing {d} of {d} · {s}…", .{ s.current_idx + 1, s.trials.items.len, tr.code }) catch "Testing codes…";
    redraw(s);
    if (!evalTryCode(t, s, tr.code, tryCodeDone)) {
        tr.status = .failed;
        s.current_idx += 1;
        return runNextTrial(t, s);
    }
}

fn tryCodeDone(t: *Tab, value: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    if (s.phase != .testing or s.current_idx >= s.trials.items.len) return;
    var ok = false;
    var msg: []const u8 = "";
    if (parseJs(TryRes, s.gpa, value)) |parsed| {
        defer parsed.deinit();
        if (parsed.value.url_changed) return halt(s, "Stopped: page navigated");
        if (parsed.value.removed) { s.trial_removed_prior = true; s.pre_trial_total_cents = s.baseline_total_cents; s.pre_trial_discount_cents = s.baseline_discount_cents; }
        ok = parsed.value.ok;
        const m = if (parsed.value.message.len > 0) parsed.value.message else parsed.value.reason;
        if (m.len > 0) msg = s.run_arena.allocator().dupe(u8, utf8Prefix(m, 80)) catch "";
    }
    if (!ok) {
        const tr = &s.trials.items[s.current_idx];
        tr.status = .failed;
        if (msg.len > 0) tr.site_message = msg;
        s.current_idx += 1;
        redraw(s);
        return runNextTrial(t, s);
    }
    t.after(0.35, pollTimer, arg);
}

fn pollTimer(t: *Tab, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    if (s.phase != .testing or s.current_idx >= s.trials.items.len) return;
    const url_js = std.json.Stringify.valueAlloc(s.gpa, expectedUrl(s), .{}) catch return finishTrials(t, s);
    defer s.gpa.free(url_js);
    const js = std.fmt.allocPrint(s.gpa, "JSON.stringify(window.__keaShopping ? window.__keaShopping.pollResult({s}, {d}, {d}, {d}, {d}) : {{}})", .{ url_js, s.pre_trial_total_cents, s.pre_trial_discount_cents, s.baseline_total_cents, s.baseline_discount_cents }) catch return finishTrials(t, s);
    defer s.gpa.free(js);
    t.evaluate(js, .kea, pollDone, arg);
}

fn pollDone(t: *Tab, value: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    if (s.phase != .testing or s.current_idx >= s.trials.items.len) return;
    var r: PollRes = .{};
    var msg: []const u8 = "";
    if (parseJs(PollRes, s.gpa, value)) |parsed| {
        defer parsed.deinit();
        if (parsed.value.url_changed) return halt(s, "Stopped: page navigated");
        r = parsed.value;
        const m = if (r.status_text.len > 0) r.status_text else if (r.message.len > 0) r.message else r.site_message;
        if (m.len > 0) msg = s.run_arena.allocator().dupe(u8, utf8Prefix(m, 120)) catch "";
    }
    var savings: i64 = 0;
    if (s.baseline_total_cents >= 0 and r.total_cents >= 0) savings = @max(savings, s.baseline_total_cents - r.total_cents);
    if (s.baseline_discount_cents >= 0 and r.discount_cents >= 0) {
        savings = @max(savings, r.discount_cents - s.baseline_discount_cents);
    } else if (s.baseline_discount_cents < 0 and r.discount_cents > 0) savings = @max(savings, r.discount_cents);
    const prior_active = !s.trial_removed_prior and ((s.pre_trial_total_cents >= 0 and s.baseline_total_cents >= 0 and s.pre_trial_total_cents < s.baseline_total_cents) or s.pre_trial_discount_cents > s.baseline_discount_cents);
    const improved_pre = (s.pre_trial_total_cents >= 0 and r.total_cents >= 0 and r.total_cents < s.pre_trial_total_cents) or (r.discount_cents >= 0 and r.discount_cents > s.pre_trial_discount_cents);
    const eff: i64 = if (r.rejected or (prior_active and !improved_pre)) 0 else savings;
    const applied_now = if (prior_active) improved_pre else r.applied;
    if (eff > 0 or r.rejected or applied_now or s.poll_attempt >= 3) {
        const tr = &s.trials.items[s.current_idx];
        tr.savings_cents = eff;
        tr.status = if (r.rejected) .rejected else if (eff > 0 or applied_now) .applied else .no_change;
        if (msg.len > 0) tr.site_message = msg;
        if (eff > 0) {
            s.last_applied_idx = s.current_idx;
            if (eff > s.best_savings_cents) { s.best_idx = s.current_idx; s.best_savings_cents = eff; }
        }
        if (r.total_cents >= 0) s.pre_trial_total_cents = r.total_cents;
        if (r.discount_cents >= 0) s.pre_trial_discount_cents = r.discount_cents;
        if (!s.is_private) t.kea.shopping_store.recordOutcome(s.host, tr.code, tr.label, tr.source, eff > 0, eff, s.currency, unixNow());
        s.current_idx += 1;
        redraw(s);
        return runNextTrial(t, s);
    }
    s.poll_attempt += 1;
    t.after(0.35, pollTimer, arg);
}

fn finishTrials(t: *Tab, s: *Session) void {
    s.phase = .done;
    if (s.best_idx) |bi| {
        s.status_note = "Best code applied";
        if (s.last_applied_idx != bi and bi < s.trials.items.len) s.finalizing_best = evalTryCode(t, s, s.trials.items[bi].code, finalApplyDone);
    } else {
        s.status_note = "No code lowered your total";
        s.clearing_failed = true;
        if (std.json.Stringify.valueAlloc(s.gpa, expectedUrl(s), .{})) |u| {
            defer s.gpa.free(u);
            if (std.fmt.allocPrint(s.gpa, "JSON.stringify(window.__keaShopping ? window.__keaShopping.clearCode({s}) : false)", .{u})) |js| {
                defer s.gpa.free(js);
                t.evaluate(js, .kea, clearDone, pack(s.id, s.run_gen));
            } else |_| {}
        } else |_| {}
    }
    redraw(s);
}
fn finalApplyDone(_: *Tab, value: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    s.finalizing_best = false;
    if (parseJs(TryRes, s.gpa, value)) |parsed| {
        defer parsed.deinit();
        if (parsed.value.url_changed) return halt(s, "Stopped: page navigated");
        if (parsed.value.ok) {
            s.last_applied_idx = s.best_idx;
            s.status_note = "Best code applied";
        } else {
            s.last_applied_idx = null;
            s.status_note = "Best code found — click Copy or Apply";
        }
    } else {
        s.last_applied_idx = null;
        s.status_note = "Best code found — click Copy or Apply";
    }
    redraw(s);
}
fn clearDone(_: *Tab, _: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    s.clearing_failed = false; redraw(s);
}
pub fn applyOne(t: *Tab, code: []const u8) void {
    if (!store.validCode(code)) return;
    const s = sessionFor(t) orelse return;
    if (s.phase == .searching or s.phase == .testing) halt(s, "Stopped");
    _ = evalTryCode(t, s, code, applyOneDone);
}
fn applyOneDone(_: *Tab, value: ?objc.Object, _: ?objc.Object, arg: usize) void {
    const s = (activeSession(arg) orelse return).s;
    if (parseJs(TryRes, s.gpa, value)) |parsed| {
        defer parsed.deinit();
        s.status_note = if (parsed.value.url_changed) "Page navigated" else if (parsed.value.ok) "Code submitted" else "Couldn't apply code";
    }
    redraw(s);
}
