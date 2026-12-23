//! Research's video mode: getting a YouTube video with the user's own
//! yt-dlp. A link is read down to its 11-character video id, the helper is
//! checked (its version, the options it knows), and one download runs with
//! fixed arguments built from that id: no config, cookies or plugins, one
//! extractor, one video, its own home folder inside the job.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("research_video_types.zig");
const tool = @import("research_video_tool.zig");
const text_cut = @import("text.zig");

const log = std.log.scoped(.research_video);
const Failure = types.Failure;
const Sink = types.Sink;
const Event = types.Event;
const Run = types.Run;
const Error = types.Error;
const max_duration_s = types.max_duration_s;
const max_download_bytes = types.max_download_bytes;
const max_title_bytes = types.max_title_bytes;
const min_ytdlp_version = types.min_ytdlp_version;

// ---- YouTube links ---------------------------------------------------------------------

pub const VideoId = [11]u8;

fn isIdByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn asId(text: []const u8) ?VideoId {
    if (text.len != 11) return null;
    for (text) |c| if (!isIdByte(c)) return null;
    return text[0..11].*;
}

/// True for anything that claims to be a web link (so it is never read as a path).
pub fn isLink(input: []const u8) bool {
    return std.mem.indexOf(u8, input, "://") != null;
}

/// A link's host and what follows it, when it is plain `http(s)://host/...`
/// with no user info and no port; null otherwise.
const Parts = struct { host: []const u8, after: []const u8 };

fn linkParts(input: []const u8) ?Parts {
    const url = std.mem.trim(u8, input, " \t\r\n");
    if (url.len > 2048) return null;
    for (url) |c| if (c <= ' ' or c == 0x7f or c == '\\' or c == '"' or c == '\'') return null;
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://"))
        url["https://".len..]
    else if (std.ascii.startsWithIgnoreCase(url, "http://"))
        url["http://".len..]
    else
        return null;
    const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host = rest[0..host_end];
    // No user info, no port: the host is exactly one of YouTube's.
    if (std.mem.indexOfAny(u8, host, "@:") != null) return null;
    return .{ .host = host, .after = rest[host_end..] };
}

fn isYoutubeHost(host: []const u8) bool {
    for ([_][]const u8{ "youtube.com", "www.youtube.com", "m.youtube.com" }) |h| if (std.ascii.eqlIgnoreCase(host, h)) return true;
    return false;
}

/// The `v=` of a `/watch?...` address (`after` is the path and what follows).
fn watchId(after: []const u8, path_end: usize) ?VideoId {
    if (path_end >= after.len or after[path_end] != '?') return null;
    const query_end = std.mem.indexOfScalar(u8, after, '#') orelse after.len;
    var params = std.mem.splitScalar(u8, after[path_end + 1 .. query_end], '&');
    while (params.next()) |param| {
        if (std.mem.startsWith(u8, param, "v=")) return asId(param[2..]);
    }
    return null;
}

/// The video id of a YouTube video link (`watch?v=`, `youtu.be/`, `shorts/`,
/// with or without `www.`/`m.`); null for anything else: playlists,
/// channels, other hosts, links with credentials or stray characters.
pub fn youtubeId(input: []const u8) ?VideoId {
    const parts = linkParts(input) orelse return null;
    const short = std.ascii.eqlIgnoreCase(parts.host, "youtu.be");
    if (!short and !isYoutubeHost(parts.host)) return null;
    const after = parts.after;
    const path_end = std.mem.indexOfAny(u8, after, "?#") orelse after.len;
    const path = after[0..path_end];
    if (short) return asId(std.mem.trim(u8, path, "/"));
    if (std.mem.startsWith(u8, path, "/shorts/")) return asId(std.mem.trimEnd(u8, path["/shorts/".len..], "/"));
    if (!std.mem.eql(u8, path, "/watch") and !std.mem.eql(u8, path, "/watch/")) return null;
    return watchId(after, path_end);
}

/// The one address yt-dlp is given, and the source's identity.
pub fn youtubeUrl(arena: std.mem.Allocator, id: VideoId) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "https://www.youtube.com/watch?v={s}", .{id[0..]});
}

// ---- the helper: its version and what it can do ----------------------------------------

/// yt-dlp's version is a date: "2026.10.26", nightlies add a fourth part.
pub fn parseVersion(text: []const u8) ?[3]u32 {
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '.');
    var out: [3]u32 = undefined;
    for (&out) |*part| part.* = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
    return out;
}

pub fn versionAtLeast(version: [3]u32, min: [3]u32) bool {
    for (version, min) |have, want| {
        if (have != want) return have > want;
    }
    return true;
}

/// The options every download passes: a yt-dlp without one of them is too old.
const required_flags = [_][]const u8{
    "--ignore-config", "--no-plugin-dirs",  "--no-cookies", "--use-extractors",  "--no-playlist",
    "--match-filters", "--max-filesize",    "--paths",      "--newline",         "--progress-template",
    "--print",         "--write-info-json", "--progress",   "--ffmpeg-location",
};

/// What this yt-dlp can do beyond the required options.
pub const Caps = struct {
    no_remote_components: bool = false,
    js_runtimes: bool = false,
    no_js_runtimes: bool = false,
};

fn hasFlag(help: []const u8, flag: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, help, from, flag)) |at| {
        const end = at + flag.len;
        // A whole option, not the start of a longer one.
        if (end >= help.len or !(std.ascii.isAlphanumeric(help[end]) or help[end] == '-')) return true;
        from = end;
    }
    return false;
}

/// The capabilities in `--help`; null (and the option in `missing`) when a
/// required one isn't there.
pub fn parseCaps(help: []const u8, missing: *[]const u8) ?Caps {
    for (required_flags) |flag| if (!hasFlag(help, flag)) {
        missing.* = flag;
        return null;
    };
    return .{
        .no_remote_components = hasFlag(help, "--no-remote-components"),
        .js_runtimes = hasFlag(help, "--js-runtimes"),
        .no_js_runtimes = hasFlag(help, "--no-js-runtimes"),
    };
}

pub const YtDlpState = enum { ok, missing, outdated };

pub const YtDlp = struct {
    state: YtDlpState = .missing,
    path: []const u8 = "",
    version: []const u8 = "",
    caps: Caps = .{},
    /// What to tell the user when it isn't `ok`.
    message: []const u8 = "",
};

/// The environment yt-dlp gets: where programs are, and `home` as its
/// home, config and cache folders, so nothing of the user's configures it
/// (no yt-dlp config, plugins or cache from their home; no proxies; no
/// PYTHONPATH plugins). `home` needn't exist for a version check.
fn helperEnv(arena: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) error{OutOfMemory}!std.process.Environ.Map {
    var clean = std.process.Environ.Map.init(arena);
    const kept = [_][]const u8{ "PATH", "TMPDIR", "SystemRoot", "SYSTEMROOT", "TEMP", "TMP", "PATHEXT" };
    for (kept) |name| if (env.get(name)) |value| try clean.put(name, value);
    const homes = [_][]const u8{ "HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME" };
    for (homes) |name| try clean.put(name, home);
    try clean.put("LC_ALL", "C.UTF-8");
    return clean;
}

/// A home for yt-dlp's version and help checks: a folder under the temp
/// folder that nobody fills.
fn probeHome(arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}![]const u8 {
    const tmp = env.get("TMPDIR") orelse env.get("TEMP") orelse if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
    return std.fs.path.join(arena, &.{ tmp, "ghostpen-helper-home" });
}

const helper_stopped = "The yt-dlp check was stopped.";

/// One of the checks' runs of yt-dlp; null when it couldn't be started.
fn ask(io: std.Io, arena: std.mem.Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, limits: tool.RunLimits) error{OutOfMemory}!?tool.RunResult {
    return tool.runTool(io, arena, argv, env, limits, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SpawnFailed => null,
    };
}

/// The user's yt-dlp (`override` from Research settings, else PATH), with
/// its version and capabilities checked.
/// `cancel` stops the checks (the result then says so: callers that were
/// cancelled read their flag, not this).
pub fn checkYtDlp(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, override: []const u8, cancel: ?*const std.atomic.Value(bool)) error{OutOfMemory}!YtDlp {
    const path = if (override.len > 0)
        (if (tool.isProgram(io, override)) override else return .{ .message = "The yt-dlp path in Research settings isn't a program." })
    else
        (try tool.findOnPath(io, arena, env, "yt-dlp")) orelse return .{ .message = "yt-dlp isn't installed." };
    var clean = try helperEnv(arena, env, try probeHome(arena, env));
    const limits: tool.RunLimits = .{ .timeout_ms = types.version_timeout_ms, .cancel = cancel, .stdout_limit = 1024 * 1024 };
    const not_started: YtDlp = .{ .path = path, .message = "yt-dlp couldn't be started." };
    // The version alone is asked without `--no-plugin-dirs`: a yt-dlp too
    // old to know it still says how old it is. Its home is empty either way.
    const version_run = (try ask(io, arena, &.{ path, "--ignore-config", "--version" }, &clean, limits)) orelse return not_started;
    if (version_run.stop != .none) return .{ .path = path, .message = helper_stopped };
    const version_text = std.mem.trim(u8, version_run.stdout, " \t\r\n");
    const version = (if (version_run.ok) parseVersion(version_text) else null) orelse
        return .{ .path = path, .message = "yt-dlp didn't report a version." };
    var found: YtDlp = .{ .state = .outdated, .path = path, .version = version_text };
    if (!versionAtLeast(version, min_ytdlp_version)) {
        found.message = try std.fmt.allocPrint(arena, "yt-dlp {s} is too old: update yt-dlp and retry.", .{version_text});
        return found;
    }
    const help = (try ask(io, arena, &.{ path, "--ignore-config", "--no-plugin-dirs", "--help" }, &clean, limits)) orelse return not_started;
    found.message = try capsProblem(arena, help, version_text, &found.caps);
    if (found.message.len == 0) found.state = .ok;
    return found;
}

/// Read what this yt-dlp can do from its `--help` run into `caps`; what to
/// tell the user when it can't be used ("" when it can).
fn capsProblem(arena: std.mem.Allocator, help: tool.RunResult, version_text: []const u8, caps: *Caps) error{OutOfMemory}![]const u8 {
    if (help.stop != .none) return helper_stopped;
    // A help that failed proves nothing about what this yt-dlp can do.
    if (!help.ok) return std.fmt.allocPrint(arena, "yt-dlp {s} couldn't list its options: update yt-dlp and retry.", .{version_text});
    var missing: []const u8 = "";
    caps.* = parseCaps(help.stdout, &missing) orelse
        return std.fmt.allocPrint(arena, "yt-dlp {s} has no {s}: update yt-dlp and retry.", .{ version_text, missing });
    return "";
}

pub const JsRuntime = struct { name: []const u8, path: []const u8 };

/// The JavaScript runtime yt-dlp is pinned to: deno, else node.
pub fn findJsRuntime(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?JsRuntime {
    if (try tool.findOnPath(io, arena, env, "deno")) |p| return .{ .name = "deno", .path = p };
    if (try tool.findOnPath(io, arena, env, "node")) |p| return .{ .name = "node", .path = p };
    return null;
}

// ---- the download ----------------------------------------------------------------------

const progress_mark = "GHOSTPEN_PROGRESS";
/// Before the finished file's path in yt-dlp's output.
const file_mark = "GHOSTPEN_FILE ";

pub const Download = struct {
    ytdlp: []const u8,
    caps: Caps = .{},
    id: VideoId,
    job_dir: []const u8,
    ffmpeg: ?[]const u8 = null,
    js: ?JsRuntime = null,
    want: enum { both, picture, sound } = .both,
};

/// yt-dlp's whole command line. Nothing in it comes from the user but the
/// validated id (inside the rebuilt URL, after `--`).
pub fn ytdlpArgs(arena: std.mem.Allocator, d: Download) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(asId(d.id[0..]) != null);
    std.debug.assert(std.fs.path.isAbsolute(d.job_dir));
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ d.ytdlp, "--ignore-config", "--no-plugin-dirs" });
    if (d.caps.no_remote_components) try args.append(arena, "--no-remote-components");
    try args.appendSlice(arena, &.{
        "--no-cookies",
        "--use-extractors",
        "youtube",
        "--no-playlist",
        "--match-filters",
        try std.fmt.allocPrint(arena, "!is_live & duration<=?{d}", .{max_duration_s}),
        "-f",
        switch (d.want) {
            .both => "bv*[height<=720]+ba/b[height<=720]",
            .picture => "bv[height<=720]/b[height<=720]",
            .sound => "ba/b[height<=720]",
        },
        "--max-filesize",
        try std.fmt.allocPrint(arena, "{d}", .{max_download_bytes}),
        "--paths",
        d.job_dir,
        "-o",
        "%(id)s.%(ext)s",
        "--newline",
        "--progress",
        "--progress-template",
        "download:" ++ progress_mark ++ " %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s",
        "--print",
        "after_move:" ++ file_mark ++ "%(filepath)s",
        "--write-info-json",
    });
    if (d.ffmpeg) |ffmpeg| try args.appendSlice(arena, &.{ "--ffmpeg-location", ffmpeg });
    if (d.js) |js| if (d.caps.js_runtimes) {
        if (d.caps.no_js_runtimes) try args.append(arena, "--no-js-runtimes");
        try args.appendSlice(arena, &.{ "--js-runtimes", try std.fmt.allocPrint(arena, "{s}:{s}", .{ js.name, js.path }) });
    };
    try args.appendSlice(arena, &.{ "--", try youtubeUrl(arena, d.id) });
    return args.items;
}

/// A byte count as yt-dlp prints it: finite and not negative ("NA" and
/// "inf" are null).
fn byteCount(text: []const u8) ?f64 {
    const n = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(n) and n >= 0) n else null;
}

/// The percent in one of our progress lines, which is the whole line: the
/// mark, the bytes done, the total and its estimate. null for anything else.
pub fn parseProgress(line: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, line, progress_mark ++ " ")) return null;
    var fields = std.mem.tokenizeScalar(u8, line[progress_mark.len..], ' ');
    const done = byteCount(fields.next() orelse return null) orelse return null;
    const exact = byteCount(fields.next() orelse return null) orelse 0;
    const estimate = byteCount(fields.next() orelse return null) orelse 0;
    if (fields.next() != null) return null;
    const total = if (exact > 0) exact else estimate;
    if (!(total > 0)) return null;
    return @intFromFloat(@min(100.0, done * 100.0 / total));
}

pub const Classified = struct { failure: Failure, message: []const u8 };

fn containsAny(text: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.ascii.indexOfIgnoreCase(text, needle) != null) return true;
    return false;
}

/// What a failed yt-dlp run means, from what it printed.
pub fn classify(output: []const u8) Classified {
    const blocked = [_][]const u8{
        "confirm you're not a bot",
        "confirm you’re not a bot",
        "Sign in to confirm",
        "Private video",
        "members-only",
        "Join this channel",
        "DRM protected",
        "This live event",
        "is_live",
        "does not pass filter",
        "larger than max-filesize",
        "Video unavailable",
        "not available in your country",
        "Premieres in",
        "age-restricted",
        "requires payment",
        "login required",
        "This video has been removed",
    };
    const outdated = [_][]const u8{
        "nsig extraction failed",            "Signature extraction failed", "Unable to extract",        "please report this issue",
        "No supported JavaScript runtime",   "no such option",              "unrecognized arguments",   "HTTP Error 403",
        "Requested format is not available", "Failed to extract",           "challenge solving failed",
    };
    const network = [_][]const u8{
        "Unable to download webpage", "urlopen error",             "Temporary failure in name resolution", "getaddrinfo failed",
        "Connection reset",           "Connection refused",        "timed out",                            "Network is unreachable",
        "HTTP Error 5",               "Name or service not known", "Read timed out",                       "TransportError",
    };
    if (containsAny(output, &blocked)) return .{
        .failure = .blocked,
        .message = "YouTube won't give this video to yt-dlp (sign-in or bot check, DRM, a live stream, or it is too long or too big). Download it yourself and attach the file.",
    };
    if (containsAny(output, &outdated)) return .{
        .failure = .helper_outdated,
        .message = "yt-dlp couldn't read this video's page: update yt-dlp and retry.",
    };
    if (containsAny(output, &network)) return .{
        .failure = .network,
        .message = "yt-dlp couldn't reach YouTube: check the connection and retry.",
    };
    return .{
        .failure = .failed,
        .message = "yt-dlp failed. Updating yt-dlp may help; or download the video yourself and attach the file.",
    };
}

/// What the info JSON says about the video (never the file's name).
pub const Info = struct {
    id: VideoId,
    title: []const u8,
    uploader: []const u8,
    /// "YYYYMMDD", or "".
    upload_date: []const u8,
    duration_ms: u64,
    license: []const u8,
};

/// Text from outside, made safe to store and show: control characters out,
/// trimmed, at most `max` bytes (cut on a character boundary).
pub fn cleanText(arena: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    const out = try arena.dupe(u8, text);
    for (out) |*c| if (c.* < ' ' or c.* == 0x7f) {
        c.* = ' ';
    };
    const trimmed = std.mem.trim(u8, out, " ");
    if (trimmed.len <= max) return trimmed;
    return std.mem.trimEnd(u8, text_cut.truncate(trimmed, max), " ");
}

/// The fields this module reads from yt-dlp's info JSON. null when the JSON
/// isn't one for video `expect` (a yt-dlp that names them differently is too old).
pub fn parseInfo(arena: std.mem.Allocator, bytes: []const u8, expect: VideoId) error{OutOfMemory}!?Info {
    const Raw = struct {
        id: ?[]const u8 = null,
        title: ?[]const u8 = null,
        uploader: ?[]const u8 = null,
        channel: ?[]const u8 = null,
        upload_date: ?[]const u8 = null,
        duration: ?f64 = null,
        license: ?[]const u8 = null,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const id = asId(raw.id orelse return null) orelse return null;
    if (!std.mem.eql(u8, &id, &expect)) return null;
    const title = try cleanText(arena, raw.title orelse return null, max_title_bytes);
    const date = raw.upload_date orelse "";
    const seconds = raw.duration orelse 0;
    return .{
        .id = id,
        .title = if (title.len > 0) title else try arena.dupe(u8, &id),
        .uploader = try cleanText(arena, raw.uploader orelse raw.channel orelse "", 200),
        .upload_date = if (date.len == 8 and std.mem.indexOfNone(u8, date, "0123456789") == null) try arena.dupe(u8, date) else "",
        .duration_ms = if (seconds > 0 and seconds < 1e9) @intFromFloat(seconds * 1000) else 0,
        .license = try cleanText(arena, raw.license orelse "", 200),
    };
}

/// Which files of a job folder go.
const Doomed = union(enum) {
    /// Partial downloads (after a cancel or a failure).
    parts,
    /// Everything this video's download wrote (after one that broke a limit).
    all_of: VideoId,

    fn has(doomed: Doomed, name: []const u8) bool {
        return switch (doomed) {
            .parts => std.mem.endsWith(u8, name, ".part") or std.mem.endsWith(u8, name, ".ytdl") or std.mem.indexOf(u8, name, ".part-") != null,
            .all_of => |id| std.mem.startsWith(u8, name, &id),
        };
    }
};

/// Delete the `doomed` files directly in a job folder (at most 64 a call;
/// the folder, its lock and its home stay for the job).
fn deleteFiles(io: std.Io, job_dir: []const u8, doomed: Doomed) void {
    var dir = std.Io.Dir.cwd().openDir(io, job_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: [64][256]u8 = undefined;
    var lens: [64]usize = undefined;
    var found: usize = 0;
    var it = dir.iterate();
    var n: usize = 0;
    while (n < 10_000 and found < names.len) : (n += 1) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .file or entry.name.len > 256 or !doomed.has(entry.name)) continue;
        @memcpy(names[found][0..entry.name.len], entry.name);
        lens[found] = entry.name.len;
        found += 1;
    }
    for (names[0..found], lens[0..found]) |*name, len| dir.deleteFile(io, name[0..len]) catch {};
}

/// Delete the partial downloads in a job folder (after a cancel or a failure).
pub fn deleteParts(io: std.Io, job_dir: []const u8) void {
    deleteFiles(io, job_dir, .parts);
}

pub const Downloaded = struct { media: []const u8, info: Info };

/// yt-dlp's lines as they come: progress to the sink, and the finished
/// file's path kept (it comes last, after lines the bounded copy may drop).
pub const ProgressLines = struct {
    sink: Sink,
    last: ?u8 = null,
    /// Which stream is coming down: video and audio are separate downloads.
    stream: usize = 1,
    final: [std.fs.max_path_bytes]u8 = undefined,
    final_len: usize = 0,
    /// More than one finished file: not what one video gives.
    finals: usize = 0,

    fn line(ctx: *anyopaque, text: []const u8) void {
        const self: *ProgressLines = @ptrCast(@alignCast(ctx));
        if (std.mem.startsWith(u8, text, file_mark)) {
            const path = text[file_mark.len..];
            self.finals += 1;
            self.final_len = if (path.len <= self.final.len) path.len else 0;
            @memcpy(self.final[0..self.final_len], path[0..self.final_len]);
            return;
        }
        const percent = parseProgress(text) orelse return;
        if (self.last) |last| {
            if (last == percent) return;
            // The count starts again: the next stream (the audio).
            if (percent + 20 < last) self.stream += 1;
        }
        self.last = percent;
        self.sink.emit(.{ .stage = .acquiring, .percent = percent, .index = self.stream });
    }
};

/// The file yt-dlp said it finished, when it is `<id>.<ext>` directly in
/// `job_dir`, a regular file and within the download cap; null otherwise.
fn finishedFile(io: std.Io, arena: std.mem.Allocator, job_dir: []const u8, id: VideoId, said: []const u8) error{OutOfMemory}!?[]const u8 {
    if (said.len == 0 or std.mem.indexOfScalar(u8, said, 0) != null) return null;
    const name = std.fs.path.basename(said);
    if (!std.mem.startsWith(u8, name, &id)) return null;
    const rest = name[id.len..];
    // "<id>.<ext>" only: not the info JSON, a part or a per-format file.
    if (rest.len < 2 or rest[0] != '.' or std.mem.indexOfScalar(u8, rest[1..], '.') != null) return null;
    if (std.mem.eql(u8, rest, ".part") or std.mem.eql(u8, rest, ".ytdl") or std.mem.eql(u8, rest, ".json")) return null;
    // Where it really is (symlinks followed) is the job folder itself.
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, said, arena) catch return null;
    const job_real = std.Io.Dir.cwd().realPathFileAlloc(io, job_dir, arena) catch return null;
    const parent = std.fs.path.dirname(real) orelse return null;
    if (!std.mem.eql(u8, parent, job_real) or !std.mem.eql(u8, std.fs.path.basename(real), name)) return null;
    const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch return null;
    if (st.kind != .file or st.size == 0 or st.size > max_download_bytes) return null;
    return real;
}

/// Download one video into `d.job_dir`. On any failure the partial files
/// are deleted and the run's `diag` says which kind it was.
pub fn download(run: Run, d: Download) Error!Downloaded {
    const io = run.io;
    const arena = run.arena;
    const opts = run.opts;
    const argv = try ytdlpArgs(arena, d);
    // Its own home, config and cache, inside the job: nothing of the
    // user's is read, and what it caches goes with the job.
    const home = try std.fs.path.join(arena, &.{ d.job_dir, "home" });
    std.Io.Dir.cwd().createDirPath(io, home) catch return run.fail(.failed, "The import's working folder couldn't be written.");
    var clean = try helperEnv(arena, opts.env, home);
    // Heap, not stack: the lines come from two reader threads.
    const lines = try arena.create(ProgressLines);
    lines.* = .{ .sink = opts.sink };
    opts.sink.emit(.{ .stage = .acquiring, .percent = 0, .index = 1 });
    const ran = tool.runTool(io, arena, argv, &clean, .{
        .timeout_ms = opts.download_timeout_ms,
        .cancel = opts.cancel,
        .watch_dir = d.job_dir,
        .max_dir_bytes = opts.max_job_bytes,
        .stdout_limit = 64 * 1024,
        .cwd = d.job_dir,
    }, .{ .ctx = lines, .lineFn = ProgressLines.line }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => return run.fail(.helper_missing, "yt-dlp couldn't be started."),
    };
    errdefer deleteParts(io, d.job_dir);
    switch (ran.stop) {
        .none => {},
        .cancelled => return run.stopped(),
        .timeout => return run.fail(.network, "The download took too long and was stopped: retry, or attach the file."),
        .disk => {
            // Everything it wrote goes, not only the parts.
            deleteFiles(io, d.job_dir, .{ .all_of = d.id });
            return run.fail(.blocked, "The download grew past the size limit and was stopped: attach a smaller file.");
        },
    }
    const said = try std.mem.concat(arena, u8, &.{ ran.stdout, "\n", ran.stderr });
    if (!ran.ok) {
        const c = classify(said);
        log.warn("yt-dlp failed ({s}): {s}", .{ @tagName(c.failure), tool.lastLine(ran.stderr) });
        return run.fail(c.failure, c.message);
    }
    return .{ .media = try downloadedFile(run, d, lines, said), .info = try downloadedInfo(run, d) };
}

/// The one file a finished yt-dlp said it made; without it, what it wrote
/// goes and the run fails with what `said` suggests.
fn downloadedFile(run: Run, d: Download, lines: *const ProgressLines, said: []const u8) Error![]const u8 {
    const finished = if (lines.finals == 1) try finishedFile(run.io, run.arena, d.job_dir, d.id, lines.final[0..lines.final_len]) else null;
    if (finished) |media| return media;
    deleteFiles(run.io, d.job_dir, .{ .all_of = d.id });
    // Exit 0 and no file: blocked when yt-dlp said the filter or the
    // size cap turned it down, a broken helper otherwise.
    const c = classify(said);
    if (c.failure == .blocked) return run.fail(.blocked, c.message);
    if (lines.finals == 0) return run.fail(.failed, "yt-dlp finished without a video and didn't say why. Updating yt-dlp may help; or download the video yourself and attach the file.");
    return run.fail(.helper_outdated, "yt-dlp reported a file GhostPen didn't ask for: update yt-dlp and retry, or attach the file.");
}

fn downloadedInfo(run: Run, d: Download) Error!Info {
    const info_path = try std.fmt.allocPrint(run.arena, "{s}{c}{s}.info.json", .{ d.job_dir, std.fs.path.sep, d.id[0..] });
    const info_bytes = std.Io.Dir.cwd().readFileAlloc(run.io, info_path, run.arena, .limited(32 * 1024 * 1024)) catch
        return run.fail(.helper_outdated, "yt-dlp wrote no video information: update yt-dlp and retry.");
    return (try parseInfo(run.arena, info_bytes, d.id)) orelse
        run.fail(.helper_outdated, "yt-dlp's video information isn't in a form GhostPen reads: update yt-dlp and retry.");
}

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;

test "youtubeId: the video forms, and nothing else" {
    const good = [_][]const u8{
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://youtube.com/watch?v=dQw4w9WgXcQ&t=42s",
        "http://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ#t=1",
        "https://youtu.be/dQw4w9WgXcQ?si=abc",
        "https://www.youtube.com/shorts/dQw4w9WgXcQ",
        "  HTTPS://WWW.YouTube.com/watch?v=dQw4w9WgXcQ  ",
        // A video inside a playlist: the video only (`--no-playlist`).
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL1234567890",
    };
    for (good) |url| try testing.expectEqualStrings("dQw4w9WgXcQ", &youtubeId(url).?);
    try testing.expectEqualStrings("-_abcDEF123", &youtubeId("https://youtu.be/-_abcDEF123").?);

    const bad = [_][]const u8{
        "",
        "dQw4w9WgXcQ",
        "https://www.youtube.com/playlist?list=PL1234567890",
        "https://www.youtube.com/@channel",
        "https://www.youtube.com/watch?list=PL1234567890",
        "https://www.youtube.com/watch?v=short",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQtoolong",
        "https://www.youtube.com/watch?v=dQw4w9WgXc!",
        "https://evil.example/watch?v=dQw4w9WgXcQ",
        "https://youtube.com.evil.example/watch?v=dQw4w9WgXcQ",
        "https://user:pw@www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://www.youtube.com@evil.example/watch?v=dQw4w9WgXcQ",
        "https://www.youtube.com:8443/watch?v=dQw4w9WgXcQ",
        "ftp://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "file:///etc/passwd",
        // Argument injection: never a link, so never near yt-dlp.
        "--exec=rm -rf ~",
        "--exec",
        "-o /tmp/x https://youtu.be/dQw4w9WgXcQ",
        "https://youtu.be/--exec=id",
        "https://youtu.be/dQw4w9WgXcQ --exec id",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ\n--exec id",
        "https://www.youtube.com/watch?v=$(id)aaaaa",
        "https://www.youtube.com/watch?v=dQw4w9WgXc\x00",
    };
    for (bad) |url| try testing.expectEqual(@as(?VideoId, null), youtubeId(url));
}

test "ytdlpArgs: fixed, built from the id, the rebuilt URL last after --" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const id = youtubeId("https://youtu.be/-_abcDEF123?si=x&list=PL1").?;
    const plain = try ytdlpArgs(a, .{ .ytdlp = "/usr/bin/yt-dlp", .id = id, .job_dir = "/tmp/job" });
    const expected = [_][]const u8{
        "/usr/bin/yt-dlp",                                                                                                     "--ignore-config",                             "--no-plugin-dirs",                      "--no-cookies",
        "--use-extractors",                                                                                                    "youtube",                                     "--no-playlist",                         "--match-filters",
        "!is_live & duration<=?10800",                                                                                         "-f",                                          "bv*[height<=720]+ba/b[height<=720]",    "--max-filesize",
        "2147483648",                                                                                                          "--paths",                                     "/tmp/job",                              "-o",
        "%(id)s.%(ext)s",                                                                                                      "--newline",                                   "--progress",                            "--progress-template",
        "download:GHOSTPEN_PROGRESS %(progress.downloaded_bytes)s %(progress.total_bytes)s %(progress.total_bytes_estimate)s", "--print",                                     "after_move:GHOSTPEN_FILE %(filepath)s", "--write-info-json",
        "--",                                                                                                                  "https://www.youtube.com/watch?v=-_abcDEF123",
    };
    try testing.expectEqual(expected.len, plain.len);
    for (expected, plain) |want, got| try testing.expectEqualStrings(want, got);

    const full = try ytdlpArgs(a, .{
        .ytdlp = "/usr/bin/yt-dlp",
        .caps = .{ .no_remote_components = true, .js_runtimes = true, .no_js_runtimes = true },
        .id = id,
        .job_dir = "/tmp/job",
        .ffmpeg = "/usr/bin/ffmpeg",
        .js = .{ .name = "deno", .path = "/usr/bin/deno" },
    });
    try testing.expectEqualStrings("--no-remote-components", full[3]);
    const tail = full[full.len - 7 ..];
    for ([_][]const u8{ "--ffmpeg-location", "/usr/bin/ffmpeg", "--no-js-runtimes", "--js-runtimes", "deno:/usr/bin/deno", "--", "https://www.youtube.com/watch?v=-_abcDEF123" }, tail) |want, got|
        try testing.expectEqualStrings(want, got);
    // Nothing of the submitted link but the id reaches the command line.
    for (full) |arg| try testing.expect(std.mem.indexOf(u8, arg, "si=x") == null and std.mem.indexOf(u8, arg, "PL1") == null);
}

test "yt-dlp's version and capabilities" {
    try testing.expectEqual([3]u32{ 2026, 10, 26 }, parseVersion("2026.10.26\n").?);
    try testing.expectEqual([3]u32{ 2025, 1, 1 }, parseVersion("2025.01.01.232800").?);
    try testing.expectEqual(@as(?[3]u32, null), parseVersion("yt-dlp: command not found"));
    try testing.expect(versionAtLeast(.{ 2025, 1, 1 }, min_ytdlp_version));
    try testing.expect(versionAtLeast(.{ 2026, 10, 26 }, min_ytdlp_version));
    try testing.expect(!versionAtLeast(.{ 2024, 12, 31 }, min_ytdlp_version));

    var help: std.ArrayList(u8) = .empty;
    defer help.deinit(testing.allocator);
    for (required_flags) |flag| try help.print(testing.allocator, "    {s} ARG    Something\n", .{flag});
    var missing: []const u8 = "";
    const old = parseCaps(help.items, &missing).?;
    try testing.expect(!old.no_remote_components and !old.js_runtimes);
    try help.appendSlice(testing.allocator, "    --no-remote-components   x\n    --js-runtimes RUNTIME[:PATH]\n    --no-js-runtimes\n");
    const new = parseCaps(help.items, &missing).?;
    try testing.expect(new.no_remote_components and new.js_runtimes and new.no_js_runtimes);
    // "--paths" alone isn't "--print", and "--no-js-runtimes" isn't "--js-runtimes".
    try testing.expectEqual(@as(?Caps, null), parseCaps("--ignore-config --no-plugin-dirs --no-cookies", &missing));
    try testing.expectEqualStrings("--use-extractors", missing);
    try testing.expect(!hasFlag("    --no-js-runtimes  x", "--js-runtimes"));
}

test "parseInfo: the fields come from the JSON, cleaned; a wrong id is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const id = youtubeId("https://youtu.be/dQw4w9WgXcQ").?;
    const json =
        \\{"id":"dQw4w9WgXcQ","title":"Apollo 11\u0000\n landing  ","uploader":"NASA","channel":"NASA Video",
        \\ "upload_date":"20190716","duration":143.5,"license":"Creative Commons Attribution license (reuse allowed)",
        \\ "is_live":false,"formats":[{"format_id":"18","url":"https://x"}],"_filename":"../../etc/passwd"}
    ;
    const info = (try parseInfo(a, json, id)).?;
    try testing.expectEqualStrings("Apollo 11   landing", info.title);
    try testing.expectEqualStrings("NASA", info.uploader);
    try testing.expectEqualStrings("20190716", info.upload_date);
    try testing.expectEqual(@as(u64, 143_500), info.duration_ms);
    try testing.expect(std.mem.startsWith(u8, info.license, "Creative Commons"));

    const sparse = (try parseInfo(a, "{\"id\":\"dQw4w9WgXcQ\",\"title\":\"\",\"uploader\":null,\"channel\":\"Chan\",\"upload_date\":\"soon\",\"duration\":90}", id)).?;
    try testing.expectEqualStrings("dQw4w9WgXcQ", sparse.title);
    try testing.expectEqualStrings("Chan", sparse.uploader);
    try testing.expectEqualStrings("", sparse.upload_date);
    try testing.expectEqual(@as(u64, 90_000), sparse.duration_ms);

    try testing.expectEqual(@as(?Info, null), try parseInfo(a, "{\"id\":\"AAAAAAAAAAA\",\"title\":\"x\"}", id));
    try testing.expectEqual(@as(?Info, null), try parseInfo(a, "{\"title\":\"x\"}", id));
    try testing.expectEqual(@as(?Info, null), try parseInfo(a, "not json", id));
    const long = try cleanText(a, "é" ** 400, max_title_bytes);
    try testing.expect(long.len <= max_title_bytes and std.unicode.utf8ValidateSlice(long));
}

test "classify: yt-dlp's errors to the failure taxonomy" {
    const cases = [_]struct { said: []const u8, failure: Failure }{
        .{ .said = "ERROR: [youtube] abc: Sign in to confirm you’re not a bot. Use --cookies-from-browser", .failure = .blocked },
        .{ .said = "ERROR: [youtube] abc: Sign in to confirm your age. This video may be inappropriate", .failure = .blocked },
        .{ .said = "ERROR: [youtube] abc: Private video. Sign in if you've been granted access", .failure = .blocked },
        .{ .said = "ERROR: [youtube] abc: This video is DRM protected", .failure = .blocked },
        .{ .said = "[download] Some stream does not pass filter (!is_live & duration<=?10800), skipping ..", .failure = .blocked },
        .{ .said = "[download] File is larger than max-filesize (3221225472 bytes > 2147483648 bytes). Aborting.", .failure = .blocked },
        .{ .said = "ERROR: [youtube] abc: Video unavailable. This video is not available", .failure = .blocked },
        .{ .said = "ERROR: [youtube] abc: Join this channel to get access to members-only content", .failure = .blocked },
        .{ .said = "WARNING: [youtube] abc: nsig extraction failed: Some formats may be missing\nERROR: Requested format is not available", .failure = .helper_outdated },
        .{ .said = "ERROR: [youtube] abc: Unable to extract initial player response; please report this issue on https://github.com/yt-dlp", .failure = .helper_outdated },
        .{ .said = "ERROR: unable to download video data: HTTP Error 403: Forbidden", .failure = .helper_outdated },
        .{ .said = "yt-dlp: error: no such option: --no-remote-components", .failure = .helper_outdated },
        .{ .said = "ERROR: [youtube] abc: Unable to download webpage: <urlopen error [Errno -3] Temporary failure in name resolution>", .failure = .network },
        .{ .said = "ERROR: unable to download video data: HTTP Error 503: Service Unavailable", .failure = .network },
        .{ .said = "ERROR: [youtube] abc: Unable to download API page: The read operation timed out", .failure = .network },
        .{ .said = "ERROR: something nobody has seen before", .failure = .failed },
    };
    for (cases) |case| {
        const got = classify(case.said);
        testing.expectEqual(case.failure, got.failure) catch |err| {
            std.debug.print("classified wrongly: {s}\n", .{case.said});
            return err;
        };
        try testing.expect(got.message.len > 0);
    }
    try testing.expect(std.mem.indexOf(u8, classify("nsig extraction failed").message, "update yt-dlp and retry") != null);
    try testing.expect(std.mem.indexOf(u8, classify("DRM protected").message, "attach the file") != null);
}

test "parseProgress: our lines only" {
    try testing.expectEqual(@as(?u8, 50), parseProgress("GHOSTPEN_PROGRESS 512 1024 NA"));
    try testing.expectEqual(@as(?u8, 25), parseProgress("GHOSTPEN_PROGRESS 256 NA 1024.0"));
    try testing.expectEqual(@as(?u8, 100), parseProgress("GHOSTPEN_PROGRESS 2048 1024 NA"));
    try testing.expectEqual(@as(?u8, null), parseProgress("GHOSTPEN_PROGRESS NA NA NA"));
    try testing.expectEqual(@as(?u8, null), parseProgress("[download] 50% of 1.00MiB"));
    // The whole line is ours, with finite counts and nothing after them.
    for ([_][]const u8{
        "title: GHOSTPEN_PROGRESS 512 1024 NA", "GHOSTPEN_PROGRESS 512 1024",       "GHOSTPEN_PROGRESS 512 1024 NA extra",
        "GHOSTPEN_PROGRESS inf 1024 NA",        "GHOSTPEN_PROGRESS nan 1024 NA",    "GHOSTPEN_PROGRESS -5 1024 NA",
        "GHOSTPEN_PROGRESS 512 inf inf",        "GHOSTPEN_PROGRESSION 512 1024 NA",
    }) |line| try testing.expectEqual(@as(?u8, null), parseProgress(line));
}

test "download progress: the audio stream is a second stream, and the finished file is the tagged line" {
    const Seen = struct {
        var streams: [8]usize = undefined;
        var percents: [8]u8 = undefined;
        var n: usize = 0;
        fn emit(_: ?*anyopaque, event: Event) void {
            streams[n] = event.index;
            percents[n] = event.percent.?;
            n += 1;
        }
    };
    Seen.n = 0;
    var lines: ProgressLines = .{ .sink = .{ .emitFn = Seen.emit } };
    for ([_][]const u8{
        "GHOSTPEN_PROGRESS 50 100 NA", "GHOSTPEN_PROGRESS 100 100 NA",       "GHOSTPEN_PROGRESS 1 10 NA",
        "GHOSTPEN_PROGRESS 10 10 NA",  "GHOSTPEN_FILE /job/dQw4w9WgXcQ.mp4",
    }) |line| ProgressLines.line(&lines, line);
    try testing.expectEqualSlices(usize, &.{ 1, 1, 2, 2 }, Seen.streams[0..Seen.n]);
    try testing.expectEqualSlices(u8, &.{ 50, 100, 10, 100 }, Seen.percents[0..Seen.n]);
    try testing.expectEqual(@as(usize, 1), lines.finals);
    try testing.expectEqualStrings("/job/dQw4w9WgXcQ.mp4", lines.final[0..lines.final_len]);
}
