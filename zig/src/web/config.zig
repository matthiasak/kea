//! `Web` (Tab.swift 15-144): Kea's content world, the user agent, the shared
//! process pool and every tab's configuration; `Muter` (152-165), `Autoplay`
//! (180-205) and `Store.followSignIns` (Store.swift 74-79).
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const Kea = @import("../app/kea.zig").Kea;
const Store = @import("../data/store.zig").Store;
const platform = @import("../sys/platform.zig");

var kea_world: ?objc.Object = null;
var page_world: ?objc.Object = null;
var client_world: ?objc.Object = null;

/// `Web.world`: where Kea's page scripts run, apart from the page's own.
pub fn world() objc.Object {
    if (kea_world) |w| return w;
    kea_world = objc.retain(objc.msg(objc.Object, objc.class("WKContentWorld"), "worldWithName:", .{objc.nsString("Kea")}));
    return kea_world.?;
}

pub fn pageWorld() objc.Object {
    if (page_world) |w| return w;
    page_world = objc.retain(objc.msg(objc.Object, objc.class("WKContentWorld"), "pageWorld", .{}));
    return page_world.?;
}

pub fn clientWorld() objc.Object {
    if (client_world) |w| return w;
    client_world = objc.retain(objc.msg(objc.Object, objc.class("WKContentWorld"), "defaultClientWorld", .{}));
    return client_world.?;
}
/// Every relay name Kea registers (`Web.release`).
pub const relay_names = [_][]const u8{ "keaScroll", "keaVeil", "keaForms", "keaImages", "keaStore", "keaPasskeys", "keaMiddle", "keaIcon", "keaReader", "keaShopping" };
/// `HoveredLink.name`, in Kea's world only.
pub const link_relay = "link";

/// `Web.release`: every handler of Kea's off a controller, in both worlds
/// — registering a name twice is a hard crash.
pub fn release(ucc: objc.Object) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    for (relay_names) |name| {
        objc.msg(void, ucc, "removeScriptMessageHandlerForName:contentWorld:", .{ objc.nsString(name), world() });
        objc.msg(void, ucc, "removeScriptMessageHandlerForName:contentWorld:", .{ objc.nsString(name), pageWorld() });
    }
    objc.msg(void, ucc, "removeScriptMessageHandlerForName:contentWorld:", .{ objc.nsString(link_relay), world() });
}

var agent_buf: [96]u8 = undefined;
var agent: ?[]const u8 = null;

/// `Web.userAgentName`: the Safari this Mac has.
pub fn userAgentName() []const u8 {
    if (agent) |a| return a;
    const version = safariVersion();
    if (comptime platform.is_ios) {
        const pool = objc.Pool.push();
        defer pool.pop();
        const dev = objc.msg(objc.Object, objc.class("UIDevice"), "currentDevice", .{});
        const is_pad = objc.msg(objc.NSInteger, dev, "userInterfaceIdiom", .{}) == 1;
        agent = if (is_pad)
            std.fmt.bufPrint(&agent_buf, "Version/{s} Safari/605.1.15", .{version}) catch "Version/18.4 Safari/605.1.15"
        else
            std.fmt.bufPrint(&agent_buf, "Version/{s} Mobile/15E148 Safari/604.1", .{version}) catch "Version/18.4 Mobile/15E148 Safari/604.1";
        return agent.?;
    }
    agent = std.fmt.bufPrint(&agent_buf, "Version/{s} Safari/605.1.15", .{version}) catch "Version/26.0 Safari/605.1.15";
    return agent.?;
}

var version_buf: [32]u8 = undefined;

fn safariVersion() []const u8 {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (comptime platform.is_ios) {
        const os = objc.msg(OsVersion, objc.msg(objc.Object, objc.class("NSProcessInfo"), "processInfo", .{}), "operatingSystemVersion", .{});
        return std.fmt.bufPrint(&version_buf, "{d}.{d}", .{ os.major, os.minor }) catch "18.4";
    }
    for ([_][]const u8{ "/System/Cryptexes/App/System/Applications/Safari.app", "/Applications/Safari.app" }) |path| {
        const bundle = objc.msg(?objc.Object, objc.class("NSBundle"), "bundleWithPath:", .{objc.nsString(path)}) orelse continue;
        const info = objc.msg(?objc.Object, bundle, "infoDictionary", .{}) orelse continue;
        const v = objc.fromNSString(objc.msg(?objc.Object, info, "objectForKey:", .{objc.nsString("CFBundleShortVersionString")}));
        if (v.len == 0 or v.len > version_buf.len) continue;
        @memcpy(version_buf[0..v.len], v);
        return version_buf[0..v.len];
    }
    // From macOS 26 Safari shares its number; before, it was 3 ahead.
    const os = objc.msg(OsVersion, objc.msg(objc.Object, objc.class("NSProcessInfo"), "processInfo", .{}), "operatingSystemVersion", .{}).major;
    return std.fmt.bufPrint(&version_buf, "{d}.0", .{if (os >= 26) os else os + 3}) catch "26.0";
}

const OsVersion = extern struct { major: objc.NSInteger, minor: objc.NSInteger, patch: objc.NSInteger };

var shared_pool: ?objc.Object = null;
extern "c" fn objc_getClass(name: [*:0]const u8) ?objc.Class;

/// `Web.pool`: one process pool for every tab, so the next process is warm.
pub fn processPool() objc.Object {
    if (shared_pool) |p| return p;
    const pool = objc.Pool.push();
    defer pool.pop();
    if (comptime !platform.is_ios) {
        if (objc_getClass("_WKProcessPoolConfiguration")) |cfg_cls| {
            const cfg = objc.msg(objc.Object, cfg_cls, "new", .{});
            defer objc.release(cfg);
            if (objc.msg(objc.BOOL, cfg, "respondsToSelector:", .{objc.sel("setPrewarmsProcessesAutomatically:")}))
                objc.msg(void, cfg, "setPrewarmsProcessesAutomatically:", .{objc.YES});
            if (objc.msg(objc.BOOL, cfg, "respondsToSelector:", .{objc.sel("setUsesWebProcessCache:")}))
                objc.msg(void, cfg, "setUsesWebProcessCache:", .{objc.NO});
            const raw = objc.alloc("WKProcessPool");
            if (objc.msg(objc.BOOL, raw, "respondsToSelector:", .{objc.sel("_initWithConfiguration:")})) {
                shared_pool = objc.msg(objc.Object, raw, "_initWithConfiguration:", .{cfg});
                return shared_pool.?;
            }
            objc.release(raw);
        }
    }
    shared_pool = objc.new("WKProcessPool");
    return shared_pool.?;
}
/// `Web.playback`: sound waits for a click; video too with
/// Settings › Videos wait for a click (`media.click`).
pub fn playback(store: *const Store) objc.NSUInteger {
    // WKAudiovisualMediaTypeAudio = 1, All = ~0.
    return if (store.bool("media.click") orelse false) std.math.maxInt(objc.NSUInteger) else 1;
}

/// `Web.configuration(shy:space:store:)`, retained (+1). `data_store`: the
/// space's own store, null for the default. Private tabs, and every tab
/// under tests (`opts.root`), get a store that keeps nothing.
pub fn configuration(kea: *Kea, shy: bool, data_store: ?objc.Object) objc.Object {
    const pool = objc.Pool.push();
    defer pool.pop();
    const config = objc.new("WKWebViewConfiguration");
    const cls = objc.class("WKWebsiteDataStore");
    const store = if (shy or kea.opts.root != null)
        objc.msg(objc.Object, cls, "nonPersistentDataStore", .{})
    else
        data_store orelse objc.msg(objc.Object, cls, "defaultDataStore", .{});
    if (!shy and kea.opts.root == null) followSignIns(store, kea.prefs.keeps_sign_ins);
    objc.msg(void, config, "setWebsiteDataStore:", .{store});
    // Its sites' notifications (Notifications.swift); a private tab's none.
    if (!shy) @import("notifications.zig").attach(kea, store);
    objc.msg(void, config, "setProcessPool:", .{processPool()});
    if (kea.opts.scheme_handler) |h| objc.msg(void, config, "setURLSchemeHandler:forURLScheme:", .{ h, objc.nsString("kea-test") });
    objc.msg(void, config, "setApplicationNameForUserAgent:", .{objc.nsString(userAgentName())});
    objc.msg(void, config, "setAllowsAirPlayForMediaPlayback:", .{objc.YES});
    if (comptime platform.is_ios) {
        objc.msg(void, config, "setAllowsInlineMediaPlayback:", .{objc.YES});
        objc.msg(void, config, "setAllowsPictureInPictureMediaPlayback:", .{objc.YES});
    } else {
        if (objc.msg(objc.BOOL, config, "respondsToSelector:", .{objc.sel("_setProcessDisplayName:")}))
            objc.msg(void, config, "_setProcessDisplayName:", .{objc.nsString("Kea Web Content")});
    }
    const prefs = objc.msg(objc.Object, config, "preferences", .{});
    objc.msg(void, prefs, "setElementFullscreenEnabled:", .{objc.YES});
    // Every `window.open` reaches `createWebView`, which blocks the unprompted
    // ones into the tab's pop-up badge (or lets an allowed site's through).
    objc.msg(void, prefs, "setJavaScriptCanOpenWindowsAutomatically:", .{objc.YES});
    if (comptime !platform.is_ios) {
        if (objc.msg(objc.BOOL, prefs, "respondsToSelector:", .{objc.sel("_setDNSPrefetchingEnabled:")}))
            objc.msg(void, prefs, "_setDNSPrefetchingEnabled:", .{objc.YES});
    }
    objc.msg(void, config, "setMediaTypesRequiringUserActionForPlayback:", .{playback(&kea.store)});
    // A test run's hidden pages keep running (WKInactiveSchedulingPolicyNone).
    if (kea.opts.root != null and !kea.opts.measuring and objc.msg(objc.BOOL, prefs, "respondsToSelector:", .{objc.sel("setInactiveSchedulingPolicy:")}))
        objc.msg(void, prefs, "setInactiveSchedulingPolicy:", .{@as(objc.NSInteger, 2)});
    // A test run's pretend camera and microphone (see ext/capture_watch.zig).
    if (kea.ext != null) @import("../ext/capture.zig").mockDevices(kea, prefs);
    // Chrome extensions see every page but a private one, unless Settings ›
    // Extensions says they may; the controller can't be added later.
    @import("../ext/controller.zig").attachTo(kea, config, shy);
    inspector(prefs, true);
    return config;
}

/// `Store.followSignIns`: tracking prevention off only once Settings says
/// to keep sign-ins; until then its flag is not touched.
fn followSignIns(store: objc.Object, keeps: bool) void {
    if (!keeps) return;
    setTrackingPrevention(store, false);
}

fn setTrackingPrevention(store: objc.Object, on: bool) void {
    if (comptime platform.is_ios) return;
    if (!objc.msg(objc.BOOL, store, "respondsToSelector:", .{objc.sel("_setResourceLoadStatisticsEnabled:")})) return;
    objc.msg(void, store, "_setResourceLoadStatisticsEnabled:", .{on});
}

pub fn followSignInsAll(kea: *Kea, keeps: bool) void {
    if (kea.opts.root != null) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const cls = objc.class("WKWebsiteDataStore");
    setTrackingPrevention(objc.msg(objc.Object, cls, "defaultDataStore", .{}), !keeps);
    for (kea.stores.values()) |s| setTrackingPrevention(s, !keeps);
}
/// `Web.inspector`: WebKit's developer extras, asked for first.
pub fn inspector(prefs: objc.Object, on: bool) void {
    if (comptime platform.is_ios) return;
    if (!objc.msg(objc.BOOL, prefs, "respondsToSelector:", .{objc.sel("_setDeveloperExtrasEnabled:")})) return;
    objc.msg(void, prefs, "_setDeveloperExtrasEnabled:", .{on});
}

/// `Muter.set`: the low bit of `_mediaMutedState`, the page's own sound.
pub fn setMuted(muted: bool, web: objc.Object) void {
    if (comptime platform.is_ios) return;
    if (!objc.msg(objc.BOOL, web, "respondsToSelector:", .{objc.sel("_mediaMutedState")})) return;
    if (!objc.msg(objc.BOOL, web, "respondsToSelector:", .{objc.sel("_setPageMuted:")})) return;
    const state = objc.msg(objc.NSUInteger, web, "_mediaMutedState", .{});
    objc.msg(void, web, "_setPageMuted:", .{if (muted) state | 1 else state & ~@as(objc.NSUInteger, 1)});
}

/// Stops all media, capture, loading, delegates, and closes the WebPageProxy immediately.
pub fn teardownWebView(wv: objc.Object) void {
    setMuted(true, wv);
    if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("pauseAllMediaPlaybackWithCompletionHandler:")}))
        objc.msg(void, wv, "pauseAllMediaPlaybackWithCompletionHandler:", .{@as(?*anyopaque, null)});
    if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("setAllMediaPlaybackSuspended:completionHandler:")}))
        objc.msg(void, wv, "setAllMediaPlaybackSuspended:completionHandler:", .{ objc.YES, @as(?*anyopaque, null) });
    if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("closeAllMediaPresentationsWithCompletionHandler:")}))
        objc.msg(void, wv, "closeAllMediaPresentationsWithCompletionHandler:", .{@as(?*anyopaque, null)});
    if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("setCameraCaptureState:completionHandler:")}))
        objc.msg(void, wv, "setCameraCaptureState:completionHandler:", .{ @as(objc.NSInteger, 0), @as(?*anyopaque, null) });
    if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("setMicrophoneCaptureState:completionHandler:")}))
        objc.msg(void, wv, "setMicrophoneCaptureState:completionHandler:", .{ @as(objc.NSInteger, 0), @as(?*anyopaque, null) });
    objc.msg(void, wv, "stopLoading", .{});
    objc.msg(void, wv, "setNavigationDelegate:", .{@as(?objc.Object, null)});
    objc.msg(void, wv, "setUIDelegate:", .{@as(?objc.Object, null)});
    if (objc.msg(?objc.Object, wv, "layer", .{})) |layer| objc.msg(void, layer, "removeAllAnimations", .{});
    objc.msg(void, wv, "removeFromSuperview", .{});
    if (comptime !platform.is_ios) {
        if (objc.msg(objc.BOOL, wv, "respondsToSelector:", .{objc.sel("_close")}))
            objc.msg(void, wv, "_close", .{});
    }
}

// MARK: Autoplay

fn autoplayKey(buf: []u8, host: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "autoplay.{s}", .{host}) catch null;
}

pub fn autoplayAllowed(store: *const Store, host: []const u8) bool {
    var buf: [300]u8 = undefined;
    return store.bool(autoplayKey(&buf, host) orelse return false) orelse false;
}

/// Off keeps nothing, as a site at the usual zoom keeps nothing.
pub fn setAutoplay(store: *const Store, on: bool, host: []const u8) void {
    var buf: [300]u8 = undefined;
    const key = autoplayKey(&buf, host) orelse return;
    if (on) store.setBool(key, true) else store.remove(key);
}

/// `Autoplay.apply`: a page about to load at `host` allowed to play.
pub fn applyAutoplay(store: *const Store, preferences: objc.Object, host: []const u8, shy: bool) void {
    if (comptime platform.is_ios) return;
    if (shy or host.len == 0 or !autoplayAllowed(store, host) or (store.bool("media.click") orelse false)) return;
    if (!objc.msg(objc.BOOL, preferences, "respondsToSelector:", .{objc.sel("_setAutoplayPolicy:")})) return;
    objc.msg(void, preferences, "_setAutoplayPolicy:", .{@as(objc.NSInteger, 1)});
}
