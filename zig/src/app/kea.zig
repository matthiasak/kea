//! App-wide state: the options a run starts with, the stores every window
//! shares, and the open browsers (one per window).
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const platform = @import("../sys/platform.zig");
const browsers = @import("browsers.zig");
const Store = @import("../data/store.zig").Store;
const Prefs = @import("../data/prefs.zig").Prefs;
const History = @import("../data/history.zig").History;
const Bookmarks = @import("../data/bookmarks.zig").Bookmarks;
const SiteSearch = @import("../data/site_search.zig").SiteSearch;
const Pins = @import("../data/pins.zig").Pins;
const Browser = @import("../model/browser.zig").Browser;
const spaces = @import("../data/spaces.zig");
const Space = spaces.Space;
const Uuid = @import("../data/json.zig").Uuid;
const Favicons = @import("../web/favicons.zig").Favicons;
const Curtain = @import("../data/curtain.zig").Curtain;
const Shield = @import("../web/shield.zig").Shield;
const Loot = @import("../data/loot.zig").Loot;
const Fetches = @import("../web/downloads.zig").Fetches;
const ShoppingStore = @import("../shopping/store.zig").ShoppingStore;

/// The app's name wherever Swift's strings name Kea the app.
pub const app_name = "Kea";

pub const Options = struct {
    /// Application Support folder override (tests).
    root: ?[]const u8 = null,
    /// NSUserDefaults suite override (tests).
    suite: ?[]const u8 = null,
    /// Windows created off-screen at (-20000,-20000), never ordered front.
    hidden: bool = false,
    /// Tabs never build a WKWebView and browsers get no window (ui-test, perf, snapshots).
    headless: bool = false,
    /// WKURLSchemeHandler registered for "kea-test" on every configuration (e2e).
    scheme_handler: ?objc.Object = null,
    /// A test run weighed and timed: hidden pages slowed as the shipped app slows them.
    measuring: bool = false,
    /// Local coding-agent Unix socket path override (tests).
    agent_socket: ?[]const u8 = null,
};

pub const Kea = struct {
    gpa: std.mem.Allocator,
    ui_app: ?*nanoui.App,
    opts: Options,
    store: Store,
    prefs: Prefs,
    history: History,
    bookmarks: Bookmarks,
    site_search: SiteSearch,
    pins: Pins,
    /// Every space, the first first (`Browser.spaces`, one list for every window).
    spaces: std.json.Parsed([]Space),
    browsers: std.ArrayList(*Browser) = .empty,
    windows: browsers.Windows = .{},
    /// Tab ids, unique across windows: a tab moved to another keeps its own.
    next_tab_id: u64 = 1,
    /// Each space's own WebKit store, made once (`Spaces.stores`).
    stores: std.AutoArrayHashMapUnmanaged(Uuid, objc.Object) = .empty,
    /// Sites' icons, every window's (`Favicons.shared`).
    favicons: *Favicons = undefined,
    /// Two fingers between spaces, every window's (`SpaceSwipe.shared`).
    swipe: @import("../chrome/space_swipe.zig").SpaceSwipe = .{},
    /// Links from other apps, waiting for a window (`Links`, app/links.zig).
    links: @import("links.zig").State = .{},
    /// Things taken off pages, by site (`Shared.curtain`).
    curtain: Curtain = undefined,
    /// The ad blocker's rule list (`Shield.shared`).
    shield: Shield = undefined,
    /// What you have kept: `downloads.json` (`Shared.loot`).
    loot: Loot = undefined,
    /// Downloads while they happen, every window's (`Shared.fetches`).
    fetches: Fetches = undefined,
    shopping_store: ShoppingStore = undefined,
    /// The bookmarks' own window, one for the app (`PanelWindow.bookmarks`).
    marks_window: ?*@import("../chrome/popped.zig").PanelWindow = null,
    /// Your own keys for the menu commands (`ShortcutStore.shared`).
    shortcuts: @import("shortcuts.zig").Shortcuts = undefined,
    /// The app's key monitor (app/keys.zig), while installed.
    key_monitor: ?objc.Object = null,
    /// The menu bar's menus as last made (app/menus.zig).
    menus: @import("menus.zig").State = .{},
    /// Ubi Chat and the AI: providers, keys, the chats (`AI`, `Chats.shared`).
    ai: *@import("../ai/ai.zig").Ai = undefined,
    /// Your Macs in step, and Send to Device (`Sync.shared`, sync/sync.zig).
    sync: @import("../sync/sync.zig").Sync = undefined,
    /// Sites' passkey requests, carried out by Kea (`Passkeys.shared`).
    passkeys: @import("../passwords/passkeys.zig").Passkeys = undefined,
    /// Chrome extensions (`Extensions.shared`, ext/controller.zig): only on
    /// macOS 15.4 and later, never headless.
    ext: ?*@import("../ext/controller.zig").Extensions = null,
    /// Local coding-agent Unix socket server (macOS only).
    agent: ?*@import("../agent/server.zig").Server = null,
    /// Optional mutation gate override for tests.
    agent_gate: ?@import("../agent/policy.zig").Gate = null,
    /// Temporary CSV written by `passwords/apple.zig` `move`, removed at quit.
    moved_csv: ?[]u8 = null,
    launch_t0: f64 = 0,
    launch_ai_ms: f64 = 0,
    launch_history_ms: f64 = 0,
    launch_ext_ms: f64 = 0,
    launch_create_ms: f64 = 0,
    /// Set by headless tests (`ui.Tester.clipboard`): copies and pastes stay
    /// off the system pasteboard.
    test_clipboard: ?*std.ArrayList(u8) = null,

    pub fn create(gpa: std.mem.Allocator, ui_app: ?*nanoui.App, opts: Options) !*Kea {
        const t_start = nanoui.ui.clock.now();
        const self = try gpa.create(Kea);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .ui_app = ui_app,
            .opts = opts,
            .store = try Store.init(gpa, opts.root, opts.suite),
            .prefs = undefined,
            .history = undefined,
            .bookmarks = undefined,
            .site_search = undefined,
            .pins = undefined,
            .spaces = undefined,
        };
        self.shopping_store = ShoppingStore.init(gpa, &self.store);
        self.prefs = Prefs.init(gpa, &self.store, .{
            .testing = opts.root != null,
            .app = platform.nativeApp(ui_app),
        });
        self.passkeys = .init(self);
        self.passkeys.on_changed = .{ .ctx = self, .func = @import("../passwords/form_relay.zig").passkeysOffered };
        self.launch_t0 = t_start;
        const t_ai = nanoui.ui.clock.now();
        self.ai = try @import("../ai/ai.zig").Ai.create(gpa, &self.store, &self.prefs, opts.root != null);
        self.launch_ai_ms = (nanoui.ui.clock.now() - t_ai) * 1000.0;
        self.ai.open_settings = @import("../model/browser_chat.zig").openAISettings;
        const t_hist = nanoui.ui.clock.now();
        self.history.init(gpa, &self.store);
        self.launch_history_ms = (nanoui.ui.clock.now() - t_hist) * 1000.0;
        self.shortcuts = .init(gpa, &self.store);
        self.bookmarks = Bookmarks.init(gpa, &self.store);
        self.ai.on_bookmarks_ctx = self;
        self.ai.on_bookmarks_changed = bookmarksChanged;
        self.site_search = SiteSearch.init(gpa, &self.store);
        self.pins = Pins.init(gpa, &self.store);
        self.spaces = spaces.read(&self.store);
        if (self.prefs.starts_fresh) {
            var ids: std.ArrayList(Uuid) = .empty;
            defer ids.deinit(gpa);
            for (self.spaces.value) |s| ids.append(gpa, s.id) catch {};
            @import("../data/session.zig").startFresh(&self.store, ids.items);
            @import("../data/windows_file.zig").startFresh(&self.store);
        }
        // What a deleted space left behind, if WebKit wouldn't let it go then.
        @import("../model/spaces.zig").sweep(self);
        self.favicons = try Favicons.create(self);
        self.curtain = Curtain.init(gpa, &self.store);
        self.shield.init(gpa, &self.store, opts.root, self.prefs.shielded);
        // Compiled once, before the first page asks for it.
        if (!opts.headless) self.shield.compile();
        self.loot = Loot.init(gpa, &self.store);
        self.fetches = .{ .kea = self, .gpa = gpa };
        // Before any tab is built: every page view is handed its controller.
        // Failing that, the browser opens without extensions.
        const t_ext = nanoui.ui.clock.now();
        if (@import("../ext/ext.zig").available() and !opts.headless)
            self.ext = @import("../ext/controller.zig").Extensions.create(self) catch null;
        self.launch_ext_ms = (nanoui.ui.clock.now() - t_ext) * 1000.0;
        // Its popups and the recording pill are Kea's own windows.
        if (self.ext) |e| {
            @import("../ext/popup.zig").install(e);
            @import("../web/recording_pill.zig").install();
        }
        // Hidden runs get no Dock icon and never take focus.
        if (comptime !platform.is_ios) if (opts.hidden) if (ui_app) |a| {
            _ = objc.msg(objc.BOOL, a.nsapp, "setActivationPolicy:", .{@as(objc.NSInteger, 2)});
        };
        // After the stores it reads and changes.
        self.sync.init(self);
        self.sync.chats = &self.ai.chats;
        self.sync.shortcuts_changed = shortcutsChanged;
        // AppleScript reads this app's windows (app/scripting.zig).
        if (ui_app != null) @import("scripting.zig").install(self);
        self.syncAgentServer();
        self.launch_create_ms = (nanoui.ui.clock.now() - t_start) * 1000.0;
        return self;
    }

    pub fn destroy(self: *Kea) void {
        // Its queue waited out while every store it reaches is still here.
        self.sync.deinit();
        self.flush();
        // Nothing of this `Kea`'s is clicked or keyed into from here on.
        @import("keys.zig").uninstall(self);
        @import("menus.zig").uninstall(self);
        self.swipe.stop();
        @import("scripting.zig").uninstall(self);
        if (self.agent) |srv| {
            self.agent = null;
            srv.stop();
        }
        self.links.deinit(self.gpa);
        // The small windows' pages are tabs of no window's: they go first.
        @import("../web/little.zig").closeAll(self);
        // An extension's popup and the recording pill, while the controller is here.
        @import("../ext/popup.zig").closeFor(self);
        @import("../web/recording_pill.zig").closeFor(self);
        if (self.marks_window) |m| {
            self.marks_window = null;
            m.close();
        }
        browsers.closeAll(self);
        // After the tabs, which let their pages' requests go as they close.
        self.passkeys.deinit();
        // Every window detached from it as it closed (app/browsers.zig).
        if (self.ext) |e| {
            self.ext = null;
            e.destroy();
        }
        @import("../web/frame_rate.zig").teardown(self);
        @import("../web/notifications.zig").forgetKea(self);
        self.browsers.deinit(self.gpa);
        self.browsers = .empty;
        for (self.stores.values()) |s| objc.release(s);
        self.stores.deinit(self.gpa);
        self.favicons.deinit();
        self.shield.deinit();
        self.fetches.deinit();
        self.loot.deinit();
        self.curtain.deinit();
        self.spaces.deinit();
        self.pins.deinit();
        self.site_search.deinit();
        @import("../ai/organize_auto.zig").cancelFor(self.ai, &self.bookmarks);
        self.bookmarks.deinit();
        self.history.deinit();
        // After every browser's assistant went with its window.
        @import("../shopping/evaluator.zig").forgetAll();
        self.ai.destroy();
        self.shortcuts.deinit();
        self.shopping_store.deinit();
        self.prefs.deinit();
        self.store.deinit();
        self.gpa.destroy(self);
    }

    pub fn syncAgentServer(self: *Kea) void {
        if (comptime platform.is_ios) return;
        const want = !self.opts.headless and (self.opts.root == null or self.opts.agent_socket != null) and self.prefs.agent_api;
        if (want) {
            if (self.agent == null) self.agent = @import("../agent/server.zig").start(self, self.opts.agent_socket) catch null;
        } else if (self.agent) |srv| {
            self.agent = null;
            srv.stop();
        }
    }

    /// What quitting must not lose (`applicationWillTerminate`, Links.swift:52-60):
    /// every window written down, the last visit still waiting out History's
    /// moment, then every write on its way.
    pub fn flush(self: *Kea) void {
        browsers.flush(self);
        self.history.flush();
        if (self.moved_csv) |p| {
            self.moved_csv = null;
            self.store.disk.remove(p);
            self.gpa.free(p);
        }
        self.store.disk.drain();
    }

    /// Another Mac's shortcuts landed in defaults (`ShortcutStore.reload`):
    /// read again, and the menu bar wears them.
    fn shortcutsChanged(self: *Kea) void {
        self.shortcuts.reload();
        if (self.shortcuts.on_change) |f| f(&self.shortcuts);
    }

    /// The list of spaces changed (`Spaces.changed`, written by
    /// `data/spaces.write`): read again, and a window showing a space that
    /// went goes back to the first.
    pub fn spacesChanged(self: *Kea) void {
        self.spaces.deinit();
        self.spaces = spaces.read(&self.store);
        for (self.browsers.items) |b| {
            if (self.spaceIndex(b.space_id) == null) b.switchSpace(Uuid.first);
            b.redraw();
        }
    }

    pub fn spaceIndex(self: *const Kea, id: Uuid) ?usize {
        for (self.spaces.value, 0..) |s, i| if (s.id.eql(id)) return i;
        return null;
    }

    pub fn tabId(self: *Kea) u64 {
        defer self.next_tab_id += 1;
        return self.next_tab_id;
    }

    /// An icon arrived (`Favicons.arrived`): every window shows it on every
    /// tab of that site.
    pub fn iconsChanged(self: *Kea) void {
        for (self.browsers.items) |b| b.redraw();
    }

    /// A space's pins changed in one window; the others follow (`Pins.changed`).
    pub fn pinsChanged(self: *Kea, from: *Browser, space: Uuid) void {
        for (self.browsers.items) |b| if (b != from) b.pinsChanged(space);
    }

    /// `Spaces.store(for:)`: null for the default store — the first space's,
    /// and every space signed in with it — and always under tests, whose
    /// tabs keep nothing (`Tab.buildWeb`); otherwise the space's own.
    pub fn dataStore(self: *Kea, space: Uuid) ?objc.Object {
        if (self.opts.root != null or self.opts.headless or space.eql(Uuid.first)) return null;
        const at = self.spaceIndex(space) orelse return null;
        if (self.spaces.value[at].sharesSignIns == true) return null;
        if (self.stores.get(space)) |made| return made;
        const cls = objc.class("WKWebsiteDataStore");
        if (!objc.msg(objc.BOOL, cls, "respondsToSelector:", .{objc.sel("dataStoreForIdentifier:")})) return null;
        const pool = objc.Pool.push();
        defer pool.pop();
        const uuid = objc.msg(objc.Object, objc.alloc("NSUUID"), "initWithUUIDBytes:", .{&space.bytes});
        defer objc.release(uuid);
        const made = objc.retain(objc.msg(objc.Object, cls, "dataStoreForIdentifier:", .{uuid}));
        self.stores.put(self.gpa, space, made) catch {
            objc.release(made);
            return null;
        };
        return made;
    }

    /// The oldest window's browser, its tabs from the session files; in a
    /// window of its own unless headless (`app/browsers.zig`).
    pub fn newBrowser(self: *Kea) !*Browser {
        return browsers.open(self, null, null);
    }

    /// The pasteboard, or the test's own while one is set.
    pub fn writeClipboard(self: *Kea, text: []const u8) void {
        const tc = self.test_clipboard orelse return nanoui.clipboard.writeText(text);
        tc.clearRetainingCapacity();
        tc.appendSlice(self.gpa, text) catch {};
    }

    /// The pasteboard's text, on `gpa`; null when there is none.
    pub fn readClipboard(self: *Kea, gpa: std.mem.Allocator) ?[]u8 {
        const tc = self.test_clipboard orelse return nanoui.clipboard.readText(gpa) catch null;
        return if (tc.items.len == 0) null else gpa.dupe(u8, tc.items) catch null;
    }
};

fn bookmarksChanged(ctx: *anyopaque) void {
    @import("../chrome/side_panels.zig").redrawAll(@ptrCast(@alignCast(ctx)));
}
