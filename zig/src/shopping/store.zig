//! Local promo-code store, JSON coupon repo parser, SSRF-safe repo fetcher, and candidate ranker.
const std = @import("std");
const Store = @import("../data/store.zig").Store;
const json = @import("../data/json.zig");
const url = @import("../data/url.zig");
const urlsession = @import("../sys/urlsession.zig");

pub const Source = enum { page, repo, ai_web, local, user };

pub const CodeEntry = struct {
    code: []const u8,
    label: []const u8 = "",
    source: Source = .local,
    min_spend_cents: i64 = 0,
    expires_unix: i64 = 0,
    success_count: u32 = 0,
    fail_count: u32 = 0,
    best_savings_cents: i64 = 0,
    currency: []const u8 = "USD",
    last_verified_unix: i64 = 0,
    confidence: f32 = 0.5,

    pub fn deinit(self: CodeEntry, a: std.mem.Allocator) void {
        inline for (.{ self.code, self.label, self.currency }) |s| if (s.len > 0) a.free(s);
    }
    pub fn dupe(self: CodeEntry, a: std.mem.Allocator) !CodeEntry {
        const code = try a.dupe(u8, self.code);
        errdefer a.free(code);
        const label = try a.dupe(u8, self.label);
        errdefer a.free(label);
        var out = self;
        out.code = code;
        out.label = label;
        out.currency = try a.dupe(u8, if (self.currency.len > 0) self.currency else "USD");
        return out;
    }
    pub fn freeList(a: std.mem.Allocator, list: []const CodeEntry) void {
        for (list) |e| e.deinit(a);
        a.free(list);
    }

    pub fn sanitizeLabel(buf: *[80]u8, raw: []const u8) []const u8 {
        var n: usize = 0;
        var sp = true;
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            const k: usize = if (c < 0x80) 1 else (std.unicode.utf8ByteSequenceLength(c) catch { i += 1; continue; });
            if (i + k > raw.len) break;
            if (k > 1 and (std.unicode.utf8Decode(raw[i .. i + k]) catch null) == null) { i += 1; continue; }
            i += k;
            if (k == 1 and (c <= 0x20 or c == 0x7f)) {
                if (!sp and n < buf.len) { buf[n] = ' '; n += 1; sp = true; }
                continue;
            }
            if (n + k > buf.len) break;
            @memcpy(buf[n .. n + k], raw[i - k .. i]);
            n += k;
            sp = false;
        }
        return std.mem.trimEnd(u8, buf[0..n], " ");
    }

    pub fn jsonF64(v: ?std.json.Value) ?f64 {
        return switch (v orelse return null) {
            .float => |f| if (std.math.isFinite(f)) f else null,
            .integer => |n| @floatFromInt(n),
            .number_string => |s| if (std.fmt.parseFloat(f64, s)) |f| (if (std.math.isFinite(f)) f else null) else |_| null,
            else => null,
        };
    }
};

pub const StoreHost = struct { host: []const u8, codes: []const CodeEntry };
pub const FetchHandle = struct {
    ctx: *anyopaque,
    cancelFn: *const fn (*anyopaque) void,
    pub fn cancel(h: FetchHandle) void { h.cancelFn(h.ctx); }
};
pub const FetchDone = *const fn (ctx: ?*anyopaque, bytes: ?[]const u8, err_msg: ?[]const u8) void;
const file_name = "shopping_codes.json";
const max_hosts: usize = 128;
const max_codes_per_host: usize = 24;
const max_repo_bytes: usize = 512 * 1024;
const repo_cache_ttl_s: f64 = 15.0 * 60.0;
const DiskFile = struct { version: u32 = 1, hosts: []const StoreHost = &.{} };

pub fn normalizeCode(buf: *[40]u8, raw: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len < 2 or s.len > 40 or !std.ascii.isAlphanumeric(s[0])) return null;
    for (s, 0..) |ch, i| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return null;
        buf[i] = std.ascii.toUpper(ch);
    }
    return buf[0..s.len];
}
pub fn validCode(raw: []const u8) bool { var buf: [40]u8 = undefined; return normalizeCode(&buf, raw) != null; }
pub fn normalizeHost(buf: *[256]u8, raw_url_or_host: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw_url_or_host, " \t\r\n");
    if (t.len == 0) return null;
    var host: []const u8 = if (std.mem.indexOf(u8, t, "://") != null)
        ((url.Parts.parse(t) orelse return null).hostName() orelse return null)
    else blk: {
        var r = if (std.mem.indexOfAny(u8, t, "/?#")) |i| t[0..i] else t;
        if (std.mem.lastIndexOfScalar(u8, r, '@')) |at| r = r[at + 1 ..];
        if (r.len > 0 and r[0] == '[') break :blk r[1..(std.mem.indexOfScalar(u8, r, ']') orelse return null)];
        break :blk if (std.mem.indexOfScalar(u8, r, ':')) |c| r[0..c] else r;
    };
    host = std.mem.trimEnd(u8, host, ".");
    if (host.len > 4 and std.ascii.startsWithIgnoreCase(host, "www.")) host = host[4..];
    if (host.len == 0 or host.len > 253) return null;
    for (host, 0..) |ch, i| {
        if (ch <= 0x20 or ch >= 0x7f or std.mem.indexOfScalar(u8, "/\\@?#", ch) != null) return null;
        buf[i] = std.ascii.toLower(ch);
    }
    return buf[0..host.len];
}

pub fn isSafeRepoUrl(raw: []const u8, allow_loopback_test: bool) bool {
    if (raw.len == 0) return false;
    for (raw) |ch| if (ch <= 0x20 or ch >= 0x7f or ch == '\\' or ch == '@' or ch == '#') return false;
    const p = url.Parts.parse(raw) orelse return false;
    if (p.user != null or p.password != null or p.fragment != null) return false;
    const raw_host = p.host orelse return false;
    if (allow_loopback_test and p.schemeIs("http")) {
        return std.mem.eql(u8, raw_host, "127.0.0.1") and
            (std.fmt.parseInt(u16, p.port orelse return false, 10) catch return false) > 0;
    }
    if (!p.schemeIs("https")) return false;
    if (p.port) |port| if (!std.mem.eql(u8, port, "443")) return false;
    if (raw_host.len == 0 or raw_host.len > 253 or raw_host[0] == '.' or raw_host[raw_host.len - 1] == '.') return false;
    if (std.mem.indexOf(u8, raw_host, "..") != null or std.mem.indexOfScalar(u8, raw_host, '.') == null) return false;
    var hbuf: [256]u8 = undefined;
    for (raw_host, 0..) |ch, i| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.')) return false;
        hbuf[i] = std.ascii.toLower(ch);
    }
    const host = hbuf[0..raw_host.len];
    for ([_][]const u8{ ".localhost", ".local", ".internal", ".home.arpa", ".lan", ".corp", ".intranet", ".arpa" }) |sfx|
        if (std.mem.endsWith(u8, host, sfx)) return false;
    var it = std.mem.splitScalar(u8, host, '.');
    var all_num = true;
    var last: []const u8 = "";
    while (it.next()) |label| {
        if (label.len == 0 or label[0] == '-' or label[label.len - 1] == '-' or std.mem.eql(u8, label, "localhost")) return false;
        if (!(std.ascii.isDigit(label[0]) or std.ascii.startsWithIgnoreCase(label, "0x"))) all_num = false;
        last = label;
    }
    return !all_num and last.len > 0 and !std.ascii.isDigit(last[0]);
}

fn hostMatches(target: []const u8, store_key_raw: []const u8) bool {
    var kb: [256]u8 = undefined;
    const key = normalizeHost(&kb, store_key_raw) orelse return false;
    return std.mem.eql(u8, target, key) or
        (target.len > key.len + 1 and std.mem.endsWith(u8, target, key) and target[target.len - key.len - 1] == '.');
}

fn sanitizeCurrency(buf: *[8]u8, raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len != 3) return "USD";
    for (s, 0..) |ch, i| {
        if (!std.ascii.isAlphabetic(ch)) return "USD";
        buf[i] = std.ascii.toUpper(ch);
    }
    return buf[0..3];
}

fn f64ToI64(f: f64) ?i64 { return if (std.math.isFinite(f) and f >= -1e15 and f <= 1e15) @as(i64, @intFromFloat(@round(f))) else null; }
fn jsonI64(v: ?std.json.Value) ?i64 { const val = v orelse return null; return if (val == .integer) val.integer else f64ToI64(CodeEntry.jsonF64(val) orelse return null); }
fn appendRepoItems(a: std.mem.Allocator, out: *std.ArrayList(CodeEntry), items: []const std.json.Value, now_unix: i64) !void {
    for (items) |item| {
        if (out.items.len >= max_codes_per_host) return;
        if (item != .object) continue;
        const obj = item.object;
        const cv = obj.get("code") orelse continue;
        if (cv != .string) continue;
        var cbuf: [40]u8 = undefined;
        const norm_code = normalizeCode(&cbuf, cv.string) orelse continue;
        const exp = jsonI64(obj.get("expires_unix") orelse obj.get("expires")) orelse 0;
        if (exp > 0 and exp < now_unix) continue;
        var lbuf: [80]u8 = undefined;
        var curbuf: [8]u8 = undefined;
        const label = if (obj.get("label")) |lv| (if (lv == .string) CodeEntry.sanitizeLabel(&lbuf, lv.string) else "") else "";
        const min_spend: i64 = if (jsonI64(obj.get("min_spend_cents"))) |c| @max(@as(i64, 0), c) else if (CodeEntry.jsonF64(obj.get("min_spend"))) |d| @max(@as(i64, 0), f64ToI64(d * 100.0) orelse 0) else 0;
        const cur = if (obj.get("currency")) |v| (if (v == .string) sanitizeCurrency(&curbuf, v.string) else "USD") else "USD";
        const conf: f32 = @floatCast(std.math.clamp(CodeEntry.jsonF64(obj.get("confidence")) orelse 0.6, 0.0, 1.0));
        const duped = try (CodeEntry{ .code = norm_code, .label = label, .source = .repo, .min_spend_cents = min_spend, .expires_unix = exp, .currency = cur, .confidence = conf }).dupe(a);
        errdefer duped.deinit(a);
        try out.append(a, duped);
    }
}

pub fn parseRepoJson(a: std.mem.Allocator, bytes: []const u8, target_host: []const u8, now_unix: i64) ![]CodeEntry {
    var th_buf: [256]u8 = undefined;
    const target = normalizeHost(&th_buf, target_host) orelse return a.alloc(CodeEntry, 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRepoJson;
    const stores = parsed.value.object.get("stores") orelse return a.alloc(CodeEntry, 0);
    var out: std.ArrayList(CodeEntry) = .empty;
    errdefer {
        for (out.items) |e| e.deinit(a);
        out.deinit(a);
    }
    switch (stores) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |kv| {
                if (out.items.len >= max_codes_per_host) break;
                if (hostMatches(target, kv.key_ptr.*) and kv.value_ptr.* == .array) try appendRepoItems(a, &out, kv.value_ptr.array.items, now_unix);
            }
        },
        .array => |arr| for (arr.items) |entry| {
            if (out.items.len >= max_codes_per_host) break;
            if (entry != .object) continue;
            const h = entry.object.get("host") orelse continue;
            const codes = entry.object.get("codes") orelse continue;
            if (h == .string and codes == .array and hostMatches(target, h.string)) try appendRepoItems(a, &out, codes.array.items, now_unix);
        },
        else => return error.InvalidRepoJson,
    }
    return out.toOwnedSlice(a);
}

fn sourceBonus(src: Source, ok: u32) f64 {
    return switch (src) { .local => if (ok > 0) 30.0 else 10.0, .user => 28.0, .page => 24.0, .repo => 18.0, .ai_web => 15.0 };
}
fn candidateScore(e: CodeEntry, subtotal_cents: i64) f64 {
    const s: f64 = @floatFromInt(e.success_count);
    const f: f64 = @floatFromInt(e.fail_count);
    const savings: f64 = if (e.best_savings_cents > 0) @min(@as(f64, @floatFromInt(e.best_savings_cents)) / 100.0, 50.0) else 0.0;
    const min_pen: f64 = if (e.min_spend_cents > 0 and subtotal_cents > 0 and e.min_spend_cents > subtotal_cents) 50.0 else 0.0;
    const fail_pen: f64 = if (e.fail_count > 0 and e.success_count == 0) 25.0 else 0.0;
    return savings + ((s + 1.0) / (s + f + 2.0)) * 40.0 + sourceBonus(e.source, e.success_count) + @as(f64, std.math.clamp(e.confidence, 0.0, 1.0)) * 10.0 - min_pen - fail_pen;
}

pub fn rankCandidates(a: std.mem.Allocator, sources: []const []const CodeEntry, subtotal_cents: i64, now_unix: i64, max_out: usize) ![]CodeEntry {
    if (max_out == 0) return a.alloc(CodeEntry, 0);
    const Merged = struct { buf: [40]u8, len: u8, entry: CodeEntry, score: f64 = 0 };
    var merged: std.ArrayList(Merged) = .empty;
    defer merged.deinit(a);
    for (sources) |list| for (list) |item| {
        if (item.expires_unix > 0 and item.expires_unix < now_unix) continue;
        var cbuf: [40]u8 = undefined;
        const norm = normalizeCode(&cbuf, item.code) orelse continue;
        var found: ?*CodeEntry = null;
        for (merged.items) |*m| if (std.mem.eql(u8, m.buf[0..m.len], norm)) {
            found = &m.entry;
            break;
        };
        if (found) |acc| {
            const prev = acc.best_savings_cents;
            acc.success_count = @max(acc.success_count, item.success_count);
            acc.fail_count = @max(acc.fail_count, item.fail_count);
            acc.best_savings_cents = @max(acc.best_savings_cents, item.best_savings_cents);
            acc.last_verified_unix = @max(acc.last_verified_unix, item.last_verified_unix);
            acc.confidence = @max(acc.confidence, item.confidence);
            if (acc.label.len == 0 and item.label.len > 0) acc.label = item.label;
            if (item.currency.len > 0 and (acc.currency.len == 0 or item.best_savings_cents > prev)) acc.currency = item.currency;
            if (item.min_spend_cents > 0 and (acc.min_spend_cents == 0 or item.min_spend_cents < acc.min_spend_cents)) acc.min_spend_cents = item.min_spend_cents;
            acc.expires_unix = @max(acc.expires_unix, item.expires_unix);
            if (sourceBonus(item.source, acc.success_count) > sourceBonus(acc.source, acc.success_count)) acc.source = item.source;
        } else {
            var m: Merged = .{ .buf = undefined, .len = @intCast(norm.len), .entry = item };
            @memcpy(m.buf[0..norm.len], norm);
            try merged.append(a, m);
        }
    };
    for (merged.items) |*m| m.score = candidateScore(m.entry, subtotal_cents);
    std.mem.sort(Merged, merged.items, {}, struct {
        fn less(_: void, l: Merged, r: Merged) bool { return if (l.score != r.score) l.score > r.score else std.mem.order(u8, l.buf[0..l.len], r.buf[0..r.len]) == .lt; }
    }.less);
    var out: std.ArrayList(CodeEntry) = .empty;
    errdefer { for (out.items) |e| e.deinit(a); out.deinit(a); }
    for (merged.items[0..@min(merged.items.len, max_out)]) |*m| {
        var e = m.entry;
        e.code = m.buf[0..m.len];
        const d = try e.dupe(a);
        errdefer d.deinit(a);
        try out.append(a, d);
    }
    return out.toOwnedSlice(a);
}

pub fn formatMoney(buf: []u8, cents: i64, currency: []const u8) []const u8 {
    const sign: []const u8 = if (cents < 0) "-" else "";
    const abs_c: u64 = @abs(cents);
    var curbuf: [8]u8 = undefined;
    const cur = sanitizeCurrency(&curbuf, currency);
    if (std.mem.eql(u8, cur, "JPY")) return std.fmt.bufPrint(buf, "{s}¥{d}", .{ sign, abs_c / 100 }) catch "";
    const sym: ?[]const u8 = if (std.mem.eql(u8, cur, "USD")) "$" else if (std.mem.eql(u8, cur, "EUR")) "€" else if (std.mem.eql(u8, cur, "GBP")) "£" else null;
    if (sym) |s| return std.fmt.bufPrint(buf, "{s}{s}{d}.{d:0>2}", .{ sign, s, abs_c / 100, abs_c % 100 }) catch "";
    return std.fmt.bufPrint(buf, "{s}{s} {d}.{d:0>2}", .{ sign, cur, abs_c / 100, abs_c % 100 }) catch "";
}

const OwnedHost = struct {
    host: []u8,
    codes: std.ArrayList(CodeEntry) = .empty,
    fn deinit(self: *OwnedHost, gpa: std.mem.Allocator) void {
        gpa.free(self.host);
        for (self.codes.items) |e| e.deinit(gpa);
        self.codes.deinit(gpa);
    }
};

const FetchJob = struct {
    owner: *ShoppingStore,
    url: []u8,
    bytes: std.ArrayList(u8) = .empty,
    task: ?*urlsession.Task = null,
    ctx: ?*anyopaque,
    done_cb: FetchDone,
    status: i64 = 0,
    finished: bool = false,

    fn finish(job: *FetchJob, cancel_task: bool, bytes: ?[]const u8, err_msg: ?[]const u8) void {
        if (job.finished) return;
        job.finished = true;
        if (cancel_task) if (job.task) |t| t.cancel();
        const owner = job.owner;
        const cb = job.done_cb;
        const c = job.ctx;
        for (owner.active_fetches.items, 0..) |it, i| if (it == job) {
            _ = owner.active_fetches.swapRemove(i);
            break;
        };
        owner.gpa.free(job.url);
        job.bytes.deinit(owner.gpa);
        owner.gpa.destroy(job);
        if (bytes != null or err_msg != null) cb(c, bytes, err_msg);
    }

    fn cancel(raw: *anyopaque) void { @as(*FetchJob, @ptrCast(@alignCast(raw))).finish(true, null, null); }
    fn onResponse(raw: *anyopaque, code: i64) void {
        const job: *FetchJob = @ptrCast(@alignCast(raw));
        job.status = code;
        if (code != 200) job.finish(true, null, "Repository returned non-200 status");
    }
    fn onLength(raw: *anyopaque, n: i64) void { if (n > @as(i64, max_repo_bytes)) @as(*FetchJob, @ptrCast(@alignCast(raw))).finish(true, null, "Repository exceeds 512 KiB"); }
    fn onData(raw: *anyopaque, chunk: []const u8) void {
        const job: *FetchJob = @ptrCast(@alignCast(raw));
        if (job.bytes.items.len + chunk.len > max_repo_bytes) return job.finish(true, null, "Repository exceeds 512 KiB");
        job.bytes.appendSlice(job.owner.gpa, chunk) catch job.finish(true, null, "Out of memory");
    }
    fn onDone(raw: *anyopaque, failure: ?urlsession.Failure) void {
        const job: *FetchJob = @ptrCast(@alignCast(raw));
        job.task = null;
        if (failure != null or job.status != 200) return job.finish(false, null, "Couldn't fetch coupon repository");
        const cached = job.owner.cacheRepo(job.url, &job.bytes) orelse return job.finish(false, null, "Out of memory");
        job.finish(false, cached, null);
    }
};

pub const ShoppingStore = struct {
    gpa: std.mem.Allocator,
    store: *Store,
    loaded: bool = false,
    hosts: std.ArrayList(OwnedHost) = .empty,
    repo_session: ?*urlsession.Session = null,
    repo_cache_url: ?[]u8 = null,
    repo_cache_bytes: ?[]u8 = null,
    repo_cache_at: f64 = 0,
    active_fetches: std.ArrayList(*FetchJob) = .empty,

    pub fn init(gpa: std.mem.Allocator, store: *Store) ShoppingStore { return .{ .gpa = gpa, .store = store }; }
    pub fn deinit(self: *ShoppingStore) void {
        if (self.repo_session) |s| s.destroy();
        for (self.active_fetches.items) |job| { self.gpa.free(job.url); job.bytes.deinit(self.gpa); self.gpa.destroy(job); }
        self.active_fetches.deinit(self.gpa);
        if (self.repo_cache_url) |u| self.gpa.free(u);
        if (self.repo_cache_bytes) |b| self.gpa.free(b);
        for (self.hosts.items) |*h| h.deinit(self.gpa);
        self.hosts.deinit(self.gpa);
    }
    pub fn load(self: *ShoppingStore) void {
        if (self.loaded) return;
        self.loaded = true;
        const parsed = self.store.load(DiskFile, file_name) orelse return;
        defer parsed.deinit();
        for (parsed.value.hosts) |sh| {
            if (self.hosts.items.len >= max_hosts) break;
            var hbuf: [256]u8 = undefined;
            const h = self.findOrAddHost(normalizeHost(&hbuf, sh.host) orelse continue) orelse break;
            for (sh.codes) |c| {
                if (h.codes.items.len >= max_codes_per_host) break;
                var cbuf: [40]u8 = undefined;
                var item = c;
                item.code = normalizeCode(&cbuf, c.code) orelse continue;
                const d = item.dupe(self.gpa) catch continue;
                h.codes.append(self.gpa, d) catch {
                    d.deinit(self.gpa);
                    break;
                };
            }
        }
    }

    pub fn codesForHost(self: *ShoppingStore, a: std.mem.Allocator, host: []const u8) ![]CodeEntry {
        if (!self.loaded) self.load();
        var hbuf: [256]u8 = undefined;
        const norm = normalizeHost(&hbuf, host) orelse return a.alloc(CodeEntry, 0);
        var out: std.ArrayList(CodeEntry) = .empty;
        errdefer {
            for (out.items) |e| e.deinit(a);
            out.deinit(a);
        }
        for (self.hosts.items) |*h| if (hostMatches(norm, h.host)) for (h.codes.items) |e| {
            const d = try e.dupe(a);
            errdefer d.deinit(a);
            try out.append(a, d);
        };
        return out.toOwnedSlice(a);
    }

    fn findOrAddHost(self: *ShoppingStore, norm_host: []const u8) ?*OwnedHost {
        for (self.hosts.items) |*h| if (std.mem.eql(u8, h.host, norm_host)) return h;
        if (self.hosts.items.len >= max_hosts) {
            var oldest: usize = 0;
            var oldest_ts: i64 = std.math.maxInt(i64);
            for (self.hosts.items, 0..) |*h, i| {
                var latest: i64 = 0;
                for (h.codes.items) |e| latest = @max(latest, e.last_verified_unix);
                if (latest < oldest_ts) {
                    oldest_ts = latest;
                    oldest = i;
                }
            }
            self.hosts.items[oldest].deinit(self.gpa);
            _ = self.hosts.swapRemove(oldest);
        }
        const host_copy = self.gpa.dupe(u8, norm_host) catch return null;
        self.hosts.append(self.gpa, .{ .host = host_copy }) catch {
            self.gpa.free(host_copy);
            return null;
        };
        return &self.hosts.items[self.hosts.items.len - 1];
    }

    fn replaceStr(self: *ShoppingStore, slot: *[]const u8, next: []const u8) void {
        const d = self.gpa.dupe(u8, next) catch return;
        if (slot.*.len > 0) self.gpa.free(slot.*);
        slot.* = d;
    }

    pub fn recordOutcome(self: *ShoppingStore, host: []const u8, code: []const u8, label: []const u8, source: Source, worked: bool, savings_cents: i64, currency: []const u8, now_unix: i64) void {
        if (!self.loaded) self.load();
        var hbuf: [256]u8 = undefined;
        var cbuf: [40]u8 = undefined;
        var lbuf: [80]u8 = undefined;
        var curbuf: [8]u8 = undefined;
        const norm_host = normalizeHost(&hbuf, host) orelse return;
        const norm_code = normalizeCode(&cbuf, code) orelse return;
        const clean_label = CodeEntry.sanitizeLabel(&lbuf, label);
        const clean_cur = sanitizeCurrency(&curbuf, currency);
        const h = self.findOrAddHost(norm_host) orelse return;
        for (h.codes.items) |*e| if (std.mem.eql(u8, e.code, norm_code)) {
            if (worked) {
                e.success_count +|= 1;
                e.best_savings_cents = @max(e.best_savings_cents, savings_cents);
                e.source = if (source == .user) .user else .local;
                self.replaceStr(&e.currency, clean_cur);
            } else e.fail_count +|= 1;
            e.last_verified_unix = now_unix;
            if (clean_label.len > 0 and (e.label.len == 0 or worked)) self.replaceStr(&e.label, clean_label);
            return self.save();
        };
        if (h.codes.items.len >= max_codes_per_host) {
            var v: usize = 0;
            for (h.codes.items[1..], 1..) |e, i| {
                const cur = h.codes.items[v];
                if (e.success_count < cur.success_count or (e.success_count == cur.success_count and e.last_verified_unix < cur.last_verified_unix)) v = i;
            }
            h.codes.items[v].deinit(self.gpa);
            _ = h.codes.swapRemove(v);
        }
        const created = (CodeEntry{ .code = norm_code, .label = clean_label, .source = if (worked and source != .user) .local else source, .success_count = if (worked) 1 else 0, .fail_count = if (worked) 0 else 1, .best_savings_cents = if (worked) @max(@as(i64, 0), savings_cents) else 0, .currency = clean_cur, .last_verified_unix = now_unix, .confidence = if (worked) 0.9 else 0.3 }).dupe(self.gpa) catch return;
        h.codes.append(self.gpa, created) catch return created.deinit(self.gpa);
        self.save();
    }

    fn save(self: *ShoppingStore) void {
        const views = self.gpa.alloc(StoreHost, self.hosts.items.len) catch return;
        defer self.gpa.free(views);
        for (self.hosts.items, 0..) |*h, i| views[i] = .{ .host = h.host, .codes = h.codes.items };
        const encoded = json.encode(self.gpa, DiskFile{ .version = 1, .hosts = views }) catch return;
        self.store.write(file_name, encoded, false);
    }

    fn cacheRepo(self: *ShoppingStore, repo_url: []const u8, bytes: *std.ArrayList(u8)) ?[]const u8 {
        const cb = bytes.toOwnedSlice(self.gpa) catch return null;
        const cu = self.gpa.dupe(u8, repo_url) catch { self.gpa.free(cb); return null; };
        if (self.repo_cache_url) |old| self.gpa.free(old);
        if (self.repo_cache_bytes) |old| self.gpa.free(old);
        self.repo_cache_url = cu;
        self.repo_cache_bytes = cb;
        self.repo_cache_at = json.now();
        return cb;
    }
    pub fn fetchRepo(self: *ShoppingStore, repo_url: []const u8, allow_loopback_test: bool, ctx: ?*anyopaque, done: FetchDone) ?FetchHandle {
        if (!isSafeRepoUrl(repo_url, allow_loopback_test)) {
            done(ctx, null, "Invalid repository URL");
            return null;
        }
        if (self.repo_cache_url) |cu| if (self.repo_cache_bytes) |cb| if (std.mem.eql(u8, cu, repo_url) and (json.now() - self.repo_cache_at) < repo_cache_ttl_s) {
            done(ctx, cb, null);
            return null;
        };
        const job = blk: {
            if (self.repo_session == null) self.repo_session = urlsession.Session.create(self.gpa, .{ .strict = true, .request_timeout = 10, .resource_timeout = 15 }) catch break :blk null;
            const j = self.gpa.create(FetchJob) catch break :blk null;
            const u = self.gpa.dupe(u8, repo_url) catch { self.gpa.destroy(j); break :blk null; };
            j.* = .{ .owner = self, .url = u, .ctx = ctx, .done_cb = done };
            self.active_fetches.append(self.gpa, j) catch { self.gpa.free(u); self.gpa.destroy(j); break :blk null; };
            break :blk j;
        } orelse { done(ctx, null, "Couldn't start repository fetch"); return null; };
        job.task = self.repo_session.?.start(.{ .url = job.url, .headers = &.{.{ "Accept", "application/json" }} }, .{ .ctx = job, .response = FetchJob.onResponse, .length = FetchJob.onLength, .data = FetchJob.onData, .done = FetchJob.onDone }) orelse {
            job.finish(false, null, "Couldn't start repository fetch");
            return null;
        };
        return .{ .ctx = job, .cancelFn = FetchJob.cancel };
    }
};

// MARK: - tests

const testing = std.testing;
const Temp = @import("../tests/temp.zig").Temp;

test "validCode, normalizeCode, and isSafeRepoUrl" {
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("SAVE20", normalizeCode(&buf, "  save20 \n").?);
    try testing.expectEqualStrings("SPRING-2026_VIP.1", normalizeCode(&buf, "spring-2026_vip.1").?);
    const too_long = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    for ([_][]const u8{ "", "A", "-BAD", "BAD');alert(1)//", "HAS SPACE", too_long }) |bad| try testing.expect(!validCode(bad));
    try testing.expect(isSafeRepoUrl("https://raw.githubusercontent.com/org/repo/main/coupons.json", false));
    try testing.expect(isSafeRepoUrl("https://1password.com:443/coupons.json", false));
    for ([_][]const u8{
        "", "http://example.com/a.json", "https://127.0.0.1/a.json", "https://100.64.0.1/a.json", "https://0x7f.0.0.1/a.json",
        "https://0177.0.0.1/a.json", "https://[::1]/a.json", "https://u:p@example.com/a.json", "https://example.com\\x/a.json",
        "https://example.com:8443/a", "https://example.com./a.json", "https://foo.localhost/a.json", "https://box.local/a.json",
        "https://api.internal/a.json", "https://example.com/a.json#f", "http://127.0.0.1:8080/a.json",
    }) |u| try testing.expect(!isSafeRepoUrl(u, false));
    try testing.expect(isSafeRepoUrl("http://127.0.0.1:8080/a.json", true));
    try testing.expect(!isSafeRepoUrl("http://127.0.0.1:0/a.json", true));
}

test "parseRepoJson, rankCandidates, formatMoney, and ShoppingStore roundtrip" {
    const gpa = testing.allocator;
    const obj = "{\"version\":1,\"stores\":{\"example.com\":[{\"code\":\"save20\",\"label\":\"20% off\\nsitewide\",\"min_spend\":50,\"expires_unix\":2000,\"confidence\":0.9},{\"code\":\"OLD10\",\"expires_unix\":500},{\"code\":\"BAD');x\"}]}}";
    const c1 = try parseRepoJson(gpa, obj, "https://shop.example.com/checkout", 1000);
    defer CodeEntry.freeList(gpa, c1);
    try testing.expectEqual(@as(usize, 1), c1.len);
    try testing.expectEqualStrings("SAVE20", c1[0].code);
    try testing.expectEqualStrings("20% off sitewide", c1[0].label);
    try testing.expectEqual(@as(i64, 5000), c1[0].min_spend_cents);
    const arr = "{\"version\":1,\"stores\":[{\"host\":\"www.example.com\",\"codes\":[{\"code\":\"WELCOME15\",\"min_spend_cents\":2500,\"expires\":3000}]}]}";
    const c2 = try parseRepoJson(gpa, arr, "example.com", 1000);
    defer CodeEntry.freeList(gpa, c2);
    try testing.expectEqual(@as(usize, 1), c2.len);
    try testing.expectEqualStrings("WELCOME15", c2[0].code);
    const s1 = [_]CodeEntry{ .{ .code = "save20", .source = .repo, .label = "20% off", .confidence = 0.8 }, .{ .code = "HIGHMIN", .source = .page, .min_spend_cents = 20000, .confidence = 0.9 }, .{ .code = "DEAD", .source = .local, .fail_count = 3 } };
    const s2 = [_]CodeEntry{ .{ .code = "SAVE20", .source = .local, .success_count = 2, .best_savings_cents = 1500 }, .{ .code = "FRESH", .source = .page, .confidence = 0.7 } };
    const ranked = try rankCandidates(gpa, &.{ &s1, &s2 }, 10000, 1000, 10);
    defer CodeEntry.freeList(gpa, ranked);
    try testing.expectEqual(@as(usize, 4), ranked.len);
    try testing.expectEqualStrings("SAVE20", ranked[0].code);
    try testing.expectEqualStrings("FRESH", ranked[1].code);
    try testing.expectEqualStrings("HIGHMIN", ranked[2].code);
    try testing.expectEqualStrings("DEAD", ranked[3].code);
    var mb: [32]u8 = undefined;
    try testing.expectEqualStrings("$12.50", formatMoney(&mb, 1250, "USD"));
    try testing.expectEqualStrings("€20.00", formatMoney(&mb, 2000, "eur"));
    try testing.expectEqualStrings("£5.05", formatMoney(&mb, 505, "GBP"));
    try testing.expectEqualStrings("¥15", formatMoney(&mb, 1500, "JPY"));
    try testing.expectEqualStrings("-$3.40", formatMoney(&mb, -340, "USD"));
    try testing.expectEqualStrings("CAD 9.99", formatMoney(&mb, 999, "CAD"));
    var tmp = try Temp.init(gpa);
    defer tmp.deinit(gpa);
    var backing = try Store.init(gpa, tmp.root, tmp.suite);
    defer backing.deinit();
    var st1 = ShoppingStore.init(gpa, &backing);
    defer st1.deinit();
    st1.recordOutcome("https://www.Example.COM/cart", "save20", "20% off", .ai_web, true, 1250, "USD", 1700000000);
    st1.recordOutcome("example.com", "NOPE", "Expired", .repo, false, 0, "USD", 1700000001);
    backing.disk.drain();
    var st2 = ShoppingStore.init(gpa, &backing);
    defer st2.deinit();
    const loaded = try st2.codesForHost(gpa, "shop.example.com");
    defer CodeEntry.freeList(gpa, loaded);
    try testing.expectEqual(@as(usize, 2), loaded.len);
    try testing.expectEqualStrings("SAVE20", loaded[0].code);
    try testing.expectEqual(@as(u32, 1), loaded[0].success_count);
    try testing.expectEqual(@as(i64, 1250), loaded[0].best_savings_cents);
}
