//! Local OpenAI-compatible transcription server (optional), as in the Tauri
//! GhostPen: other local tools (e.g. an agent that receives voice notes)
//! transcribe through GhostPen's own whisper model instead of running a
//! second one.
//!
//! It is also the model service (`model_server.zig`): chat, vision and
//! embeddings from the built-in models, for other local apps (GhostReel).
//!
//! On by default, on what Settings → Model & speech service says
//! (`127.0.0.1:8771`: this machine only); `GHOSTPEN_MODEL_SERVER=0` turns it
//! off, `GHOSTPEN_STT_BIND` overrides the setting. `GHOSTPEN_STT_SERVER=1`
//! (as before) also loads the whisper model at startup. It serves:
//!
//! - `POST /v1/audio/transcriptions`: the OpenAI Whisper API shape: a
//!   multipart `file` (any format ffmpeg reads), optional `language` and
//!   `response_format`: `json` (default, `{"text": …}`), `text` (the raw
//!   transcript), `verbose_json` (plus language, duration and timestamped
//!   `segments: [{id, start, end, text}]`), `srt`, `vtt`.
//! - `POST /v1/audio/speech`: the OpenAI speech API shape, with GhostPen's
//!   Kokoro voice: a JSON body `{"input", "voice"?, "response_format"?,
//!   "speed"?, "model"?}` plus `"lang"?` (an espeak language or a translate
//!   target; guessed from the text when absent). `voice` is a GhostPen voice
//!   id (`af_heart`, `ef_dora`) or a cloned voice's (a recording in the
//!   voices folder, read by Qwen3-TTS); "auto", an OpenAI name (`alloy`) or
//!   any other id means the language's voice. The answer is the audio, not
//!   played: `audio/wav` (`response_format` `wav`, the default) or
//!   `audio/pcm` (`pcm`: raw s16le mono, 24 kHz); mp3, opus, aac and flac
//!   are refused with a 400. It takes its turn behind what is being read
//!   aloud, and a reading started meanwhile waits for it.
//! - `POST /speak`: GhostPen's own (`ghostpen say`): reads it aloud here.
//! - `GET /v1/models`: the served model and these capabilities.
//! - `GET /health`: `ok`.
//! - `GET /metrics`: the built-in model's performance counters (tokens,
//!   wall-clock and tok/s of the totals, the last request and the running
//!   one; model_server.zig).
//!
//! The model is `GHOSTPEN_STT_MODEL`, else Settings → Captions (read per
//! request); `GHOSTPEN_STT_LANGUAGE` is the default language (`auto`). It
//! shares the resident model and its lock with captions and dictation, so a
//! voice note never loads a second copy into GPU memory. Audio is decoded by
//! `ffmpeg`, which must be installed.

const std = @import("std");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const models = @import("models.zig");
const model_server = @import("model_server.zig");
const tts = @import("tts.zig");
const wav = @import("wav.zig");

const log = std.log.scoped(.stt_server);
const gpa = oriel.gpa;

/// Uploads larger than this are refused (an hour of opus is ~30 MB).
const max_body = 200 * 1024 * 1024;

const Config = struct {
    model_override: ?[]const u8,
    language: []const u8,
};

var config: Config = .{ .model_override = null, .language = "auto" };

var env_map: *const std.process.Environ.Map = undefined;
/// Whisper loaded at startup (GHOSTPEN_STT_SERVER=1), else on the first request.
var preload = false;
/// The listening port, and whether the bind address is loopback (then only
/// loopback Host names are served: `hostAllowed`).
var bind_port: u16 = 8771;
var bind_loopback = true;

/// Start the server (see the top of the file). Never fails: problems are logged.
pub fn maybeStart(io: std.Io, env: *const std.process.Environ.Map) void {
    env_map = env;
    const stt_flag = if (env.get("GHOSTPEN_STT_SERVER")) |f| std.mem.eql(u8, f, "1") else false;
    const off = if (env.get("GHOSTPEN_MODEL_SERVER")) |f| std.mem.eql(u8, f, "0") else false;
    if (off and !stt_flag) return;
    preload = stt_flag;
    // Where it listens: GHOSTPEN_STT_BIND overrides, else Settings →
    // Model & speech service (host:port; this machine only by default).
    const bind: []const u8 = if (env.get("GHOSTPEN_STT_BIND")) |b|
        (gpa.dupe(u8, b) catch return)
    else blk: {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const s = services.context.?.shared.get(io, arena.allocator()) catch break :blk (gpa.dupe(u8, "127.0.0.1:8771") catch return);
        break :blk std.fmt.allocPrint(gpa, "{s}:{d}", .{ s.server.host, s.server.port }) catch return;
    };
    config = .{
        .model_override = if (env.get("GHOSTPEN_STT_MODEL")) |m| (if (std.mem.trim(u8, m, " ").len > 0) gpa.dupe(u8, m) catch null else null) else null,
        .language = gpa.dupe(u8, env.get("GHOSTPEN_STT_LANGUAGE") orelse "auto") catch "auto",
    };
    const address = parseBind(bind) catch {
        defer gpa.free(bind);
        log.warn("invalid GHOSTPEN_STT_BIND \"{s}\": not starting", .{bind});
        return;
    };
    bind_port = address.getPort();
    bind_loopback = isLoopback(address);
    const t = std.Thread.spawn(.{}, serve, .{ io, address, bind }) catch |err| {
        gpa.free(bind);
        log.warn("can't start: {s}", .{@errorName(err)});
        return;
    };
    t.detach();
}

/// `host:port` (IPv4 or `[ipv6]:port`).
fn parseBind(bind: []const u8) !std.Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, bind, ':') orelse return error.InvalidBind;
    const port = try std.fmt.parseInt(u16, bind[colon + 1 ..], 10);
    var host = bind[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    return std.Io.net.IpAddress.parse(host, port);
}

fn isLoopback(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.eql(u8, &a.bytes, &(.{0} ** 15 ++ .{1})),
    };
}

/// The model the server was started with (GHOSTPEN_STT_MODEL), if any.
pub fn modelOverride() ?[]const u8 {
    return config.model_override;
}

/// The model to serve now: the override, else the live captions setting.
fn currentModel(arena: std.mem.Allocator) []const u8 {
    if (config.model_override) |m| return m;
    const s = services.context.?.shared.get(services.io(), arena) catch return "base";
    return s.captions.model;
}

fn serve(io: std.Io, address: std.Io.net.IpAddress, bind: []const u8) void {
    defer gpa.free(bind);
    // GHOSTPEN_STT_SERVER=1: load the model first so the first request isn't
    // slow; not downloaded: don't serve (every request would fail).
    if (preload) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const model = currentModel(arena.allocator());
        models.ensure(io, gpa, model) catch |err| {
            log.warn("can't load the whisper model \"{s}\" ({s}): not starting (download it in Settings → Live Captions)", .{ model, @errorName(err) });
            return;
        };
        log.info("listening on http://{s} (model {s})", .{ bind, model });
    }
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        log.warn("can't listen on {s}: {s}", .{ bind, @errorName(err) });
        return;
    };
    defer server.deinit(io);
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        // Other apps connect over loopback whatever the bind address.
        const url = std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}", .{address.getPort()}) catch return;
        model_server.writeDiscovery(io, env_map, url, currentModel(arena.allocator()));
        log.info("model service on http://{s}", .{bind});
    }
    if (std.Thread.spawn(.{}, watchConnections, .{io})) |t| t.detach() else |err| log.warn("no read timeouts ({s})", .{@errorName(err)});
    while (true) {
        const stream = server.accept(io) catch |err| {
            log.warn("accept: {s}", .{@errorName(err)});
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            continue;
        };
        const conn = claimConnection(io, stream) orelse {
            refuseConnection(io, stream);
            continue;
        };
        const t = std.Thread.spawn(.{}, handleConnection, .{ io, conn }) catch {
            releaseConnection(io, conn);
            continue;
        };
        t.detach();
    }
}

/// Connections served at once (a thread each, and a transcription's upload
/// can hold hundreds of MB): more get a 503.
const max_connections = 16;
/// A client this slow to send a request's head (or the next one on a
/// kept-alive connection), or its body, is cut off: a stalled peer would
/// hold its slot forever. Not while the model works on the answer.
const head_timeout_ms = 30_000;
const body_timeout_ms = 5 * 60_000;

const Connection = struct {
    stream: std.Io.net.Stream = undefined,
    used: bool = false,
    /// While reading from the client: when to give up (awake clock, ms); 0
    /// otherwise.
    deadline_ms: std.atomic.Value(i64) = .init(0),
};

/// Guards `used` and `stream`: the watchdog never shuts down a closed (or
/// reused) socket.
var conns_mutex: std.Io.Mutex = .init;
var conns: [max_connections]Connection = @splat(.{});
threadlocal var this_conn: ?*Connection = null;

fn claimConnection(io: std.Io, stream: std.Io.net.Stream) ?*Connection {
    conns_mutex.lockUncancelable(io);
    defer conns_mutex.unlock(io);
    for (&conns) |*c| if (!c.used) {
        c.* = .{ .stream = stream, .used = true };
        return c;
    };
    return null;
}

fn releaseConnection(io: std.Io, conn: *Connection) void {
    {
        conns_mutex.lockUncancelable(io);
        defer conns_mutex.unlock(io);
        conn.used = false;
        conn.deadline_ms.store(0, .release);
    }
    conn.stream.close(io);
}

fn refuseConnection(io: std.Io, stream: std.Io.net.Stream) void {
    defer stream.close(io);
    const body = "busy: too many connections, retry later";
    const response = std.fmt.comptimePrint("HTTP/1.1 503 Service Unavailable\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ body.len, body });
    var buf: [256]u8 = undefined;
    var w = stream.writer(io, &buf);
    w.interface.writeAll(response) catch return;
    w.interface.flush() catch {};
}

/// This thread's connection reads from the client for at most `ms` from now
/// (0: not reading, no deadline).
fn readingFor(io: std.Io, ms: i64) void {
    const conn = this_conn orelse return;
    conn.deadline_ms.store(if (ms == 0) 0 else std.Io.Clock.awake.now(io).toMilliseconds() + ms, .release);
}

/// Shuts down the sockets past their read deadline: the blocked read ends
/// (EOF) and the thread closes the connection. A socket receive timeout
/// (SO_RCVTIMEO) would make Zig's reader see EAGAIN, a panic in debug
/// builds, and Windows has no posix setsockopt.
fn watchConnections(io: std.Io) void {
    while (true) {
        io.sleep(.fromSeconds(1), .awake) catch return;
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        conns_mutex.lockUncancelable(io);
        defer conns_mutex.unlock(io);
        for (&conns) |*c| {
            if (!c.used) continue;
            const deadline = c.deadline_ms.load(.acquire);
            if (deadline == 0 or now < deadline) continue;
            c.deadline_ms.store(0, .release);
            c.stream.shutdown(io, .both) catch {};
        }
    }
}

fn handleConnection(io: std.Io, conn: *Connection) void {
    defer releaseConnection(io, conn);
    this_conn = conn;
    defer this_conn = null;
    var in_buf: [16 * 1024]u8 = undefined;
    var out_buf: [16 * 1024]u8 = undefined;
    var reader = conn.stream.reader(io, &in_buf);
    var writer = conn.stream.writer(io, &out_buf);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    while (true) {
        readingFor(io, head_timeout_ms);
        var request = http.receiveHead() catch return;
        readingFor(io, 0);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        handle(io, arena.allocator(), &request) catch return;
        if (!request.head.keep_alive) return;
    }
}

/// Transcriptions running or waiting for the model.
var active: std.atomic.Value(u32) = .init(0);
const max_active = 2;
/// Chat and embedding requests running or queued for their runner (one
/// runs at a time; each waiting one holds its body and a connection).
var chat_queued: std.atomic.Value(u32) = .init(0);
/// Sayings waiting for the voice (POST /speak, `ghostpen say`).
var speak_queued: std.atomic.Value(u32) = .init(0);
var embed_queued: std.atomic.Value(u32) = .init(0);
/// Speech requests waiting for the voice (POST /v1/audio/speech).
var speech_queued: std.atomic.Value(u32) = .init(0);
const max_queued = 4;

const Reply = model_server.Reply;

fn textReply(status: std.http.Status, message: []const u8) Reply {
    return .{ .status = status, .body = message, .content_type = "text/plain; charset=utf-8" };
}

/// One more request on `counter`, unless `max` are already there.
fn admit(counter: *std.atomic.Value(u32), max: u32) bool {
    if (counter.fetchAdd(1, .acq_rel) < max) return true;
    _ = counter.fetchSub(1, .acq_rel);
    return false;
}

const GetRoute = enum { health, models, props, slots, metrics };
const get_routes = std.StaticStringMap(GetRoute).initComptime(.{
    .{ "/health", .health },
    .{ "/v1/models", .models },
    .{ "/props", .props },
    .{ "/slots", .slots },
    .{ "/metrics", .metrics },
});

const PostRoute = enum { unload, embeddings, chat, speak, speech, transcriptions };
const post_routes = std.StaticStringMap(PostRoute).initComptime(.{
    .{ "/unload", .unload },
    .{ "/v1/embeddings", .embeddings },
    .{ "/v1/chat/completions", .chat },
    .{ "/speak", .speak },
    .{ "/v1/audio/speech", .speech },
    .{ "/v1/audio/transcriptions", .transcriptions },
});

fn handle(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request) !void {
    // A bodyless POST without a length must close so respond doesn't wait for EOF.
    if (request.head.method.requestHasBody() and request.head.content_length == null and request.head.transfer_encoding == .none)
        request.head.keep_alive = false;
    const path = if (std.mem.indexOfScalar(u8, request.head.target, '?')) |q| request.head.target[0..q] else request.head.target;
    const reply = if (refusal(request)) |r| blk: {
        request.head.keep_alive = false; // its body is unread
        break :blk r;
    } else (try dispatch(io, arena, request, path)) orelse return; // streamed
    try request.respond(reply.body, .{
        .status = reply.status,
        .keep_alive = request.head.keep_alive,
        .extra_headers = &.{.{ .name = "content-type", .value = reply.content_type }},
    });
}

fn dispatch(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request, path: []const u8) !?Reply {
    switch (request.head.method) {
        .GET => if (get_routes.get(path)) |route| return switch (route) {
            .health => textReply(.ok, "ok"),
            .models => .{ .body = try modelsBody(arena) },
            .props => try model_server.propsReply(arena),
            .slots => try model_server.slotsReply(arena),
            .metrics => try model_server.metricsReply(io, arena),
        },
        .POST => if (post_routes.get(path)) |route| return postReply(io, arena, request, route),
        else => {},
    }
    return textReply(.not_found, "not found");
}

const Queue = struct {
    counter: *std.atomic.Value(u32),
    busy_message: []const u8,
};

fn requestQueue(route: PostRoute) ?Queue {
    return switch (route) {
        .embeddings => .{ .counter = &embed_queued, .busy_message = "busy: too many embedding requests waiting, retry later" },
        .chat => .{ .counter = &chat_queued, .busy_message = "busy: too many chat requests waiting, retry later" },
        .speak => .{ .counter = &speak_queued, .busy_message = "busy: too much waiting to be said, retry later" },
        .speech => .{ .counter = &speech_queued, .busy_message = "busy: too many speech requests waiting, retry later" },
        .unload, .transcriptions => null,
    };
}

fn postReply(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request, route: PostRoute) !?Reply {
    if (route == .transcriptions) return try transcribeRequest(io, arena, request);
    const queue = requestQueue(route);
    if (queue) |q| {
        if (!admit(q.counter, max_queued)) return busy(arena, request, q.busy_message);
    }
    defer if (queue) |q| {
        _ = q.counter.fetchSub(1, .acq_rel);
    };
    const body = switch (try readJsonBody(io, arena, request)) {
        .data => |data| data,
        .refused => |reply| return reply,
    };
    return switch (route) {
        .unload => try model_server.unloadReply(io, arena, body),
        .embeddings => try model_server.embeddingsReply(io, arena, body),
        .chat => try model_server.chatReply(io, arena, request, body),
        .speak => try speakReply(arena, body),
        .speech => try speechReply(arena, body),
        .transcriptions => unreachable,
    };
}

fn transcribeRequest(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request) !Reply {
    // Each queued upload and its PCM can hold hundreds of MB.
    if (!admit(&active, max_active)) {
        request.head.keep_alive = false;
        return textReply(.service_unavailable, "busy: too many transcriptions at once, retry later");
    }
    defer _ = active.fetchSub(1, .acq_rel);
    return transcriptionReply(io, arena, request) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => textReply(.internal_server_error, @errorName(err)),
    };
}

test "HTTP route matching preserves methods and exact paths" {
    try std.testing.expectEqual(GetRoute.models, get_routes.get("/v1/models").?);
    try std.testing.expect(post_routes.get("/v1/models") == null);
    try std.testing.expect(get_routes.get("/v1/models/") == null);
    try std.testing.expectEqual(PostRoute.transcriptions, post_routes.get("/v1/audio/transcriptions").?);
}

/// A 503 before the body is read (the connection closes).
/// POST /speak {"input": "...", "lang"?, "voice"?, "model"?}: read it aloud
/// on this computer with the built-in voice, after what's already being
/// said; answers once it's done. GhostPen's own (not OpenAI's
/// /v1/audio/speech, which returns the audio instead of playing it).
fn speakReply(arena: std.mem.Allocator, body: []const u8) !Reply {
    const Args = struct { input: []const u8 = "", text: []const u8 = "", lang: []const u8 = "", voice: []const u8 = "", model: []const u8 = "" };
    const a = std.json.parseFromSliceLeaky(Args, arena, body, .{ .ignore_unknown_fields = true }) catch
        return model_server.errorReply(.bad_request, "expected {\"input\": \"text to say\"}", arena);
    const text = std.mem.trim(u8, if (a.input.len > 0) a.input else a.text, " \t\r\n");
    if (text.len == 0) return model_server.errorReply(.bad_request, "nothing to say: \"input\" is empty", arena);
    const r = tts.sayQueued(gpa, .{ .text = text, .lang = a.lang, .voice = a.voice, .model = a.model }) catch |err| {
        log.warn("speak: {s}", .{@errorName(err)});
        return model_server.errorReply(.service_unavailable, if (err == error.NoDataDir) "GhostPen has no voice here" else tts.speakMessage(err), arena);
    };
    defer {
        gpa.free(r.voice);
        gpa.free(r.lang);
        gpa.free(r.backend);
    }
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{ .voice = r.voice, .lang = r.lang, .seconds = r.audio_s }, .{}) };
}

/// The longest `input` of a speech request: the voice is shared with the
/// readings in the windows, which wait while it works.
const max_speech_input = 50_000;

/// The `response_format`s a speech request may ask for (`/v1/models` lists them).
const speech_formats = .{ "wav", "pcm" };

/// A GhostPen voice id from OpenAI's `voice`: the id itself when the catalog
/// has it or it is a cloned voice, else "" (the language's voice): "auto",
/// `alloy`, `nova`...
fn speechVoice(name: []const u8) []const u8 {
    const v = std.mem.trim(u8, name, " \t\r\n");
    return if (tts.knownVoice(v)) v else "";
}

/// POST /v1/audio/speech: OpenAI's speech API on GhostPen's voice. The audio
/// comes back as the body; nothing is played.
fn speechReply(arena: std.mem.Allocator, body: []const u8) !Reply {
    const Args = struct {
        model: ?[]const u8 = null,
        input: ?[]const u8 = null,
        voice: ?[]const u8 = null,
        response_format: ?[]const u8 = null,
        speed: ?f32 = null,
        lang: ?[]const u8 = null,
    };
    const a = std.json.parseFromSliceLeaky(Args, arena, body, .{ .ignore_unknown_fields = true }) catch
        return model_server.errorReply(.bad_request, "expected {\"input\": \"text to say\", \"voice\"?, \"response_format\"?: \"wav\"|\"pcm\", \"speed\"?}", arena);
    const text = std.mem.trim(u8, a.input orelse "", " \t\r\n");
    if (text.len == 0) return model_server.errorReply(.bad_request, "nothing to say: \"input\" is empty", arena);
    if (text.len > max_speech_input) return model_server.errorReply(.payload_too_large, "\"input\" is too long (50000 bytes at most)", arena);
    const format = try std.ascii.allocLowerString(arena, std.mem.trim(u8, a.response_format orelse "", " "));
    const pcm = std.mem.eql(u8, format, "pcm");
    if (format.len > 0 and !pcm and !std.mem.eql(u8, format, "wav")) {
        const message = try std.fmt.allocPrint(arena, "unsupported response_format \"{s}\": GhostPen answers only wav or pcm (raw 16-bit mono PCM)", .{format});
        return model_server.errorReply(.bad_request, message, arena);
    }
    const speed = a.speed orelse 1.0;
    if (!(speed >= 0.25 and speed <= 4.0)) return model_server.errorReply(.bad_request, "\"speed\" must be between 0.25 and 4", arena);
    // The OpenAI model names ("tts-1") mean nothing here; a Kokoro model id does.
    const model = if (a.model) |m| (if (tts.knownModel(m)) m else "") else "";

    return synthesizeSpeech(arena, .{
        .text = text,
        .lang = std.mem.trim(u8, a.lang orelse "", " "),
        .voice = speechVoice(a.voice orelse ""),
        .model = model,
        .speed = speed,
    }, pcm);
}

fn synthesizeSpeech(arena: std.mem.Allocator, req: tts.Request, pcm: bool) !Reply {
    const audio = tts.synthesize(gpa, req, .log) catch |err| {
        log.warn("speech: {s}", .{@errorName(err)});
        return switch (err) {
            error.NothingToSay => model_server.errorReply(.bad_request, tts.speakMessage(err), arena),
            error.OutOfMemory => err,
            else => model_server.errorReply(.service_unavailable, if (err == error.NoDataDir) "GhostPen has no voice here" else tts.speakMessage(err), arena),
        };
    };
    defer audio.deinit(gpa);
    if (pcm) return .{ .body = try wav.encodePcm16(arena, audio.samples), .content_type = "audio/pcm" };
    return .{ .body = try wav.encodeMono(arena, audio.samples, audio.rate), .content_type = "audio/wav" };
}

fn busy(arena: std.mem.Allocator, request: *std.http.Server.Request, message: []const u8) Reply {
    request.head.keep_alive = false;
    return model_server.errorReply(.service_unavailable, message, arena);
}

/// A reply refusing what a web page could send: this service has no
/// authentication, so it must not answer a browser.
fn refusal(request: *const std.http.Server.Request) ?Reply {
    var host: ?[]const u8 = null;
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        // Browsers send Origin on cross-site POSTs (and fetches); native
        // clients (GhostReel, curl, the OpenAI SDKs) don't, and GhostPen's own
        // UI never calls this server.
        if (std.ascii.eqlIgnoreCase(h.name, "origin")) return textReply(.forbidden, "forbidden: browser requests aren't served");
        if (std.ascii.eqlIgnoreCase(h.name, "host")) host = h.value;
    }
    if (!hostAllowed(host, bind_port, bind_loopback)) return textReply(.forbidden, "forbidden: unexpected Host");
    return null;
}

/// Whether a request's Host names this server. Bound to loopback, only
/// loopback names: a page whose DNS name was rebound to 127.0.0.1 sends its
/// own. Bound to the network, any (the clients use whatever address
/// reaches it; `refusal` still turns browsers away). No Host (HTTP/1.0):
/// not a browser.
fn hostAllowed(host: ?[]const u8, port: u16, loopback: bool) bool {
    if (!loopback) return true;
    const h = std.mem.trim(u8, host orelse return true, " \t");
    // `name:port`, or the name alone when the port is HTTP's default.
    var name = h;
    var host_port: u16 = 80;
    if (std.mem.lastIndexOfScalar(u8, h, ':')) |i| {
        // Not inside a bare IPv6 address (`[::1]` has colons of its own).
        if (std.mem.endsWith(u8, h[0..i], "]") or std.mem.indexOfScalar(u8, h[0..i], ':') == null) {
            name = h[0..i];
            host_port = std.fmt.parseInt(u16, h[i + 1 ..], 10) catch return false;
        }
    }
    if (host_port != port) return false;
    return std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.eql(u8, name, "127.0.0.1") or std.mem.eql(u8, name, "[::1]");
}

const Body = union(enum) { data: []const u8, refused: Reply };

/// A JSON request body (chat requests carry base64 images: up to 40 MB),
/// or the reply refusing it (the connection then closes: its body may be
/// unread).
fn readJsonBody(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request) !Body {
    const limit = 40 * 1024 * 1024;
    // No length and not chunked: HTTP says there's no body (don't wait for one).
    if (request.head.content_length == null and request.head.transfer_encoding == .none) return .{ .data = "" };
    if (request.head.content_length == 0) return .{ .data = "" };
    // A browser can POST text/plain anywhere without asking first; JSON
    // needs its preflight, which this server never grants.
    const json = if (request.head.content_type) |ct| std.ascii.startsWithIgnoreCase(std.mem.trim(u8, ct, " "), "application/json") else false;
    // Until it's all read, a refusal closes the connection.
    const keep_alive = request.head.keep_alive;
    request.head.keep_alive = false;
    if (!json) return .{ .refused = model_server.errorReply(.unsupported_media_type, "expected Content-Type: application/json", arena) };
    if (request.head.content_length) |len| if (len > limit) return .{ .refused = model_server.errorReply(.payload_too_large, "the body is too large (40 MB at most)", arena) };
    readingFor(io, body_timeout_ms);
    defer readingFor(io, 0);
    var body_buf: [64 * 1024]u8 = undefined;
    const r = request.readerExpectContinue(&body_buf) catch return .{ .refused = model_server.errorReply(.bad_request, "can't read the body", arena) };
    const body = r.allocRemaining(arena, .limited(limit)) catch |err| return switch (err) {
        error.OutOfMemory => err,
        error.StreamTooLong => .{ .refused = model_server.errorReply(.payload_too_large, "the body is too large (40 MB at most)", arena) },
        else => .{ .refused = model_server.errorReply(.bad_request, "can't read the body", arena) },
    };
    request.head.keep_alive = keep_alive;
    return .{ .data = body };
}

/// The whisper model first (clients read its `segments` capability from the
/// first entry), then the built-in chat and embedding models.
fn modelsBody(arena: std.mem.Allocator) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &w.writer };
    try js.beginObject();
    try js.objectField("object");
    try js.write("list");
    try js.objectField("data");
    try js.beginArray();
    try js.write(.{
        .id = currentModel(arena),
        .object = "model",
        .owned_by = "ghostpen",
        .capabilities = .{
            .response_formats = .{ "json", "text", "verbose_json", "srt", "vtt" },
            .segments = true,
            // POST /v1/audio/speech
            .speech_formats = speech_formats,
        },
    });
    for (try model_server.modelEntries(arena)) |e| try js.write(e);
    try js.endArray();
    try js.endObject();
    return w.written();
}

fn badRequest(message: []const u8) Reply {
    return .{ .status = .bad_request, .body = message, .content_type = "text/plain; charset=utf-8" };
}

fn transcriptionReply(io: std.Io, arena: std.mem.Allocator, request: *std.http.Server.Request) !Reply {
    // Until the body is all read, a refusal closes the connection.
    const keep_alive = request.head.keep_alive;
    request.head.keep_alive = false;
    const content_type = request.head.content_type orelse return textReply(.unsupported_media_type, "expected multipart/form-data");
    // The head points into the connection's read buffer, which reading the
    // body reuses: copy what's needed first.
    const boundary = try arena.dupe(u8, multipartBoundary(content_type) orelse return textReply(.unsupported_media_type, "expected multipart/form-data"));
    if (request.head.content_length) |len| if (len > max_body) return textReply(.payload_too_large, "the upload is too large");
    const body = blk: {
        // The deadline covers the upload, not the transcription.
        readingFor(io, body_timeout_ms);
        defer readingFor(io, 0);
        var body_buf: [64 * 1024]u8 = undefined;
        const body_reader = request.readerExpectContinue(&body_buf) catch return badRequest("can't read the body");
        break :blk body_reader.allocRemaining(arena, .limited(max_body)) catch |err| return switch (err) {
            error.OutOfMemory => err,
            error.StreamTooLong => textReply(.payload_too_large, "the upload is too large"),
            else => badRequest("can't read the body"),
        };
    };
    request.head.keep_alive = keep_alive;

    const upload = try readUpload(arena, body, boundary);
    const data = upload.audio orelse return badRequest("missing 'file' field");
    const samples = decodeToPcm16k(io, arena, data) catch |err| return switch (err) {
        error.OutOfMemory => err,
        error.StreamTooLong => textReply(.payload_too_large, "the audio is too long (3 hours at most)"),
        else => .{
            .status = .bad_request,
            .body = try std.fmt.allocPrint(arena, "audio decode failed: {s} (is ffmpeg installed?)", .{@errorName(err)}),
            .content_type = "text/plain; charset=utf-8",
        },
    };
    const model = currentModel(arena);
    const transcript = try models.transcribeSegments(io, gpa, arena, .{ .id = model, .samples = samples, .language = upload.language });
    const duration = @as(f64, @floatFromInt(samples.len)) / @as(f64, @floatFromInt(models.sample_rate));

    return renderTranscript(arena, transcript, duration, upload.format);
}

const Upload = struct { audio: ?[]const u8, language: []const u8, format: []const u8 };

fn readUpload(arena: std.mem.Allocator, body: []const u8, boundary: []const u8) !Upload {
    var audio: ?[]const u8 = null;
    var language: []const u8 = config.language;
    var format: []const u8 = "json";
    var parts = Multipart{ .body = body, .boundary = boundary };
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, "file")) {
            audio = part.data;
        } else if (std.mem.eql(u8, part.name, "language")) {
            const v = std.mem.trim(u8, part.data, " \t\r\n");
            if (v.len > 0) language = v;
        } else if (std.mem.eql(u8, part.name, "response_format")) {
            const v = std.mem.trim(u8, part.data, " \t\r\n");
            if (v.len > 0) format = try std.ascii.allocLowerString(arena, v);
        }
    }
    return .{ .audio = audio, .language = language, .format = format };
}

fn renderTranscript(arena: std.mem.Allocator, transcript: models.Transcript, duration: f64, format: []const u8) !Reply {
    if (std.mem.eql(u8, format, "text")) return .{ .body = try transcript.text(arena), .content_type = "text/plain; charset=utf-8" };
    if (std.mem.eql(u8, format, "srt")) return .{ .body = try subtitles(arena, transcript.segments, .srt), .content_type = "application/x-subrip" };
    if (std.mem.eql(u8, format, "vtt")) return .{ .body = try subtitles(arena, transcript.segments, .vtt), .content_type = "text/vtt" };
    if (std.mem.eql(u8, format, "verbose_json")) return .{ .body = try verboseJson(arena, transcript, duration) };
    return .{ .body = try std.json.Stringify.valueAlloc(arena, .{ .text = try transcript.text(arena) }, .{}) };
}

/// `multipart/form-data; boundary=XYZ` → `XYZ` (quotes removed).
fn multipartBoundary(content_type: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(std.mem.trim(u8, content_type, " "), "multipart/form-data")) return null;
    var it = std.mem.splitScalar(u8, content_type, ';');
    while (it.next()) |param| {
        const p = std.mem.trim(u8, param, " ");
        if (std.ascii.startsWithIgnoreCase(p, "boundary=")) {
            const v = std.mem.trim(u8, p["boundary=".len..], "\"");
            return if (v.len > 0 and v.len <= 200) v else null;
        }
    }
    return null;
}

/// The parts of a multipart/form-data body.
const Multipart = struct {
    body: []const u8,
    boundary: []const u8,
    pos: usize = 0,

    const Part = struct { name: []const u8, data: []const u8 };

    fn next(self: *Multipart) ?Part {
        var delim_buf: [256]u8 = undefined;
        const delim = std.fmt.bufPrint(&delim_buf, "--{s}", .{self.boundary}) catch return null;
        while (true) {
            const start = std.mem.indexOfPos(u8, self.body, self.pos, delim) orelse return null;
            var p = start + delim.len;
            if (std.mem.startsWith(u8, self.body[p..], "--")) return null; // closing delimiter
            if (std.mem.startsWith(u8, self.body[p..], "\r\n")) p += 2;
            const headers_end = std.mem.indexOfPos(u8, self.body, p, "\r\n\r\n") orelse return null;
            const headers = self.body[p..headers_end];
            const data_start = headers_end + 4;
            var end_buf: [260]u8 = undefined;
            const end_delim = std.fmt.bufPrint(&end_buf, "\r\n--{s}", .{self.boundary}) catch return null;
            const data_end = std.mem.indexOfPos(u8, self.body, data_start, end_delim) orelse return null;
            self.pos = data_end + 2;
            if (partName(headers)) |name| return .{ .name = name, .data = self.body[data_start..data_end] };
        }
    }

    /// `name="…"` from the Content-Disposition header (not `filename="…"`).
    fn partName(headers: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            if (!std.ascii.startsWithIgnoreCase(line, "content-disposition:")) continue;
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, line, from, "name=\"")) |i| : (from = i + 1) {
                if (i == 0 or (line[i - 1] != ' ' and line[i - 1] != ';')) continue;
                const s = i + "name=\"".len;
                const e = std.mem.indexOfScalarPos(u8, line, s, '"') orelse return null;
                return line[s..e];
            }
        }
        return null;
    }
};

/// Any audio ffmpeg reads → 16 kHz mono f32 (what whisper takes).
fn decodeToPcm16k(io: std.Io, arena: std.mem.Allocator, bytes: []const u8) ![]const f32 {
    var tree = try @import("process_tree.zig").spawn(io, .{
        // Only the pipe: an uploaded playlist or concat file can't make
        // ffmpeg open local files or URLs.
        .argv = &.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "pipe", "-i", "pipe:0", "-ar", "16000", "-ac", "1", "-f", "f32le", "pipe:1" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer tree.deinit(io);
    const child = &tree.child;
    // Feed stdin from another thread: ffmpeg's full stdout pipe would
    // otherwise block it while we block on its stdin.
    const Feed = struct {
        fn run(i: std.Io, file: std.Io.File, data: []const u8) void {
            file.writeStreamingAll(i, data) catch {};
            file.close(i);
        }
    };
    const stdin = child.stdin.?;
    child.stdin = null; // closed by the feeder
    const feeder = std.Thread.spawn(.{}, Feed.run, .{ io, stdin, bytes }) catch |err| {
        stdin.close(io);
        tree.stop();
        return err;
    };
    var buf: [64 * 1024]u8 = undefined;
    var r = child.stdout.?.readerStreaming(io, &buf);
    // f32 samples straight into a 4-aligned buffer (no second copy). At most
    // what the whisper runner takes (3 h): longer fails here, not after
    // decoding hours more.
    var pcm: std.array_list.Aligned(u8, .@"4") = .empty;
    r.interface.appendRemainingAligned(arena, .@"4", &pcm, .limited(models.max_samples * @sizeOf(f32))) catch |err| {
        // Kill first: ffmpeg blocked on a full stdout would keep the feeder
        // blocked on its stdin, and the join would never return.
        tree.stop();
        feeder.join();
        return err;
    };
    feeder.join();
    const term = try tree.wait(io, .none);
    if (term != .exited or term.exited != 0) return error.FfmpegFailed;
    const n = pcm.items.len / 4;
    const samples: []f32 = @as([*]f32, @ptrCast(pcm.items.ptr))[0..n];
    if (@import("builtin").cpu.arch.endian() != .little) {
        for (samples) |*s| s.* = @bitCast(@byteSwap(@as(u32, @bitCast(s.*))));
    }
    return samples;
}

fn verboseJson(arena: std.mem.Allocator, t: models.Transcript, duration: f64) ![]const u8 {
    const Seg = struct { id: usize, start: f64, end: f64, text: []const u8 };
    const segs = try arena.alloc(Seg, t.segments.len);
    for (t.segments, segs, 0..) |s, *o, i| o.* = .{ .id = i, .start = s.start, .end = s.end, .text = std.mem.trim(u8, s.text, " \t\r\n") };
    return std.json.Stringify.valueAlloc(arena, .{
        .task = "transcribe",
        .language = t.language,
        .duration = duration,
        .text = try t.text(arena),
        .segments = segs,
    }, .{});
}

const SubtitleFormat = enum { srt, vtt };

fn subtitles(arena: std.mem.Allocator, segments: []const models.Segment, format: SubtitleFormat) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const sep: u8 = if (format == .srt) ',' else '.';
    if (format == .vtt) try w.writeAll("WEBVTT\n\n");
    for (segments, 0..) |seg, i| {
        if (format == .srt) try w.print("{d}\n", .{i + 1});
        try writeTime(w, seg.start, sep);
        try w.writeAll(" --> ");
        try writeTime(w, seg.end, sep);
        try w.print("\n{s}\n\n", .{std.mem.trim(u8, seg.text, " \t\r\n")});
    }
    return out.written();
}

/// `HH:MM:SS<sep>mmm`.
fn writeTime(w: *std.Io.Writer, seconds: f64, sep: u8) !void {
    const ms: u64 = @intFromFloat(@round(@max(seconds, 0) * 1000));
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>3}", .{ ms / 3_600_000, ms % 3_600_000 / 60_000, ms % 60_000 / 1000, sep, ms % 1000 });
}

test subtitles {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const segs = [_]models.Segment{
        .{ .start = 0, .end = 2.5, .text = " Hello there." },
        .{ .start = 3661.04, .end = 3662, .text = " Second line" },
    };
    try std.testing.expectEqualStrings(
        "1\n00:00:00,000 --> 00:00:02,500\nHello there.\n\n2\n01:01:01,040 --> 01:01:02,000\nSecond line\n\n",
        try subtitles(a, &segs, .srt),
    );
    try std.testing.expect(std.mem.startsWith(u8, try subtitles(a, &segs, .vtt), "WEBVTT\n\n00:00:00.000 --> 00:00:02.500\nHello there.\n"));
    const t: models.Transcript = .{ .segments = &segs, .language = "en" };
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try verboseJson(a, t, 3662), .{});
    try std.testing.expectEqualStrings("Hello there. Second line", v.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 1), v.object.get("segments").?.array.items[1].object.get("id").?.integer);
}

test Multipart {
    const body = "--XX\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n" ++
        "--XX\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.ogg\"\r\nContent-Type: audio/ogg\r\n\r\nOGG\x00DATA\r\n" ++
        "--XX\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\ntext\r\n--XX--\r\n";
    var m = Multipart{ .body = body, .boundary = "XX" };
    const a = m.next().?;
    try std.testing.expectEqualStrings("model", a.name);
    const b = m.next().?;
    try std.testing.expectEqualStrings("file", b.name);
    try std.testing.expectEqualStrings("OGG\x00DATA", b.data);
    try std.testing.expectEqualStrings("text", m.next().?.data);
    try std.testing.expect(m.next() == null);
    try std.testing.expectEqualStrings("abc", multipartBoundary("multipart/form-data; boundary=\"abc\"").?);
    try std.testing.expect(multipartBoundary("application/json") == null);
}

test parseBind {
    _ = try parseBind("0.0.0.0:8771");
    _ = try parseBind("[::1]:9000");
    try std.testing.expectError(error.InvalidBind, parseBind("nocolon"));
}

test hostAllowed {
    try std.testing.expect(hostAllowed("127.0.0.1:8771", 8771, true));
    try std.testing.expect(hostAllowed("LocalHost:8771", 8771, true));
    try std.testing.expect(hostAllowed("[::1]:8771", 8771, true));
    try std.testing.expect(hostAllowed(null, 8771, true));
    try std.testing.expect(hostAllowed("localhost", 80, true));
    // DNS rebinding: a page's own name, or the right name on another port.
    try std.testing.expect(!hostAllowed("evil.example:8771", 8771, true));
    try std.testing.expect(!hostAllowed("localhost:9999", 8771, true));
    try std.testing.expect(!hostAllowed("localhost", 8771, true));
    try std.testing.expect(!hostAllowed("[::1]", 8771, true));
    try std.testing.expect(!hostAllowed("127.0.0.1:x", 8771, true));
    // Bound to the network: whatever address the client used.
    try std.testing.expect(hostAllowed("192.168.1.20:8771", 8771, false));
    try std.testing.expect(isLoopback(try parseBind("127.0.0.1:8771")));
    try std.testing.expect(isLoopback(try parseBind("[::1]:8771")));
    try std.testing.expect(!isLoopback(try parseBind("0.0.0.0:8771")));
}

test speechVoice {
    try std.testing.expectEqualStrings("ef_dora", speechVoice("ef_dora"));
    try std.testing.expectEqualStrings("af_heart", speechVoice(" af_heart\n"));
    // OpenAI's names, "auto" and what the catalog lacks: the language's voice.
    try std.testing.expectEqualStrings("", speechVoice("alloy"));
    try std.testing.expectEqualStrings("", speechVoice("auto"));
    try std.testing.expectEqualStrings("", speechVoice("af_sky"));
    try std.testing.expectEqualStrings("", speechVoice(""));
}

test "speechReply refuses what it can't answer before synthesizing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { body: []const u8, status: std.http.Status, needle: []const u8 }{
        .{ .body = "{\"input\":\"Hola\",\"response_format\":\"mp3\"}", .status = .bad_request, .needle = "only wav or pcm" },
        .{ .body = "{\"input\":\"Hola\",\"response_format\":\"Opus\"}", .status = .bad_request, .needle = "only wav or pcm" },
        .{ .body = "{\"input\":\"Hola\",\"response_format\":\"flac\"}", .status = .bad_request, .needle = "\\\"flac\\\"" },
        .{ .body = "{\"input\":\"  \"}", .status = .bad_request, .needle = "\"input\\\" is empty" },
        .{ .body = "{}", .status = .bad_request, .needle = "is empty" },
        .{ .body = "{\"input\":\"Hola\",\"speed\":9}", .status = .bad_request, .needle = "between 0.25 and 4" },
        .{ .body = "{\"input\":\"Hola\",\"speed\":0}", .status = .bad_request, .needle = "between 0.25 and 4" },
        .{ .body = "not json", .status = .bad_request, .needle = "expected" },
        .{ .body = "{\"input\":5}", .status = .bad_request, .needle = "expected" },
    };
    for (cases) |c| {
        const r = try speechReply(a, c.body);
        try std.testing.expectEqual(c.status, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.body, c.needle) != null);
    }
    const big = try a.alloc(u8, max_speech_input + 1);
    @memset(big, 'a');
    const body = try std.fmt.allocPrint(a, "{{\"input\":\"{s}\"}}", .{big});
    try std.testing.expectEqual(std.http.Status.payload_too_large, (try speechReply(a, body)).status);
}
