//! ghostpen-cli: run a GhostPen action from the terminal, with the app's
//! settings and AI client and no GUI or OS interaction.
//!
//!     ghostpen-cli <action> [--lang L] [--level subtle|balanced|strong]
//!                  [--profile ID] [--model M] [--stream] [-v] [TEXT...]
//!     ghostpen-cli prompt <instruction> [options] [TEXT...]
//!     ghostpen-cli profiles
//!     ghostpen-cli transcribe [OPTIONS] <file>
//!
//! TEXT defaults to stdin. Settings: $GHOSTPEN_SETTINGS, else the app's
//! settings.json (the store file of the GUI app).

const std = @import("std");
const builtin = @import("builtin");
const ai = @import("ai.zig");
const settings = @import("settings.zig");
const local_llm = @import("local_llm.zig");
const llm_models = @import("llm_models.zig");

/// Warnings and errors only (the model's load/unload notes are for the app's log).
pub const std_options: std.Options = .{ .log_level = .warn };

const usage =
    \\Usage: ghostpen-cli <action> [OPTIONS] [TEXT...]
    \\       ghostpen-cli prompt <instruction> [OPTIONS] [TEXT...]
    \\       ghostpen-cli profiles
    \\       ghostpen-cli models
    \\       ghostpen-cli transcribe [OPTIONS] <file>
    \\
    \\Actions: proofread, professional, casual, concise, expand, translate,
    \\         or the id of a custom action from the settings.
    \\Transcribe a local audio/video file to JSON (see `transcribe --help`).
    \\
    \\Options:
    \\  --lang <language>     Target language for translate (default: Spanish)
    \\  --level <level>       subtle | balanced | strong (default: balanced)
    \\  --profile <id>        AI profile to use (default: the active one)
    \\  --model <model>       Override the profile's model
    \\  --stream              Print the answer as it streams in
    \\  -v, --verbose         Diagnostics on stderr
    \\  -h, --help            This help
    \\
    \\`models` lists the built-in models ("Built-in" profiles, run by GhostPen
    \\itself with its embedded llama.cpp; download
    \\them in the app's Settings). A local profile runs the model through
    \\ghostpen, which must sit next to ghostpen-cli.
    \\
    \\TEXT is read from stdin when not given. Settings come from
    \\$GHOSTPEN_SETTINGS or the GhostPen app's settings.json.
    \\
;

const Args = struct {
    action: ?[]const u8 = null,
    instruction: ?[]const u8 = null,
    lang: []const u8 = "Spanish",
    level: ai.Level = .balanced,
    profile_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    stream: bool = false,
    verbose: bool = false,
    text_parts: std.ArrayList([]const u8) = .empty,
};

const ParsedArgs = union(enum) { options: Args, exit_code: u8 };
const Flag = enum { help, lang, level, profile, model, stream, verbose };
const flags = std.StaticStringMap(Flag).initComptime(.{
    .{ "-h", .help },           .{ "--help", .help },
    .{ "--lang", .lang },       .{ "--level", .level },
    .{ "--profile", .profile }, .{ "--model", .model },
    .{ "--stream", .stream },   .{ "-v", .verbose },
    .{ "--verbose", .verbose },
});

fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !ParsedArgs {
    var parsed: Args = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (flags.get(arg)) |flag| {
            switch (flag) {
                .help => {
                    try out.writeAll(usage);
                    return .{ .exit_code = 0 };
                },
                .stream => parsed.stream = true,
                .verbose => parsed.verbose = true,
                else => {
                    i += 1;
                    if (i == args.len) {
                        err.print("error: {s} needs a value\n", .{arg}) catch {};
                        return .{ .exit_code = 2 };
                    }
                    if (!try setOption(&parsed, flag, args[i], err)) return .{ .exit_code = 2 };
                },
            }
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            try err.print("error: unknown option {s}\n\n{s}", .{ arg, usage });
            return .{ .exit_code = 2 };
        } else if (parsed.action == null) {
            parsed.action = arg;
        } else if (std.mem.eql(u8, parsed.action.?, "prompt") and parsed.instruction == null) {
            parsed.instruction = arg;
        } else {
            try parsed.text_parts.append(arena, arg);
        }
    }
    return .{ .options = parsed };
}

fn setOption(parsed: *Args, flag: Flag, value: []const u8, err: *std.Io.Writer) !bool {
    switch (flag) {
        .lang => parsed.lang = value,
        .level => parsed.level = std.meta.stringToEnum(ai.Level, value) orelse {
            try err.writeAll("error: --level must be subtle, balanced or strong\n");
            return false;
        },
        .profile => parsed.profile_id = value,
        .model => parsed.model = value,
        else => unreachable,
    }
    return true;
}

test "CLI parser keeps prompt instruction and input separate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const result = try parseArgs(arena.allocator(), &.{ "ghostpen-cli", "--stream", "prompt", "Rewrite", "Some", "text", "--lang", "French" }, &writer, &writer);
    try std.testing.expectEqualStrings("prompt", result.options.action.?);
    try std.testing.expectEqualStrings("Rewrite", result.options.instruction.?);
    try std.testing.expectEqualStrings("French", result.options.lang);
    try std.testing.expectEqual(@as(usize, 2), result.options.text_parts.items.len);
    try std.testing.expect(result.options.stream);
}

pub fn main(init: std.process.Init) !u8 {
    const guard = @import("child_guard.zig");
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], guard.flag)) {
        const words = try init.arena.allocator().alloc([]const u8, args.len - 2);
        for (words, args[2..]) |*word, arg| word.* = arg;
        return guard.main(init.io, words);
    }
    guard.exe = try std.process.executablePathAlloc(init.io, init.arena.allocator());
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(io, &err_buf);
    defer out.interface.flush() catch {};
    defer err.interface.flush() catch {};

    if (args.len > 1 and std.mem.eql(u8, args[1], "transcribe")) {
        return @import("cli_transcribe.zig").run(init, guard.exe.?, args[2..], &out.interface, &err.interface);
    }

    const parsed = switch (try parseArgs(arena, args, &out.interface, &err.interface)) {
        .options => |options| options,
        .exit_code => |code| return code,
    };

    const s = loadSettings(io, gpa, arena, init.environ_map, if (parsed.verbose) &err.interface else null) catch |e| {
        try err.interface.print("error: can't read the settings: {s}\n", .{@errorName(e)});
        return 1;
    };

    const act = parsed.action orelse {
        try err.interface.writeAll(usage);
        return 2;
    };

    cli_io = io;
    cli_env = init.environ_map;
    cli_local = s.localLlm;
    ai.local_resolver = &resolveLocal;
    defer local_llm.unload(io);

    if (std.mem.eql(u8, act, "models")) return listModels(io, arena, init.environ_map, &out.interface, &err.interface);
    if (std.mem.eql(u8, act, "profiles")) {
        for (s.profiles) |p| {
            try out.interface.print("{s} {s}\t{s}\t{s}\t{s}\n", .{ if (std.mem.eql(u8, p.id, s.activeProfileId)) "*" else " ", p.id, p.name, p.model, p.baseUrl });
        }
        return 0;
    }

    return runAction(init, s, parsed, act, &out.interface, &err.interface);
}

fn listModels(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const own = llm_models.ownDir(arena, env) orelse {
        try err.writeAll("error: no data directory (HOME is not set)\n");
        return 1;
    };
    const st = try llm_models.status(io, arena, try llm_models.dirs(arena, own, env));
    for (st.models) |m| {
        try out.print("{s}\t{s}\t{d:.1} GB\t{s}\n", .{ m.id, m.name, @as(f64, @floatFromInt(m.size)) / 1e9, if (m.path.len > 0) m.path else if (m.partial > 0) "partial download" else "not downloaded" });
    }
    for (st.others) |o| try out.print("{s}\t{s}\t{d:.1} GB\tfound on disk\n", .{ o.id, o.name, @as(f64, @floatFromInt(o.size)) / 1e9 });
    return 0;
}

fn runAction(init: std.process.Init, s: settings.Settings, parsed: Args, act: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var profile = s.activeProfile();
    if (parsed.profile_id) |id| {
        for (s.profiles) |p| {
            if (std.mem.eql(u8, p.id, id)) {
                profile = p;
                break;
            }
        } else {
            try err.print("error: no profile '{s}' (see `ghostpen-cli profiles`)\n", .{id});
            return 1;
        }
    }

    const system: []const u8 = if (std.mem.eql(u8, act, "prompt")) blk: {
        const ins = parsed.instruction orelse {
            try err.writeAll("error: `prompt` needs an instruction\n");
            return 2;
        };
        break :blk try ai.instructionPrompt(arena, ins);
    } else if (try ai.builtinPrompt(arena, act, parsed.lang, parsed.level)) |p| p else blk: {
        for (s.customActions) |c| if (std.mem.eql(u8, c.id, act)) {
            if (c.model.len > 0) profile.model = c.model;
            break :blk c.prompt;
        };
        try err.print("error: Unknown action: {s}\n", .{act});
        return 1;
    };
    if (parsed.model) |m| profile.model = m;

    const text = if (parsed.text_parts.items.len > 0)
        try std.mem.join(arena, " ", parsed.text_parts.items)
    else
        stripBom(try @import("stdin_text.zig").read(io, arena, 4 * 1024 * 1024));
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        try err.writeAll("error: no text (give TEXT or pipe it on stdin)\n");
        return 2;
    }

    if (parsed.verbose) try err.print("profile {s} · model {s} · {s}\n", .{ profile.id, profile.model, profile.baseUrl });

    return runRequest(init, parsed.stream, .{ .profile = profile, .system = system, .user = .{ .text = text } }, out, err);
}

fn runRequest(init: std.process.Init, stream: bool, req: ai.Request, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    var diag: ai.Diag = .{};
    const result = if (stream) blk: {
        const Print = struct {
            w: *std.Io.Writer,
            streamed: std.ArrayList(u8) = .empty,
            arena: std.mem.Allocator,
            fn chunk(self: *@This(), delta: []const u8) void {
                self.streamed.appendSlice(self.arena, delta) catch {};
                self.w.writeAll(delta) catch {};
                self.w.flush() catch {};
            }
        };
        var p: Print = .{ .w = out, .arena = arena };
        const final = ai.completeStream(io, gpa, arena, .{ .req = req, .diag = &diag }, &p, Print.chunk) catch |e| return report(err, e, diag);
        try out.writeAll("\n");
        // The stream was the model's reasoning and a retry replaced it: print the answer.
        if (!std.mem.eql(u8, std.mem.trim(u8, p.streamed.items, " \t\r\n"), final)) {
            try out.print("--- answer:\n{s}\n", .{final});
        }
        break :blk final;
    } else ai.complete(io, gpa, arena, req, &diag) catch |e| return report(err, e, diag);

    if (!stream) try out.print("{s}\n", .{result});
    return 0;
}

var cli_io: std.Io = undefined;
var cli_env: *const std.process.Environ.Map = undefined;
var cli_local: settings.LocalLlm = .{};

/// `ai.local_resolver` for the CLI: the model in the app's folders, run by
/// the ghostpen next to this executable.
fn resolveLocal(arena: std.mem.Allocator, profile: settings.Profile, diag: *ai.Diag) ai.Error!local_llm.Config {
    const own = llm_models.ownDir(arena, cli_env) orelse {
        diag.message = "No data directory (HOME is not set).";
        return error.AiFailed;
    };
    const d = llm_models.dirs(arena, own, cli_env) catch return error.OutOfMemory;
    const path = try @import("local_model_path.zig").require(cli_io, arena, d, profile.model, " (see `ghostpen-cli models`; download it in GhostPen's Settings).", diag);
    const self = std.process.executablePathAlloc(cli_io, arena) catch {
        diag.message = "Can't find this executable's directory.";
        return error.AiFailed;
    };
    const exe = std.fs.path.join(arena, &.{ std.fs.path.dirname(self) orelse ".", if (builtin.os.tag == .windows) "ghostpen.exe" else "ghostpen" }) catch return error.OutOfMemory;
    return .{ .exe = exe, .model = path, .mmproj = llm_models.projector(cli_io, arena, d, path), .ctx = cli_local.ctxTokens, .gpu = cli_local.gpu, .moe_pct = cli_local.moePct, .idle_minutes = 0 };
}

/// Without a leading UTF-8 byte-order mark: Windows PowerShell pipes one to
/// native programs, and it would reach the model as part of the text.
fn stripBom(text: []u8) []u8 {
    const bom = "\xEF\xBB\xBF";
    return if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
}

test stripBom {
    var with = "\xEF\xBB\xBFteh text".*;
    try std.testing.expectEqualStrings("teh text", stripBom(&with));
    var without = "teh text".*;
    try std.testing.expectEqualStrings("teh text", stripBom(&without));
    var empty = "".*;
    try std.testing.expectEqualStrings("", stripBom(&empty));
}

fn report(w: *std.Io.Writer, e: ai.Error, diag: ai.Diag) u8 {
    w.print("error: {s}\n", .{if (e == error.AiFailed) diag.message else @errorName(e)}) catch {};
    return 1;
}

/// $GHOSTPEN_SETTINGS, else the GUI app's store file (Oriel's config dir for
/// the app id), else the defaults.
fn loadSettings(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, env: *const std.process.Environ.Map, verbose: ?*std.Io.Writer) !settings.Settings {
    _ = gpa;
    const path = env.get("GHOSTPEN_SETTINGS") orelse try defaultPath(arena, env) orelse {
        if (verbose) |v| try v.writeAll("settings: no config dir; using defaults\n");
        return .{};
    };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => {
            if (verbose) |v| try v.print("settings: {s} not found; using defaults\n", .{path});
            return .{};
        },
        else => return e,
    };
    if (verbose) |v| try v.print("settings: {s}\n", .{path});
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return .{};
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return settings.parse(arena, value);
}

/// Where Oriel's store keeps `settings.json` for the app id.
fn defaultPath(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    const id = settings.app_id;
    return switch (builtin.os.tag) {
        .windows => if (env.get("APPDATA")) |d| try std.fs.path.join(arena, &.{ d, id, "settings.json" }) else null,
        .macos => if (env.get("HOME")) |h| try std.fs.path.join(arena, &.{ h, "Library", "Application Support", id, "settings.json" }) else null,
        else => if (env.get("XDG_CONFIG_HOME")) |d|
            try std.fs.path.join(arena, &.{ d, id, "settings.json" })
        else if (env.get("HOME")) |h|
            try std.fs.path.join(arena, &.{ h, ".config", id, "settings.json" })
        else
            null,
    };
}
