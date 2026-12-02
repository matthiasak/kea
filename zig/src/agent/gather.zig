//! Read-only tab discovery and parallel content gathering for the local
//! coding-agent API. Never reads private tabs and never wakes sleeping tabs.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const Kea = @import("../app/kea.zig").Kea;
const Tab = @import("../web/tab.zig").Tab;
const Uuid = @import("../data/json.zig").Uuid;
const page_text = @import("../ai/page_text.zig");
const pdf_text = @import("../ai/pdf_text.zig");
const sse = @import("../ai/client_sse.zig");
const policy = @import("policy.zig");

const read_timeout_ns: u64 = 10 * std.time.ns_per_s;

pub const TabDoc = struct {
    id: u64,
    serial: u64,
    window: usize,
    space_id: []const u8,
    space_name: []const u8,
    active: bool,
    visible: bool,
    pinned: bool,
    asleep: bool,
    loading: bool,
    content_type: []const u8,
    url: []const u8,
    title: []const u8,
    text: []const u8,
    links: []const []const u8 = &.{},
    truncated: bool = false,
    prompt_injection_suspected: bool = false,
    fence: []const u8 = "",
    pdf_pages: ?usize = null,
    pdf_sections: []const pdf_text.Section = &.{},
};

pub const Filter = struct {
    space_id: ?Uuid = null,
    tab_ids: ?[]const u64 = null,
    only_awake: bool = false,
    max_chars: usize = 200_000,
    include_links: bool = true,
};

pub const GatherDone = *const fn (ctx: *anyopaque, docs: []const TabDoc) void;
pub const OneDone = *const fn (ctx: *anyopaque, doc: ?TabDoc) void;

pub const Located = struct {
    window: usize,
    space_id: Uuid,
    space_name: []const u8,
    tab: *Tab,
    active: bool,
    visible: bool,
};

pub fn spaceName(kea: *const Kea, id: Uuid) []const u8 {
    if (kea.spaceIndex(id)) |idx| return kea.spaces.value[idx].name;
    return "";
}

fn isVisible(vis: [2]u64, id: u64) bool {
    return id != 0 and (vis[0] == id or vis[1] == id);
}

fn containsId(ids: []const u64, id: u64) bool {
    for (ids) |x| if (x == id) return true;
    return false;
}

/// Scans non-popup windows across active and parked spaces for a non-private
/// tab matching `tab_id`.
pub fn findTab(kea: *Kea, tab_id: u64) ?Located {
    if (tab_id == 0) return null;
    for (kea.browsers.items, 0..) |b, wi| {
        if (b.ext.popup != null) continue;
        const vis = b.visibleTabIDs();
        for (b.tabs.items) |t| {
            if (t.id != tab_id) continue;
            if (policy.isPrivateTab(t)) return null;
            return .{
                .window = wi,
                .space_id = b.space_id,
                .space_name = spaceName(kea, b.space_id),
                .tab = t,
                .active = t.id == b.active_id,
                .visible = isVisible(vis, t.id),
            };
        }
        const keys = b.parked.keys();
        const vals = b.parked.values();
        for (keys, vals) |sid, row| {
            for (row.tabs.items) |t| {
                if (t.id != tab_id) continue;
                if (policy.isPrivateTab(t)) return null;
                return .{
                    .window = wi,
                    .space_id = sid,
                    .space_name = spaceName(kea, sid),
                    .tab = t,
                    .active = false,
                    .visible = false,
                };
            }
        }
    }
    return null;
}

fn rawTabUrl(t: *const Tab) []const u8 {
    return t.committed orelse t.address orelse "";
}

pub fn isTabAsleep(t: *const Tab) bool {
    return !t.isBlank() and (t.asleep() or t.web == null);
}

fn initDoc(a: std.mem.Allocator, loc: Located) TabDoc {
    const t = loc.tab;
    const sid_arr = loc.space_id.string();
    const sid = a.dupe(u8, &sid_arr) catch "";
    const sname = if (loc.space_name.len > 0) (a.dupe(u8, loc.space_name) catch "") else "";
    const clean_url = policy.sanitizeUrl(a, rawTabUrl(t)) catch "";
    const title: []const u8 = if (t.page_title.len > 0)
        (policy.sanitizeTitle(a, t.page_title, if (clean_url.len > 0) clean_url else "New Tab") catch "")
    else if (clean_url.len > 0)
        clean_url
    else
        "New Tab";

    var fence_buf: [21]u8 = undefined;
    const fence = a.dupe(u8, page_text.newFence(&fence_buf)) catch "";
    const is_blank = t.isBlank();
    const is_asleep = isTabAsleep(t);
    return .{
        .id = t.id,
        .serial = t.serial,
        .window = loc.window,
        .space_id = sid,
        .space_name = sname,
        .active = loc.active,
        .visible = loc.visible,
        .pinned = t.pin != null,
        .asleep = is_asleep,
        .loading = t.loading,
        .content_type = if (is_blank) "blank" else if (is_asleep) "asleep" else "html",
        .url = clean_url,
        .title = title,
        .text = "",
        .fence = fence,
    };
}

fn applyRead(a: std.mem.Allocator, doc: *TabDoc, read_opt: ?page_text.Read, max_chars: usize, include_links: bool) void {
    const r = read_opt orelse {
        doc.content_type = "empty";
        return;
    };
    doc.content_type = switch (r.kind) {
        .html => "html",
        .pdf => "pdf",
        .x_thread => "x_thread",
    };
    if (r.url) |u| if (u.len > 0) {
        if (policy.sanitizeUrl(a, u)) |clean| doc.url = clean else |_| {}
    };
    if (r.title.len > 0) {
        if (r.url != null and std.mem.eql(u8, r.title, r.url.?)) {
            doc.title = doc.url;
        } else if (policy.sanitizeTitle(a, r.title, doc.url)) |title| {
            doc.title = title;
        } else |_| {}
    }

    const capped = if (max_chars == 0) "" else sse.prefix(r.text, max_chars);
    doc.truncated = r.cut or (capped.len < r.text.len);
    doc.text = if (capped.len > 0) (a.dupe(u8, capped) catch "") else "";

    if (include_links and r.links.len > 0) {
        var links: std.ArrayList([]const u8) = .empty;
        for (r.links) |raw_link| {
            const clean = policy.sanitizeUrl(a, raw_link) catch continue;
            if (clean.len == 0) continue;
            links.append(a, clean) catch break;
        }
        if (links.items.len > 0) {
            doc.links = links.toOwnedSlice(a) catch links.items;
        } else {
            links.deinit(a);
        }
    }

    doc.prompt_injection_suspected = r.addressed;
    var fence_buf: [21]u8 = undefined;
    doc.fence = a.dupe(u8, page_text.newFence(&fence_buf)) catch "";
    doc.pdf_pages = r.pdf_pages;
    if (r.pdf_sections.len > 0) {
        if (a.alloc(pdf_text.Section, r.pdf_sections.len)) |secs| {
            for (r.pdf_sections, 0..) |s, i| {
                secs[i] = .{
                    .heading = a.dupe(u8, s.heading) catch "",
                    .page = s.page,
                    .excerpt = a.dupe(u8, s.excerpt) catch "",
                };
            }
            doc.pdf_sections = secs;
        } else |_| {}
    }
}

const OnePending = struct {
    a: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    doc: TabDoc,
    max_chars: usize,
    include_links: bool,
    ctx: *anyopaque,
    done: OneDone,
    finished: bool = false,
    refs: usize = 2, // 1 for page_text.read, 1 for caller stack / timeout

    fn release(self: *OnePending) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.scratch.deinit();
            std.heap.c_allocator.destroy(self);
        }
    }

    fn onRead(raw_ctx: *anyopaque, r: ?page_text.Read) void {
        const self: *OnePending = @ptrCast(@alignCast(raw_ctx));
        defer self.release();
        if (self.finished) return;
        self.finished = true;
        applyRead(self.a, &self.doc, r, self.max_chars, self.include_links);
        self.done(self.ctx, self.doc);
    }

    fn onTimeout(raw_ctx: ?*anyopaque) callconv(.c) void {
        const self: *OnePending = @ptrCast(@alignCast(raw_ctx orelse return));
        defer self.release();
        if (self.finished) return;
        self.finished = true;
        self.doc.content_type = "timeout";
        self.done(self.ctx, self.doc);
    }
};

/// Reads a single non-private tab by ID onto `a`. Calls `done` exactly once.
pub fn readOne(
    kea: *Kea,
    tab_id: u64,
    max_chars: usize,
    include_links: bool,
    a: std.mem.Allocator,
    ctx: *anyopaque,
    done: OneDone,
) void {
    const loc = findTab(kea, tab_id) orelse return done(ctx, null);
    const doc = initDoc(a, loc);
    if (loc.tab.isBlank() or isTabAsleep(loc.tab)) {
        return done(ctx, doc);
    }

    const p = std.heap.c_allocator.create(OnePending) catch return done(ctx, doc);
    p.* = .{
        .a = a,
        .scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        .doc = doc,
        .max_chars = max_chars,
        .include_links = include_links,
        .ctx = ctx,
        .done = done,
    };
    page_text.read(loc.tab, p.scratch.allocator(), p, OnePending.onRead);
    if (!p.finished) {
        objc.dispatchAfter(read_timeout_ns, p, OnePending.onTimeout);
    } else {
        p.release();
    }
}

const BatchSlot = struct {
    batch: *Batch,
    index: usize,
};

const Batch = struct {
    a: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    docs: []TabDoc,
    settled: []bool,
    slots: []BatchSlot,
    remaining: usize,
    refs: usize,
    max_chars: usize,
    include_links: bool,
    ctx: *anyopaque,
    done: GatherDone,
    finished: bool = false,

    fn release(self: *Batch) void {
        self.refs -= 1;
        if (self.refs == 0) {
            std.heap.c_allocator.free(self.slots);
            std.heap.c_allocator.free(self.settled);
            self.scratch.deinit();
            std.heap.c_allocator.destroy(self);
        }
    }

    fn onRead(raw_slot: *anyopaque, r: ?page_text.Read) void {
        const slot: *BatchSlot = @ptrCast(@alignCast(raw_slot));
        const self = slot.batch;
        defer self.release();
        if (self.finished) return;
        if (!self.settled[slot.index]) {
            self.settled[slot.index] = true;
            applyRead(self.a, &self.docs[slot.index], r, self.max_chars, self.include_links);
            self.remaining -= 1;
            if (self.remaining == 0) {
                self.finished = true;
                self.done(self.ctx, self.docs);
            }
        }
    }

    fn onTimeout(raw_ctx: ?*anyopaque) callconv(.c) void {
        const self: *Batch = @ptrCast(@alignCast(raw_ctx orelse return));
        defer self.release();
        if (self.finished) return;
        self.finished = true;
        for (self.docs, self.settled) |*doc, is_settled| {
            if (!is_settled) doc.content_type = "timeout";
        }
        self.done(self.ctx, self.docs);
    }
};

/// Gathers non-private tabs matching `filter` in deterministic window/space/tab
/// order, fanning out `page_text.read` in parallel for awake non-blank tabs
/// under a shared 10-second timeout barrier. Calls `done` exactly once.
pub fn gather(
    kea: *Kea,
    filter: Filter,
    a: std.mem.Allocator,
    ctx: *anyopaque,
    done: GatherDone,
) void {
    var selected: std.ArrayList(Located) = .empty;
    defer selected.deinit(kea.gpa);

    for (kea.browsers.items, 0..) |b, wi| {
        if (b.ext.popup != null) continue;
        if (filter.space_id == null or filter.space_id.?.eql(b.space_id)) {
            const vis = b.visibleTabIDs();
            const sname = spaceName(kea, b.space_id);
            for (b.tabs.items) |t| {
                if (policy.isPrivateTab(t)) continue;
                if (filter.only_awake and isTabAsleep(t)) continue;
                if (filter.tab_ids) |ids| if (!containsId(ids, t.id)) continue;
                selected.append(kea.gpa, .{
                    .window = wi,
                    .space_id = b.space_id,
                    .space_name = sname,
                    .tab = t,
                    .active = t.id == b.active_id,
                    .visible = isVisible(vis, t.id),
                }) catch return done(ctx, &.{});
            }
        }
        for (kea.spaces.value) |sp| {
            if (sp.id.eql(b.space_id)) continue;
            if (filter.space_id) |want| if (!want.eql(sp.id)) continue;
            const row = b.parked.get(sp.id) orelse continue;
            for (row.tabs.items) |t| {
                if (policy.isPrivateTab(t)) continue;
                if (filter.only_awake and isTabAsleep(t)) continue;
                if (filter.tab_ids) |ids| if (!containsId(ids, t.id)) continue;
                selected.append(kea.gpa, .{
                    .window = wi,
                    .space_id = sp.id,
                    .space_name = sp.name,
                    .tab = t,
                    .active = false,
                    .visible = false,
                }) catch return done(ctx, &.{});
            }
        }
    }

    if (selected.items.len == 0) return done(ctx, &.{});

    const docs = a.alloc(TabDoc, selected.items.len) catch return done(ctx, &.{});
    var pending_count: usize = 0;
    for (selected.items, 0..) |loc, i| {
        docs[i] = initDoc(a, loc);
        if (!loc.tab.isBlank() and !isTabAsleep(loc.tab)) {
            pending_count += 1;
        }
    }

    if (pending_count == 0) return done(ctx, docs);

    const batch = std.heap.c_allocator.create(Batch) catch return done(ctx, docs);
    const settled = std.heap.c_allocator.alloc(bool, docs.len) catch {
        std.heap.c_allocator.destroy(batch);
        return done(ctx, docs);
    };
    const slots = std.heap.c_allocator.alloc(BatchSlot, pending_count) catch {
        std.heap.c_allocator.free(settled);
        std.heap.c_allocator.destroy(batch);
        return done(ctx, docs);
    };

    var slot_idx: usize = 0;
    for (selected.items, 0..) |loc, i| {
        const needs_read = !loc.tab.isBlank() and !isTabAsleep(loc.tab);
        settled[i] = !needs_read;
        if (needs_read) {
            slots[slot_idx] = .{ .batch = batch, .index = i };
            slot_idx += 1;
        }
    }

    batch.* = .{
        .a = a,
        .scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        .docs = docs,
        .settled = settled,
        .slots = slots,
        .remaining = pending_count,
        .refs = pending_count + 1, // 1 per pending tab + 1 for caller stack / timeout
        .max_chars = filter.max_chars,
        .include_links = filter.include_links,
        .ctx = ctx,
        .done = done,
    };

    for (slots) |*slot| {
        const t = selected.items[slot.index].tab;
        page_text.read(t, batch.scratch.allocator(), slot, Batch.onRead);
    }

    if (!batch.finished) {
        objc.dispatchAfter(read_timeout_ns, batch, Batch.onTimeout);
    } else {
        batch.release();
    }
}

const testing = std.testing;

test "gather and readOne exclude private tabs, sanitize URLs, and respect filters" {
    const Temp = @import("../tests/temp.zig").Temp;
    var tmp = try Temp.init(testing.allocator);
    defer tmp.deinit(testing.allocator);

    const k = try Kea.create(testing.allocator, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();
    const b = try k.newBrowser();

    const normal = b.open("https://user:pass@example.com/docs?token=secret&page=2#top", .{ .foreground = true });
    normal.setTitle("Docs");

    b.newTab();
    const blank = b.activeTab().?;

    const sleeping = b.makeAsleep("https://sleep.example.com/item?api_key=abc&id=5#h", "Sleeping", null, b.space_id);
    b.adopt(sleeping);

    b.newShyTab();
    const private_tab = b.activeTab().?;
    private_tab.go("https://private.example.com/?token=never");
    b.select(normal);

    // readOne on private tab -> null.
    const OneCapture = struct {
        called: usize = 0,
        doc: ?TabDoc = null,
        fn cb(ctx: *anyopaque, doc: ?TabDoc) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called += 1;
            self.doc = doc;
        }
    };
    const ManyCapture = struct {
        called: usize = 0,
        docs: []const TabDoc = &.{},
        fn cb(ctx: *anyopaque, docs: []const TabDoc) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called += 1;
            self.docs = docs;
        }
    };

    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cap: OneCapture = .{};
        readOne(k, private_tab.id, 1000, true, arena.allocator(), &cap, OneCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        try testing.expect(cap.doc == null);
    }
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cap: OneCapture = .{};
        readOne(k, normal.id, 1000, true, arena.allocator(), &cap, OneCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        const d = cap.doc.?;
        try testing.expectEqual(normal.id, d.id);
        try testing.expect(d.active);
        try testing.expectEqualStrings("https://example.com/docs?page=2", d.url);
        try testing.expectEqualStrings("Docs", d.title);
        try testing.expectEqualStrings("asleep", d.content_type);
        try testing.expect(d.asleep);
    }
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cap: OneCapture = .{};
        readOne(k, blank.id, 1000, true, arena.allocator(), &cap, OneCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        try testing.expectEqualStrings("blank", cap.doc.?.content_type);
        try testing.expect(!cap.doc.?.asleep);
    }
    {
        // gather all non-private tabs (excludes private_tab, sanitizes sleeping URL, never wakes).
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cap: ManyCapture = .{};
        gather(k, .{}, arena.allocator(), &cap, ManyCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        var saw_normal = false;
        var saw_blank = false;
        var saw_sleeping = false;
        for (cap.docs) |d| {
            try testing.expect(d.id != private_tab.id);
            try testing.expect(std.mem.indexOf(u8, d.url, "private.example.com") == null);
            try testing.expect(std.mem.indexOf(u8, d.url, "secret") == null);
            try testing.expect(std.mem.indexOf(u8, d.url, "api_key") == null);
            if (d.id == normal.id) saw_normal = true;
            if (d.id == blank.id) saw_blank = true;
            if (d.id == sleeping.id) {
                saw_sleeping = true;
                try testing.expectEqualStrings("https://sleep.example.com/item?id=5", d.url);
                try testing.expectEqualStrings("asleep", d.content_type);
                try testing.expect(d.asleep);
            }
        }
        try testing.expect(saw_normal and saw_blank and saw_sleeping);
        try testing.expect(sleeping.asleep());
    }
    {
        // only_awake skips every tab considered asleep (including headless web == null).
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var cap: ManyCapture = .{};
        gather(k, .{ .only_awake = true }, arena.allocator(), &cap, ManyCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        var saw_blank = false;
        for (cap.docs) |d| {
            try testing.expect(!d.asleep);
            try testing.expect(!std.mem.eql(u8, d.content_type, "asleep"));
            try testing.expect(d.id != sleeping.id);
            try testing.expect(d.id != normal.id);
            try testing.expect(d.id != private_tab.id);
            if (d.id == blank.id) saw_blank = true;
        }
        try testing.expect(saw_blank);
    }
    {
        // tab_ids filter returns only requested non-private IDs.
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const want = [_]u64{ sleeping.id, private_tab.id };
        var cap: ManyCapture = .{};
        gather(k, .{ .tab_ids = &want }, arena.allocator(), &cap, ManyCapture.cb);
        try testing.expectEqual(@as(usize, 1), cap.called);
        try testing.expectEqual(@as(usize, 1), cap.docs.len);
        try testing.expectEqual(sleeping.id, cap.docs[0].id);
    }
}
