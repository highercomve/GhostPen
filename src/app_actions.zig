//! Clipboard selection, synthetic input, and AI editing commands.
const std = @import("std");
const oriel = @import("oriel");
const app = @import("oriel_app");
const ai = @import("ai.zig");
const settings_mod = @import("settings.zig");
const image = @import("image.zig");
const local_llm = @import("local_llm.zig");
const llm_models = @import("llm_models.zig");
const services = @import("app_services.zig");
const windows = @import("app_windows.zig");
const event_api = @import("app_events.zig");
const AiProgress = event_api.AiProgress;
const events = event_api.events;
const Settings = settings_mod.Settings;
const App = oriel.App;
const gpa = oriel.gpa;
const log = std.log.scoped(.ghostpen);

/// What the menu works on (the clipboard after the trigger's copy), and what
/// the clipboard held before (restored after pasting). Owned by `gpa`.
const Content = union(enum) {
    empty,
    text: []u8,
    image: []u8, // PNG

    fn deinit(self: Content) void {
        switch (self) {
            .empty => {},
            .text, .image => |b| gpa.free(b),
        }
    }

    fn eql(self: Content, other: Content) bool {
        return switch (self) {
            .empty => other == .empty,
            .text => |b| other == .text and std.mem.eql(u8, b, other.text),
            .image => |b| other == .image and std.mem.eql(u8, b, other.image),
        };
    }
};

var state_mutex: std.Io.Mutex = .init;
var current_input: Content = .empty;
var snapshot: Content = .empty;
/// Where `current_input` came from. Only `selection` may be pasted over: the
/// rest was on the clipboard before, whatever is selected now.
var input_source: Source = .selection;
/// From a trigger until its menu is dismissed or its result delivered.
var menu_open = false;
/// The menu shows the clipboard and nothing was done with it: a copy that
/// comes late may still replace it (`takeLateCopy`). Counts the triggers.
var awaits_copy: ?u32 = null;
var trigger_count: u32 = 0;

const Source = enum {
    /// Copied from the app for this menu, or manual mode, where the user
    /// copies (and pastes) by hand.
    selection,
    clipboard,
    /// Ctrl+C was sent, but this desktop doesn't tell whether it copied:
    /// `get_selection` compares.
    unverified,
};

/// What came of the synthetic Ctrl+C.
const Copied = enum { yes, no, unknown };

fn replace(slot: *Content, new: Content) void {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    slot.deinit();
    slot.* = new;
}

/// Take the snapshot; the caller owns it. Whoever takes it decides what the
/// clipboard holds next: `deliver` for a result, else `menu_dismissed`.
fn takeSnapshot() Content {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    defer snapshot = .empty;
    menu_open = false;
    awaits_copy = null;
    return snapshot;
}

/// Put a taken snapshot back, unless a new trigger took its own meanwhile.
fn returnSnapshot(snap: Content) void {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    if (snapshot == .empty) snapshot = snap else snap.deinit();
}

/// A trigger: copy the selection for the menu, and keep what the clipboard
/// held before. Returns this trigger's number for `takeLateCopy`.
fn captureSelection(desktop: anytype) u32 {
    // The shortcut's own keys are usually still down, and the app would get
    // them with the Ctrl+C (Ctrl+Alt+C), which copies nothing.
    const keys_up = desktop.waitKeysUp();
    const before = desktop.readContent();
    const copied: Copied = if (keys_up) desktop.copy() else .no;
    if (copied == .no) log.info("the shortcut copied nothing: the menu gets the clipboard", .{});
    const now: Content = if (copied == .no) .empty else desktop.readContent();
    defer now.deinit();

    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    // The menu is still open from the last trigger, and its text is still
    // what the clipboard holds (Ctrl+C in the menu copies it again): keep
    // that, where it came from, and the clipboard from before.
    const same = menu_open and current_input != .empty and before.eql(current_input);
    trigger_count +%= 1;
    if (same and (copied == .no or now.eql(current_input))) {
        before.deinit();
        return trigger_count;
    }
    if (same) {
        before.deinit();
    } else {
        snapshot.deinit();
        snapshot = before;
    }
    current_input.deinit();
    current_input = .empty; // `get_selection` reads it
    input_source = switch (copied) {
        .yes => .selection,
        .no => .clipboard,
        .unknown => .unverified,
    };
    menu_open = true;
    awaits_copy = if (copied == .no and keys_up) trigger_count else null;
    return trigger_count;
}

/// The app answered the Ctrl+C of `trigger` after its menu was shown. Returns
/// whether the menu now has to read the clipboard again: not when it was
/// closed, its text was already used, or the clipboard holds the same as
/// before (the menu's own "Copy all").
fn takeLateCopy(desktop: anytype, trigger: u32) bool {
    const now = desktop.readContent();
    defer now.deinit();
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    if (awaits_copy != trigger or now == .empty or now.eql(snapshot)) return false;
    awaits_copy = null;
    current_input.deinit();
    current_input = .empty;
    input_source = .selection;
    return true;
}

/// `content` is what the menu works on now. Returns whether it was on the
/// clipboard already, rather than selected.
fn setInput(content: Content) bool {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    current_input.deinit();
    current_input = content;
    if (input_source == .unverified and content != .empty)
        input_source = if (content.eql(snapshot)) .clipboard else .selection;
    return input_source == .clipboard;
}

/// An action starts on the input. Whether its result is shown, never pasted by
/// itself.
fn inputFromClipboard() bool {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    awaits_copy = null;
    return input_source != .selection;
}

/// What `deliver` and `menu_dismissed` do to the desktop; the tests bring
/// their own.
const Desktop = struct {
    /// Since the Ctrl+C of `copy`; null without one, or when this desktop
    /// doesn't tell.
    watch: ?oriel.clipboard.Watch = null,

    fn deinit(d: *Desktop) void {
        if (d.watch) |*w| w.deinit();
    }

    /// Whether Ctrl+C can work: false when a key was held for too long.
    fn waitKeysUp(_: *Desktop) bool {
        return waitForKeys();
    }

    fn readContent(_: *Desktop) Content {
        return readClipboard();
    }

    /// Ctrl+C, and whether the app then put something on the clipboard: also
    /// when that is the same text as before.
    fn copy(d: *Desktop) Copied {
        if (!oriel.input.available) return .no;
        d.watch = @as(oriel.clipboard.Watch, undefined);
        d.watch.?.init(gpa) catch |err| {
            if (err != error.Unsupported) log.warn("can't watch the clipboard: {s}", .{@errorName(err)});
            d.watch = null;
        };
        oriel.input.copy() catch |err| {
            log.warn("synthetic copy failed: {s}", .{@errorName(err)});
            return .no;
        };
        return d.copiedWithin(copy_timeout_ms);
    }

    fn copiedWithin(d: *Desktop, timeout_ms: u32) Copied {
        if (d.watch) |*w| {
            const changed = w.changed(timeout_ms) catch |err| {
                log.warn("can't watch the clipboard: {s}", .{@errorName(err)});
                return .unknown;
            };
            return if (changed) .yes else .no;
        }
        return .unknown;
    }

    fn readText(_: *Desktop) ![]u8 {
        return oriel.clipboard.readText(gpa);
    }

    fn writeText(_: *Desktop, text: []const u8) !void {
        return oriel.clipboard.writeText(text);
    }

    fn canPaste(_: *Desktop, s: Settings) bool {
        // Android has no synthetic input: the result is copied (and shown).
        return oriel.input.available and useSynthetic(s);
    }

    /// Hide the menu, so the app underneath gets the keystroke.
    fn hideMenu(_: *Desktop) void {
        App.runOnMain({}, struct {
            fn hide(_: void) void {
                if (App.getWindow("main")) |w| w.hide();
            }
        }.hide);
        services.io().sleep(.fromMilliseconds(150), .awake) catch {};
    }

    fn paste(_: *Desktop) !void {
        if (!oriel.input.available) return error.InputUnavailable;
        return oriel.input.paste();
    }

    /// Takes ownership of `snap`.
    fn restore(_: *Desktop, snap: Content, delay_ms: u64) void {
        if (delay_ms == 0) return restoreSnapshot(snap, 0);
        const t = std.Thread.spawn(.{}, restoreSnapshot, .{ snap, delay_ms }) catch |err| {
            log.warn("the previous clipboard is not restored: {s}", .{@errorName(err)});
            return snap.deinit();
        };
        t.detach();
    }
};

/// How long the keys of a shortcut may stay down before the menu opens (or a
/// dictation ends) without them coming up.
const keys_timeout_ms = 2500;
/// How long the menu waits for the app to answer Ctrl+C. All of it passes only
/// when nothing is selected.
const copy_timeout_ms = 400;
/// How long after that the answer of a busy app still counts.
const late_copy_ms = 3000;

fn waitForKeys() bool {
    if (!oriel.input.available) return true;
    const keys = oriel.input.waitModifiersUp(keys_timeout_ms) catch |err| {
        log.warn("can't tell which keys are down: {s}", .{@errorName(err)});
        return true;
    };
    if (keys == .held) log.info("the shortcut's keys are still down after {d} ms", .{keys_timeout_ms});
    return keys != .held;
}

pub fn acquireBusy() !void {
    if (services.context.?.busy.swap(true, .acq_rel)) return oriel.ipc.fail("Another action is still running.", .{});
}

/// Synthetic copy/paste works here (probed once at startup, off the UI
/// thread); without it GhostPen runs in manual-copy mode.
var input_available: std.atomic.Value(bool) = .init(false);
var input_probed: std.atomic.Value(bool) = .init(false);

pub fn useSynthetic(s: Settings) bool {
    return input_available.load(.acquire) or s.forceSynthetic;
}

/// Wait (briefly) for the startup probe: a `--trigger` at launch must not
/// fall into manual mode just because the probe hasn't finished.
fn waitForInputProbe() void {
    var waited: u32 = 0;
    while (!input_probed.load(.acquire) and waited < 2000) : (waited += 20) {
        services.io().sleep(.fromMilliseconds(20), .awake) catch return;
    }
}

/// `{kind: "empty"} | {kind: "text", text} | {kind: "image", preview, width, height}`.
const SelectionInfo = struct {
    kind: []const u8,
    /// Nothing was selected: this was on the clipboard before.
    from_clipboard: bool = false,
    text: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,

    pub fn jsonStringify(self: SelectionInfo, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write(self.kind);
        try jw.objectField("from_clipboard");
        try jw.write(self.from_clipboard);
        if (self.text) |t| {
            try jw.objectField("text");
            try jw.write(t);
        }
        if (self.preview) |p| {
            try jw.objectField("preview");
            try jw.write(p);
            try jw.objectField("width");
            try jw.write(self.width orelse 0);
            try jw.objectField("height");
            try jw.write(self.height orelse 0);
        }
        try jw.endObject();
    }
};

const ProcessResult = struct {
    output: []const u8,
    pasted: bool,
    manual: bool,
    /// Shown in the menu instead of pasted (Shift+action, or Settings).
    shown: bool = false,
};

/// A local model setting for display: the catalog name, or the file's name.
pub fn localModelName(model: []const u8) []const u8 {
    if (llm_models.find(model)) |e| return e.name;
    const base = std.fs.path.basename(if (std.mem.startsWith(u8, model, "file:")) model["file:".len..] else model);
    return if (std.ascii.endsWithIgnoreCase(base, ".gguf")) base[0 .. base.len - ".gguf".len] else base;
}

// ---- AI helpers ------------------------------------------------------------------------

fn parseLevel(level: ?[]const u8) ai.Level {
    return std.meta.stringToEnum(ai.Level, level orelse "balanced") orelse .balanced;
}

const Resolved = struct { system: []const u8, profile: settings_mod.Profile };

/// System prompt and profile for an action id (built-in or custom).
fn resolveAction(arena: std.mem.Allocator, s: Settings, action: []const u8, lang: ?[]const u8, level: ai.Level) !Resolved {
    var profile = s.activeProfile();
    if (try ai.builtinPrompt(arena, action, lang, level)) |p| return .{ .system = p, .profile = profile };
    for (s.customActions) |c| if (std.mem.eql(u8, c.id, action)) {
        if (c.model.len > 0) profile.model = c.model;
        return .{ .system = c.prompt, .profile = profile };
    };
    return oriel.ipc.fail("Unknown action: {s}", .{action});
}

/// Emit the first ai-progress event for a request about to run, so the menu
/// leaves "Starting…" at once, and return the model name to report. A
/// connected service is one request ("waiting"); the built-in model streams,
/// so it reads "loading" until it's in memory, then "reading".
fn emitFirstProgress(profile: settings_mod.Profile) []const u8 {
    const local = profile.isLocal();
    const model = if (local) localModelName(profile.model) else profile.name;
    const first: []const u8 = if (!local) "waiting" else if (local_llm.loaded()) "reading" else "loading";
    events.emitTo("main", .@"ghostpen://ai-progress", AiProgress{ .stage = first, .model = model }) catch {};
    return model;
}

/// A menu action's completion, telling the menu how it goes
/// (ghostpen://ai-progress). The built-in model streams, so the tokens are
/// counted as they come; a connected service is one request.
fn completeWithProgress(arena: std.mem.Allocator, req: ai.Request) ![]const u8 {
    if (req.cancellation) |c| if (c.cancelled()) return requestCancelled();
    const local = req.profile.isLocal();
    const model = emitFirstProgress(req.profile);
    if (!local) return complete(arena, req);

    const Counter = struct {
        model: []const u8,
        start: std.Io.Timestamp,
        first_token: ?std.Io.Timestamp = null,
        tokens: u32 = 0,
        last_ms: i64 = -1000,

        fn chunk(c: *@This(), _: []const u8) void {
            const now = std.Io.Clock.awake.now(services.io());
            if (c.first_token == null) c.first_token = now;
            c.tokens += 1;
            const ms = c.start.durationTo(now).toMilliseconds();
            if (ms - c.last_ms < 120) return; // a few updates a second
            c.last_ms = ms;
            const writing_ms = c.first_token.?.durationTo(now).toMilliseconds();
            const tok_s: f32 = if (writing_ms > 0) @as(f32, @floatFromInt(c.tokens)) * 1000 / @as(f32, @floatFromInt(writing_ms)) else 0;
            events.emitTo("main", .@"ghostpen://ai-progress", AiProgress{ .stage = "writing", .model = c.model, .tokens = c.tokens, .tok_s = tok_s }) catch {};
        }
    };
    var counter: Counter = .{ .model = model, .start = std.Io.Clock.awake.now(services.io()) };
    var diag: ai.Diag = .{};
    const result = ai.completeStream(services.io(), gpa, arena, .{ .req = req, .diag = &diag }, &counter, Counter.chunk);
    return finishRequest(result, req.profile, diag.message, counter.start);
}

fn complete(arena: std.mem.Allocator, req: ai.Request) ![]const u8 {
    var diag: ai.Diag = .{};
    const start = std.Io.Clock.awake.now(services.io());
    const result = ai.complete(services.io(), gpa, arena, req, &diag);
    return finishRequest(result, req.profile, diag.message, start);
}

fn finishRequest(result: ai.Error![]const u8, profile: settings_mod.Profile, message: []const u8, start: std.Io.Timestamp) ![]const u8 {
    const out = result catch |err| {
        log.warn("AI request ({s} {s}) failed: {s}", .{ profile.name, profile.model, if (err == error.AiFailed) message else @errorName(err) });
        return switch (err) {
            error.AiFailed => oriel.ipc.fail("{s}", .{message}),
            else => err,
        };
    };
    const ms = start.durationTo(std.Io.Clock.awake.now(services.io())).toMilliseconds();
    log.info("AI request ({s} {s}): {d} chars in {d} ms", .{ profile.name, profile.model, out.len, ms });
    if (std.mem.trim(u8, out, " \t\r\n").len == 0) log.warn("AI request returned only whitespace", .{});
    return out;
}

/// AI translation for captions (runs on the captions worker).
pub fn translateText(arena: std.mem.Allocator, text: []const u8, target: []const u8) ![]const u8 {
    const s = try services.context.?.shared.get(services.io(), arena);
    const system = (try ai.builtinPrompt(arena, "translate", target, .balanced)).?;
    var diag: ai.Diag = .{};
    return ai.complete(services.io(), gpa, arena, .{ .profile = s.activeProfile(), .system = system, .user = .{ .text = text } }, &diag);
}

/// The built-in proofread prompt, for dictation.
pub fn proofread(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const s = try services.context.?.shared.get(services.io(), arena);
    const system = (try ai.builtinPrompt(arena, "proofread", null, .balanced)).?;
    var diag: ai.Diag = .{};
    return ai.complete(services.io(), gpa, arena, .{ .profile = s.activeProfile(), .system = system, .user = .{ .text = text } }, &diag);
}

/// Dictation's delivery: `output` on the clipboard, `label`'s window hidden
/// (focus goes back to the app underneath), pasted there, and the previous
/// clipboard back after the restore delay. False when synthetic input isn't
/// available: the text then stays on the clipboard.
pub fn pasteFromWindow(label: []const u8, output: []const u8, s: Settings) !bool {
    const prev = readClipboard();
    oriel.clipboard.writeText(output) catch |err| {
        prev.deinit();
        return err;
    };
    if (!useSynthetic(s)) {
        prev.deinit();
        return false;
    }
    const Hide = struct {
        fn run(l: []const u8) void {
            if (App.getWindow(l)) |w| w.hide();
        }
    };
    App.runOnMain(label, Hide.run);
    services.io().sleep(.fromMilliseconds(150), .awake) catch {};
    if (!oriel.input.available) return false;
    // Ended with its shortcut, whose keys can still be down.
    if (!waitForKeys()) {
        prev.deinit();
        return false;
    }
    oriel.input.paste() catch |err| {
        log.warn("dictation: paste failed ({s}); the text is on the clipboard", .{@errorName(err)});
        prev.deinit();
        return false;
    };
    log.info("dictation: {d} chars pasted; the previous clipboard comes back in {d} ms", .{ output.len, s.restoreDelayMs });
    const t = std.Thread.spawn(.{}, restoreSnapshot, .{ prev, s.restoreDelayMs }) catch {
        prev.deinit();
        return true;
    };
    t.detach();
    return true;
}

fn requestCancelled() error{CommandFailed} {
    log.info("the menu's request was cancelled", .{});
    return oriel.ipc.fail("Request cancelled.", .{});
}

/// What happens to an action's result: shown, pasted, or nothing when the
/// menu was closed meanwhile. The last look at `cancellation`: `deliver`
/// hides the menu, and the page then cancels as for any closed menu.
fn finishAction(desktop: anytype, cancellation: local_llm.Cancellation, output: []const u8, s: Settings, show: bool) !ProcessResult {
    if (cancellation.cancelled()) return requestCancelled();
    if (show or s.showResults()) return showResult(output);
    return deliverTo(desktop, output, s);
}

/// The result stays in the menu (with Copy): nothing pasted, the clipboard
/// untouched, e.g. for text selected in something read-only.
fn showResult(output: []const u8) ProcessResult {
    log.info("deliver: {d} chars shown in the menu", .{output.len});
    return .{ .output = output, .pasted = false, .manual = false, .shown = true };
}

/// Put the result on the clipboard, paste it into the app underneath (hide
/// the menu first so it gets the keystroke), then restore what the
/// clipboard held before.
fn deliver(output: []const u8, s: Settings) !ProcessResult {
    var desktop: Desktop = .{};
    return deliverTo(&desktop, output, s);
}

fn deliverTo(desktop: anytype, output: []const u8, s: Settings) !ProcessResult {
    // Before anything else: hiding the menu below makes its page call
    // `menu_dismissed`, which must find no snapshot to restore or drop. A new
    // trigger during the restore delay must not replace it either.
    const snap = takeSnapshot();
    desktop.writeText(output) catch |err| {
        returnSnapshot(snap); // the menu stays open: closing it restores
        log.warn("deliver: writing the clipboard failed: {s}", .{@errorName(err)});
        return oriel.ipc.fail("Could not write the clipboard ({s}).", .{@errorName(err)});
    };
    if (!desktop.canPaste(s)) {
        snap.deinit();
        log.info("deliver: {d} chars on the clipboard (manual mode: paste with Ctrl+V)", .{output.len});
        return .{ .output = output, .pasted = false, .manual = true };
    }

    desktop.hideMenu();
    desktop.paste() catch |err| {
        snap.deinit();
        log.warn("paste failed ({s}); the result is on the clipboard", .{@errorName(err)});
        return .{ .output = output, .pasted = false, .manual = true };
    };
    log.info("deliver: {d} chars on the clipboard, Ctrl+V sent; the previous clipboard comes back in {d} ms", .{ output.len, s.restoreDelayMs });

    // Restore after the target app has read the clipboard.
    desktop.restore(snap, s.restoreDelayMs);
    return .{ .output = output, .pasted = true, .manual = false };
}

fn restoreSnapshot(snap: Content, delay_ms: u64) void {
    defer snap.deinit();
    services.io().sleep(.fromMilliseconds(@intCast(@min(delay_ms, 60_000))), .awake) catch {};
    // Nothing was read before the copy: the result stays, rather than an
    // emptied clipboard.
    if (snap == .empty) return log.info("no previous clipboard to restore", .{});
    (switch (snap) {
        .empty => unreachable,
        .text => |t| oriel.clipboard.writeText(t),
        .image => |png| oriel.clipboard.writeImage(png),
    }) catch |err| return log.warn("restoring the previous clipboard ({s}) failed: {s}", .{ @tagName(snap), @errorName(err) });
    log.info("previous clipboard restored ({s})", .{@tagName(snap)});
}

// ---- the trigger (hotkey / tray / --trigger) -------------------------------------------

/// Snapshot the clipboard, copy the selection, then show the menu. Runs on
/// its own thread: clipboard reads and the copy delay must not block the UI.
pub fn triggerMenuFlow() void {
    const t = std.Thread.spawn(.{}, triggerWorker, .{}) catch |err| {
        log.err("trigger: {s}", .{@errorName(err)});
        return;
    };
    t.detach();
}

var capturing: std.atomic.Value(bool) = .init(false);

fn triggerWorker() void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // The menu starts over: a request still running is for the last selection.
    cancel_ai(gpa, .{});
    const s = services.context.?.shared.get(services.io(), arena_state.allocator()) catch Settings{};
    waitForInputProbe();

    var desktop: Desktop = .{};
    defer desktop.deinit();
    var trigger: u32 = undefined;
    const synthetic = useSynthetic(s);
    if (synthetic) {
        // Pressed again before the first one was done.
        if (capturing.swap(true, .acq_rel)) return;
        defer capturing.store(false, .release);
        trigger = captureSelection(&desktop);
    } else {
        replace(&snapshot, .empty);
        replace(&current_input, .empty);
        state_mutex.lockUncancelable(services.io());
        input_source = .selection;
        state_mutex.unlock(services.io());
    }
    App.runOnMain({}, showMenu);

    if (!synthetic or !awaitsCopy(trigger)) return;
    if (desktop.copiedWithin(late_copy_ms) == .yes and takeLateCopy(&desktop, trigger)) {
        log.info("the selection came late: the menu gets it now", .{});
        App.runOnMain({}, showMenu);
    }
}

fn awaitsCopy(trigger: u32) bool {
    state_mutex.lockUncancelable(services.io());
    defer state_mutex.unlock(services.io());
    return awaits_copy == trigger;
}

fn showMenu(_: void) void {
    windows.showWindow("main", true);
    events.emitTo("main", .@"ghostpen://show", .{}) catch {};
}

/// The clipboard now: text when there is some, else an image; empty when
/// neither, or when it can't be read: an action then goes on without a
/// clipboard to restore, and the log says why.
fn readClipboard() Content {
    return readClipboardChecked() catch |err| {
        log.warn("the clipboard can't be read ({s}): it will not be restored", .{@errorName(err)});
        return .empty;
    };
}

/// Like `readClipboard`, but an error when the clipboard can't be read at all.
fn readClipboardChecked() !Content {
    var text_err: ?anyerror = null;
    if (oriel.clipboard.readText(gpa)) |text| {
        // An image offered as text (an X11 owner that serves its data for any
        // target, e.g. xclip) arrives as binary: that's not text.
        if (std.mem.trim(u8, text, " \t\r\n").len > 0 and isText(text)) return .{ .text = text };
        gpa.free(text);
    } else |err| text_err = err;
    if (oriel.clipboard.readImage(gpa)) |maybe| {
        if (maybe) |png| return .{ .image = png };
    } else |err| if (text_err != null) return err;
    // GTK reports an empty clipboard as ClipboardReadFailed; anything else
    // (a timeout, out of memory) is not "empty".
    if (text_err) |err| if (err != error.ClipboardReadFailed) return err;
    return .empty;
}

/// Valid UTF-8 without control characters other than tab and line breaks
/// (binary data that GTK turned into "text" keeps its control bytes).
fn isText(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    for (bytes) |c| switch (c) {
        '\t', '\n', '\r' => {},
        0...8, 11, 12, 14...31, 127 => return false,
        else => {},
    };
    return true;
}

test isText {
    try std.testing.expect(isText("teh quick brown fox"));
    try std.testing.expect(isText("año · 日本"));
    try std.testing.expect(!isText("\x89PNG\r\n\x1a\n"));
    try std.testing.expect(!isText("a\x00b"));
    // What GTK makes of a PNG served as text.
    try std.testing.expect(!isText("\\89PNG\r\n\x1a\n"));
    try std.testing.expect(isText("line one\r\n\tindented"));
}

/// The page's message for an image `image.fitWithin` refused or could not read.
fn imageFail(err: anyerror) error{CommandFailed} {
    return switch (err) {
        error.ImageTooLarge => oriel.ipc.fail("The image is too large (over {d} megapixels).", .{image.max_pixels / 1_000_000}),
        else => oriel.ipc.fail("Could not read the image ({s}).", .{@errorName(err)}),
    };
}

fn selectionText(arena: std.mem.Allocator) ![]const u8 {
    {
        state_mutex.lockUncancelable(services.io());
        defer state_mutex.unlock(services.io());
        switch (current_input) {
            .text => |t| return arena.dupe(u8, t),
            .image => return oriel.ipc.fail("An image is selected: extract its text first.", .{}),
            .empty => {},
        }
    }
    const text = oriel.clipboard.readText(gpa) catch |err| return oriel.ipc.fail("Could not read the clipboard ({s}).", .{@errorName(err)});
    defer gpa.free(text);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return oriel.ipc.fail("Nothing selected: highlight some text, then trigger GhostPen.", .{});
    return arena.dupe(u8, text);
}

pub fn probeInput() void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    defer input_probed.store(true, .release);
    if (!oriel.input.available) return;
    const check = oriel.input.check(arena.allocator(), .{ .io = services.io(), .icon_png = app.build.icon.? }) catch return;
    input_available.store(check.ok, .release);
    if (!check.ok) log.info("synthetic input unavailable ({s}): manual-copy mode", .{check.detail});
}

/// The clipboard's text, when there is any (the summary window's link
/// box prefills from it: the URL is usually just copied).
pub fn clipboard_text(arena: std.mem.Allocator) ![]const u8 {
    const t = oriel.clipboard.readText(gpa) catch |err| {
        log.warn("the clipboard's text can't be read: {s}", .{@errorName(err)});
        return "";
    };
    defer gpa.free(t);
    return arena.dupe(u8, t);
}

/// The clipboard (after the trigger's copy): text first, then an image.
pub fn get_selection(arena: std.mem.Allocator) !SelectionInfo {
    const content = readClipboardChecked() catch |err| return oriel.ipc.fail("Could not read the clipboard ({s}).", .{@errorName(err)});
    errdefer content.deinit();
    var info: SelectionInfo = switch (content) {
        .empty => .{ .kind = "empty" },
        .text => |t| .{ .kind = "text", .text = try arena.dupe(u8, t) },
        .image => |png| blk: {
            const size = image.pngSize(png) orelse image.Size{ .width = 0, .height = 0 };
            const thumb = image.fitWithin(gpa, png, 512) catch |err| return imageFail(err);
            defer gpa.free(thumb);
            const uri = try image.dataUri(gpa, thumb);
            defer gpa.free(uri);
            break :blk .{ .kind = "image", .preview = try arena.dupe(u8, uri), .width = size.width, .height = size.height };
        },
    };
    info.from_clipboard = setInput(content);
    return info;
}

/// OCR of the selected image through the vision model; the text becomes
/// the working selection.
pub fn extract_image_text(arena: std.mem.Allocator, args: struct { request: u64 }) ![]const u8 {
    const cancellation = menuCancellation(args.request);
    try acquireBusy();
    defer services.context.?.busy.store(false, .release);
    const s = try services.context.?.shared.get(services.io(), arena);

    state_mutex.lockUncancelable(services.io());
    const png: ?[]u8 = switch (current_input) {
        .image => |p| arena.dupe(u8, p) catch null,
        else => null,
    };
    state_mutex.unlock(services.io());
    const src = png orelse return oriel.ipc.fail("No image selected.", .{});

    const scaled = image.fitWithin(gpa, src, s.ocr.maxDimension) catch |err| return imageFail(err);
    defer gpa.free(scaled);
    var profile = s.activeProfile();
    if (s.ocr.modelOverride.len > 0) profile.model = s.ocr.modelOverride;
    const system = if (std.mem.trim(u8, s.ocr.systemPrompt, " \t\r\n").len > 0) s.ocr.systemPrompt else ai.ocr_system_prompt;

    // Report what's happening now: with no event the menu sits on
    // "Starting…" for the whole (non-streamed) OCR request.
    _ = emitFirstProgress(profile);

    var diag: ai.Diag = .{};
    const text = ai.complete(services.io(), gpa, arena, .{
        .cancellation = cancellation,
        .profile = profile,
        .system = system,
        .user = .{ .image_with_text = .{ .text = ai.ocr_user_text, .png = scaled } },
    }, &diag) catch |err| switch (err) {
        error.AiFailed => return if (std.mem.startsWith(u8, diag.message, "API 4"))
            oriel.ipc.fail("The active model may not support images (try a vision model like gemma4:e4b). {s}", .{diag.message})
        else
            oriel.ipc.fail("{s}", .{diag.message}),
        else => return err,
    };
    if (cancellation.cancelled()) return requestCancelled();
    replace(&current_input, .{ .text = try gpa.dupe(u8, text) });
    return text;
}

pub fn copy_text(_: std.mem.Allocator, args: struct { text: []const u8 }) !void {
    oriel.clipboard.writeText(args.text) catch |err| return oriel.ipc.fail("Could not write the clipboard ({s}).", .{@errorName(err)});
}

/// Paste a result the user read in the menu (after Shift+action): put it
/// on the clipboard and send Ctrl+V to the app underneath, like a normal
/// action would have done right away.
pub fn paste_result(arena: std.mem.Allocator, args: struct { text: []const u8 }) !ProcessResult {
    try acquireBusy();
    defer services.context.?.busy.store(false, .release);
    const s = try services.context.?.shared.get(services.io(), arena);
    return deliver(args.text, s);
}

/// `show`: keep the result in the menu (Shift+action) instead of pasting
/// it over the selection; also when Settings say "show".
pub fn process_ai_action(arena: std.mem.Allocator, args: struct { action: []const u8, targetLang: ?[]const u8 = null, level: ?[]const u8 = null, show: bool = false, request: u64 }) !ProcessResult {
    const cancellation = menuCancellation(args.request);
    try acquireBusy();
    defer services.context.?.busy.store(false, .release);
    const s = try services.context.?.shared.get(services.io(), arena);
    const text = try selectionText(arena);
    const show = args.show or inputFromClipboard();
    log.info("action {s}{s}{s} ({s}) on {d} chars", .{ args.action, if (args.targetLang != null) " → " else "", args.targetLang orelse "", args.level orelse "balanced", text.len });
    const r = try resolveAction(arena, s, args.action, args.targetLang, parseLevel(args.level));
    const output = try completeWithProgress(arena, .{ .profile = r.profile, .system = r.system, .user = .{ .text = text }, .cancellation = cancellation });
    var desktop: Desktop = .{};
    return finishAction(&desktop, cancellation, output, s, show);
}

pub fn process_ai_custom(arena: std.mem.Allocator, args: struct { instruction: []const u8, show: bool = false, request: u64 }) !ProcessResult {
    const cancellation = menuCancellation(args.request);
    try acquireBusy();
    defer services.context.?.busy.store(false, .release);
    const s = try services.context.?.shared.get(services.io(), arena);
    const text = try selectionText(arena);
    const show = args.show or inputFromClipboard();
    const system = try ai.instructionPrompt(arena, args.instruction);
    const output = try completeWithProgress(arena, .{ .profile = s.activeProfile(), .system = system, .user = .{ .text = text }, .cancellation = cancellation });
    var desktop: Desktop = .{};
    return finishAction(&desktop, cancellation, output, s, show);
}

/// Playground: transform text directly, no clipboard.
pub fn process_text(arena: std.mem.Allocator, args: struct { action: []const u8, targetLang: ?[]const u8 = null, level: ?[]const u8 = null, text: []const u8 }) ![]const u8 {
    const s = try services.context.?.shared.get(services.io(), arena);
    const r = try resolveAction(arena, s, args.action, args.targetLang, parseLevel(args.level));
    return complete(arena, .{ .profile = r.profile, .system = r.system, .user = .{ .text = args.text } });
}

/// Streaming variant: `ghostpen://chunk` per delta, then `done` (the
/// final text, which replaces the chunks) or `error`, to the Playground.
/// `instruction` (the Playground's prompt bar) replaces the action with a
/// freeform one, like the menu's process_ai_custom.
pub fn process_text_stream(arena: std.mem.Allocator, args: struct { action: []const u8, targetLang: ?[]const u8 = null, level: ?[]const u8 = null, text: []const u8, instruction: ?[]const u8 = null }) !void {
    const s = try services.context.?.shared.get(services.io(), arena);
    const r: Resolved = if (args.instruction) |ins|
        .{ .profile = s.activeProfile(), .system = try ai.instructionPrompt(arena, ins) }
    else
        try resolveAction(arena, s, args.action, args.targetLang, parseLevel(args.level));
    const Emit = struct {
        fn chunk(_: void, delta: []const u8) void {
            events.emitTo(windows.windowFor("playground"), .@"ghostpen://chunk", delta) catch {};
        }
    };
    var diag: ai.Diag = .{};
    const final = ai.completeStream(services.io(), gpa, arena, .{ .req = .{ .profile = r.profile, .system = r.system, .user = .{ .text = args.text } }, .diag = &diag }, {}, Emit.chunk) catch |err| {
        const msg = if (err == error.AiFailed) diag.message else @errorName(err);
        events.emitTo(windows.windowFor("playground"), .@"ghostpen://error", msg) catch {};
        return;
    };
    events.emitTo(windows.windowFor("playground"), .@"ghostpen://done", final) catch {};
}

// ---- Summarize a link ----

/// The menu closed without pasting (Escape, Close, a cancelled or failed
/// action): put back what the clipboard held before the trigger's copy,
/// unless the clipboard changed since (the user copied something else).
/// Also called when `deliver` hides the menu: it has taken the snapshot then,
/// and nothing happens here.
pub fn menu_dismissed(_: std.mem.Allocator) void {
    var desktop: Desktop = .{};
    dismissOn(&desktop);
}

fn dismissOn(desktop: anytype) void {
    state_mutex.lockUncancelable(services.io());
    const snap = snapshot;
    snapshot = .empty;
    menu_open = false;
    awaits_copy = null;
    const copied: ?[]u8 = switch (current_input) {
        .text => |t| gpa.dupe(u8, t) catch null,
        else => null,
    };
    state_mutex.unlock(services.io());
    defer if (copied) |c| gpa.free(c);
    if (snap == .empty) return;
    const still_selection = blk: {
        const now = desktop.readText() catch |err| {
            log.warn("the clipboard can't be read ({s}): the previous one is not restored", .{@errorName(err)});
            break :blk false;
        };
        defer gpa.free(now);
        // An image selection has no text to compare: the clipboard then holds no text.
        break :blk if (copied) |c| std.mem.eql(u8, now, c) else std.mem.trim(u8, now, " \t\r\n").len == 0;
    };
    if (!still_selection) {
        snap.deinit();
        return;
    }
    desktop.restore(snap, 0);
}

/// A clipboard and an app to paste into. Hiding the menu runs the page's
/// `cancel_ai` and `menu_dismissed`, as the real window does (Menu.tsx,
/// visibilitychange).
const TestDesktop = struct {
    clipboard: []const u8,
    buf: [32]u8 = undefined,
    pasted: []const u8 = "",
    pasted_buf: [32]u8 = undefined,
    fail_write: bool = false,
    fail_paste: bool = false,
    /// What Ctrl+C copies, if anything.
    selected: ?[]const u8 = null,
    keys_up: bool = true,
    /// Whether this desktop tells about clipboard changes.
    tells: bool = true,
    sent_copy: bool = false,

    fn waitKeysUp(d: *TestDesktop) bool {
        return d.keys_up;
    }

    fn readContent(d: *TestDesktop) Content {
        return .{ .text = d.readText() catch unreachable };
    }

    fn copy(d: *TestDesktop) Copied {
        d.sent_copy = true;
        if (d.selected) |text| d.clipboard = text;
        if (!d.tells) return .unknown;
        return if (d.selected != null) .yes else .no;
    }

    fn readText(d: *TestDesktop) ![]u8 {
        return gpa.dupe(u8, d.clipboard);
    }

    fn writeText(d: *TestDesktop, text: []const u8) !void {
        if (d.fail_write) return error.ClipboardSetFailed;
        d.clipboard = std.fmt.bufPrint(&d.buf, "{s}", .{text}) catch unreachable;
    }

    fn canPaste(_: *TestDesktop, _: Settings) bool {
        return true;
    }

    fn hideMenu(d: *TestDesktop) void {
        cancel_ai(gpa, .{});
        dismissOn(d);
    }

    fn paste(d: *TestDesktop) !void {
        if (d.fail_paste) return error.NoKeyboard;
        d.pasted = std.fmt.bufPrint(&d.pasted_buf, "{s}", .{d.clipboard}) catch unreachable;
    }

    fn restore(d: *TestDesktop, snap: Content, _: u64) void {
        defer snap.deinit();
        if (snap == .text) d.writeText(snap.text) catch unreachable;
    }

    /// The state after a trigger: `old` was copied before, `selection` now.
    fn trigger(old: []const u8, selection: []const u8) !TestDesktop {
        replace(&snapshot, if (old.len > 0) .{ .text = try gpa.dupe(u8, old) } else .empty);
        replace(&current_input, .{ .text = try gpa.dupe(u8, selection) });
        input_source = .selection;
        menu_open = true;
        return .{ .clipboard = selection };
    }

    fn reset() void {
        replace(&snapshot, .empty);
        replace(&current_input, .empty);
        input_source = .selection;
        menu_open = false;
        awaits_copy = null;
    }
};

test "deliver pastes the result and restores the clipboard although hiding dismisses the menu" {
    defer TestDesktop.reset();
    // "same": the text was already right, so the result equals the selection.
    for ([_][]const u8{ "result", "same" }) |output| {
        var d = try TestDesktop.trigger("old", "same");
        const r = try finishAction(&d, menuCancellation(menu_request(gpa)), output, .{}, false);
        try std.testing.expect(r.pasted);
        try std.testing.expectEqualStrings(output, d.pasted);
        try std.testing.expectEqualStrings("old", d.clipboard);
    }
}

test "the menu gets the selection, and pastes over it" {
    defer TestDesktop.reset();
    // "old" selected: the same text as on the clipboard is still a selection.
    for ([_][]const u8{ "selection", "old" }) |selected| {
        var d: TestDesktop = .{ .clipboard = "old", .selected = selected };
        _ = captureSelection(&d);
        try std.testing.expect(!setInput(d.readContent()));
        try std.testing.expectEqualStrings(selected, current_input.text);
        const r = try finishAction(&d, menuCancellation(menu_request(gpa)), "result", .{}, inputFromClipboard());
        try std.testing.expect(r.pasted);
        try std.testing.expectEqualStrings("old", d.clipboard);
    }
}

test "when nothing was copied, the old clipboard is never pasted over the selection" {
    defer TestDesktop.reset();
    const cases = [_]TestDesktop{
        .{ .clipboard = "old", .selected = null }, // nothing selected, a terminal
        .{ .clipboard = "old", .selected = "selection", .keys_up = false }, // the shortcut held
        .{ .clipboard = "old", .selected = null, .tells = false }, // no way to watch the clipboard
    };
    for (cases) |case| {
        var d = case;
        _ = captureSelection(&d);
        try std.testing.expectEqual(case.keys_up, d.sent_copy);
        try std.testing.expect(setInput(d.readContent())); // "From clipboard"
        const r = try finishAction(&d, menuCancellation(menu_request(gpa)), "result", .{}, inputFromClipboard());
        try std.testing.expect(r.shown and !r.pasted);
        try std.testing.expectEqualStrings("", d.pasted);
        dismissOn(&d);
        try std.testing.expectEqualStrings("old", d.clipboard);
    }

    // Before the page read anything, too.
    var early: TestDesktop = .{ .clipboard = "old", .selected = null };
    _ = captureSelection(&early);
    try std.testing.expect(inputFromClipboard());

    var untold: TestDesktop = .{ .clipboard = "old", .selected = "selection", .tells = false };
    _ = captureSelection(&untold);
    try std.testing.expect(!setInput(untold.readContent()));
}

test "a copy that comes after the menu opened replaces the clipboard's text" {
    defer TestDesktop.reset();
    var d: TestDesktop = .{ .clipboard = "old", .selected = null };
    const trigger = captureSelection(&d);
    try std.testing.expect(setInput(d.readContent()));
    try std.testing.expect(!takeLateCopy(&d, trigger)); // "Copy all" in the menu
    try std.testing.expect(setInput(d.readContent()));
    d.clipboard = "selection";
    try std.testing.expect(takeLateCopy(&d, trigger));
    try std.testing.expect(!setInput(d.readContent()));
    const r = try finishAction(&d, menuCancellation(menu_request(gpa)), "result", .{}, inputFromClipboard());
    try std.testing.expect(r.pasted);
    try std.testing.expectEqualStrings("old", d.clipboard);

    // Not when an action already used that text, the menu was closed, or
    // another trigger came.
    d = .{ .clipboard = "old", .selected = null };
    const used = captureSelection(&d);
    _ = setInput(d.readContent());
    try std.testing.expect(inputFromClipboard());
    d.clipboard = "late";
    try std.testing.expect(!takeLateCopy(&d, used));
    try std.testing.expect(inputFromClipboard());
    const closed = captureSelection(&d);
    dismissOn(&d);
    try std.testing.expect(!takeLateCopy(&d, closed));
    const first = captureSelection(&d);
    dismissOn(&d);
    _ = captureSelection(&d);
    try std.testing.expect(!takeLateCopy(&d, first));
}

test "a trigger while the menu is open keeps its text and the clipboard from before the first" {
    defer TestDesktop.reset();
    for ([_]?[]const u8{ "selection", null }) |selected| {
        var d: TestDesktop = .{ .clipboard = "old", .selected = selected };
        _ = captureSelection(&d);
        const from_clipboard = setInput(d.readContent());
        try std.testing.expectEqual(selected == null, from_clipboard);
        // The menu has the focus now: Ctrl+C copies its own text, or nothing.
        for ([_]?[]const u8{ d.clipboard, null }) |in_menu| {
            d.selected = in_menu;
            _ = captureSelection(&d);
            try std.testing.expectEqual(from_clipboard, setInput(d.readContent()));
        }
        dismissOn(&d);
        try std.testing.expectEqualStrings("old", d.clipboard);

        // Dismissed: the same text on the clipboard is old now.
        d.selected = null;
        _ = captureSelection(&d);
        try std.testing.expect(setInput(d.readContent()));
        dismissOn(&d);
    }

    // Another selection, made with the menu still open.
    var d: TestDesktop = .{ .clipboard = "old", .selected = "selection" };
    _ = captureSelection(&d);
    _ = setInput(d.readContent());
    d.selected = "another";
    _ = captureSelection(&d);
    try std.testing.expect(!setInput(d.readContent()));
    try std.testing.expectEqualStrings("another", current_input.text);
    dismissOn(&d);
    try std.testing.expectEqualStrings("old", d.clipboard);

    // Something else was copied since: that is what to restore.
    d = .{ .clipboard = "old", .selected = "selection" };
    _ = captureSelection(&d);
    _ = setInput(d.readContent());
    d.clipboard = "newer";
    _ = captureSelection(&d);
    _ = setInput(d.readContent());
    dismissOn(&d);
    try std.testing.expectEqualStrings("newer", d.clipboard);
}

test "a cancelled request sends and pastes nothing" {
    defer TestDesktop.reset();
    // Before the request's worker got to run.
    const waiting = menuCancellation(menu_request(gpa));
    cancel_ai(gpa, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.CommandFailed, completeWithProgress(arena.allocator(), .{
        .profile = (Settings{}).activeProfile(),
        .system = "",
        .user = .{ .text = "selection" },
        .cancellation = waiting,
    }));

    // After the answer, before its delivery; also when it would be shown.
    for ([_]bool{ false, true }) |show| {
        var d = try TestDesktop.trigger("old", "selection");
        const done = menuCancellation(menu_request(gpa));
        cancel_ai(gpa, .{});
        dismissOn(&d);
        try std.testing.expectError(error.CommandFailed, finishAction(&d, done, "result", .{}, show));
        try std.testing.expectEqualStrings("", d.pasted);
        try std.testing.expectEqualStrings("old", d.clipboard);
    }

    // Another window's Stop leaves the menu's request alone.
    const running = menuCancellation(menu_request(gpa));
    cancel_ai(gpa, .{ .scope = .summary });
    try std.testing.expect(!running.cancelled());
}

test "without a previous clipboard, or when the paste fails, the result stays on it" {
    defer TestDesktop.reset();
    var empty = try TestDesktop.trigger("", "selection");
    _ = try deliverTo(&empty, "result", .{});
    try std.testing.expectEqualStrings("result", empty.clipboard);

    var failing = try TestDesktop.trigger("old", "same");
    failing.fail_paste = true;
    const r = try deliverTo(&failing, "same", .{});
    try std.testing.expect(!r.pasted and r.manual);
    try std.testing.expectEqualStrings("same", failing.clipboard);
}

test "dismissing the menu restores the clipboard, also after a failed write" {
    defer TestDesktop.reset();
    var d = try TestDesktop.trigger("old", "selection");
    d.fail_write = true;
    try std.testing.expectError(error.CommandFailed, deliverTo(&d, "result", .{}));
    d.fail_write = false;
    dismissOn(&d);
    try std.testing.expectEqualStrings("old", d.clipboard);

    // The user copied something else while the menu was open: that stays.
    var changed = try TestDesktop.trigger("old", "selection");
    changed.clipboard = "newer";
    dismissOn(&changed);
    try std.testing.expectEqualStrings("newer", changed.clipboard);
}

var menu_cancel: std.atomic.Value(u64) = .init(0);
pub var summary_cancel: std.atomic.Value(u64) = .init(0);

/// The number the menu's next request passes along; `cancel_ai` ends every
/// request with an earlier one. Both run on the main thread, in the page's
/// order, so a cancel also reaches a request still waiting for a worker.
pub fn menu_request(_: std.mem.Allocator) u64 {
    return menu_cancel.load(.acquire);
}

fn menuCancellation(request: u64) local_llm.Cancellation {
    return .{ .generation = &menu_cancel, .started = request };
}

/// Cancel only the request that belongs to the window issuing Stop.
pub fn cancel_ai(_: std.mem.Allocator, args: struct { scope: enum { menu, summary } = .menu }) void {
    local_llm.cancelScoped(services.io(), switch (args.scope) {
        .menu => &menu_cancel,
        .summary => &summary_cancel,
    });
}

pub fn inputAvailable() bool {
    return input_available.load(.acquire);
}
