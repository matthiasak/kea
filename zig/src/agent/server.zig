//! Local AF_UNIX NDJSON server for Kea's coding-agent API (macOS only; no-op stub on iOS).
//! Runs on `objc.mainQueue()` via libdispatch read sources with `0o700` dir, `0o600` socket,
//! symlink & live-server clobber protection, and `getpeereid()` same-UID enforcement.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const platform = @import("../sys/platform.zig");
const dispatch = @import("../sys/dispatch.zig");
const Kea = @import("../app/kea.zig").Kea;
const handler = @import("handler.zig");

const max_req_bytes: usize = 64 * 1024;
const max_sock_path: usize = 104;
const write_timeout_ns: u64 = 10 * std.time.ns_per_s;

pub const Server = if (platform.is_ios) IosServer else MacServer;

const IosServer = struct {
    pub fn stop(_: *IosServer) void {}
    pub fn socketPath(_: *const IosServer) []const u8 { return ""; }
};

pub fn defaultPath(a: std.mem.Allocator, store_folder: []const u8, root_override: ?[]const u8) ![]u8 {
    if (comptime platform.is_ios) return error.Unsupported;
    if (root_override != null) return std.fmt.allocPrint(a, "{s}/run/agent.sock", .{store_folder});
    const home = platform.homeDir();
    if (home.len == 0) return error.NoHomeDir;
    return std.fmt.allocPrint(a, "{s}/Library/Application Support/Kea/run/agent.sock", .{home});
}

pub fn start(kea: *Kea, socket_override: ?[]const u8) !*Server {
    if (comptime platform.is_ios) return error.Unsupported;
    return MacServer.startImpl(kea, socket_override);
}

pub fn stop(self: *Server) void { self.stop(); }
pub fn socketPath(self: *const Server) []const u8 { return self.socketPath(); }

const Mac = struct {
    extern "c" fn lstat(path: [*:0]const u8, buf: *std.c.Stat) c_int;
    extern "c" fn getpeereid(fildes: std.c.fd_t, euid: *std.c.uid_t, egid: *std.c.gid_t) c_int;
    extern "c" const _dispatch_source_type_write: anyopaque;
    const SOL_LOCAL: i32 = 0;
    const LOCAL_PEERPID: u32 = 0x002;
};

const ListenBox = struct {
    fd: std.c.fd_t,
    owner: ?*MacServer,
};

const Conn = struct {
    fd: std.c.fd_t,
    peer_pid: i32,
    server: ?*MacServer,
    source: ?*anyopaque = null,
    buf: std.ArrayList(u8) = .empty,
    source_live: bool = true,
    in_handler: bool = false,
    dispatched: bool = false,
    out_buf: ?[]u8 = null,
    out_sent: usize = 0,
    write_source: ?*anyopaque = null,
    write_active: bool = false,
    write_timed_out: bool = false,
    watchdog_pending: bool = false,

    fn cancelSource(self: *Conn) void {
        if (self.source) |s| {
            self.source = null;
            dispatch.dispatch_source_cancel(s);
            dispatch.dispatch_release(s);
        }
    }

    fn cancelWriteSource(self: *Conn) void {
        if (self.write_source) |ws| {
            self.write_source = null;
            dispatch.dispatch_source_cancel(ws);
            dispatch.dispatch_release(ws);
        }
    }

    fn detachServer(self: *Conn) void {
        if (self.server) |srv| {
            self.server = null;
            if (std.mem.indexOfScalar(*Conn, srv.conns.items, self)) |idx| _ = srv.conns.swapRemove(idx);
        }
    }

    fn maybeFinish(self: *Conn) void {
        if (self.source_live or self.write_active or self.in_handler) return;
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
        if (self.out_buf) |b| {
            std.heap.c_allocator.free(b);
            self.out_buf = null;
        }
        self.buf.deinit(std.heap.c_allocator);
        self.buf = .empty;
        if (!self.watchdog_pending) std.heap.c_allocator.destroy(self);
    }
};

const MacServer = struct {
    gpa: std.mem.Allocator,
    kea: *Kea,
    path: [:0]u8,
    source: *anyopaque,
    listen_box: *ListenBox,
    conns: std.ArrayList(*Conn) = .empty,
    stopping: bool = false,

    pub fn socketPath(self: *const MacServer) []const u8 { return self.path; }

    fn startImpl(kea: *Kea, socket_override: ?[]const u8) !*MacServer {
        const gpa = kea.gpa;
        const raw_path = if (socket_override) |o| try gpa.dupe(u8, o) else try defaultPath(gpa, kea.store.folder, kea.opts.root);
        defer gpa.free(raw_path);

        if (raw_path.len == 0 or raw_path.len >= max_sock_path) return error.SocketPathTooLong;
        const dir = std.fs.path.dirname(raw_path) orelse return error.UnsafeSocketDir;
        try prepareSocketDir(gpa, dir);

        const path_z = try gpa.dupeSentinel(u8, raw_path, 0);
        errdefer gpa.free(path_z);

        const un = try makeUnixAddr(raw_path);
        try checkExistingSocket(path_z, &un.addr, un.len);

        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        try setCloexecNonblockNoSigpipe(fd);

        if (std.c.bind(fd, @ptrCast(&un.addr), un.len) != 0) return error.BindFailed;
        errdefer unlinkIfSocket(path_z);
        if (std.c.chmod(path_z, 0o600) != 0) return error.ChmodFailed;
        if (std.c.listen(fd, 16) != 0) return error.ListenFailed;

        const self = try gpa.create(MacServer);
        errdefer gpa.destroy(self);
        const box = try std.heap.c_allocator.create(ListenBox);
        errdefer std.heap.c_allocator.destroy(box);
        box.* = .{ .fd = fd, .owner = self };

        const src = dispatch.dispatch_source_create(&dispatch._dispatch_source_type_read, @intCast(fd), 0, objc.mainQueue()) orelse
            return error.DispatchSourceFailed;
        self.* = .{ .gpa = gpa, .kea = kea, .path = path_z, .source = src, .listen_box = box };
        dispatch.dispatch_set_context(src, box);
        dispatch.dispatch_source_set_event_handler_f(src, onAccept);
        dispatch.dispatch_source_set_cancel_handler_f(src, onListenCancel);
        dispatch.dispatch_resume(src);
        return self;
    }

    pub fn stop(self: *MacServer) void {
        self.stopping = true;
        while (self.conns.items.len > 0) {
            const c = self.conns.pop().?;
            c.server = null;
            c.cancelSource();
            c.cancelWriteSource();
        }
        self.listen_box.owner = null;
        dispatch.dispatch_source_cancel(self.source);
        dispatch.dispatch_release(self.source);
        unlinkIfSocket(self.path);
        self.conns.deinit(self.gpa);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }
};

fn onListenCancel(ctx: ?*anyopaque) callconv(.c) void {
    const box: *ListenBox = @ptrCast(@alignCast(ctx orelse return));
    _ = std.c.close(box.fd);
    std.heap.c_allocator.destroy(box);
}

fn onAccept(ctx: ?*anyopaque) callconv(.c) void {
    const box: *ListenBox = @ptrCast(@alignCast(ctx orelse return));
    const srv = box.owner orelse return;
    if (srv.stopping) return;

    while (true) {
        const cfd = std.c.accept(box.fd, null, null);
        if (cfd < 0) {
            const e = std.c.errno(cfd);
            if (e == .INTR) continue;
            return;
        }
        acceptClient(srv, cfd);
    }
}

fn acceptClient(srv: *MacServer, cfd: std.c.fd_t) void {
    setCloexecNonblockNoSigpipe(cfd) catch { _ = std.c.close(cfd); return; };
    var euid: std.c.uid_t = 0;
    var egid: std.c.gid_t = 0;
    if (Mac.getpeereid(cfd, &euid, &egid) != 0 or euid != std.c.geteuid()) { _ = std.c.close(cfd); return; }
    var peer_pid: i32 = 0;
    var pid_len: std.c.socklen_t = @sizeOf(i32);
    if (std.c.getsockopt(cfd, Mac.SOL_LOCAL, Mac.LOCAL_PEERPID, &peer_pid, &pid_len) != 0) peer_pid = 0;
    srv.conns.ensureUnusedCapacity(srv.gpa, 1) catch { _ = std.c.close(cfd); return; };
    const conn = std.heap.c_allocator.create(Conn) catch { _ = std.c.close(cfd); return; };
    conn.* = .{ .fd = cfd, .peer_pid = peer_pid, .server = srv };
    const src = dispatch.dispatch_source_create(&dispatch._dispatch_source_type_read, @intCast(cfd), 0, objc.mainQueue()) orelse {
        _ = std.c.close(cfd);
        std.heap.c_allocator.destroy(conn);
        return;
    };
    conn.source = src;
    dispatch.dispatch_set_context(src, conn);
    dispatch.dispatch_source_set_event_handler_f(src, onConnRead);
    dispatch.dispatch_source_set_cancel_handler_f(src, onConnCancel);
    srv.conns.appendAssumeCapacity(conn);
    dispatch.dispatch_resume(src);
}

fn onConnCancel(ctx: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(ctx orelse return));
    conn.source_live = false;
    conn.maybeFinish();
}

fn onConnRead(ctx: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(ctx orelse return));
    const srv = conn.server orelse return conn.cancelSource();
    if (conn.dispatched or srv.stopping) return conn.cancelSource();

    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = std.c.read(conn.fd, &chunk, chunk.len);
        if (n < 0) {
            const e = std.c.errno(n);
            if (e == .INTR) continue;
            if (e == .AGAIN) return;
            conn.detachServer();
            return conn.cancelSource();
        }
        if (n == 0) {
            if (conn.buf.items.len > 0) return dispatchLine(srv, conn, conn.buf.items);
            conn.detachServer();
            return conn.cancelSource();
        }
        const got = chunk[0..@intCast(n)];
        if (conn.buf.items.len + got.len > max_req_bytes) {
            conn.dispatched = true;
            conn.cancelSource();
            return beginWrite(conn, "{\"ok\":false,\"error\":\"request_too_large\",\"gated\":false}");
        }
        conn.buf.appendSlice(std.heap.c_allocator, got) catch { conn.detachServer(); return conn.cancelSource(); };
        if (std.mem.indexOfScalar(u8, conn.buf.items, '\n')) |nl| {
            return dispatchLine(srv, conn, conn.buf.items[0..nl]);
        }
    }
}

fn dispatchLine(srv: *MacServer, conn: *Conn, line: []const u8) void {
    conn.dispatched = true;
    conn.in_handler = true;
    conn.cancelSource();
    handler.handle(srv.kea, conn.peer_pid, line, conn, onResponse);
}

fn onResponse(raw_ctx: *anyopaque, json_line: []const u8) void {
    const conn: *Conn = @ptrCast(@alignCast(raw_ctx));
    if (conn.server != null and !conn.server.?.stopping) {
        beginWrite(conn, json_line);
    } else {
        conn.detachServer();
    }
    conn.in_handler = false;
    conn.maybeFinish();
}

const WriteStep = enum { done, again, failed };

fn writeNonBlocking(fd: std.c.fd_t, data: []const u8, sent: *usize) WriteStep {
    while (sent.* < data.len) {
        const n = std.c.write(fd, data.ptr + sent.*, data.len - sent.*);
        if (n > 0) {
            sent.* += @intCast(n);
            continue;
        }
        if (n == 0) return .failed;
        const e = std.c.errno(n);
        if (e == .INTR) continue;
        if (e == .AGAIN) return .again;
        return .failed;
    }
    return .done;
}

fn beginWrite(conn: *Conn, json_line: []const u8) void {
    const out = std.heap.c_allocator.alloc(u8, json_line.len + 1) catch { conn.detachServer(); return; };
    @memcpy(out[0..json_line.len], json_line);
    out[json_line.len] = '\n';
    var sent: usize = 0;
    switch (writeNonBlocking(conn.fd, out, &sent)) {
        .done => {
            std.heap.c_allocator.free(out);
            _ = std.c.shutdown(conn.fd, std.c.SHUT.WR);
            conn.detachServer();
        },
        .failed => {
            std.heap.c_allocator.free(out);
            conn.detachServer();
        },
        .again => {
            const wsrc = dispatch.dispatch_source_create(&Mac._dispatch_source_type_write, @intCast(conn.fd), 0, objc.mainQueue()) orelse {
                std.heap.c_allocator.free(out);
                conn.detachServer();
                return;
            };
            conn.out_buf = out;
            conn.out_sent = sent;
            conn.write_source = wsrc;
            conn.write_active = true;
            conn.watchdog_pending = true;
            dispatch.dispatch_set_context(wsrc, conn);
            dispatch.dispatch_source_set_event_handler_f(wsrc, onConnWrite);
            dispatch.dispatch_source_set_cancel_handler_f(wsrc, onConnWriteCancel);
            dispatch.dispatch_resume(wsrc);
            objc.dispatchAfter(write_timeout_ns, conn, onConnWriteTimeout);
        },
    }
}

fn onConnWrite(ctx: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(ctx orelse return));
    if (conn.server == null or conn.server.?.stopping or conn.write_timed_out) {
        conn.detachServer();
        return conn.cancelWriteSource();
    }
    const out = conn.out_buf orelse { conn.detachServer(); return conn.cancelWriteSource(); };
    switch (writeNonBlocking(conn.fd, out, &conn.out_sent)) {
        .again => return,
        .done => {
            std.heap.c_allocator.free(out);
            conn.out_buf = null;
            _ = std.c.shutdown(conn.fd, std.c.SHUT.WR);
            conn.detachServer();
            conn.cancelWriteSource();
        },
        .failed => {
            std.heap.c_allocator.free(out);
            conn.out_buf = null;
            conn.detachServer();
            conn.cancelWriteSource();
        },
    }
}

fn onConnWriteCancel(ctx: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(ctx orelse return));
    conn.write_active = false;
    conn.maybeFinish();
}

fn onConnWriteTimeout(ctx: ?*anyopaque) callconv(.c) void {
    const conn: *Conn = @ptrCast(@alignCast(ctx orelse return));
    conn.watchdog_pending = false;
    if (conn.write_active) {
        conn.write_timed_out = true;
        conn.detachServer();
        conn.cancelWriteSource();
    }
    conn.maybeFinish();
}

fn prepareSocketDir(a: std.mem.Allocator, dir: []const u8) !void {
    if (dir.len == 0) return error.UnsafeSocketDir;
    var i: usize = 1;
    while (i < dir.len) : (i += 1) {
        if (dir[i] != '/') continue;
        const part_z = try a.dupeSentinel(u8, dir[0..i], 0);
        defer a.free(part_z);
        _ = std.c.mkdir(part_z, 0o700);
    }
    const dir_z = try a.dupeSentinel(u8, dir, 0);
    defer a.free(dir_z);
    if (std.c.mkdir(dir_z, 0o700) != 0) {
        const e = std.c.errno(@as(c_int, -1));
        if (e != .EXIST) return error.MkdirFailed;
    }
    var st: std.c.Stat = undefined;
    if (Mac.lstat(dir_z, &st) != 0) return error.UnsafeSocketDir;
    if ((st.mode & std.c.S.IFMT) != std.c.S.IFDIR or st.uid != std.c.geteuid()) return error.UnsafeSocketDir;
    if (std.c.chmod(dir_z, 0o700) != 0) return error.ChmodFailed;
}

fn makeUnixAddr(path: []const u8) !struct { addr: std.c.sockaddr.un, len: std.c.socklen_t } {
    if (path.len == 0 or path.len >= max_sock_path) return error.SocketPathTooLong;
    var addr: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    const slen: usize = @offsetOf(std.c.sockaddr.un, "path") + path.len + 1;
    addr.len = @intCast(slen);
    return .{ .addr = addr, .len = @intCast(slen) };
}

fn checkExistingSocket(path_z: [:0]const u8, addr: *const std.c.sockaddr.un, addr_len: std.c.socklen_t) !void {
    var st: std.c.Stat = undefined;
    if (Mac.lstat(path_z, &st) != 0) return;
    if ((st.mode & std.c.S.IFMT) != std.c.S.IFSOCK) return error.UnsafeSocketPath;

    const pfd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (pfd < 0) return error.SocketFailed;
    defer _ = std.c.close(pfd);
    try setCloexecNonblockNoSigpipe(pfd);

    const rc = std.c.connect(pfd, @ptrCast(addr), addr_len);
    if (rc == 0) return error.AlreadyRunning;
    return switch (std.c.errno(rc)) {
        .ISCONN, .AGAIN, .INPROGRESS => error.AlreadyRunning,
        .CONNREFUSED => if (std.c.unlink(path_z) != 0) error.UnlinkFailed else {},
        else => error.AlreadyRunning,
    };
}

fn unlinkIfSocket(path_z: [:0]const u8) void {
    var st: std.c.Stat = undefined;
    if (Mac.lstat(path_z, &st) == 0 and (st.mode & std.c.S.IFMT) == std.c.S.IFSOCK) {
        _ = std.c.unlink(path_z);
    }
}

fn setCloexecNonblockNoSigpipe(fd: std.c.fd_t) !void {
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return error.FcntlFailed;
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.FcntlFailed;
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.FcntlFailed;
    var one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
}

const TestLoop = struct {
    extern "c" const kCFRunLoopDefaultMode: *const anyopaque;
    extern "c" fn CFRunLoopRunInMode(mode: *const anyopaque, seconds: f64, return_after_source_handled: u8) i32;

    fn pump(ticks: usize) void {
        for (0..ticks) |_| _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, 1);
    }

    fn roundTrip(a: std.mem.Allocator, sock_path: []const u8, req: []const u8) ![]u8 {
        const un = try makeUnixAddr(sock_path);
        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        defer _ = std.c.close(fd);
        try setCloexecNonblockNoSigpipe(fd);

        const rc = std.c.connect(fd, @ptrCast(&un.addr), un.len);
        if (rc < 0) {
            const e = std.c.errno(rc);
            if (e != .INPROGRESS and e != .AGAIN) return error.ConnectFailed;
        }
        const wire = try std.fmt.allocPrint(a, "{s}\n", .{req});
        defer a.free(wire);
        var sent: usize = 0;
        var wt: usize = 0;
        while (sent < wire.len and wt < 200) : (wt += 1) {
            switch (writeNonBlocking(fd, wire, &sent)) {
                .done => break,
                .again => _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, 1),
                .failed => return error.WriteFailed,
            }
        }
        if (sent != wire.len) return error.WriteFailed;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var buf: [16384]u8 = undefined;
        var tries: usize = 0;
        while (tries < 2000) : (tries += 1) {
            _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, 1);
            while (true) {
                const n = std.c.read(fd, &buf, buf.len);
                if (n > 0) {
                    const got = buf[0..@intCast(n)];
                    const prev = out.items.len;
                    try out.appendSlice(a, got);
                    if (std.mem.indexOfScalar(u8, got, '\n')) |nl| {
                        out.shrinkRetainingCapacity(prev + nl);
                        return out.toOwnedSlice(a);
                    }
                    continue;
                }
                if (n == 0) return out.toOwnedSlice(a);
                if (std.c.errno(n) == .INTR) continue;
                break;
            }
        }
        return error.Timeout;
    }

    fn callJson(a: std.mem.Allocator, sock: []const u8, req: []const u8) !std.json.Parsed(std.json.Value) {
        const resp = try roundTrip(a, sock, req);
        defer a.free(resp);
        return std.json.parseFromSlice(std.json.Value, a, resp, .{});
    }
};

test "agent server permissions, symlink refusal, live clobber refusal, and AF_UNIX round-trip" {
    if (comptime platform.is_ios) return;
    const Temp = @import("../tests/temp.zig").Temp;
    const gpa = std.testing.allocator;
    var tmp = try Temp.init(gpa);
    defer tmp.deinit(gpa);
    const k = try Kea.create(gpa, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();
    _ = try k.newBrowser();
    const dir = try std.fmt.allocPrint(gpa, "{s}/r", .{tmp.folder});
    defer gpa.free(dir);
    const sock = try std.fmt.allocPrint(gpa, "{s}/a.sock", .{dir});
    defer gpa.free(sock);

    // Symlink refusal: must return UnsafeSocketPath and NOT unlink symlink.
    {
        try prepareSocketDir(gpa, dir);
        const sym_z = try gpa.dupeSentinel(u8, sock, 0);
        defer gpa.free(sym_z);
        try std.testing.expectEqual(@as(c_int, 0), std.c.symlink("/nonexistent-target", sym_z));
        try std.testing.expectError(error.UnsafeSocketPath, start(k, sock));
        var st: std.c.Stat = undefined;
        try std.testing.expect(Mac.lstat(sym_z, &st) == 0 and (st.mode & std.c.S.IFMT) == std.c.S.IFLNK);
        _ = std.c.unlink(sym_z);
    }

    const srv = try start(k, sock);
    defer { srv.stop(); TestLoop.pump(4); }
    k.agent = srv;
    defer k.agent = null;
    {
        const dir_z = try gpa.dupeSentinel(u8, dir, 0);
        defer gpa.free(dir_z);
        const sock_z = try gpa.dupeSentinel(u8, sock, 0);
        defer gpa.free(sock_z);
        var dir_st: std.c.Stat = undefined;
        var sock_st: std.c.Stat = undefined;
        try std.testing.expect(Mac.lstat(dir_z, &dir_st) == 0 and (dir_st.mode & 0o777) == 0o700);
        try std.testing.expect(Mac.lstat(sock_z, &sock_st) == 0 and (sock_st.mode & 0o777) == 0o600);
    }
    try std.testing.expectError(error.AlreadyRunning, start(k, sock));

    const p1 = try TestLoop.callJson(gpa, sock, "{\"id\":1,\"method\":\"ping\"}");
    defer p1.deinit();
    try std.testing.expect(p1.value.object.get("ok").?.bool and p1.value.object.get("result").?.object.get("pong").?.bool);
    const p2 = try TestLoop.callJson(gpa, sock, "{\"id\":2,\"method\":\"status\"}");
    defer p2.deinit();
    try std.testing.expect(p2.value.object.get("ok").?.bool and std.mem.eql(u8, sock, p2.value.object.get("result").?.object.get("socket").?.string));
    const p3 = try TestLoop.callJson(gpa, sock, "{\"id\":3,\"method\":\"open_tab\",\"params\":{\"url\":\"https://example.com/\"}}");
    defer p3.deinit();
    try std.testing.expect(!p3.value.object.get("ok").?.bool and p3.value.object.get("gated").?.bool and std.mem.eql(u8, "mutations_disabled", p3.value.object.get("error").?.string));
}

test "agent server delivers > 512 KiB response over AF_UNIX via non-blocking write drain" {
    if (comptime platform.is_ios) return;
    const Temp = @import("../tests/temp.zig").Temp;
    const bm = @import("../data/bookmarks.zig");
    const Uuid = @import("../data/json.zig").Uuid;
    const gpa = std.testing.allocator;
    var tmp = try Temp.init(gpa);
    defer tmp.deinit(gpa);
    const k = try Kea.create(gpa, null, .{ .root = tmp.root, .suite = tmp.suite, .headless = true });
    defer k.destroy();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ta = arena.allocator();
    const items = try ta.alloc(bm.Bookmark, 400);
    const title_buf = try ta.alloc(u8, 1500);
    @memset(title_buf, 'x');
    for (0..400) |i| items[i] = .{ .id = Uuid.random(), .title = title_buf, .url = try std.fmt.allocPrint(ta, "https://example.com/large/{d}", .{i}) };
    k.bookmarks.replace(items);
    const sock = try std.fmt.allocPrint(gpa, "{s}/r/big.sock", .{tmp.folder});
    defer gpa.free(sock);
    const srv = try start(k, sock);
    defer { srv.stop(); TestLoop.pump(8); }
    const resp = try TestLoop.roundTrip(gpa, sock, "{\"id\":9,\"method\":\"bookmarks\",\"params\":{\"limit\":500}}");
    defer gpa.free(resp);
    try std.testing.expect(resp.len > 512 * 1024);
    const p = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
    defer p.deinit();
    const res = p.value.object.get("result").?.object;
    const got = res.get("bookmarks").?.array.items;
    try std.testing.expect(p.value.object.get("ok").?.bool and res.get("count").?.integer == 400 and got.len == 400);
    try std.testing.expectEqualStrings(title_buf, got[0].object.get("title").?.string);
    try std.testing.expectEqualStrings(title_buf, got[399].object.get("title").?.string);
}
