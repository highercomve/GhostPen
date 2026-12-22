//! Command-line flags handled before the desktop app starts.
const std = @import("std");
const oriel = @import("oriel");
const tts = @import("tts.zig");

pub fn earlyExit(gpa: std.mem.Allocator, args: []const []const u8, tts_ready: bool) ?u8 {
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print(
                \\Usage: ghostpen [--trigger | --voice-input | --captions | --settings | --playground | --summary | --meetings | --research | --tray]
                \\       ghostpen say [OPTIONS] [TEXT...]   (speak aloud; `ghostpen say --help`)
                \\       ghostpen logs [-f | --follow]
                \\       ghostpen research add|describe|search|grant|revoke|embed|mcp ...   (`ghostpen research --help`)
                \\
                \\A running GhostPen receives these flags from later launches, so a
                \\desktop keybinding can run e.g. `ghostpen --trigger`.
                \\
            , .{});
            return 0;
        }
        if (std.mem.eql(u8, a, "-V") or std.mem.eql(u8, a, "--version")) {
            std.debug.print("ghostpen {s}\n", .{@import("ghostpen_build").version});
            return 0;
        }
        // `ghostpen --say "text" [--lang en-us] [--voice af_heart] [--model id]`:
        // read it through the built-in voice, then exit. The first run
        // downloads the model and the voice (see src/tts.zig).
        if (std.mem.eql(u8, a, "--say")) return sayLegacy(gpa, args, tts_ready);
    }
    return null;
}

fn sayLegacy(gpa: std.mem.Allocator, args: []const []const u8, tts_ready: bool) u8 {
    const req = legacyRequest(args[2..]);
    if (!tts_ready) {
        std.debug.print("No data directory for the voice.\n", .{});
        return 1;
    }
    defer oriel.tts.deinit();
    const r = tts.say(gpa, req) catch return 1;
    defer {
        gpa.free(r.voice);
        gpa.free(r.lang);
        gpa.free(r.backend);
    }
    std.debug.print("Said it ({s}, {s}, on {s}): first audio in {d} ms (model load {d} ms), {d:.1} s of audio synthesized in {d} ms.\n", .{
        r.voice, r.lang, r.backend, r.first_audio_ms, r.load_ms, r.audio_s, r.synth_ms,
    });
    return 0;
}

fn legacyRequest(rest: []const []const u8) tts.Request {
    var req: tts.Request = .{ .text = "Hello" };
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        const value = if (i + 1 < rest.len) rest[i + 1] else null;
        if (value) |v| {
            if (std.mem.eql(u8, arg, "--lang")) req.lang = v;
            if (std.mem.eql(u8, arg, "--voice")) req.voice = v;
            if (std.mem.eql(u8, arg, "--model")) req.model = v;
            if (std.mem.eql(u8, arg, "--lang") or std.mem.eql(u8, arg, "--voice") or std.mem.eql(u8, arg, "--model")) {
                i += 1;
                continue;
            }
        }
        req.text = arg;
    }
    return req;
}
