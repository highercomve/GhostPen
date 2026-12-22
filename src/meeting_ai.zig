//! Meeting summaries, transcript prompts, chat progress, and notes.
const std = @import("std");
const oriel = @import("oriel");
const services = @import("app_services.zig");
const store = @import("meeting_store.zig");
const events = @import("app_events.zig").events;
const gpa = std.heap.smp_allocator;
const ai = @import("ai.zig");
const Meeting = store.Meeting;
const log = std.log.scoped(.meetings);

/// Input characters per summary request: the summary needs the context
/// more than the proofread does (it reads much more than it writes).
fn summaryBudget(s: services.Settings) usize {
    const p = s.activeProfile();
    if (!p.isLocal()) return 6000; // unknown context (Ollama's default is small)
    const ctx: usize = s.localLlm.ctxTokens;
    // ~3.5 characters a token, less the prompt and a ~700-token answer.
    return std.math.clamp((ctx -| 1500) * 3, 2000, 20_000);
}

/// Chat can read a long meeting directly when the selected local model has
/// room. The summary's 20k-character cap forced unnecessary map/reduce calls.
fn questionBudget(s: services.Settings) usize {
    if (!s.activeProfile().isLocal()) return summaryBudget(s);
    return std.math.clamp((@as(usize, s.localLlm.ctxTokens) -| 4096) * 2, 2000, 256_000);
}

test "meeting chat uses the selected local context without enlarging unknown remote contexts" {
    var s: services.Settings = .{};
    try std.testing.expectEqual(@as(usize, 6000), questionBudget(s));
    s.profiles = &.{.{ .id = "local", .name = "Local", .provider = "local", .model = "test" }};
    s.activeProfileId = "local";
    s.localLlm.ctxTokens = 131072;
    try std.testing.expect(questionBudget(s) > 200_000);
    s.localLlm.ctxTokens = 4096;
    try std.testing.expectEqual(@as(usize, 2000), questionBudget(s));
}

/// The meeting's summary (Markdown). A meeting too long for one request is
/// taken in parts: notes on each, then the summary of the notes (notes
/// that still don't fit are condensed again, a few rounds at most).
pub fn summarize(arena: std.mem.Allocator, id: []const u8, m: Meeting, s: services.Settings) ![]const u8 {
    const budget = summaryBudget(s);
    const parts = try store.summaryParts(arena, m, budget);
    if (parts.len == 1) return ask(arena, s, store.summary_system, parts[0]);
    // Progress: one step per part, plus the final request.
    const total: f64 = @floatFromInt(parts.len + 1);
    var notes: std.ArrayList([]const u8) = .empty;
    for (parts, 0..) |part, i| {
        const prompt = try std.fmt.allocPrint(arena, "Part {d} of {d} of the meeting:\n\n{s}", .{ i + 1, parts.len, part });
        try notes.append(arena, try ask(arena, s, store.summary_part_system, prompt));
        emitState(id, "summarizing", @as(f64, @floatFromInt(i + 1)) / total, "");
    }
    var current = notes.items;
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        const groups = try store.groupNotes(arena, current, budget);
        if (groups.len == 1) return ask(arena, s, store.summary_system, try std.fmt.allocPrint(arena, "Notes on the meeting's parts, in order:\n\n{s}", .{groups[0]}));
        var next: std.ArrayList([]const u8) = .empty;
        for (groups) |g| try next.append(arena, try ask(arena, s, store.summary_part_system, g));
        current = next.items;
    }
    // Still too long after four rounds: the summary of the first group's worth.
    const groups = try store.groupNotes(arena, current, budget);
    return ask(arena, s, store.summary_system, groups[0]);
}

/// The user's question over the meeting: the answer at once when the
/// meeting fits one request, else notes on what each part has on it
/// (parts with nothing are skipped), then the answer from the notes.
pub const ChatRun = struct {
    arena: std.mem.Allocator,
    id: []const u8,
    prompt: []const u8,
    began: std.Io.Timestamp,
    totals: ai.telemetry.Stats = .{},
    active: ai.telemetry.Stats = .{},
    part: usize = 0,
    parts: usize = 0,

    pub fn elapsed(self: *ChatRun) u64 {
        return @intCast(@max(self.began.durationTo(std.Io.Clock.awake.now(services.io())).toMilliseconds(), 0));
    }

    pub fn snapshot(self: *ChatRun) ai.telemetry.Stats {
        var stats = ai.telemetry.combine(self.totals, self.active);
        stats.elapsedMs = self.elapsed();
        return stats;
    }

    fn observer(self: *ChatRun) ai.telemetry.Observer {
        return .{ .context = self, .callback = report };
    }

    fn report(context: *anyopaque, progress: ai.telemetry.Progress) void {
        const self: *ChatRun = @ptrCast(@alignCast(context));
        self.active = progress.stats;
        self.active.model = self.arena.dupe(u8, progress.stats.model) catch "";
        self.active.backend = self.arena.dupe(u8, progress.stats.backend) catch "";
        if (progress.stage == .complete) {
            self.totals = ai.telemetry.combine(self.totals, self.active);
            self.active = .{};
        }
        self.publish(if (progress.stage == .complete) .loading_conversation else progress.stage, progress.prefilledTokens);
    }

    pub fn publish(self: *ChatRun, stage: ai.telemetry.Stage, processed: ?u64) void {
        const status: ChatStatus = .{
            .id = self.id,
            .prompt = self.prompt,
            .stage = stage,
            .stats = self.snapshot(),
            .prefilledTokens = processed,
            .prefillTotalTokens = self.active.promptTokens,
            .part = self.part,
            .parts = self.parts,
        };
        chat_status_mutex.lockUncancelable(services.io());
        chat_status = status;
        chat_status_mutex.unlock(services.io());
        events.emit(.@"ghostpen://meeting-chat-progress", status);
    }
};

const ChatStatus = @import("app_events.zig").ChatStatus;
var chat_status_mutex: std.Io.Mutex = .init;
var chat_status: ?ChatStatus = null;

pub fn clearChatStatus() void {
    chat_status_mutex.lockUncancelable(services.io());
    defer chat_status_mutex.unlock(services.io());
    chat_status = null;
}

pub const MeetingQuestion = struct {
    m: Meeting,
    s: services.Settings,
    prompt: []const u8,
};

pub fn askMeeting(arena: std.mem.Allocator, root: []const u8, id: []const u8, question: MeetingQuestion, chat: *ChatRun) ![]const u8 {
    const m = question.m;
    const s = question.s;
    const prompt = question.prompt;
    const personal_notes = try store.loadPersonalNotes(services.io(), arena, root, id);
    var budget = questionBudget(s);
    // A runner can shrink its actual context to fit memory. Tokenization also
    // varies by language/model: retry smaller groups only for context errors.
    for (0..8) |_| {
        return answerMeetingParts(arena, id, .{ .m = m, .s = s, .prompt = prompt, .personal_notes = personal_notes, .budget = budget }, chat) catch |err| {
            if (err != error.CommandFailed or budget <= 2000) return err;
            const why = oriel.ipc.errorText(err);
            if (!contextTooLong(why)) return err;
            budget = @max(budget / 2, 2000);
            log.info("meeting {s}: context limit reached; retrying chat with {d}-character groups", .{ id, budget });
            continue;
        };
    }
    return oriel.ipc.fail("The meeting could not fit the model's context. Raise its context size in Settings.", .{});
}

fn contextTooLong(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "context") != null and
        (std.mem.indexOf(u8, message, "too long") != null or
            std.mem.indexOf(u8, message, "context_length_exceeded") != null or
            std.mem.indexOf(u8, message, "maximum context length") != null);
}

const QuestionParts = struct {
    m: Meeting,
    s: services.Settings,
    prompt: []const u8,
    personal_notes: []const u8,
    budget: usize,
};

fn answerMeetingParts(arena: std.mem.Allocator, id: []const u8, question: QuestionParts, chat: *ChatRun) ![]const u8 {
    const m = question.m;
    const s = question.s;
    const prompt = question.prompt;
    const personal_notes = question.personal_notes;
    const budget = question.budget;
    const parts = try store.questionParts(arena, m, personal_notes, budget);
    log.info("meeting {s}: chat reads {d} source group(s), {d}-character budget", .{ id, parts.len, budget });
    if (parts.len == 0) return oriel.ipc.fail("Nothing to ask about yet. Add notes or transcribe the meeting first.", .{});
    chat.parts = if (parts.len > 1) parts.len + 1 else 1;
    chat.part = 1;
    chat.totals.conversationMs = chat.elapsed() -| chat.totals.queueMs;
    if (parts.len == 1) return answerMeeting(arena, id, .{ .m = m, .s = s, .prompt = prompt, .body = parts[0] }, chat);
    const total: f64 = @floatFromInt(parts.len + 1);
    var notes: std.ArrayList([]const u8) = .empty;
    for (parts, 0..) |part, i| {
        chat.part = i + 1;
        const body = try std.fmt.allocPrint(arena, "Source part {d} of {d} of the meeting:\n\n{s}", .{ i + 1, parts.len, part });
        const n = try askObserved(arena, s, store.ask_part_system, try store.askPrompt(arena, m, prompt, body), chat.observer());
        if (!store.isNone(n)) try notes.append(arena, n);
        emitState(id, "asking", @as(f64, @floatFromInt(i + 1)) / total, "");
    }
    if (notes.items.len == 0) return answerMeeting(arena, id, .{ .m = m, .s = s, .prompt = prompt, .body = "(No part of the meeting had anything on this request.)" }, chat);
    var current = notes.items;
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        const groups = try store.groupNotes(arena, current, budget);
        if (groups.len == 1) break;
        var next: std.ArrayList([]const u8) = .empty;
        for (groups) |g| {
            const n = try askObserved(arena, s, store.ask_part_system, try store.askPrompt(arena, m, prompt, g), chat.observer());
            if (!store.isNone(n)) try next.append(arena, n);
        }
        current = next.items;
    }
    const groups = try store.groupNotes(arena, current, budget);
    const body = try std.fmt.allocPrint(arena, "Notes on the meeting's parts, in order:\n\n{s}", .{if (groups.len > 0) groups[0] else "(none)"});
    return answerMeeting(arena, id, .{ .m = m, .s = s, .prompt = prompt, .body = body }, chat);
}

const QuestionAnswer = struct {
    m: Meeting,
    s: services.Settings,
    prompt: []const u8,
    body: []const u8,
};

fn answerMeeting(arena: std.mem.Allocator, id: []const u8, question: QuestionAnswer, chat: *ChatRun) ![]const u8 {
    const m = question.m;
    const s = question.s;
    const prompt = question.prompt;
    const body = question.body;
    chat.part = chat.parts;
    const Emit = struct {
        id: []const u8,
        prompt: []const u8,
        chat: *ChatRun,
        fn chunk(self: *@This(), text: []const u8) void {
            if (self.chat.totals.firstTokenMs == null) self.chat.totals.firstTokenMs = self.chat.elapsed();
            events.emit(.@"ghostpen://meeting-answer", .{ .id = self.id, .prompt = self.prompt, .text = text, .reset = false });
        }
    };
    var emit: Emit = .{ .id = id, .prompt = prompt, .chat = chat };
    events.emit(.@"ghostpen://meeting-answer", .{ .id = id, .prompt = prompt, .text = "", .reset = true });
    var diag: ai.Diag = .{};
    return ai.completeStream(services.io(), gpa, arena, .{ .req = .{
        .profile = s.activeProfile(),
        .system = store.ask_system,
        .user = .{ .text = try store.askPrompt(arena, m, prompt, body) },
        .observer = chat.observer(),
    }, .diag = &diag }, &emit, Emit.chunk) catch |err|
        return if (err == error.AiFailed) oriel.ipc.fail("{s}", .{diag.message}) else err;
}

/// The saved notes whose ids are in `kept` (the page's list after a
/// Delete): it only removes answers, never adds or rewrites one.
pub fn keptNotes(arena: std.mem.Allocator, saved: []const store.Note, kept: []const store.Note) ![]const store.Note {
    var out: std.ArrayList(store.Note) = .empty;
    for (saved) |n| {
        for (kept) |k| {
            if (std.mem.eql(u8, n.id, k.id)) {
                try out.append(arena, n);
                break;
            }
        }
    }
    return out.items;
}

/// The notes with this answer: replacing note `replace` (asked again), else
/// a new note at the end.
pub fn withNote(arena: std.mem.Allocator, notes: []const store.Note, replace: []const u8, prompt: []const u8, answer: []const u8, stats: ?ai.telemetry.Stats) ![]const store.Note {
    const now = std.Io.Clock.real.now(services.io()).toMilliseconds();
    var out: std.ArrayList(store.Note) = .empty;
    var replaced = false;
    var max: usize = 0;
    for (notes) |n| {
        if (n.id.len > 1 and n.id[0] == 'n') max = @max(max, std.fmt.parseInt(usize, n.id[1..], 10) catch 0);
        if (replace.len > 0 and std.mem.eql(u8, n.id, replace)) {
            try out.append(arena, .{ .id = n.id, .prompt = prompt, .answer = answer, .askedAt = now, .stats = stats });
            replaced = true;
        } else try out.append(arena, n);
    }
    if (!replaced) try out.append(arena, .{ .id = try std.fmt.allocPrint(arena, "n{d}", .{max + 1}), .prompt = prompt, .answer = answer, .askedAt = now, .stats = stats });
    return out.items;
}

/// One request to the active profile; the answer trimmed, a ```markdown
/// fence the model wrapped it in taken off.
pub fn ask(arena: std.mem.Allocator, s: services.Settings, system: []const u8, user: []const u8) ![]const u8 {
    return askObserved(arena, s, system, user, null);
}

fn askObserved(arena: std.mem.Allocator, s: services.Settings, system: []const u8, user: []const u8, observer: ?ai.telemetry.Observer) ![]const u8 {
    var diag: ai.Diag = .{};
    const answer = ai.complete(services.io(), gpa, arena, .{ .profile = s.activeProfile(), .system = system, .user = .{ .text = user }, .observer = observer }, &diag) catch |err|
        return if (err == error.AiFailed) oriel.ipc.fail("{s}", .{diag.message}) else err;
    var t = std.mem.trim(u8, answer, " \t\r\n");
    if (std.mem.startsWith(u8, t, "```")) {
        if (std.mem.indexOfScalar(u8, t, '\n')) |nl| t = t[nl + 1 ..];
        if (std.mem.endsWith(u8, t, "```")) t = t[0 .. t.len - 3];
        t = std.mem.trim(u8, t, " \t\r\n");
    }
    return t;
}

/// Input characters per proofread request: what fits the model's context
/// with the answer (about as long) and the prompt.
pub fn batchBudget(s: services.Settings) usize {
    const p = s.activeProfile();
    if (!p.isLocal()) return 3000; // unknown context (Ollama's default is small)
    const ctx: usize = s.localLlm.ctxTokens;
    // ~3.5 characters a token, input + answer + prompt.
    return std.math.clamp((ctx -| 600) * 3 / 2, 1000, 8000);
}

test keptNotes {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const saved = [_]store.Note{ .{ .id = "n1", .prompt = "p1", .answer = "a1" }, .{ .id = "n2", .prompt = "p2", .answer = "a2" } };
    // Delete n1; a forged n3 and a rewritten n2 change nothing else.
    const kept = try keptNotes(a, &saved, &.{ .{ .id = "n2", .prompt = "x", .answer = "forged" }, .{ .id = "n3", .prompt = "new" } });
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("a2", kept[0].answer);
}
pub fn emitState(id: []const u8, state: []const u8, progress: f64, message: []const u8) void {
    events.emit(.@"ghostpen://meeting", .{ .id = id, .state = state, .progress = progress, .message = message });
}

/// Save `m` with a new state and tell the windows.
pub fn meetings_chat_status(arena: std.mem.Allocator, args: struct { id: []const u8 }) !?ChatStatus {
    chat_status_mutex.lockUncancelable(services.io());
    defer chat_status_mutex.unlock(services.io());
    var status = chat_status orelse return null;
    if (!std.mem.eql(u8, status.id, args.id)) return null;
    status.id = try arena.dupe(u8, status.id);
    status.prompt = try arena.dupe(u8, status.prompt);
    status.stats.model = try arena.dupe(u8, status.stats.model);
    status.stats.backend = try arena.dupe(u8, status.stats.backend);
    return status;
}
