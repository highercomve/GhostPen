//! File transcription through the packaged GhostPen Whisper helper.
const std = @import("std");
const builtin = @import("builtin");
const transcript = @import("transcript.zig");
const ProcessTree = @import("process_tree.zig");
const llm_models = @import("llm_models.zig");

const default_model = "large-v3-turbo-q5_0";
const sample_rate = 16_000;
const max_pcm_bytes = 3 * 60 * 60 * sample_rate * @sizeOf(f32);
const usage =
    \\Usage: ghostpen-cli transcribe [--lang CODE] [--model ID] [--cpu] [--] <file>
    \\
    \\Transcribe the first audio stream of a local audio or video file (up to 3 hours).
    \\Writes JSON with text, language, and words [{text,start,end}] in seconds.
    \\  --lang CODE  Whisper language code (default: auto)
    \\  --model ID   Installed Whisper model (default: large-v3-turbo-q5_0)
    \\  --cpu        Disable GPU acceleration
    \\
    \\Requires ffmpeg on PATH and ghostpen next to ghostpen-cli.
    \\Set GHOSTPEN_EXECUTABLE to use a different ghostpen executable.
    \\
;

pub fn run(init: std.process.Init, self: []const u8, args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var model: []const u8 = default_model;
    var language: []const u8 = "auto";
    var cpu = false;
    var file: ?[]const u8 = null;
    var positional = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional and arg.len > 0 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--")) {
                positional = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try out.writeAll(usage);
                return 0;
            } else if (std.mem.eql(u8, arg, "--cpu")) {
                cpu = true;
            } else if (std.mem.eql(u8, arg, "--lang") or std.mem.eql(u8, arg, "--model")) {
                i += 1;
                if (i == args.len or args[i].len == 0 or args[i][0] == '-') {
                    try err.print("error: {s} needs a value\n", .{arg});
                    return 2;
                }
                if (std.mem.eql(u8, arg, "--lang")) language = args[i] else model = args[i];
            } else {
                try err.print("error: unknown transcription option {s}\n{s}", .{ arg, usage });
                return 2;
            }
        } else if (file == null) {
            file = arg;
        } else {
            try err.writeAll("error: provide exactly one input file\n");
            return 2;
        }
    }
    const input = file orelse {
        try err.writeAll("error: provide an input file\n");
        try err.writeAll(usage);
        return 2;
    };
    if (model.len > 64 or std.mem.indexOfNone(u8, model, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-") != null) {
        try err.writeAll("error: --model expects a Whisper model ID such as " ++ default_model ++ "\n");
        return 2;
    }

    const io = init.io;
    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const path = cwd.realPathFileAlloc(io, input, arena) catch |e| {
        try err.print("error: can't resolve input file '{s}': {s}\n", .{ input, @errorName(e) });
        return 1;
    };
    const stat = cwd.statFile(io, path, .{}) catch |e| {
        try err.print("error: can't read '{s}': {s}\n", .{ input, @errorName(e) });
        return 1;
    };
    if (stat.kind != .file) {
        try err.print("error: '{s}' must be a regular audio or video file\n", .{input});
        return 1;
    }
    const own = llm_models.ownDir(arena, init.environ_map) orelse {
        try err.writeAll("error: can't find the GhostPen model directory for this user\n");
        return 1;
    };
    const dirs = try llm_models.dirs(arena, own, init.environ_map);
    const filename = try std.fmt.allocPrint(arena, "ggml-{s}.bin", .{model});
    const model_path = try findModel(io, arena, dirs, filename) orelse {
        try err.print("error: Whisper model '{s}' is missing. Install it in GhostPen's speech settings or put {s} in '{s}'.\n", .{ model, filename, own });
        return 1;
    };
    const helper_path = init.environ_map.get("GHOSTPEN_EXECUTABLE") orelse try std.fs.path.join(arena, &.{
        std.fs.path.dirname(self) orelse ".", if (builtin.os.tag == .windows) "ghostpen.exe" else "ghostpen",
    });
    const exe = cwd.realPathFileAlloc(io, helper_path, arena) catch |e| {
        try err.print("error: can't find GhostPen at '{s}' ({s}). Install it beside ghostpen-cli or set GHOSTPEN_EXECUTABLE.\n", .{ helper_path, @errorName(e) });
        return 1;
    };

    const pcm = decode(io, init.gpa, path) catch |e| {
        const message = switch (e) {
            error.FfmpegMissing => "can't run ffmpeg. Install it and make sure it's on PATH",
            error.FfmpegFailed => "ffmpeg couldn't decode the first audio stream. Check that the file contains readable audio",
            error.StreamTooLong => "audio exceeds the 3-hour limit. Split the input into shorter files",
            error.NoAudio => "the audio stream contains no samples",
            else => @errorName(e),
        };
        try err.print("error: {s}\n", .{message});
        return 1;
    };
    defer init.gpa.free(pcm);
    const reply = transcribe(io, arena, exe, cpu, pcm, model_path, language) catch |e| {
        try err.print("error: GhostPen's Whisper helper failed ({s}). Check the GhostPen installation and model file{s}.\n", .{ @errorName(e), if (cpu) "" else ", or retry with --cpu" });
        return 1;
    };
    if (reply.@"error") |message| {
        try err.print("error: Whisper: {s}. Check the model and --lang setting{s}.\n", .{ message, if (cpu) "" else " or retry with --cpu" });
        return 1;
    }
    var words: std.ArrayList(transcript.Word) = .empty;
    for (reply.segments.?) |segment| try words.appendSlice(arena, segment.words);
    const cleaned = std.mem.trim(u8, reply.text.?, " \t\r\n");
    if (cleaned.len > 0 and words.items.len == 0) {
        try err.writeAll("error: the Whisper helper returned text without word timestamps. Use a current GhostPen executable.\n");
        return 1;
    }
    try std.json.Stringify.value(.{ .text = cleaned, .language = reply.language, .words = words.items }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
    return 0;
}

fn findModel(io: std.Io, arena: std.mem.Allocator, dirs: llm_models.Dirs, name: []const u8) !?[]const u8 {
    for (try std.mem.concat(arena, []const u8, &.{ &.{dirs.own}, dirs.others })) |dir| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind == .file) return path;
    }
    return null;
}

fn decode(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const format = if (builtin.cpu.arch.endian() == .little) "f32le" else "f32be";
    var ffmpeg = try ProcessTree.spawn(io, .{
        .argv = &.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-protocol_whitelist", "file", "-i", path, "-map", "0:a:0", "-ar", "16000", "-ac", "1", "-f", format, "pipe:1" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer ffmpeg.deinit(io);
    var buffer: [64 * 1024]u8 = undefined;
    var output = ffmpeg.child.stdout.?.readerStreaming(io, &buffer);
    const pcm = try output.interface.allocRemaining(gpa, .limited(max_pcm_bytes + 1));
    errdefer gpa.free(pcm);
    if (pcm.len > max_pcm_bytes) return error.StreamTooLong;
    const term = try ffmpeg.wait(io, .none);
    if (term == .exited and term.exited == 127) return error.FfmpegMissing;
    if (term != .exited or term.exited != 0 or pcm.len % @sizeOf(f32) != 0) return error.FfmpegFailed;
    if (pcm.len == 0) return error.NoAudio;
    return pcm;
}

const Reply = struct {
    id: u64,
    @"error": ?[]const u8 = null,
    text: ?[]const u8 = null,
    language: []const u8 = "",
    segments: ?[]const transcript.Segment = null,
};

fn transcribe(io: std.Io, arena: std.mem.Allocator, exe: []const u8, cpu: bool, pcm: []const u8, model: []const u8, language: []const u8) !Reply {
    const argv = [_][]const u8{ exe, "--whisper-helper", "--cpu" };
    var helper = try ProcessTree.spawn(io, .{
        .argv = argv[0..if (cpu) 3 else 2],
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer helper.deinit(io);
    const samples = pcm.len / @sizeOf(f32);
    var deadline: @import("runner_deadline.zig").Deadline = .{
        .child = &helper,
        .kill_after_ms = 300_000 + 4_000 * (samples / sample_rate),
    };
    deadline.start(io);
    defer deadline.finish();

    const buffer = try arena.alloc(u8, 8 * 1024 * 1024);
    var output = helper.child.stdout.?.readerStreaming(io, buffer);
    while (try output.interface.takeDelimiter('\n')) |line| {
        const ready = std.json.parseFromSliceLeaky(struct { ready: bool }, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (ready.ready) break;
    } else return error.HelperNotReady;

    var input_buffer: [4096]u8 = undefined;
    var input = helper.child.stdin.?.writerStreaming(io, &input_buffer);
    try std.json.Stringify.value(transcript.Request{
        .id = 1,
        .cmd = "transcribe",
        .model = model,
        .language = language,
        .segments = true,
        .words = true,
        .samples = samples,
    }, .{}, &input.interface);
    try input.interface.writeByte('\n');
    try input.interface.writeAll(pcm);
    try input.interface.flush();
    helper.child.stdin.?.close(io);
    helper.child.stdin = null;

    while (try output.interface.takeDelimiter('\n')) |line| {
        const reply = std.json.parseFromSliceLeaky(Reply, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (reply.id == 0 and reply.@"error" != null) return reply;
        if (reply.id != 1) continue;
        if (reply.@"error" == null and (reply.text == null or reply.segments == null)) return error.InvalidTranscript;
        return reply;
    }
    return if (deadline.timed_out.load(.acquire)) error.HelperTimedOut else error.NoTranscript;
}
