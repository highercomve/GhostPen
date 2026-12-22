//! A web page (or a local file) for the summarizer: fetch a URL or read a
//! file and pull the readable text out of the HTML (no rendering, no
//! dependencies: the articles the menu's "Summarize link" reads are plain
//! HTML).
//!
//! The extraction is deliberately dumber than a reader mode: scripts,
//! styles, chrome (nav/header/footer/aside) and attributes are dropped,
//! block tags become paragraph breaks, entities are decoded and runs of
//! whitespace collapse. What reaches the model is one plain-text document
//! plus the page's title.

const std = @import("std");
const document = @import("web_document.zig");
pub const Image = document.Image;
pub const Page = document.Page;
pub const extract = document.extract;
pub const extractAt = document.extractAt;
pub const imageData = document.imageData;
pub const collapseAlt = document.collapseAlt;
pub const max_image_bytes = document.max_image_bytes;

/// Ten seconds for a page: articles are small, and waiting is the worst
/// part of a failed read.
const fetch_timeout_ms = 10_000;
/// The HTML read from the site: beyond it the page is cut (articles are far
/// smaller; this bounds a hostile or endless response).
const max_html_bytes = 8 * 1024 * 1024;
/// Redirects followed by hand (each target checked, see `allowedRedirect`).
const max_redirects = 5;

/// The summary's depth: the picker in the summary window.
pub const Level = enum { brief, standard, detailed };

/// `args.level` (a string over the protocol) as a `Level`; the default is
/// the shape the summarizer launched with.
pub fn parseLevel(level: ?[]const u8) Level {
    return std.meta.stringToEnum(Level, level orelse "standard") orelse .standard;
}

/// The summary prompt for `level`: what the model reads the document with.
/// It writes Markdown (the summary window renders it), so the shapes it
/// uses are the ones the renderer handles: headings, lists, quotes, bold.
pub fn summaryPrompt(arena: std.mem.Allocator, level: Level) ![]const u8 {
    const honesty =
        \\You summarize documents for a reader who opened a link or a file.
        \\Work only from the document you are given: never invent facts,
        \\numbers or names, and when the document doesn't say something, say
        \\so in one short sentence instead of filling the gap.
        \\Answer ONLY the summary itself, in clean Markdown.
        \\Start with an opening paragraph (2-3 sentences): what this is and
        \\what makes it worth reading. The opening is prose, not a list item.
    ;
    const etiquette =
        \\Section headings must begin at the start of their own line with
        \\`## `, never with a bullet or indentation (never `- ## Details`).
        \\Start each bullet with `- ` followed by its text. Use bullets only
        \\for list items, not for headings or whole sections.
        \\Separate headings, lists, and paragraphs with blank lines.
        \\Do not wrap the summary in a code fence.
        \\Use **bold** sparingly, only for the few names worth scanning for.
        \\No preamble ("Here is..."), no closing question to the reader.
    ;
    const shape: []const u8 = switch (level) {
        .brief =>
        \\After the opening, write the heading `## Key points` on its own line.
        \\Under it, write 3-5 bullets, one line each, only the concrete facts
        \\(names, numbers, prices, dates).
        \\Nothing else: no Details section, no quotes, no closing.
        ,
        .standard =>
        \\After the opening, write the heading `## Key points` on its own line.
        \\Under it, write a compact bulleted list, one line per point, with
        \\the concrete facts.
        \\Then write the heading `## Details` on its own line.
        \\Under it, write 2-5 short paragraphs (or short sub-lists) following
        \\the document's own order.
        \\Include at most two quoted sentences, as `> quote` lines, when a
        \\line is worth reading exactly as written.
        ,
        .detailed =>
        \\After the opening, write the heading `## Key points` on its own line.
        \\Under it, write 5-8 bullets, one line per point, with the concrete facts.
        \\Then write the heading `## Details` on its own line.
        \\Under it, write 4-8 short paragraphs (or short sub-lists) following
        \\the document's own order, keeping its numbers, prices, dates and names.
        \\Include up to three quoted sentences, as `> quote` lines, when a
        \\line is worth reading exactly as written.
        ,
    };
    return std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{ honesty, shape, etiquette });
}

pub const Diag = struct { message: []const u8 = "" };
pub const Error = error{AiFailed} || std.mem.Allocator.Error;

/// Fetch `url` (HTTP or HTTPS) and extract the document; `diag` carries a
/// user-facing phrase on failure.
pub fn read(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, url: []const u8, diag: *Diag) Error!Page {
    return readPage(io, gpa, arena, url, diag, false);
}

pub fn readPublic(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, url: []const u8, diag: *Diag) Error!Page {
    return readPage(io, gpa, arena, url, diag, true);
}

fn readPage(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, url: []const u8, diag: *Diag, public_only: bool) Error!Page {
    if (std.mem.startsWith(u8, url, "//")) {
        return diagFail(arena, diag, "Links need a scheme (https://...).", .{});
    }
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) {
        return diagFail(arena, diag, "This doesn't look like a web link: it must start with https://.", .{});
    }

    var html_buf: std.Io.Writer.Allocating = .init(gpa);
    defer html_buf.deinit();
    const response = try fetch(io, gpa, arena, .{ .url = url, .sink = &html_buf.writer, .options = .{ .public_only = public_only } }, diag);
    const status = response.status;
    switch (status) {
        .ok, .moved_permanently, .found, .multiple_choice => {},
        .not_found => return diagFail(arena, diag, "The page doesn't exist (404): is the link right?", .{}),
        .forbidden, .unauthorized => return diagFail(arena, diag, "The site refuses automated readers (401/403): open the page in a browser and copy its text here instead.", .{}),
        .too_many_requests => return diagFail(arena, diag, "The site asked to slow down (429): try again in a minute.", .{}),
        else => return diagFail(arena, diag, "The site answered with HTTP {d}.", .{@intFromEnum(status)}),
    }
    const html = html_buf.written();
    if (html.len == 0) return diagFail(arena, diag, "The site answered with an empty page.", .{});
    return extractAt(arena, html, response.url) catch return diagFail(arena, diag, "Could not read the page's text.", .{});
}

fn diagFail(arena: std.mem.Allocator, diag: *Diag, comptime fmt: []const u8, args: anytype) Error {
    diag.message = std.fmt.allocPrint(arena, fmt, args) catch return error.OutOfMemory;
    return error.AiFailed;
}

/// A local file as a document (the summarize box takes paths too):
/// `file://…`, `~/…`, absolute and relative paths all read. Plain text,
/// Markdown and code go through as they are; an HTML file still extracts;
/// binary files are refused. The title comes from the file's name, or the
/// `# heading` at the top of a document.
pub fn readPath(io: std.Io, arena: std.mem.Allocator, home: ?[]const u8, raw: []const u8, diag: *Diag) Error!Page {
    var path = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, path, "file://")) path = path["file://".len..];
    if (std.mem.startsWith(u8, path, "~/") or std.mem.eql(u8, path, "~")) {
        const dir = home orelse
            return diagFail(arena, diag, "That starts with ~, but there is no home directory to expand it with.", .{});
        path = std.fmt.allocPrint(arena, "{s}{s}", .{ dir, path[1..] }) catch return error.OutOfMemory;
    }
    if (path.len == 0) return diagFail(arena, diag, "No file path to summarize.", .{});

    const file = try openDocument(io, arena, path, diag);
    defer file.close(io);

    var read_buf: std.Io.Writer.Allocating = .init(arena);
    var rbuf: [256 * 1024]u8 = undefined;
    var r = file.reader(io, &rbuf);
    if (r.interface.stream(&read_buf.writer, .limited(max_html_bytes))) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return diagFail(arena, diag, "That file can't be read (I/O error).", .{}),
    }
    const body = read_buf.written();
    if (body.len == 0) return diagFail(arena, diag, "That file is empty.", .{});

    return localDocument(io, arena, path, body, diag);
}

fn openDocument(io: std.Io, arena: std.mem.Allocator, path: []const u8, diag: *Diag) Error!std.Io.File {
    // Check before opening so a named pipe cannot block waiting for a writer.
    if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
        if (stat.kind != .file)
            return diagFail(arena, diag, "Choose a regular file.", .{});
    } else |_| {}

    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return diagFail(arena, diag, "That file doesn't exist on this machine: check the path.", .{}),
        error.AccessDenied => return diagFail(arena, diag, "That file can't be read (permission denied).", .{}),
        error.IsDir => return diagFail(arena, diag, "That path is a folder, not a file.", .{}),
        else => return diagFail(arena, diag, "That file can't be read ({s}).", .{@errorName(err)}),
    };
    errdefer file.close(io);
    const stat = file.stat(io) catch
        return diagFail(arena, diag, "Could not check the file type.", .{});
    if (stat.kind != .file) return diagFail(arena, diag, "Choose a regular file.", .{});

    return file;
}

fn localDocument(io: std.Io, arena: std.mem.Allocator, path: []const u8, body: []const u8, diag: *Diag) Error!Page {
    // An HTML file (a saved page) shapes down like one from the network.
    const name = std.fs.path.basename(path);
    if (std.ascii.endsWithIgnoreCase(name, ".html") or std.ascii.endsWithIgnoreCase(name, ".htm") or
        std.ascii.endsWithIgnoreCase(name, ".xhtml"))
    {
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return extract(arena, body);
        const uri: std.Uri = .{ .scheme = "file", .host = .{ .raw = "" }, .path = .{ .raw = absolute } };
        return extractAt(arena, body, try std.fmt.allocPrint(arena, "{f}", .{uri})) catch return diagFail(arena, diag, "Could not read the page's text.", .{});
    }
    if (std.mem.indexOfScalar(u8, body[0..@min(body.len, 8192)], 0) != null) {
        return diagFail(arena, diag, "That file looks binary: summaries read text documents (Markdown, code, logs).", .{});
    }

    // The file's name without its extension, or a top `# heading`.
    const stem = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot|
        (if (dot > 0) name[0..dot] else name)
    else
        name;
    var title: []const u8 = stem;
    if (std.mem.startsWith(u8, body, "# ")) {
        if (std.mem.indexOfScalar(u8, body, '\n')) |eol| {
            const heading = std.mem.trim(u8, body[2..eol], " \t");
            if (heading.len > 0) title = heading;
        }
    }

    // Capped like a page, cut at a line's end.
    const text = document.capText(std.mem.trim(u8, body, "\n \t\r"));
    return .{ .title = title, .text = text };
}

const Timeout = struct {
    fn sleep(i: std.Io, ms: u32) void {
        i.sleep(.fromMilliseconds(ms), .awake) catch {};
    }
};

const FetchOptions = struct {
    public_only: bool = false,
    image: bool = false,
    limit: usize = max_html_bytes,
    timeout_ms: u32 = fetch_timeout_ms,
    test_loopback_first_hop: bool = false,
};

pub const Response = struct { status: std.http.Status, url: []const u8, mime: []const u8 };

/// One image to fetch: its public address, where its bytes go, and the
/// most bytes and time it gets.
pub const ImageRequest = struct {
    url: []const u8,
    sink: *std.Io.Writer,
    limit: usize,
    timeout_ms: u32,
};

pub fn fetchImage(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, request: ImageRequest, diag: *Diag) Error!Response {
    return fetch(io, gpa, arena, .{ .url = request.url, .sink = request.sink, .options = .{ .public_only = true, .image = true, .limit = request.limit, .timeout_ms = request.timeout_ms } }, diag);
}

const FetchTarget = struct {
    url: []const u8,
    sink: *std.Io.Writer,
    options: FetchOptions,
};

fn fetch(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, target: FetchTarget, diag: *Diag) Error!Response {
    const url = target.url;
    const sink = target.sink;
    const options = target.options;
    const Fetch = struct {
        fn run(i: std.Io, alloc: std.mem.Allocator, a: std.mem.Allocator, u: []const u8, w: *std.Io.Writer, opts: FetchOptions) anyerror!Response {
            var client: std.http.Client = .{ .allocator = alloc, .io = i };
            defer client.deinit();
            // Redirect targets live here (each resolved against the last).
            var location_buf: [16 * 1024]u8 = undefined;
            var aux: []u8 = &location_buf;
            var uri = try std.Uri.parse(u);
            var hops: u32 = 0;
            while (true) : (hops += 1) {
                const connection = if (opts.public_only and !(@import("builtin").is_test and opts.test_loopback_first_hop and hops == 0))
                    try connectPublic(&client, uri, if (hops == 0) error.PrivateAddress else error.RedirectToPrivateAddress)
                else
                    null;
                var req = try client.request(.GET, uri, .{
                    // Followed below: a page must not bounce the request to
                    // this machine or the local network.
                    .redirect_behavior = .unhandled,
                    .connection = connection,
                    .keep_alive = false,
                    .headers = .{
                        .accept_encoding = .{ .override = "identity" },
                        .user_agent = .{ .override = "Mozilla/5.0 (X11; Linux x86_64) GhostPen/2.19" },
                    },
                });
                defer req.deinit();
                try req.sendBodiless();
                var response = try req.receiveHead(&.{});
                if (response.head.status.class() == .redirect) {
                    if (hops >= max_redirects) return error.TooManyHttpRedirects;
                    uri = try followRedirect(i, uri, response.head.location, &aux, opts.public_only);
                    continue;
                }
                const status = response.head.status;
                const mime = try a.dupe(u8, response.head.content_type orelse "");
                const final_url = try std.fmt.allocPrint(a, "{f}", .{uri});
                if (!opts.image or status == .ok) try readBody(alloc, &response, w, opts.limit);
                return .{ .status = status, .url = final_url, .mime = mime };
            }
        }
    };
    const Outcome = union(enum) { done: anyerror!Response, timeout: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    sel.concurrent(.done, Fetch.run, .{ io, gpa, arena, url, sink, options }) catch return diagFail(arena, diag, "Could not start the request.", .{});
    // The fetch points into this frame: never return while it may still run.
    sel.concurrent(.timeout, Timeout.sleep, .{ io, options.timeout_ms }) catch {
        sel.cancelDiscard();
        return diagFail(arena, diag, "Could not start the request.", .{});
    };
    const first = sel.await() catch {
        sel.cancelDiscard();
        return diagFail(arena, diag, "Request cancelled.", .{});
    };
    sel.cancelDiscard();
    return switch (first) {
        .timeout => if (options.image)
            diagFail(arena, diag, "The image request timed out.", .{})
        else
            diagFail(arena, diag, "The page took too long (10 s): is the site reachable?", .{}),
        .done => |result| result catch |err| fetchError(arena, diag, options.image, err),
    };
}

fn followRedirect(io: std.Io, uri: std.Uri, location: ?[]const u8, aux: *[]u8, public_only: bool) !std.Uri {
    const loc = location orelse return error.HttpRedirectLocationMissing;
    if (loc.len > aux.*.len) return error.HttpRedirectLocationOversize;
    @memcpy(aux.*[0..loc.len], loc);
    const target = uri.resolveInPlace(loc.len, aux) catch return error.HttpRedirectLocationInvalid;
    if (!public_only and !try allowedRedirect(io, target)) return error.RedirectToPrivateAddress;
    return target;
}

fn fetchError(arena: std.mem.Allocator, diag: *Diag, image: bool, err: anyerror) Error {
    return switch (err) {
        error.ConnectionRefused, error.UnknownHostName, error.NetworkUnreachable, error.HostUnreachable, error.ConnectionResetByPeer, error.ConnectionTimedOut => diagFail(arena, diag, "Could not connect to the site.", .{}),
        error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidFormat, error.UnexpectedCharacter, error.InvalidPort => diagFail(arena, diag, "The link is not valid.", .{}),
        error.PrivateAddress => if (image)
            diagFail(arena, diag, "The image address is local, private, or invalid.", .{})
        else
            diagFail(arena, diag, "That link points at this machine or a private network (or doesn't resolve): Research reads public pages only.", .{}),
        error.RedirectToPrivateAddress => diagFail(arena, diag, "The site redirected to a local or private address: not followed.", .{}),
        error.TooManyHttpRedirects => diagFail(arena, diag, "The site redirected too many times.", .{}),
        error.OutOfMemory => error.OutOfMemory,
        else => diagFail(arena, diag, "The request failed ({s}).", .{@errorName(err)}),
    };
}

/// The response body into `w`, decompressed, cut at `max_html_bytes`.
fn readBody(alloc: std.mem.Allocator, response: *std.http.Client.Response, w: *std.Io.Writer, limit: usize) anyerror!void {
    const window: usize = switch (response.head.content_encoding) {
        .identity => 0,
        .zstd => std.compress.zstd.default_window_len,
        .deflate, .gzip => std.compress.flate.max_window_len,
        .compress => return error.UnsupportedCompressionMethod,
    };
    const decompress_buf = try alloc.alloc(u8, window);
    defer alloc.free(decompress_buf);
    var transfer_buf: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
    var left = limit;
    while (left > 0) {
        const n = reader.stream(w, .limited(left)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            error.WriteFailed => return error.WriteFailed,
        };
        left -= n;
    }
    // Past the cap the rest is dropped: what was read still extracts.
}

/// A redirect target may not be this machine or a private network (the
/// first URL is the user's choice; where a site sends it is not).
fn allowedRedirect(io: std.Io, uri: std.Uri) !bool {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (uri.user != null or uri.password != null) return false;
    return publicUri(io, uri);
}

/// Whether `url` points at the public internet: false for this machine, a
/// private network, or a link that doesn't parse or resolve. For callers
/// that refuse local addresses on the first hop too (Research captures).
pub fn publicUrl(io: std.Io, url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return publicUri(io, uri) catch false;
}

fn publicUri(io: std.Io, uri: std.Uri) !bool {
    return (try publicAddress(io, uri)) != null;
}

/// Resolve once, rejecting mixed public/private replies.
fn publicAddress(io: std.Io, uri: std.Uri) !?std.Io.net.IpAddress {
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try uri.getHost(&host_buf);
    const name = std.mem.trim(u8, host.bytes, "[]");
    if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost")) return null;
    if (std.Io.net.IpAddress.parse(name, 0)) |addr| return if (isPrivate(addr)) null else addr else |_| {}
    if (std.mem.indexOfScalar(u8, name, ':') != null) return null;
    var results_buf: [32]std.Io.net.HostName.LookupResult = undefined;
    var results: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&results_buf);
    try host.lookup(io, &results, .{ .port = 0 });
    var first: ?std.Io.net.IpAddress = null;
    while (results.getOne(io)) |r| switch (r) {
        .address => |addr| {
            if (isPrivate(addr)) return null;
            if (first == null) first = addr;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => |e| return e,
    }
    return first;
}

fn connectPublic(client: *std.http.Client, uri: std.Uri, denied: anyerror) !*std.http.Client.Connection {
    if (uri.user != null or uri.password != null) return denied;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return denied;
    const addr = (publicAddress(client.io, uri) catch |err| switch (err) {
        error.Canceled => return err,
        else => return denied,
    }) orelse return denied;
    var address_buf: [80]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&address_buf, "{f}", .{addr});
    const name = switch (addr) {
        .ip4 => formatted[0 .. formatted.len - ":0".len],
        .ip6 => formatted[1 .. formatted.len - "]:0".len],
    };
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try uri.getHost(&host_buf);
    // The numeric destination cannot rebind. The original host is used for
    // TLS verification and the request URI supplies the HTTP Host header.
    if (tls and client.now == null) {
        const now = std.Io.Clock.real.now(client.io);
        try client.ca_bundle.rescan(client.allocator, client.io, now);
        client.now = now;
    }
    return client.connectTcpOptions(.{
        .host = .{ .bytes = name },
        .port = uri.port orelse if (tls) @as(u16, 443) else 80,
        .protocol = if (tls) .tls else .plain,
        .proxied_host = host,
    });
}

/// Loopback, unspecified, private (RFC 1918, ULA), CGNAT and link-local.
fn isPrivate(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| privateIp4(a.bytes),
        .ip6 => |a| blk: {
            const b = a.bytes;
            const zero10 = std.mem.allEqual(u8, b[0..10], 0);
            if (zero10 and std.mem.allEqual(u8, b[10..15], 0) and b[15] <= 1) break :blk true; // :: and ::1
            if (zero10 and b[10] == 0xff and b[11] == 0xff) break :blk privateIp4(b[12..16].*); // v4-mapped
            break :blk (b[0] & 0xfe) == 0xfc or (b[0] == 0xfe and (b[1] & 0xc0) == 0x80);
        },
    };
}

fn privateIp4(b: [4]u8) bool {
    return b[0] == 0 or b[0] == 10 or b[0] == 127 or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and (b[1] & 0xf0) == 16) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 100 and (b[1] & 0xc0) == 64);
}

test "redirect targets: private and loopback addresses are refused" {
    const P = std.Io.net.IpAddress;
    try std.testing.expect(isPrivate(try P.parse("127.0.0.1", 0)));
    try std.testing.expect(isPrivate(try P.parse("10.1.2.3", 0)));
    try std.testing.expect(isPrivate(try P.parse("172.20.0.1", 0)));
    try std.testing.expect(isPrivate(try P.parse("192.168.1.1", 0)));
    try std.testing.expect(isPrivate(try P.parse("169.254.169.254", 0)));
    try std.testing.expect(isPrivate(try P.parse("0.0.0.0", 0)));
    try std.testing.expect(isPrivate(try P.parse("::1", 0)));
    try std.testing.expect(isPrivate(try P.parse("fe80::1", 0)));
    try std.testing.expect(isPrivate(try P.parse("fd00::1", 0)));
    try std.testing.expect(isPrivate(try P.parse("::ffff:127.0.0.1", 0)));
    try std.testing.expect(!isPrivate(try P.parse("93.184.216.34", 0)));
    try std.testing.expect(!isPrivate(try P.parse("172.32.0.1", 0)));
    try std.testing.expect(!isPrivate(try P.parse("2606:4700::1", 0)));
}

test "publicUrl: loopback, private literals and localhost are not public" {
    const io = std.testing.io;
    for ([_][]const u8{
        "http://127.0.0.1/",      "http://127.0.0.1:8080/admin", "https://localhost/",
        "http://LOCALHOST:3000/", "http://app.localhost/",       "http://10.0.0.5/",
        "http://172.16.4.1/",     "http://192.168.1.1/router",   "http://169.254.169.254/latest/meta-data/",
        "http://0.0.0.0/",        "http://[::1]/",               "http://[fe80::1]/",
        "http://[fd00::1]/",      "http://[::ffff:127.0.0.1]/",  "http://100.64.0.1/",
        "not a url",              "http:///no-host",
    }) |url| {
        try std.testing.expect(!publicUrl(io, url));
    }
    // Public literals need no lookup.
    try std.testing.expect(publicUrl(io, "https://93.184.216.34/"));
    try std.testing.expect(publicUrl(io, "https://[2606:4700::1]/page?q=1"));
}

test "readPath: a markdown file reads with its heading as the title" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plan.md", .data =
        \\# Secret rotation plan
        \\
        \\1. Rotate the client key.
        \\2. Add a budget rule.
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const p = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..n], "plan.md" });
    defer std.testing.allocator.free(p);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: Diag = .{};
    const page = try readPath(io, arena_state.allocator(), "/home/testing", p, &diag);
    try std.testing.expectEqualStrings("Secret rotation plan", page.title);
    try std.testing.expect(std.mem.indexOf(u8, page.text, "Rotate the client key.") != null);
    try std.testing.expectEqualStrings("", diag.message);
}

test "readPath: ~/ expands through the home, binary and missing files say why" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "page.htm", .data =
        \\<!DOCTYPE html><html><head><title>Saved</title></head><body><p>one</p><script>x</script></body></html>
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "blob.bin", .data = "text" ++ [_]u8{0} ++ "more" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // `~/page.htm` with the tmp dir standing in for the home.
    var diag: Diag = .{};
    const page = try readPath(io, a, path_buf[0..n], "~/page.htm", &diag);
    try std.testing.expectEqualStrings("Saved", page.title);
    try std.testing.expectEqualStrings("one", page.text);

    const blob = try std.fs.path.join(std.testing.allocator, &.{ path_buf[0..n], "blob.bin" });
    defer std.testing.allocator.free(blob);
    var diag2: Diag = .{};
    try std.testing.expectError(error.AiFailed, readPath(io, a, "/home/testing", blob, &diag2));
    try std.testing.expectEqualStrings("That file looks binary: summaries read text documents (Markdown, code, logs).", diag2.message);

    var diag3: Diag = .{};
    try std.testing.expectError(error.AiFailed, readPath(io, a, "/home/testing", try std.fmt.allocPrint(a, "{s}/gone.md", .{path_buf[0..n]}), &diag3));
    try std.testing.expectEqualStrings("That file doesn't exist on this machine: check the path.", diag3.message);
}

test "image requests refuse private redirects and cap responses and wait time" {
    const Server = struct {
        fn reply(io: std.Io, server: *std.Io.net.Server, response: []const u8) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var input: [8192]u8 = undefined;
            var reader = stream.reader(io, &input);
            while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
            if (response.len > 0) {
                var output: [256]u8 = undefined;
                var writer = stream.writer(io, &output);
                try writer.interface.writeAll(response);
                try writer.interface.flush();
            } else {
                _ = try reader.interface.discardRemaining();
            }
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const ip = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try ip.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/image.png", .{server.socket.address.getPort()});
    const cases = [_]struct { response: []const u8, status: ?std.http.Status, body: []const u8, issue: []const u8 = "" }{
        .{ .response = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n", .status = null, .body = "", .issue = "redirected to a local or private address" },
        .{ .response = "HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\nnope", .status = .not_found, .body = "" },
        .{ .response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 10\r\n\r\n0123456789", .status = .ok, .body = "01234" },
        .{ .response = "", .status = null, .body = "", .issue = "timed out" },
    };
    for (cases) |item| {
        var pending = try io.concurrent(Server.reply, .{ io, &server, item.response });
        defer _ = pending.cancel(io) catch {};
        var sink: std.Io.Writer.Allocating = .init(a);
        var diag: Diag = .{};
        const result = fetch(io, gpa, a, .{ .url = url, .sink = &sink.writer, .options = .{
            .public_only = true,
            .image = true,
            .test_loopback_first_hop = true,
            .limit = 5,
            .timeout_ms = if (item.response.len == 0) 100 else 2000,
        } }, &diag);
        if (item.status) |status| {
            const received = try result;
            try std.testing.expectEqual(status, received.status);
            if (status == .ok) try std.testing.expectEqualStrings("text/plain", received.mime);
        } else {
            try std.testing.expectError(error.AiFailed, result);
            try std.testing.expect(std.mem.indexOf(u8, diag.message, item.issue) != null);
        }
        try std.testing.expectEqualStrings(item.body, sink.written());
        try pending.await(io);
    }
}
