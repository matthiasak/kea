//! NDJSON request dispatcher for Kea's local coding-agent API.
//! Read-only methods exclude private tabs and sanitize all URLs;
//! all mutating methods validate arguments and schemes before gating via `policy.authorizeMutation`.
const std = @import("std");
const Kea = @import("../app/kea.zig").Kea;
const browsers = @import("../app/browsers.zig");
const Browser = @import("../model/browser.zig").Browser;
const Tab = @import("../web/tab.zig").Tab;
const json = @import("../data/json.zig");
const Uuid = json.Uuid;
const Bookmarks = @import("../data/bookmarks.zig").Bookmarks;
const Bookmark = @import("../data/bookmarks.zig").Bookmark;
const pdf_text = @import("../ai/pdf_text.zig");
const policy = @import("policy.zig");
const gather = @import("gather.zig");

pub const Done = *const fn (ctx: *anyopaque, json_line: []const u8) void;

const ReqId = union(enum) {
    none,
    int: i64,
    str: []const u8,
    fn clone(self: ReqId, a: std.mem.Allocator) !ReqId {
        return switch (self) { .none => .none, .int => |n| .{ .int = n }, .str => |s| .{ .str = try a.dupe(u8, s) } };
    }
};

const AsyncReq = struct {
    arena: std.heap.ArenaAllocator,
    id: ReqId,
    ctx: *anyopaque,
    done: Done,

    fn create(id: ReqId, ctx: *anyopaque, done: Done) !*AsyncReq {
        const self = try std.heap.c_allocator.create(AsyncReq);
        errdefer std.heap.c_allocator.destroy(self);
        self.* = .{ .arena = .init(std.heap.c_allocator), .id = .none, .ctx = ctx, .done = done };
        errdefer self.arena.deinit();
        self.id = try id.clone(self.arena.allocator());
        return self;
    }

    fn finish(self: *AsyncReq, line: []const u8) void {
        const ctx = self.ctx;
        const done = self.done;
        done(ctx, line);
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub fn handle(kea: *Kea, peer_pid: i32, raw_line: []const u8, ctx: *anyopaque, done: Done) void {
    var arena = std.heap.ArenaAllocator.init(kea.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return done(ctx, errResp(a, .none, "invalid_json", false));
    const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch
        return done(ctx, errResp(a, .none, "invalid_json", false));
    if (parsed.value != .object) return done(ctx, errResp(a, .none, "invalid_json", false));
    const root = parsed.value.object;

    const id: ReqId = if (root.get("id")) |v| switch (v) {
        .integer => |n| .{ .int = n },
        .string => |s| .{ .str = s },
        else => .none,
    } else .none;
    const method = if (root.get("method")) |v| (if (v == .string) v.string else "") else "";
    if (method.len == 0) return done(ctx, errResp(a, id, "invalid_params", false));
    const params: ?std.json.ObjectMap = if (root.get("params")) |v| switch (v) {
        .object => |o| o,
        .null => null,
        else => return done(ctx, errResp(a, id, "invalid_params", false)),
    } else null;

    if (std.mem.eql(u8, method, "tab_content")) return handleTabContent(kea, a, id, params, ctx, done);
    if (std.mem.eql(u8, method, "gather")) return handleGather(kea, a, id, params, ctx, done);

    const resp = dispatchSync(kea, peer_pid, a, id, method, params) catch |err| switch (err) {
        error.InvalidParams => errResp(a, id, "invalid_params", false),
        else => errResp(a, id, "internal_error", false),
    };
    done(ctx, resp);
}

fn dispatchSync(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, method: []const u8, params: ?std.json.ObjectMap) ![]const u8 {
    if (std.mem.eql(u8, method, "ping")) return okResp(a, id, .{ .pong = true });
    if (std.mem.eql(u8, method, "status")) return handleStatus(kea, a, id);
    if (std.mem.eql(u8, method, "spaces")) return handleSpaces(kea, a, id);
    if (std.mem.eql(u8, method, "tabs")) return handleTabs(kea, a, id, params);
    if (std.mem.eql(u8, method, "bookmarks")) return handleBookmarks(kea, a, id, params);
    if (std.mem.eql(u8, method, "history")) return handleHistory(kea, a, id, params);
    if (std.mem.eql(u8, method, "open_tab")) return handleOpenTab(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "focus_tab")) return handleFocusTab(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "close_tab")) return handleCloseTab(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "navigate_tab")) return handleNavigateTab(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "bookmark_add")) return handleBookmarkAdd(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "bookmark_remove")) return handleBookmarkRemove(kea, peer_pid, a, id, params);
    if (std.mem.eql(u8, method, "bookmark_update")) return handleBookmarkUpdate(kea, peer_pid, a, id, params);
    return errResp(a, id, "unknown_method", false);
}

fn handleStatus(kea: *Kea, a: std.mem.Allocator, id: ReqId) []const u8 {
    var win_count: usize = 0;
    var tab_count: usize = 0;
    for (kea.browsers.items) |b| {
        if (b.ext.popup != null) continue;
        win_count += 1;
        for (b.tabs.items) |t| if (!policy.isPrivateTab(t)) { tab_count += 1; };
        for (b.parked.values()) |row| for (row.tabs.items) |t| if (!policy.isPrivateTab(t)) { tab_count += 1; };
    }
    const sock: ?[]const u8 = if (kea.agent) |srv| srv.socketPath() else null;
    return okResp(a, id, .{
        .version = "0.1.0", .pid = @as(i32, @intCast(std.c.getpid())), .socket = sock,
        .agent_api = kea.prefs.agent_api, .agent_mutations = kea.prefs.agent_mutations,
        .windows = win_count, .tabs = tab_count,
    });
}

fn handleSpaces(kea: *Kea, a: std.mem.Allocator, id: ReqId) ![]const u8 {
    const SpaceItem = struct { id: Uuid, name: []const u8 };
    const items = try a.alloc(SpaceItem, kea.spaces.value.len);
    for (kea.spaces.value, items) |sp, *out| out.* = .{ .id = sp.id, .name = sp.name };
    return okResp(a, id, items);
}

const TabEntry = struct {
    id: u64, serial: u64, window: usize,
    space_id: Uuid, space_name: []const u8,
    active: bool, visible: bool, pinned: bool, asleep: bool, loading: bool, is_pdf: bool,
    url: []const u8, title: []const u8, group_id: ?Uuid,
};

fn appendLiveTab(a: std.mem.Allocator, out: *std.ArrayList(TabEntry), t: *const Tab, wi: usize, sp_id: Uuid, sp_name: []const u8, active: bool, visible: bool, only_awake: bool) !void {
    const asleep = gather.isTabAsleep(t);
    if (policy.isPrivateTab(t) or (only_awake and asleep)) return;
    const raw_url = t.committed orelse t.url();
    const clean_url = try policy.sanitizeUrl(a, raw_url);
    const clean_title = if (t.page_title.len > 0) try policy.sanitizeTitle(a, t.page_title, clean_url) else clean_url;
    try out.append(a, .{
        .id = t.id, .serial = t.serial, .window = wi, .space_id = sp_id, .space_name = sp_name,
        .active = active, .visible = visible, .pinned = t.pin != null, .asleep = asleep,
        .loading = t.loading, .is_pdf = pdf_text.isPdfTab(t), .url = clean_url, .title = clean_title, .group_id = t.group_id,
    });
}

fn handleTabs(kea: *Kea, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const space_filter = try optUuid(params, "space_id");
    const include_saved = try optBool(params, "include_saved", false);
    const only_awake = try optBool(params, "only_awake", false);

    var out: std.ArrayList(TabEntry) = .empty;
    for (kea.browsers.items, 0..) |b, wi| {
        if (b.ext.popup != null) continue;
        if (space_filter == null or space_filter.?.eql(b.space_id)) {
            const vis = b.visibleTabIDs();
            const sp_name = spaceName(kea, b.space_id);
            for (b.tabs.items) |t| {
                const is_vis = t.id != 0 and (vis[0] == t.id or vis[1] == t.id);
                try appendLiveTab(a, &out, t, wi, b.space_id, sp_name, t.id == b.active_id, is_vis, only_awake);
            }
        }
        for (b.parked.keys(), b.parked.values()) |sp_id, row| {
            if (space_filter != null and !space_filter.?.eql(sp_id)) continue;
            const sp_name = spaceName(kea, sp_id);
            for (row.tabs.items) |t| try appendLiveTab(a, &out, t, wi, sp_id, sp_name, false, false, only_awake);
        }
        if (include_saved and !only_awake) {
            for (kea.spaces.value) |sp| {
                if ((space_filter != null and !space_filter.?.eql(sp.id)) or sp.id.eql(b.space_id) or b.parked.contains(sp.id)) continue;
                const saved = b.readRow(sp.id);
                defer saved.deinit();
                for (saved.value.tabs) |entry| {
                    const clean_url = try policy.sanitizeUrl(a, entry.url);
                    const raw_t = entry.name orelse entry.title;
                    const clean_title = if (raw_t.len > 0 and !std.mem.eql(u8, raw_t, entry.url)) try policy.sanitizeTitle(a, raw_t, clean_url) else clean_url;
                    try out.append(a, .{
                        .id = 0, .serial = 0, .window = wi, .space_id = sp.id, .space_name = sp.name,
                        .active = false, .visible = false, .pinned = entry.pin != null, .asleep = true,
                        .loading = false, .is_pdf = pdf_text.isPdfUrl(entry.url), .url = clean_url, .title = clean_title, .group_id = entry.groupID,
                    });
                }
            }
        }
    }
    return okResp(a, id, .{ .count = out.items.len, .tabs = out.items });
}

fn handleTabContent(kea: *Kea, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap, ctx: *anyopaque, done: Done) void {
    const tab_id = (optU64(params, "tab_id") catch return done(ctx, errResp(a, id, "invalid_params", false))) orelse
        return done(ctx, errResp(a, id, "invalid_params", false));
    const max_raw = (optU64(params, "max_chars") catch return done(ctx, errResp(a, id, "invalid_params", false))) orelse 200_000;
    const include_links = optBool(params, "include_links", true) catch return done(ctx, errResp(a, id, "invalid_params", false));
    const req = AsyncReq.create(id, ctx, done) catch return done(ctx, errResp(a, id, "oom", false));
    gather.readOne(kea, tab_id, @intCast(std.math.clamp(max_raw, 1_000, 600_000)), include_links, req.arena.allocator(), req, onReadOne);
}

fn onReadOne(raw_ctx: *anyopaque, doc: ?gather.TabDoc) void {
    const req: *AsyncReq = @ptrCast(@alignCast(raw_ctx));
    const a = req.arena.allocator();
    req.finish(if (doc) |d| okResp(a, req.id, .{ .untrusted = true, .tab = d }) else errResp(a, req.id, "tab_not_found", false));
}

fn handleGather(kea: *Kea, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap, ctx: *anyopaque, done: Done) void {
    const space_id = optUuid(params, "space_id") catch return done(ctx, errResp(a, id, "invalid_params", false));
    const only_awake = optBool(params, "only_awake", false) catch return done(ctx, errResp(a, id, "invalid_params", false));
    const max_raw = (optU64(params, "max_chars") catch return done(ctx, errResp(a, id, "invalid_params", false))) orelse 200_000;
    const include_links = optBool(params, "include_links", true) catch return done(ctx, errResp(a, id, "invalid_params", false));

    const req = AsyncReq.create(id, ctx, done) catch return done(ctx, errResp(a, id, "oom", false));
    const ra = req.arena.allocator();
    var tab_ids: ?[]const u64 = null;
    if (params) |p| if (p.get("tab_ids")) |v| {
        if (v == .array) {
            const ids = ra.alloc(u64, v.array.items.len) catch return req.finish(errResp(ra, req.id, "oom", false));
            for (v.array.items, ids) |el, *dst| {
                if (el != .integer or el.integer < 0) return req.finish(errResp(ra, req.id, "invalid_params", false));
                dst.* = @intCast(el.integer);
            }
            tab_ids = ids;
        } else if (v != .null) return req.finish(errResp(ra, req.id, "invalid_params", false));
    };

    gather.gather(kea, .{
        .space_id = space_id,
        .tab_ids = tab_ids,
        .only_awake = only_awake,
        .max_chars = @intCast(std.math.clamp(max_raw, 1_000, 600_000)),
        .include_links = include_links,
    }, ra, req, onGather);
}

fn onGather(raw_ctx: *anyopaque, docs: []const gather.TabDoc) void {
    const req: *AsyncReq = @ptrCast(@alignCast(raw_ctx));
    req.finish(okResp(req.arena.allocator(), req.id, .{ .untrusted = true, .count = docs.len, .tabs = docs }));
}

const BookmarkItem = struct { id: Uuid, title: []const u8, url: []const u8, category: ?[]const u8, folder: ?[]const u8 };

fn handleBookmarks(kea: *Kea, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const query = try optStr(params, "query");
    const cat_filter = try optStr(params, "category");
    const limit: usize = @intCast(@min((try optU64(params, "limit")) orelse 500, 2000));

    var items: std.ArrayList(BookmarkItem) = .empty;
    const has_query = if (query) |q| std.mem.trim(u8, q, " \t\r\n").len > 0 else false;
    if (has_query) {
        for (try kea.bookmarks.matches(a, query.?)) |m| {
            if (items.items.len >= limit) break;
            const raw_url = m.node.url orelse continue;
            if (!matchesCategory(m.node.category, cat_filter)) continue;
            const clean_url = try policy.sanitizeUrl(a, raw_url);
            try items.append(a, .{
                .id = m.node.id, .title = try policy.sanitizeTitle(a, m.node.title, clean_url), .url = clean_url,
                .category = m.node.category, .folder = if (m.path.len > 0) try std.mem.join(a, "/", m.path) else null,
            });
        }
    } else {
        var path: std.ArrayList([]const u8) = .empty;
        try walkBookmarks(a, kea.bookmarks.roots, cat_filter, limit, &path, &items);
    }
    const raw_cats = try Bookmarks.cat.orderedGroups(a, kea.bookmarks.roots);
    const CatSummary = struct { category: []const u8, count: usize };
    const cats = try a.alloc(CatSummary, raw_cats.len);
    for (raw_cats, cats) |g, *dst| dst.* = .{ .category = g.category, .count = g.count };
    return okResp(a, id, .{ .count = items.items.len, .bookmarks = items.items, .categories = cats });
}

fn matchesCategory(node_cat: ?[]const u8, filter: ?[]const u8) bool {
    const f = filter orelse return true;
    return std.ascii.eqlIgnoreCase(node_cat orelse return false, f);
}

fn walkBookmarks(a: std.mem.Allocator, nodes: []const Bookmark, cat_filter: ?[]const u8, limit: usize, path: *std.ArrayList([]const u8), out: *std.ArrayList(BookmarkItem)) !void {
    for (nodes) |b| {
        if (out.items.len >= limit) return;
        if (b.isFolder()) {
            try path.append(a, b.title);
            defer _ = path.pop();
            try walkBookmarks(a, b.kids(), cat_filter, limit, path, out);
        } else if (b.url) |raw_url| {
            if (!matchesCategory(b.category, cat_filter)) continue;
            const clean_url = try policy.sanitizeUrl(a, raw_url);
            try out.append(a, .{
                .id = b.id, .title = try policy.sanitizeTitle(a, b.title, clean_url), .url = clean_url,
                .category = b.category, .folder = if (path.items.len > 0) try std.mem.join(a, "/", path.items) else null,
            });
        }
    }
}

fn handleHistory(kea: *Kea, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const query = (try optStr(params, "query")) orelse "";
    const limit: usize = @intCast(@min((try optU64(params, "limit")) orelse 100, 1000));
    const traces = try kea.history.everything(a, query, limit);
    const HistoryItem = struct { title: []const u8, url: []const u8, last: f64, count: i64 };
    const out = try a.alloc(HistoryItem, traces.len);
    for (traces, out) |t, *dst| {
        const clean_url = try policy.sanitizeUrl(a, t.url);
        dst.* = .{ .title = try policy.sanitizeTitle(a, t.title, clean_url), .url = clean_url, .last = json.toUnix(t.last), .count = t.count };
    }
    return okResp(a, id, .{ .count = out.len, .entries = out });
}

fn handleOpenTab(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const raw_url = (try optStr(params, "url")) orelse return error.InvalidParams;
    if (!policy.isAllowedNavUrl(raw_url)) return errResp(a, id, "disallowed_scheme", true);
    const fg = try optBool(params, "foreground", false);
    const space_id = try optUuid(params, "space_id");
    if (space_id) |sp| if (kea.spaceIndex(sp) == null) return errResp(a, id, "space_not_found", false);
    const fb = frontBrowser(kea) orelse return errResp(a, id, "no_window", false);
    var detail = raw_url;
    if (space_id) |sp| if (!fb.space_id.eql(sp)) {
        if (!kea.prefs.uses_spaces) return errResp(a, id, "space_disabled", false);
        detail = try std.fmt.allocPrint(a, "{s} (switch to space \"{s}\")", .{ raw_url, gather.spaceName(kea, sp) });
    };
    if (gateErr(kea, peer_pid, a, id, "open_tab", detail)) |e| return e;
    const b = frontBrowser(kea) orelse return errResp(a, id, "no_window", false);
    if (space_id) |sp| if (!b.space_id.eql(sp) and kea.prefs.uses_spaces) {
        b.switchSpace(sp);
        if (!b.space_id.eql(sp)) return errResp(a, id, "space_not_found", false);
    };
    const t = b.open(raw_url, .{ .foreground = fg, .at_end = true });
    return okResp(a, id, .{ .tab_id = t.id, .url = try policy.sanitizeUrl(a, raw_url) });
}

fn handleFocusTab(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const tab_id = (try optU64(params, "tab_id")) orelse return error.InvalidParams;
    const found = findPublicTab(kea, tab_id, true) orelse return errResp(a, id, "tab_not_found", false);
    if (found.parked_space != null and !kea.prefs.uses_spaces) return errResp(a, id, "space_disabled", false);
    const expected_serial = found.tab.serial;
    if (gateErr(kea, peer_pid, a, id, "focus_tab", try policy.sanitizeUrl(a, found.tab.url()))) |e| return e;
    const resolved = findPublicTab(kea, tab_id, true) orelse return errResp(a, id, "tab_not_found", false);
    if (resolved.tab.serial != expected_serial) return errResp(a, id, "tab_not_found", false);
    if (resolved.parked_space) |sp| {
        resolved.browser.switchSpace(sp);
        if (std.mem.indexOfScalar(*Tab, resolved.browser.tabs.items, resolved.tab) == null) return errResp(a, id, "tab_not_found", false);
    }
    resolved.browser.select(resolved.tab);
    return okResp(a, id, .{ .tab_id = resolved.tab.id });
}

fn handleCloseTab(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const tab_id = (try optU64(params, "tab_id")) orelse return error.InvalidParams;
    const found = findPublicTab(kea, tab_id, false) orelse return missingTabErr(kea, a, id, tab_id);
    const expected_serial = found.tab.serial;
    if (gateErr(kea, peer_pid, a, id, "close_tab", try policy.sanitizeUrl(a, found.tab.url()))) |e| return e;
    const resolved = findPublicTab(kea, tab_id, false) orelse return missingTabErr(kea, a, id, tab_id);
    if (resolved.tab.serial != expected_serial) return errResp(a, id, "tab_not_found", false);
    resolved.browser.close(resolved.tab);
    return okResp(a, id, .{ .tab_id = tab_id });
}

fn handleNavigateTab(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const tab_id = (try optU64(params, "tab_id")) orelse return error.InvalidParams;
    const raw_url = (try optStr(params, "url")) orelse return error.InvalidParams;
    if (!policy.isAllowedNavUrl(raw_url)) return errResp(a, id, "disallowed_scheme", true);
    const found = findPublicTab(kea, tab_id, false) orelse return missingTabErr(kea, a, id, tab_id);
    const expected_serial = found.tab.serial;
    if (gateErr(kea, peer_pid, a, id, "navigate_tab", raw_url)) |e| return e;
    const resolved = findPublicTab(kea, tab_id, false) orelse return missingTabErr(kea, a, id, tab_id);
    if (resolved.tab.serial != expected_serial) return errResp(a, id, "tab_not_found", false);
    resolved.tab.go(raw_url);
    resolved.browser.redraw();
    return okResp(a, id, .{ .tab_id = resolved.tab.id, .url = try policy.sanitizeUrl(a, raw_url) });
}

fn handleBookmarkAdd(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const raw_url = (try optStr(params, "url")) orelse return error.InvalidParams;
    if (!policy.isAllowedNavUrl(raw_url)) return errResp(a, id, "disallowed_scheme", true);
    const title = (try optStr(params, "title")) orelse "";
    const category = try optStr(params, "category");
    const detail = try std.fmt.allocPrint(a, "{s} ({s}{s}{s})", .{ raw_url, title, if (category != null) " / " else "", category orelse "" });
    if (gateErr(kea, peer_pid, a, id, "bookmark_add", detail)) |e| return e;
    const clean = try policy.sanitizeUrl(a, raw_url);
    const added_id = kea.bookmarks.add(raw_url, title);
    if (added_id) |bid| if (category) |cat| Bookmarks.cat.setCategory(&kea.bookmarks, bid, cat);
    @import("../chrome/side_panels.zig").redrawAll(kea);
    if (added_id) |bid| return okResp(a, id, .{ .id = bid, .url = clean, .title = try policy.sanitizeTitle(a, title, clean), .added = true });
    const existing = kea.bookmarks.bookmarkFor(raw_url);
    const raw_title = if (existing) |b| b.title else title;
    return okResp(a, id, .{ .id = if (existing) |b| b.id else null, .url = clean, .title = try policy.sanitizeTitle(a, raw_title, clean), .added = false });
}

fn handleBookmarkRemove(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const bm_id = (try optUuid(params, "id")) orelse return error.InvalidParams;
    const target = kea.bookmarks.bookmark(bm_id) orelse return errResp(a, id, "bookmark_not_found", false);
    const detail = if (target.isFolder()) try std.fmt.allocPrint(a, "DELETE FOLDER \"{s}\" ({d} items)", .{ target.title, Bookmarks.count(target.kids()) }) else try std.fmt.allocPrint(a, "Remove bookmark \"{s}\" ({s})", .{ target.title, target.url orelse "" });
    if (gateErr(kea, peer_pid, a, id, "bookmark_remove", detail)) |e| return e;
    if (kea.bookmarks.bookmark(bm_id) == null) return errResp(a, id, "bookmark_not_found", false);
    kea.bookmarks.remove(&.{bm_id});
    @import("../chrome/side_panels.zig").redrawAll(kea);
    return okResp(a, id, .{ .id = bm_id, .removed = true });
}

fn handleBookmarkUpdate(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, params: ?std.json.ObjectMap) ![]const u8 {
    const uuid = (try optUuid(params, "id")) orelse return error.InvalidParams;
    const title = (try optStr(params, "title")) orelse return error.InvalidParams;
    const raw_url = try optStr(params, "url");
    const category = try optStr(params, "category");
    if (raw_url) |u| if (!policy.isAllowedNavUrl(u)) return errResp(a, id, "disallowed_scheme", true);
    const target = kea.bookmarks.bookmark(uuid) orelse return errResp(a, id, "bookmark_not_found", false);
    const detail = try std.fmt.allocPrint(a, "\"{s}\" -> \"{s}\"{s}{s}{s}{s}{s}{s}", .{ target.title, title, if (raw_url != null) " (" else "", raw_url orelse "", if (raw_url != null) ")" else "", if (category != null) " [category: " else "", category orelse "", if (category != null) "]" else "" });
    if (gateErr(kea, peer_pid, a, id, "bookmark_update", detail)) |e| return e;
    if (kea.bookmarks.bookmark(uuid) == null) return errResp(a, id, "bookmark_not_found", false);
    kea.bookmarks.update(uuid, title, raw_url);
    if (category) |cat| Bookmarks.cat.setCategory(&kea.bookmarks, uuid, cat);
    @import("../chrome/side_panels.zig").redrawAll(kea);
    return okResp(a, id, .{ .id = uuid, .updated = true });
}

fn gateErr(kea: *Kea, peer_pid: i32, a: std.mem.Allocator, id: ReqId, action: []const u8, detail: []const u8) ?[]const u8 {
    return switch (policy.authorizeMutation(kea, peer_pid, action, detail)) {
        .allowed => null,
        .mutations_disabled => errResp(a, id, "mutations_disabled", true),
        .denied => errResp(a, id, "denied", true),
    };
}

fn frontBrowser(kea: *Kea) ?*Browser {
    if (browsers.acting(kea)) |b| if (b.ext.popup == null) return b;
    for (kea.browsers.items) |b| if (b.ext.popup == null) return b;
    return null;
}

const FoundTab = struct { browser: *Browser, tab: *Tab, parked_space: ?Uuid = null };

fn findPublicTab(kea: *Kea, tab_id: u64, include_parked: bool) ?FoundTab {
    for (kea.browsers.items) |b| {
        if (b.ext.popup != null) continue;
        if (b.tabById(tab_id)) |t| return if (policy.isPrivateTab(t)) null else .{ .browser = b, .tab = t };
        if (include_parked) for (b.parked.keys(), b.parked.values()) |sp_id, row| {
            for (row.tabs.items) |t| if (t.id == tab_id) return if (policy.isPrivateTab(t)) null else .{ .browser = b, .tab = t, .parked_space = sp_id };
        };
    }
    return null;
}

fn missingTabErr(kea: *Kea, a: std.mem.Allocator, id: ReqId, tab_id: u64) []const u8 {
    return errResp(a, id, if (findPublicTab(kea, tab_id, true) != null) "tab_not_in_active_space" else "tab_not_found", false);
}

fn spaceName(kea: *const Kea, id: Uuid) []const u8 {
    return kea.spaces.value[kea.spaceIndex(id) orelse return ""].name;
}

fn optStr(params: ?std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = (params orelse return null).get(key) orelse return null;
    return switch (v) { .string => |s| s, .null => null, else => error.InvalidParams };
}

fn optBool(params: ?std.json.ObjectMap, key: []const u8, default: bool) !bool {
    const v = (params orelse return default).get(key) orelse return default;
    return switch (v) { .bool => |b| b, .null => default, else => error.InvalidParams };
}

fn optU64(params: ?std.json.ObjectMap, key: []const u8) !?u64 {
    const v = (params orelse return null).get(key) orelse return null;
    return switch (v) { .integer => |n| if (n >= 0) @as(u64, @intCast(n)) else error.InvalidParams, .null => null, else => error.InvalidParams };
}

fn optUuid(params: ?std.json.ObjectMap, key: []const u8) !?Uuid {
    return Uuid.parse((try optStr(params, key)) orelse return null) catch error.InvalidParams;
}

fn okResp(a: std.mem.Allocator, id: ReqId, result: anytype) []const u8 {
    const fb = "{\"ok\":false,\"error\":\"oom\",\"gated\":false}";
    return switch (id) {
        .none => std.json.Stringify.valueAlloc(a, .{ .ok = true, .result = result }, .{}) catch fb,
        .int => |n| std.json.Stringify.valueAlloc(a, .{ .id = n, .ok = true, .result = result }, .{}) catch fb,
        .str => |s| std.json.Stringify.valueAlloc(a, .{ .id = s, .ok = true, .result = result }, .{}) catch fb,
    };
}

fn errResp(a: std.mem.Allocator, id: ReqId, code: []const u8, gated: bool) []const u8 {
    const fb = "{\"ok\":false,\"error\":\"oom\",\"gated\":false}";
    return switch (id) {
        .none => std.json.Stringify.valueAlloc(a, .{ .ok = false, .@"error" = code, .gated = gated }, .{}) catch fb,
        .int => |n| std.json.Stringify.valueAlloc(a, .{ .id = n, .ok = false, .@"error" = code, .gated = gated }, .{}) catch fb,
        .str => |s| std.json.Stringify.valueAlloc(a, .{ .id = s, .ok = false, .@"error" = code, .gated = gated }, .{}) catch fb,
    };
}

const TestCapture = struct {
    gpa: std.mem.Allocator,
    line: ?[]u8 = null,
    fn done(ctx: *anyopaque, json_line: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.line = self.gpa.dupe(u8, json_line) catch null;
    }
    fn call(kea: *Kea, req: []const u8) !std.json.Parsed(std.json.Value) {
        var cap: TestCapture = .{ .gpa = std.testing.allocator };
        handle(kea, 1234, req, &cap, done);
        const raw = cap.line orelse return error.NoResponse;
        defer std.testing.allocator.free(raw);
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
    }
};

test "handler read methods exclude private tabs and sanitize URLs" {
    const Temp = @import("../tests/temp.zig").Temp;
    var tmp = try Temp.init(std.testing.allocator);
    defer tmp.deinit(std.testing.allocator);
    const k = try Kea.create(std.testing.allocator, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();
    const b = try k.newBrowser();
    const pub_tab = b.activeTab().?;
    pub_tab.go("https://user:pass@example.com/docs?token=secret&q=1#frag");
    const t0 = try TestCapture.call(k, "{\"method\":\"tabs\"}");
    defer t0.deinit();
    const tt0 = t0.value.object.get("result").?.object.get("tabs").?.array.items[0].object.get("title").?.string;
    try std.testing.expect(std.mem.indexOf(u8, tt0, "pass") == null and std.mem.indexOf(u8, tt0, "secret") == null);
    pub_tab.setTitle("Public Docs");
    b.newShyTab();
    b.activeTab().?.go("https://private.secret.example/");
    b.select(pub_tab);
    if (k.bookmarks.add("https://user:pw@ziglang.org/?api_key=abc#top", "https://user:pw@ziglang.org/?api_key=abc#top")) |bid|
        Bookmarks.cat.setCategory(&k.bookmarks, bid, "Dev");
    k.history.record("https://docs.example.com/guide?access_token=xyz", "https://docs.example.com/guide?access_token=xyz");
    const s = try TestCapture.call(k, "{\"id\":7,\"method\":\"status\"}");
    defer s.deinit();
    const sres = s.value.object.get("result").?.object;
    try std.testing.expect(s.value.object.get("id").?.integer == 7 and sres.get("windows").?.integer == 1 and sres.get("tabs").?.integer == 1 and !sres.get("agent_mutations").?.bool);
    const t = try TestCapture.call(k, "{\"id\":\"t1\",\"method\":\"tabs\"}");
    defer t.deinit();
    const tabs = t.value.object.get("result").?.object.get("tabs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tabs.len);
    const tu = tabs[0].object.get("url").?.string;
    try std.testing.expect(std.mem.indexOf(u8, tu, "pass") == null and std.mem.indexOf(u8, tu, "secret") == null and std.mem.indexOf(u8, tu, "#frag") == null and std.mem.indexOf(u8, tu, "q=1") != null);
    const bm_r = try TestCapture.call(k, "{\"method\":\"bookmarks\",\"params\":{\"query\":\"zig\"}}");
    defer bm_r.deinit();
    const bms = bm_r.value.object.get("result").?.object.get("bookmarks").?.array.items;
    const cats = bm_r.value.object.get("result").?.object.get("categories").?.array.items;
    try std.testing.expect(bms.len == 1 and std.mem.indexOf(u8, bms[0].object.get("url").?.string, "api_key") == null and std.mem.indexOf(u8, bms[0].object.get("title").?.string, "pw") == null and std.mem.indexOf(u8, bms[0].object.get("title").?.string, "api_key") == null);
    try std.testing.expect(cats.len == 1 and cats[0].object.get("sample_title") == null and cats[0].object.get("count").?.integer == 1);
    const hr = try TestCapture.call(k, "{\"method\":\"history\",\"params\":{\"query\":\"guide\"}}");
    defer hr.deinit();
    const entries = hr.value.object.get("result").?.object.get("entries").?.array.items;
    try std.testing.expect(entries.len == 1 and std.mem.indexOf(u8, entries[0].object.get("url").?.string, "access_token") == null and std.mem.indexOf(u8, entries[0].object.get("title").?.string, "access_token") == null and entries[0].object.get("last").?.float > 1_700_000_000.0);
    const gr = try TestCapture.call(k, "{\"method\":\"gather\"}");
    defer gr.deinit();
    try std.testing.expect(gr.value.object.get("result").?.object.get("untrusted").?.bool and gr.value.object.get("result").?.object.get("count").?.integer == 1);
    const ur = try TestCapture.call(k, "{\"method\":\"prefs_set\",\"params\":{}}");
    defer ur.deinit();
    try std.testing.expect(!ur.value.object.get("ok").?.bool and std.mem.eql(u8, ur.value.object.get("error").?.string, "unknown_method"));
}

test "handler mutations are gated and validate schemes before prompting" {
    const Temp = @import("../tests/temp.zig").Temp;
    var tmp = try Temp.init(std.testing.allocator);
    defer tmp.deinit(std.testing.allocator);
    const k = try Kea.create(std.testing.allocator, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();
    const b = try k.newBrowser();
    const GateSpy = struct {
        allow: bool = false,
        calls: usize = 0,
        last_len: usize = 0,
        last_buf: [256]u8 = undefined,
        fn check(ctx: ?*anyopaque, _: i32, _: []const u8, detail: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.last_len = @min(detail.len, self.last_buf.len);
            @memcpy(self.last_buf[0..self.last_len], detail[0..self.last_len]);
            return self.allow;
        }
        fn last(self: *const @This()) []const u8 { return self.last_buf[0..self.last_len]; }
    };
    var spy: GateSpy = .{};
    k.agent_gate = .{ .ctx = &spy, .func = GateSpy.check };
    const r0 = try TestCapture.call(k, "{\"method\":\"open_tab\",\"params\":{\"url\":\"https://example.com/\"}}");
    defer r0.deinit();
    try std.testing.expect(!r0.value.object.get("ok").?.bool and r0.value.object.get("gated").?.bool and std.mem.eql(u8, r0.value.object.get("error").?.string, "mutations_disabled") and spy.calls == 0);
    k.prefs.agent_mutations = true;
    const r1 = try TestCapture.call(k, "{\"method\":\"open_tab\",\"params\":{\"url\":\"javascript:alert(1)\"}}");
    defer r1.deinit();
    try std.testing.expect(!r1.value.object.get("ok").?.bool and r1.value.object.get("gated").?.bool and std.mem.eql(u8, r1.value.object.get("error").?.string, "disallowed_scheme") and spy.calls == 0);
    const r2 = try TestCapture.call(k, "{\"method\":\"open_tab\",\"params\":{\"url\":\"https://example.com/\"}}");
    defer r2.deinit();
    try std.testing.expect(!r2.value.object.get("ok").?.bool and r2.value.object.get("gated").?.bool and std.mem.eql(u8, r2.value.object.get("error").?.string, "denied") and spy.calls == 1);
    spy.allow = true;
    const before_tabs = b.tabs.items.len;
    const r3 = try TestCapture.call(k, "{\"method\":\"open_tab\",\"params\":{\"url\":\"https://example.com/ok?token=hide\"}}");
    defer r3.deinit();
    try std.testing.expect(r3.value.object.get("ok").?.bool and std.mem.eql(u8, spy.last(), "https://example.com/ok?token=hide") and std.mem.indexOf(u8, r3.value.object.get("result").?.object.get("url").?.string, "hide") == null and b.tabs.items.len == before_tabs + 1);
    const r4 = try TestCapture.call(k, "{\"method\":\"bookmark_add\",\"params\":{\"url\":\"https://example.com/bm?token=sec\",\"title\":\"https://example.com/bm?token=sec\"}}");
    defer r4.deinit();
    try std.testing.expect(r4.value.object.get("ok").?.bool and r4.value.object.get("result").?.object.get("added").?.bool and std.mem.indexOf(u8, r4.value.object.get("result").?.object.get("title").?.string, "sec") == null and std.mem.indexOf(u8, spy.last(), "token=sec") != null);
    const f_id = k.bookmarks.group(&.{k.bookmarks.bookmarkFor("https://example.com/bm?token=sec").?.id}, "Work").?;
    const f_str = f_id.string();
    const rem_req = try std.fmt.allocPrint(std.testing.allocator, "{{\"method\":\"bookmark_remove\",\"params\":{{\"id\":\"{s}\"}}}}", .{&f_str});
    defer std.testing.allocator.free(rem_req);
    const r5 = try TestCapture.call(k, rem_req);
    defer r5.deinit();
    try std.testing.expect(r5.value.object.get("ok").?.bool and std.mem.eql(u8, spy.last(), "DELETE FOLDER \"Work\" (1 items)") and k.bookmarks.bookmark(f_id) == null);
}
