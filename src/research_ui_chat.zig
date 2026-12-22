//! Desktop Research: asking the active AI profile about one source or the
//! whole library, streaming its answer to the window and saving it.
const std = @import("std");
const oriel = @import("oriel");
const ai = @import("ai.zig");
const Cancellation = @import("local_llm.zig").Cancellation;
const chat = @import("research_chat.zig");
const store = @import("research_store.zig");
const embed = @import("research_embed.zig");
const app = @import("research_app.zig");
const indexing = @import("research_ui_index.zig");

const log = std.log.scoped(.research);
const gpa = std.heap.smp_allocator;

/// The answer as it is written. `reset` starts it over (a shorter retry).
pub const AnswerChunk = struct { job_id: []const u8, text: []const u8, reset: bool = false };
const events = oriel.App.events(struct { @"ghostpen://research-answer": AnswerChunk });

/// One question at a time; `stop` counts up to cancel the one running.
var asking: std.Io.Mutex = .init;
var stop: std.atomic.Value(u64) = .init(0);

const max_question = 4000;
/// Below this a request that still doesn't fit won't fit.
const min_budget = 3000;

/// Bytes of passages the profile's model can take. A service's context isn't
/// known: a generous start, halved when it refuses. Ollama doesn't refuse, it
/// cuts the start off in silence, and its default context is small.
fn startBudget(s: app.Settings) usize {
    const profile = s.activeProfile();
    if (profile.isLocal()) return std.math.clamp((@as(usize, s.localLlm.ctxTokens) -| 3000) * 3, min_budget, 120_000);
    if (profile.isSystem()) return 6000;
    if (std.mem.indexOf(u8, profile.baseUrl, ":11434") != null) return 8000;
    return 96_000;
}

fn contextTooLong(message: []const u8) bool {
    for ([_][]const u8{ "context length", "context_length", "context size", "too long", "too many tokens", "maximum context", "exceed" }) |sign|
        if (std.ascii.indexOfIgnoreCase(message, sign) != null) return true;
    return false;
}

const Asked = struct {
    job_id: []const u8,
    question: []const u8,
    source_id: ?i64,
    replace: ?i64,
    cancel: Cancellation,
};

/// The question to search with: a short follow-up says little on its own.
fn searchText(arena: std.mem.Allocator, question: []const u8, earlier: []const chat.Answer) ![]const u8 {
    if (question.len >= 40 or earlier.len == 0) return question;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ earlier[earlier.len - 1].question, question });
}

fn answer(arena: std.mem.Allocator, asked: Asked) !?chat.Answer {
    const settings = try app.settings(arena);
    const profile = settings.activeProfile();
    var earlier: []const chat.Answer = &.{};
    var titles: std.ArrayList([]const u8) = .empty;
    {
        const db = try app.openLibrary(arena);
        defer db.close();
        const saved = try chat.list(db, arena, asked.source_id);
        // Asked again, an answer is replaced: only what came before it counts.
        earlier = for (saved, 0..) |a, i| {
            if (asked.replace == a.id) break saved[0..i];
        } else saved;
        if (asked.source_id == null)
            for (try db.listSources(arena, try db.everything(arena), store.max_sources)) |s| try titles.append(arena, s.title);
    }
    const text = try searchText(arena, asked.question, earlier);
    var diag: embed.Diag = .{};
    var service = indexing.embeddingService(embed.ServiceEmbedder.query_timeout_ms);
    // Without embeddings the question's words find the passages.
    const vector = try embed.embedQuery(service.embedder(), arena, text, &diag);
    const split = if (asked.source_id == null) try chat.parts(arena, asked.question) else &.{};
    const parts = try arena.alloc(chat.Part, split.len);
    for (parts, split) |*part, words|
        part.* = .{ .text = words, .vector = if (vector == null) null else try embed.embedQuery(service.embedder(), arena, words, &diag) };

    var budget = startBudget(settings);
    while (true) {
        const found = blk: {
            const db = try app.openLibrary(arena);
            defer db.close();
            break :blk try chat.context(db, arena, .{ .text = text, .source_id = asked.source_id, .vector = vector, .parts = parts, .budget = budget });
        };
        if (found.passages.len == 0) return oriel.ipc.fail("Nothing saved here to answer from yet.", .{});
        if (asked.cancel.cancelled()) return null;
        log.info("ask: {d} passages, {d}-byte budget", .{ found.passages.len, budget });
        const prompt = try chat.prompt(arena, .{ .question = asked.question, .context = found, .earlier = earlier, .titles = titles.items });
        const written = try request(arena, asked, profile, prompt);
        switch (written) {
            .cancelled => return null,
            .failed => |message| {
                if (!contextTooLong(message) or budget <= min_budget) return oriel.ipc.fail("{s}", .{message});
                budget = @max(budget / 2, min_budget);
            },
            .text => |reply| return .{
                .id = 0,
                .source_id = asked.source_id,
                .question = asked.question,
                .answer = reply,
                .citations = try chat.citations(arena, reply, found.passages),
                .model = profile.model,
                .created_at = std.Io.Clock.real.now(app.io()).toSeconds(),
            },
        }
    }
}

const Written = union(enum) { text: []const u8, failed: []const u8, cancelled };

fn request(arena: std.mem.Allocator, asked: Asked, profile: @TypeOf(@as(app.Settings, undefined).activeProfile()), prompt: []const u8) !Written {
    const Emit = struct {
        job_id: []const u8,
        fn chunk(self: *@This(), text: []const u8) void {
            events.emit(.@"ghostpen://research-answer", .{ .job_id = self.job_id, .text = text });
        }
    };
    var emit: Emit = .{ .job_id = asked.job_id };
    events.emit(.@"ghostpen://research-answer", .{ .job_id = asked.job_id, .text = "", .reset = true });
    var diag: ai.Diag = .{};
    const reply = ai.completeStream(app.io(), gpa, arena, .{ .req = .{
        .cancellation = asked.cancel,
        .profile = profile,
        .system = chat.system,
        .user = .{ .text = prompt },
    }, .diag = &diag }, &emit, Emit.chunk) catch |err| {
        if (asked.cancel.cancelled()) return .cancelled;
        return if (err == error.AiFailed) .{ .failed = diag.message } else err;
    };
    return if (asked.cancel.cancelled()) .cancelled else .{ .text = reply };
}

pub const Commands = struct {
    /// The saved questions and answers about one source, or about the library.
    pub fn research_chat(arena: std.mem.Allocator, args: struct { source_id: ?i64 = null }) ![]const chat.Answer {
        const db = try app.openLibrary(arena);
        defer db.close();
        return chat.list(db, arena, args.source_id);
    }

    /// Ask, wait for the answer (it streams as `ghostpen://research-answer`)
    /// and save it, in place of the answer `replace` if given. Null when it
    /// was stopped.
    pub fn research_ask(arena: std.mem.Allocator, args: struct { job_id: []const u8, question: []const u8, source_id: ?i64 = null, replace: ?i64 = null }) !?chat.Answer {
        const question = std.mem.trim(u8, args.question, " \t\r\n");
        if (question.len == 0) return oriel.ipc.fail("Type a question first.", .{});
        if (question.len > max_question) return oriel.ipc.fail("The question is too long (up to {d} bytes).", .{max_question});
        const cancel = Cancellation.snapshot(&stop);
        if (!asking.tryLock()) return oriel.ipc.fail("Another research answer is still being written. Wait for it, or stop it.", .{});
        defer asking.unlock(app.io());
        var saved = (try answer(arena, .{ .job_id = args.job_id, .question = question, .source_id = args.source_id, .replace = args.replace, .cancel = cancel })) orelse return null;
        const db = try app.openLibrary(arena);
        defer db.close();
        saved.id = try chat.save(db, arena, saved);
        if (args.replace) |old| try chat.delete(db, old);
        return saved;
    }

    pub fn research_ask_stop(_: std.mem.Allocator) void {
        _ = stop.fetchAdd(1, .acq_rel);
    }

    pub fn research_delete_answer(arena: std.mem.Allocator, args: struct { id: i64 }) !void {
        const db = try app.openLibrary(arena);
        defer db.close();
        try chat.delete(db, args.id);
    }
};

test "a short follow-up is searched with the question before it" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const before = [_]chat.Answer{.{ .id = 1, .source_id = null, .question = "Who pollinates it?", .answer = "", .citations = &.{}, .model = "", .created_at = 0 }};
    try std.testing.expectEqualStrings("Who pollinates it? and why?", try searchText(scratch.allocator(), "and why?", &before));
    try std.testing.expectEqualStrings("and why?", try searchText(scratch.allocator(), "and why?", &.{}));
}

test "context refusals are told from other failures" {
    try std.testing.expect(contextTooLong("This model's maximum context length is 8192 tokens"));
    try std.testing.expect(!contextTooLong("Connection refused"));
}
