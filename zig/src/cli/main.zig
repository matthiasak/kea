//! `kea-cli`: standalone libc-only CLI for Kea's local coding-agent Unix socket.
const std = @import("std");

const max_response_bytes: usize = 64 * 1024 * 1024;

const Opts = struct {
    socket: ?[]const u8 = null,
    format: enum { json, markdown } = .json,
    space: ?[]const u8 = null,
    only_awake: bool = false,
    max_chars: ?usize = null,
    query: ?[]const u8 = null,
    category: ?[]const u8 = null,
    limit: ?usize = null,
    foreground: bool = false,
    include_saved: bool = false,
    no_links: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);

    var opts: Opts = .{};
    var pos: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            opts.socket = nextArg(args, &i, "--socket");
        } else if (std.mem.eql(u8, arg, "--format")) {
            const v = nextArg(args, &i, "--format");
            if (std.mem.eql(u8, v, "json")) opts.format = .json else if (std.mem.eql(u8, v, "markdown")) opts.format = .markdown else die("invalid --format (expected json or markdown)");
        } else if (std.mem.eql(u8, arg, "--space")) {
            opts.space = nextArg(args, &i, "--space");
        } else if (std.mem.eql(u8, arg, "--only-awake")) {
            opts.only_awake = true;
        } else if (std.mem.eql(u8, arg, "--max-chars")) {
            opts.max_chars = std.fmt.parseInt(usize, nextArg(args, &i, "--max-chars"), 10) catch die("invalid --max-chars");
        } else if (std.mem.eql(u8, arg, "--query")) {
            opts.query = nextArg(args, &i, "--query");
        } else if (std.mem.eql(u8, arg, "--category")) {
            opts.category = nextArg(args, &i, "--category");
        } else if (std.mem.eql(u8, arg, "--limit")) {
            opts.limit = std.fmt.parseInt(usize, nextArg(args, &i, "--limit"), 10) catch die("invalid --limit");
        } else if (std.mem.eql(u8, arg, "--foreground")) {
            opts.foreground = true;
        } else if (std.mem.eql(u8, arg, "--include-saved")) {
            opts.include_saved = true;
        } else if (std.mem.eql(u8, arg, "--no-links")) {
            opts.no_links = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            die("unknown flag");
        } else {
            try pos.append(a, arg);
        }
    }

    if (pos.items.len == 0 or std.mem.eql(u8, pos.items[0], "help")) {
        printUsage();
        return;
    }

    const cmd = pos.items[0];
    const req = try buildRequest(a, cmd, pos.items[1..], opts);
    const sock_path = try resolveSocketPath(a, opts.socket);
    const resp = try sendRequest(a, sock_path, req);

    const parsed = std.json.parseFromSlice(std.json.Value, a, resp, .{}) catch {
        writeAll(2, resp);
        writeAll(2, "\n");
        std.c.exit(1);
    };
    const ok = if (parsed.value == .object)
        if (parsed.value.object.get("ok")) |v| (v == .bool and v.bool) else false
    else
        false;

    if (!ok) {
        writeAll(2, resp);
        writeAll(2, "\n");
        std.c.exit(1);
    }

    if (opts.format == .markdown and (std.mem.eql(u8, cmd, "gather") or std.mem.eql(u8, cmd, "read"))) {
        const md = try renderMarkdown(a, parsed.value);
        writeAll(1, md);
        return;
    }

    writeAll(1, resp);
    writeAll(1, "\n");
}

fn nextArg(args: []const []const u8, i: *usize, flag: []const u8) []const u8 {
    if (i.* + 1 >= args.len) {
        writeAll(2, "missing value for ");
        writeAll(2, flag);
        writeAll(2, "\n");
        std.c.exit(1);
    }
    i.* += 1;
    return args[i.*];
}

fn die(msg: []const u8) noreturn {
    writeAll(2, "kea-cli: ");
    writeAll(2, msg);
    writeAll(2, "\n");
    std.c.exit(1);
}

fn writeAll(fd: std.c.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return;
        }
        if (n == 0) return;
        off += @intCast(n);
    }
}

fn resolveSocketPath(a: std.mem.Allocator, explicit: ?[]const u8) ![]const u8 {
    if (explicit) |p| return p;
    if (std.c.getenv("KEA_AGENT_SOCKET")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    }
    const home_z = std.c.getenv("HOME") orelse die("HOME is not set; pass --socket <path>");
    return std.fmt.allocPrint(a, "{s}/Library/Application Support/Kea/run/agent.sock", .{std.mem.span(home_z)});
}

fn sendRequest(a: std.mem.Allocator, path: []const u8, line: []const u8) ![]const u8 {
    var addr: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.c.AF.UNIX;
    if (path.len == 0 or path.len >= addr.path.len) die("socket path too long (must be < 104 bytes)");
    @memcpy(addr.path[0..path.len], path);

    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) die("socket() failed");
    defer _ = std.c.close(fd);

    var one: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));

    while (true) {
        const rc = std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un));
        if (rc == 0) break;
        if (std.c.errno(rc) == .INTR) continue;
        die("failed to connect to Kea agent socket (is Kea running with Local coding-agent API enabled?)");
    }

    writeAll(fd, line);
    if (line.len == 0 or line[line.len - 1] != '\n') writeAll(fd, "\n");

    var out: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        const chunk = buf[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
            if (out.items.len + nl > max_response_bytes) die("response exceeded 64 MiB limit");
            try out.appendSlice(a, chunk[0..nl]);
            break;
        }
        if (out.items.len + chunk.len >= max_response_bytes) die("response exceeded 64 MiB limit");
        try out.appendSlice(a, chunk);
    }
    return std.mem.trimEnd(u8, out.items, "\r\n");
}

fn buildRequest(a: std.mem.Allocator, cmd: []const u8, rest: []const []const u8, o: Opts) ![]const u8 {
    if (std.mem.eql(u8, cmd, "raw")) {
        if (rest.len < 1) die("raw requires a JSON object argument");
        return rest[0];
    }

    var p: std.ArrayList(u8) = .empty;
    try p.append(a, '{');
    var first = true;

    const method: []const u8 = if (std.mem.eql(u8, cmd, "ping"))
        "ping"
    else if (std.mem.eql(u8, cmd, "status"))
        "status"
    else if (std.mem.eql(u8, cmd, "spaces"))
        "spaces"
    else if (std.mem.eql(u8, cmd, "tabs")) blk: {
        if (o.space) |v| try addStr(a, &p, &first, "space_id", v);
        if (o.only_awake) try addBool(a, &p, &first, "only_awake", true);
        if (o.include_saved) try addBool(a, &p, &first, "include_saved", true);
        break :blk "tabs";
    } else if (std.mem.eql(u8, cmd, "read")) blk: {
        if (rest.len < 1) die("read requires <tab-id>");
        const id = std.fmt.parseInt(u64, rest[0], 10) catch die("invalid <tab-id>");
        try addUint(a, &p, &first, "tab_id", id);
        if (o.max_chars) |v| try addUint(a, &p, &first, "max_chars", v);
        if (o.no_links) try addBool(a, &p, &first, "include_links", false);
        break :blk "tab_content";
    } else if (std.mem.eql(u8, cmd, "gather")) blk: {
        if (o.space) |v| try addStr(a, &p, &first, "space_id", v);
        if (o.only_awake) try addBool(a, &p, &first, "only_awake", true);
        if (o.max_chars) |v| try addUint(a, &p, &first, "max_chars", v);
        if (o.no_links) try addBool(a, &p, &first, "include_links", false);
        break :blk "gather";
    } else if (std.mem.eql(u8, cmd, "bookmarks")) blk: {
        if (o.query) |v| try addStr(a, &p, &first, "query", v);
        if (o.category) |v| try addStr(a, &p, &first, "category", v);
        if (o.limit) |v| try addUint(a, &p, &first, "limit", v);
        break :blk "bookmarks";
    } else if (std.mem.eql(u8, cmd, "history")) blk: {
        if (o.query) |v| try addStr(a, &p, &first, "query", v);
        if (o.limit) |v| try addUint(a, &p, &first, "limit", v);
        break :blk "history";
    } else if (std.mem.eql(u8, cmd, "open")) blk: {
        if (rest.len < 1) die("open requires <url>");
        try addStr(a, &p, &first, "url", rest[0]);
        if (o.space) |v| try addStr(a, &p, &first, "space_id", v);
        if (o.foreground) try addBool(a, &p, &first, "foreground", true);
        break :blk "open_tab";
    } else if (std.mem.eql(u8, cmd, "focus")) blk: {
        if (rest.len < 1) die("focus requires <tab-id>");
        const id = std.fmt.parseInt(u64, rest[0], 10) catch die("invalid <tab-id>");
        try addUint(a, &p, &first, "tab_id", id);
        break :blk "focus_tab";
    } else if (std.mem.eql(u8, cmd, "close")) blk: {
        if (rest.len < 1) die("close requires <tab-id>");
        const id = std.fmt.parseInt(u64, rest[0], 10) catch die("invalid <tab-id>");
        try addUint(a, &p, &first, "tab_id", id);
        break :blk "close_tab";
    } else if (std.mem.eql(u8, cmd, "navigate")) blk: {
        if (rest.len < 2) die("navigate requires <tab-id> <url>");
        const id = std.fmt.parseInt(u64, rest[0], 10) catch die("invalid <tab-id>");
        try addUint(a, &p, &first, "tab_id", id);
        try addStr(a, &p, &first, "url", rest[1]);
        break :blk "navigate_tab";
    } else if (std.mem.eql(u8, cmd, "bookmark-add")) blk: {
        if (rest.len < 1) die("bookmark-add requires <url> [title]");
        try addStr(a, &p, &first, "url", rest[0]);
        if (rest.len >= 2) try addStr(a, &p, &first, "title", rest[1]);
        if (o.category) |v| try addStr(a, &p, &first, "category", v);
        break :blk "bookmark_add";
    } else if (std.mem.eql(u8, cmd, "bookmark-remove")) blk: {
        if (rest.len < 1) die("bookmark-remove requires <uuid>");
        try addStr(a, &p, &first, "id", rest[0]);
        break :blk "bookmark_remove";
    } else if (std.mem.eql(u8, cmd, "bookmark-update")) blk: {
        if (rest.len < 2) die("bookmark-update requires <uuid> <title> [url]");
        try addStr(a, &p, &first, "id", rest[0]);
        try addStr(a, &p, &first, "title", rest[1]);
        if (rest.len >= 3) try addStr(a, &p, &first, "url", rest[2]);
        if (o.category) |v| try addStr(a, &p, &first, "category", v);
        break :blk "bookmark_update";
    } else die("unknown subcommand (run `kea-cli --help`)");

    try p.append(a, '}');
    return std.fmt.allocPrint(a, "{{\"id\":1,\"method\":\"{s}\",\"params\":{s}}}", .{ method, p.items });
}

fn addSep(a: std.mem.Allocator, buf: *std.ArrayList(u8), first: *bool) !void {
    if (!first.*) try buf.append(a, ',');
    first.* = false;
}

fn addStr(a: std.mem.Allocator, buf: *std.ArrayList(u8), first: *bool, key: []const u8, val: []const u8) !void {
    try addSep(a, buf, first);
    const enc = try std.json.Stringify.valueAlloc(a, val, .{});
    try buf.appendSlice(a, try std.fmt.allocPrint(a, "\"{s}\":{s}", .{ key, enc }));
}

fn addUint(a: std.mem.Allocator, buf: *std.ArrayList(u8), first: *bool, key: []const u8, val: u64) !void {
    try addSep(a, buf, first);
    try buf.appendSlice(a, try std.fmt.allocPrint(a, "\"{s}\":{d}", .{ key, val }));
}

fn addBool(a: std.mem.Allocator, buf: *std.ArrayList(u8), first: *bool, key: []const u8, val: bool) !void {
    try addSep(a, buf, first);
    try buf.appendSlice(a, try std.fmt.allocPrint(a, "\"{s}\":{s}", .{ key, if (val) "true" else "false" }));
}

fn renderMarkdown(a: std.mem.Allocator, root: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const res = if (root == .object) root.object.get("result") orelse return "" else return "";
    if (res == .array) {
        for (res.array.items) |item| try appendDocMarkdown(a, &out, item);
    } else if (res == .object) {
        if (res.object.get("tabs")) |tabs| {
            if (tabs == .array) for (tabs.array.items) |item| try appendDocMarkdown(a, &out, item);
        } else if (res.object.get("docs")) |docs| {
            if (docs == .array) for (docs.array.items) |item| try appendDocMarkdown(a, &out, item);
        } else if (res.object.get("tab")) |tab_val| {
            if (tab_val == .object) try appendDocMarkdown(a, &out, tab_val);
        } else {
            try appendDocMarkdown(a, &out, res);
        }
    }
    return out.items;
}

fn singleLine(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (s) |c| {
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (out.items.len > 0) space = true;
        } else {
            if (space) {
                try out.append(a, ' ');
                space = false;
            }
            try out.append(a, c);
        }
    }
    return out.items;
}

fn unfenced(a: std.mem.Allocator, s: []const u8, open: []const u8, close: []const u8) ![]const u8 {
    var cur = s;
    var rounds: usize = 0;
    while (rounds < 8 and (std.mem.indexOf(u8, cur, open) != null or std.mem.indexOf(u8, cur, close) != null)) : (rounds += 1) {
        const once = try std.mem.replaceOwned(u8, a, cur, open, "");
        cur = try std.mem.replaceOwned(u8, a, once, close, "");
    }
    return cur;
}

fn appendDocMarkdown(a: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    if (v != .object) return;
    const obj = v.object;
    const fence = strField(obj, "fence");
    const tag = if (fence.len > 0) fence else "page-untrusted";
    const open = try std.fmt.allocPrint(a, "<{s}>", .{tag});
    const close = try std.fmt.allocPrint(a, "</{s}>", .{tag});

    const title = try unfenced(a, try singleLine(a, strField(obj, "title")), open, close);
    const url = try unfenced(a, try singleLine(a, strField(obj, "url")), open, close);
    const ctype = strField(obj, "content_type");
    const safe_text = try unfenced(a, strField(obj, "text"), open, close);

    try out.appendSlice(a, try std.fmt.allocPrint(a, "## {s}\n", .{if (title.len > 0) title else url}));
    if (url.len > 0) try out.appendSlice(a, try std.fmt.allocPrint(a, "- URL: {s}\n", .{url}));
    if (ctype.len > 0) {
        if (obj.get("pdf_pages")) |pp| {
            if (pp == .integer) {
                try out.appendSlice(a, try std.fmt.allocPrint(a, "- Type: {s} ({d} pages)\n", .{ ctype, pp.integer }));
            } else try out.appendSlice(a, try std.fmt.allocPrint(a, "- Type: {s}\n", .{ctype}));
        } else try out.appendSlice(a, try std.fmt.allocPrint(a, "- Type: {s}\n", .{ctype}));
    }
    if (obj.get("pdf_sections")) |secs| {
        if (secs == .array and secs.array.items.len > 0) {
            try out.appendSlice(a, "- Outline:\n");
            for (secs.array.items) |sec| {
                if (sec != .object) continue;
                const st = try unfenced(a, try singleLine(a, strField(sec.object, "heading")), open, close);
                const sp = if (sec.object.get("page")) |p| (if (p == .integer) p.integer else 0) else 0;
                if (sp > 0)
                    try out.appendSlice(a, try std.fmt.allocPrint(a, "  - {s} (p. {d})\n", .{ st, sp }))
                else
                    try out.appendSlice(a, try std.fmt.allocPrint(a, "  - {s}\n", .{st}));
            }
        }
    }
    if (obj.get("prompt_injection_suspected")) |pi| {
        if (pi == .bool and pi.bool)
            try out.appendSlice(a, "\n> [!WARNING] Possible prompt injection detected in untrusted page content.\n");
    }
    try out.appendSlice(a, try std.fmt.allocPrint(a, "\n{s}\n{s}\n{s}\n\n", .{ open, safe_text, close }));
}

fn strField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    if (obj.get(key)) |v| if (v == .string) return v.string;
    return "";
}

fn printUsage() void {
    writeAll(1,
        \\Usage: kea-cli [flags] <command> [args...]
        \\
        \\Flags:
        \\  --socket <path>       Unix socket path (default $KEA_AGENT_SOCKET or ~/Library/Application Support/Kea/run/agent.sock)
        \\  --format json|markdown Output format for `gather` and `read` (default json)
        \\  --space <uuid>        Filter by space UUID (or target space for `open`)
        \\  --only-awake          Only include awake tabs
        \\  --max-chars <N>       Maximum characters to extract
        \\  --query <text>        Search query for `bookmarks` / `history`
        \\  --category <name>     Bookmark category filter or assignment
        \\  --limit <N>           Maximum result count
        \\  --foreground          Focus newly opened tab
        \\  --include-saved       Include saved/closed tabs
        \\  --no-links            Omit extracted links
        \\
        \\Commands:
        \\  ping | status | spaces
        \\  tabs | read <tab-id> | gather
        \\  bookmarks | history
        \\  open <url> | focus <tab-id> | close <tab-id> | navigate <tab-id> <url>
        \\  bookmark-add <url> [title] | bookmark-remove <uuid> | bookmark-update <uuid> <title> [url]
        \\  raw <json>
        \\
    );
}
