//! One HTTP exchange that can be ended at any moment: timeout and cancellation
//! polling for a request raced with std.Io.Select, and a fetch that survives it.
const std = @import("std");

pub fn Wait(comptime Cancellation: type, comptime isCancelled: fn (Cancellation) bool) type {
    return struct {
        pub fn run(io: std.Io, ms: u32, cancellation: ?Cancellation) bool {
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + ms;
            while (true) {
                if (cancellation) |ticket| if (isCancelled(ticket)) return true;
                const remaining = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
                if (remaining <= 0) return false;
                io.sleep(.fromMilliseconds(if (cancellation == null) remaining else @min(remaining, 50)), .awake) catch return false;
            }
        }
    };
}

pub const Options = struct {
    url: []const u8,
    method: std.http.Method,
    payload: ?[]const u8 = null,
    headers: std.http.Client.Request.Headers = .{},
    /// Gets the body, uncompressed (the request asks for no compression).
    sink: *std.Io.Writer,
};

/// `std.http.Client.fetch` for one request. The standard one panics when the
/// connection ends in the middle of a body (cancelled, or the server gone):
/// it takes for granted a `bodyErr` that only malformed chunks set.
pub fn fetch(client: *std.http.Client, options: Options) !std.http.Status {
    var headers = options.headers;
    headers.accept_encoding = .{ .override = "identity" };
    var redirects: [8 * 1024]u8 = undefined;
    var req = try client.request(options.method, try std.Uri.parse(options.url), .{
        .keep_alive = false,
        .headers = headers,
        .redirect_behavior = if (options.payload == null) @enumFromInt(3) else .unhandled,
    });
    defer req.deinit();
    if (options.payload) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        if (req.connection) |connection| try connection.flush();
    } else try req.sendBodiless();
    var response = try req.receiveHead(&redirects);
    if (response.head.content_encoding != .identity) return error.UnsupportedCompressionMethod;
    var transfer: [64]u8 = undefined;
    _ = response.reader(&transfer).streamRemaining(options.sink) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    try options.sink.flush();
    switch (req.reader.state) {
        // Fewer bytes than announced came before the end.
        .body_remaining_content_length => |left| if (left > 0) return error.HttpBodyTruncated,
        else => {},
    }
    return response.head.status;
}

/// Answers one request with `reply`; then hangs up, or keeps the connection
/// open until it is cancelled.
const TestServer = struct {
    listening: std.Io.net.Server,
    url_buf: [64]u8 = undefined,

    fn init(io: std.Io) !TestServer {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listening = try address.listen(io, .{}) };
    }

    fn url(self: *TestServer) ![]const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}/", .{self.listening.socket.address.getPort()});
    }

    fn run(self: *TestServer, io: std.Io, reply: []const u8, hold: bool) !void {
        const stream = try self.listening.accept(io);
        defer stream.close(io);
        var in: [2048]u8 = undefined;
        var reader = stream.reader(io, &in);
        // The request's head: up to the blank line.
        while (std.mem.trim(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n").len > 0) {}
        var out: [256]u8 = undefined;
        var writer = stream.writer(io, &out);
        try writer.interface.writeAll(reply);
        try writer.interface.flush();
        if (hold) try io.sleep(.fromSeconds(30), .awake);
    }
};

test "an answer cut short is an error, a whole one is not" {
    const io = std.testing.io;
    var server = try TestServer.init(io);
    defer server.listening.deinit(io);
    for ([_]struct { []const u8, bool }{
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhalf", true },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n40\r\nhalf", true },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nfull", false },
        .{ "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nfull\r\n0\r\n\r\n", false },
    }) |case| {
        const reply, const cut = case;
        var serving = try io.concurrent(TestServer.run, .{ &server, io, reply, false });
        defer serving.cancel(io) catch {};
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer body.deinit();
        const result = fetch(&client, .{ .url = try server.url(), .method = .GET, .sink = &body.writer });
        if (cut) try std.testing.expect(std.meta.isError(result)) else try std.testing.expectEqual(.ok, try result);
    }
}

test "a request cancelled in the middle of its answer ends without a panic" {
    const io = std.testing.io;
    var server = try TestServer.init(io);
    defer server.listening.deinit(io);
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhalf",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nhalf\r\n",
        "",
    }) |reply| {
        var serving = try io.concurrent(TestServer.run, .{ &server, io, reply, true });
        defer serving.cancel(io) catch {};
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer body.deinit();
        const Task = struct {
            fn run(c: *std.http.Client, options: Options) anyerror!std.http.Status {
                return fetch(c, options);
            }
        };
        var asking = try io.concurrent(Task.run, .{ &client, Options{ .url = try server.url(), .method = .POST, .payload = "{}", .sink = &body.writer } });
        try io.sleep(.fromMilliseconds(150), .awake);
        try std.testing.expect(std.meta.isError(asking.cancel(io)));
    }
}
