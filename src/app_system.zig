//! OS capabilities, system AI, and microphone permission.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const ai = @import("ai.zig");
const services = @import("app_services.zig");
const windows = @import("app_windows.zig");

pub fn sessionName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "windows",
        .macos => "macos",
        else => if (std.c.getenv("WAYLAND_DISPLAY") != null) "wayland" else "x11",
    };
}

const SystemInfo = struct {
    version: []const u8,
    oriel: []const u8,
    os: []const u8,
    os_version: []const u8 = "",
    /// The phone's maker and model (Android).
    device: []const u8 = "",
    arch: []const u8,
    abi: []const u8,
    build: []const u8,
    cpus: u32,
    memory_mb: u64 = 0,
    /// The backend ggml found ("Vulkan", "CUDA", "Metal", "OpenCL") or "CPU".
    gpu: []const u8 = "",
    layout: []const u8,
    session: []const u8,
    system_ai: bool,
    system_voice: bool,
    speech_recognition: bool,
};

/// MemTotal from /proc/meminfo, in MB (0 when unreadable).
fn memTotalMb(arena: std.mem.Allocator) u64 {
    const text = std.Io.Dir.cwd().readFileAlloc(services.io(), "/proc/meminfo", arena, .limited(64 * 1024)) catch return 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        var words = std.mem.tokenizeScalar(u8, line["MemTotal:".len..], ' ');
        const kb = std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch return 0;
        return kb / 1024;
    }
    return 0;
}

extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

/// An Android system property ("" when unset).
fn systemProperty(arena: std.mem.Allocator, comptime name: [:0]const u8) []const u8 {
    if (comptime !builtin.abi.isAndroid()) return "";
    var buf: [92]u8 = undefined; // PROP_VALUE_MAX
    const n = __system_property_get(name, &buf);
    if (n <= 0) return "";
    return arena.dupe(u8, buf[0..@intCast(n)]) catch "";
}

// ---- the device's own model (oriel.system_ai: Gemini Nano on Android) --------------------

/// The streamed reply's destination, for oriel.system_ai's token callback
/// (it has no context; it also runs one generate at a time).
var system_sink: ?ai.TextSink = null;
var system_busy: std.atomic.Value(bool) = .init(false);

fn systemToken(text: []const u8) void {
    if (system_sink) |s| s.on_text(s.ctx, text);
}

pub fn systemGenerate(arena: std.mem.Allocator, req: ai.SystemRequest, sink: ?ai.TextSink, diag: *ai.Diag) ai.Error![]const u8 {
    if (comptime !oriel.system_ai.available) unreachable;
    if (system_busy.swap(true, .acq_rel)) {
        diag.message = "The on-device model is busy with another request.";
        return error.AiFailed;
    }
    defer system_busy.store(false, .release);
    system_sink = sink;
    defer system_sink = null;
    var one: [1]oriel.system_ai.Image = undefined;
    const images: []const oriel.system_ai.Image = if (req.png) |png| blk: {
        one[0] = .{ .bytes = png, .mime = "image/png" };
        break :blk &one;
    } else &.{};
    return oriel.system_ai.generate(arena, .{
        .system = req.system,
        .prompt = req.prompt,
        .images = images,
        .temperature = @floatCast(req.temperature),
        .max_tokens = req.max_tokens,
    }, if (sink != null) &systemToken else null) catch |err| {
        const st = oriel.system_ai.status();
        diag.message = switch (err) {
            error.Unavailable => std.fmt.allocPrint(arena, "This device has no on-device model ({s}).", .{st.reason()}) catch "This device has no on-device model.",
            error.NotReady => "The on-device model isn't downloaded yet: Settings → AI profile → Download.",
            error.Busy => "The on-device model is busy with another request.",
            error.Cancelled => "Cancelled.",
            error.Timeout => "The on-device model took too long.",
            error.TooLarge => "Too much text for the on-device model.",
            else => std.fmt.allocPrint(arena, "The on-device model failed: {s}", .{oriel.system_ai.lastError()}) catch "The on-device model failed.",
        };
        return error.AiFailed;
    };
}

/// The microphone permission, asked for when it can be (Android, macOS) and
/// waited on (a worker thread: the system dialog takes as long as the user).
/// Captions, meetings and dictation all need it: Android's playback capture too.
pub fn ensureMicrophone() !void {
    switch (oriel.permissions.status(.microphone)) {
        .granted => return,
        .denied => return oriel.ipc.fail("GhostPen isn't allowed to use the microphone: allow it in the system settings (Apps → GhostPen → Permissions).", .{}),
        .prompt, .unknown => {},
    }
    if (oriel.permissions.request(.microphone) == .granted) return;
    var waited: u32 = 0;
    while (waited < 120_000) : (waited += 100) {
        services.io().sleep(.fromMilliseconds(100), .awake) catch break;
        switch (oriel.permissions.status(.microphone)) {
            .granted => return,
            .denied => return oriel.ipc.fail("GhostPen needs the microphone for this: allow it when asked, or in the system settings.", .{}),
            .prompt, .unknown => {},
        }
    }
    return oriel.ipc.fail("No answer about the microphone permission.", .{});
}

pub fn system_info(arena: std.mem.Allocator) !SystemInfo {
    const build_opts = @import("ghostpen_build");
    var info: SystemInfo = .{
        .version = build_opts.version,
        .oriel = build_opts.oriel_version,
        .os = if (builtin.abi.isAndroid()) "Android" else switch (builtin.os.tag) {
            .linux => "Linux",
            .windows => "Windows",
            .macos => "macOS",
            else => @tagName(builtin.os.tag),
        },
        .arch = @tagName(builtin.cpu.arch),
        .abi = @tagName(builtin.abi),
        .build = @tagName(builtin.mode),
        .cpus = @intCast(std.Thread.getCpuCount() catch 0),
        .layout = if (windows.isSingle()) "single" else "windows",
        .session = if (builtin.abi.isAndroid()) "android" else sessionName(),
        .system_ai = oriel.system_ai.available,
        .system_voice = oriel.tts.systemAvailable(),
        .speech_recognition = builtin.abi.isAndroid() and oriel.dictation.available,
    };
    if (builtin.os.tag == .linux) {
        info.memory_mb = memTotalMb(arena);
        if (builtin.abi.isAndroid()) {
            info.os_version = try std.fmt.allocPrint(arena, "{s} (API {s})", .{ systemProperty(arena, "ro.build.version.release"), systemProperty(arena, "ro.build.version.sdk") });
            info.device = try std.fmt.allocPrint(arena, "{s} {s}", .{ systemProperty(arena, "ro.product.manufacturer"), systemProperty(arena, "ro.product.model") });
        } else {
            const u = std.posix.uname();
            info.os_version = try arena.dupe(u8, std.mem.sliceTo(&u.release, 0));
        }
    }
    const st = oriel.tts.status();
    info.gpu = try arena.dupe(u8, st.backend);
    return info;
}

/// The device's own model: whether this build has it, and its state
/// ("available", "downloadable", "downloading", "unavailable") with why.
pub fn system_ai_status(arena: std.mem.Allocator) !struct { built: bool, state: []const u8, reason: []const u8 } {
    if (comptime !oriel.system_ai.available) return .{ .built = false, .state = "unavailable", .reason = "Not in this build." };
    const st = oriel.system_ai.status();
    return .{ .built = true, .state = @tagName(st.state), .reason = try arena.dupe(u8, st.reason()) };
}

/// Download the device's model (progress: the page's "system_ai:download").
pub fn system_ai_download(_: std.mem.Allocator) !void {
    if (comptime !oriel.system_ai.available) return oriel.ipc.fail("Not in this build.", .{});
    oriel.system_ai.download(null) catch |err| return oriel.ipc.fail("Couldn't download the on-device model ({s}).", .{@errorName(err)});
}
