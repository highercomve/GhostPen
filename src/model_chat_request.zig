//! Parse OpenAI model requests and adapt them to the local runner.
const std = @import("std");
const local_llm = @import("local_llm.zig");
const settings = @import("settings.zig");

/// The context a request asks for: Ollama's `options.num_ctx`, or `n_ctx`
/// (null: GhostPen's setting). At most 256k tokens.
fn requestedCtx(obj: std.json.ObjectMap) ?u32 {
    const v = blk: {
        if (obj.get("options")) |o| if (o == .object) if (o.object.get("num_ctx")) |n| break :blk n;
        break :blk obj.get("n_ctx") orelse return null;
    };
    return switch (v) {
        .integer => |n| if (n <= 0) null else @intCast(@min(n, 262144)),
        else => null,
    };
}

/// The longest `keep_alive` honored: a day keeps a runner as good as
/// forever, and the client's number can't overflow the arithmetic.
const max_keep_alive_ms: u64 = 24 * 60 * 60 * 1000;

/// A request's `keep_alive` in milliseconds (null: the runner's default).
pub fn keepAliveMs(obj: std.json.ObjectMap) ?u64 {
    const v = obj.get("keep_alive") orelse return null;
    return switch (v) {
        .integer => |n| if (n < 0) null else @min(std.math.mul(u64, @intCast(n), 1000) catch max_keep_alive_ms, max_keep_alive_ms),
        .float => |f| scaledMs(f, 1000),
        .string => |t| parseDuration(t),
        else => null,
    };
}

/// `n` units of `unit_ms` as milliseconds, at most a day; null when
/// negative, NaN or infinite.
fn scaledMs(n: f64, unit_ms: f64) ?u64 {
    if (!std.math.isFinite(n) or n < 0) return null;
    const ms = n * unit_ms;
    if (ms >= @as(f64, @floatFromInt(max_keep_alive_ms))) return max_keep_alive_ms;
    return @intFromFloat(ms);
}

/// "30s", "5m", "1h", "250ms" or plain seconds; null when negative or unreadable.
fn parseDuration(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0 or t[0] == '-') return null;
    const units = [_]struct { suffix: []const u8, ms: f64 }{
        .{ .suffix = "ms", .ms = 1 },
        .{ .suffix = "s", .ms = 1000 },
        .{ .suffix = "m", .ms = 60_000 },
        .{ .suffix = "h", .ms = 3_600_000 },
    };
    for (units) |u| if (std.mem.endsWith(u8, t, u.suffix)) {
        return scaledMs(std.fmt.parseFloat(f64, t[0 .. t.len - u.suffix.len]) catch return null, u.ms);
    };
    return scaledMs(std.fmt.parseFloat(f64, t) catch return null, 1000);
}

// ---- /v1/chat/completions -----------------------------------------------------------

pub const ChatRequest = struct {
    chat: local_llm.Chat,
    model: ?[]const u8 = null,
    stream: bool,
    /// `stream_options.include_usage`: a final chunk with `usage` (and empty
    /// `choices`) before `[DONE]`.
    include_usage: bool = false,
    /// Tools were offered: the answer is JSON (`ToolAnswer`), turned into
    /// OpenAI `tool_calls` or content.
    tools: bool = false,
};

/// The JSON the model answers with when tools are offered (the grammar
/// `toolSchema` builds allows exactly this).
pub const ToolAnswer = struct {
    tool_calls: ?[]const struct { name: []const u8, arguments: std.json.Value } = null,
    answer: ?[]const u8 = null,
};

/// The runner's request from an OpenAI chat body; null (with `err` set) when
/// it can't be served.
pub fn parseChat(arena: std.mem.Allocator, body: []const u8, defaults: Defaults, err: *[]const u8) !?ChatRequest {
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch {
        err.* = "the body isn't JSON";
        return null;
    };
    if (root != .object) {
        err.* = "expected a JSON object";
        return null;
    }
    const messages = switch (root.object.get("messages") orelse .null) {
        .array => |a| a.items,
        else => {
            err.* = "missing messages";
            return null;
        },
    };

    // A small model in an agent loop calls the same tool with the same
    // arguments, gets the same result, and calls it again: a note on that
    // result, then a turn without tools so it answers.
    const repeats = try repeatedTurns(arena, messages);
    if (repeats >= repeat_note_at) {
        try noteRepeat(arena, messages, repeats);
        if (repeats >= repeat_answer_at) _ = root.object.orderedRemove("tools");
    }
    const request_body = if (repeats >= repeat_note_at) try std.json.Stringify.valueAlloc(arena, root, .{}) else body;
    const obj = root.object;

    // Tools (unless tool_choice is "none").
    const tools: []const std.json.Value = if (obj.get("tools")) |t| (if (t == .array) t.array.items else &.{}) else &.{};
    const choice = toolChoice(obj);
    const use_tools = tools.len > 0 and choice != .none;

    const folded = try foldMessages(arena, messages, err) orelse return null;
    // Other apps' agents get the model's reasoning by default (it picks
    // tools far better with it); GhostPen's own features run without.
    var chat: local_llm.Chat = .{ .system = folded.system, .user = folded.user, .image = folded.image, .think = true, .temperature = defaults.temperature, .sampling = defaults.sampling };
    try applyOptions(arena, obj, &chat);
    // Without an image the model's own chat template takes the request as it
    // is, as llama-server does: the messages with their tool calls and
    // results, and the tools, in the format the model was trained on. An
    // image goes the runner's vision way: one system and one user turn.
    if (folded.image == null) chat.request = request_body;
    if (use_tools and chat.request.len == 0) {
        chat.schema = try toolSchema(arena, tools, choice);
        const guide = try toolGuide(arena, tools, choice);
        chat.system = if (chat.system.len > 0) try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ chat.system, guide }) else guide;
    }
    return responseOptions(obj, chat, use_tools);
}

fn responseOptions(obj: std.json.ObjectMap, chat: local_llm.Chat, use_tools: bool) ChatRequest {
    const stream = if (obj.get("stream")) |s| s == .bool and s.bool else false;
    var include_usage = false;
    if (obj.get("stream_options")) |so| if (so == .object) if (so.object.get("include_usage")) |iu| {
        include_usage = iu == .bool and iu.bool;
    };
    const requested = if (obj.get("model")) |m| (if (m == .string and m.string.len > 0) m.string else null) else null;
    return .{ .chat = chat, .model = requested, .stream = stream, .include_usage = include_usage, .tools = use_tools };
}

/// The same tool calls with the same results this many turns in a row: a
/// note on the last result; then the tools are left out.
const repeat_note_at = 2;
const repeat_answer_at = 3;

/// How many assistant turns in a row, up to the end, made the very same tool
/// calls (names and arguments, not ids) and got the very same results; 0
/// unless the request ends with tool results. A poll whose answer changes
/// isn't a repeat.
fn repeatedTurns(arena: std.mem.Allocator, messages: []const std.json.Value) !usize {
    var n: usize = 0;
    var latest: ?[]const u8 = null;
    var end = messages.len;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const role = roleOf(messages[i]) orelse continue;
        if (std.mem.eql(u8, role, "tool")) continue;
        if (!std.mem.eql(u8, role, "assistant") or i + 1 == end) break;
        const key = try turnKey(arena, messages[i..end]) orelse break;
        if (latest) |l| {
            if (!std.mem.eql(u8, l, key)) break;
        } else latest = key;
        n += 1;
        end = i;
    }
    return n;
}

fn foldToolResult(arena: std.mem.Allocator, transcript: *std.ArrayList(u8), call_names: *const std.StringHashMapUnmanaged([]const u8), obj: std.json.ObjectMap, text: []const u8) !void {
    const id = if (obj.get("tool_call_id")) |t| (if (t == .string) t.string else "") else "";
    const name = call_names.get(id) orelse (if (obj.get("name")) |n| (if (n == .string) n.string else "tool") else "tool");
    try transcript.print(arena, "Tool result ({s}):\n{s}\n\n", .{ name, text });
}

/// An assistant turn's tool calls (their functions) and the results after
/// it, as JSON text to compare; null when it called no tool.
fn turnKey(arena: std.mem.Allocator, turn: []const std.json.Value) !?[]const u8 {
    const calls = turn[0].object.get("tool_calls") orelse return null;
    if (calls != .array or calls.array.items.len == 0) return null;
    var w: std.Io.Writer.Allocating = .init(arena);
    for (calls.array.items) |call| {
        const f = if (call == .object) call.object.get("function") orelse .null else .null;
        try std.json.Stringify.value(f, .{}, &w.writer);
    }
    for (turn[1..]) |result| if (result == .object) {
        try std.json.Stringify.value(result.object.get("content") orelse .null, .{}, &w.writer);
    };
    return w.written();
}

/// Tells the model, after the last tool result, that it keeps making the
/// same call (and, from `repeat_answer_at`, that it has no tools now).
fn noteRepeat(arena: std.mem.Allocator, messages: []std.json.Value, repeats: usize) !void {
    var i = messages.len;
    const last = while (i > 0) {
        i -= 1;
        const role = roleOf(messages[i]) orelse continue;
        if (std.mem.eql(u8, role, "tool")) break &messages[i];
    } else return;
    const note = try std.fmt.allocPrint(arena, "\n\n[Note: you have made this same tool call with the same arguments {d} times in a row, and it returned the same result each time. {s}]", .{
        repeats,
        if (repeats >= repeat_answer_at) "Tools are off for this turn: answer the user now with what you have." else "Do not call it again: use the result above, or answer the user.",
    });
    const content = last.object.getPtr("content") orelse return;
    switch (content.*) {
        .string => |t| content.* = .{ .string = try std.mem.concat(arena, u8, &.{ t, note }) },
        .array => |*parts| {
            var part: std.json.ObjectMap = .empty;
            try part.put(arena, "type", .{ .string = "text" });
            try part.put(arena, "text", .{ .string = note });
            try parts.append(.{ .object = part });
        },
        else => content.* = .{ .string = note },
    }
}

fn toolChoice(obj: std.json.ObjectMap) ToolChoice {
    const tc = obj.get("tool_choice") orelse return .auto;
    return switch (tc) {
        .string => |c| if (std.mem.eql(u8, c, "none")) .none else if (std.mem.eql(u8, c, "required")) .required else .auto,
        .object => |o| blk: {
            const f = o.get("function") orelse break :blk .auto;
            if (f != .object) break :blk .auto;
            const n = f.object.get("name") orelse break :blk .auto;
            break :blk if (n == .string) .{ .function = n.string } else .auto;
        },
        else => .auto,
    };
}

const Folded = struct { system: []const u8, user: []const u8, image: ?[]const u8 };

/// The messages as the runner's one system and one user turn: system and
/// developer messages joined; one user turn after them as it is, else the
/// conversation as a transcript (tool results carry the tool's name). The
/// last user turn's image. Null (with `err` set) on an image it can't take.
fn foldMessages(arena: std.mem.Allocator, messages: []const std.json.Value, err: *[]const u8) !?Folded {
    var system: std.ArrayList(u8) = .empty;
    var image: ?[]const u8 = null;
    var last_user_index: ?usize = null;
    var n_turns: usize = 0;
    for (messages, 0..) |m, i| if (roleOf(m)) |r| {
        if (std.mem.eql(u8, r, "user")) last_user_index = i;
        if (!std.mem.eql(u8, r, "system") and !std.mem.eql(u8, r, "developer")) n_turns += 1;
    };
    // One user turn after the system prompt: no transcript, tools or not (a
    // "Continue as the assistant" wrapper makes models narrate instead of
    // calling the tool).
    const simple = n_turns <= 1;

    var transcript: std.ArrayList(u8) = .empty;
    var last_user: []const u8 = "";
    var call_names: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (messages, 0..) |m, i| {
        const role = roleOf(m) orelse continue;
        const text = try messageText(arena, m, if (i == last_user_index) &image else null, err) orelse return null;
        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
            if (system.items.len > 0) try system.appendSlice(arena, "\n\n");
            try system.appendSlice(arena, text);
        } else if (std.mem.eql(u8, role, "assistant")) {
            if (text.len > 0) try transcript.print(arena, "Assistant: {s}\n\n", .{text});
            if (m.object.get("tool_calls")) |tcs| if (tcs == .array) try foldToolCalls(arena, &transcript, &call_names, tcs.array.items);
        } else if (std.mem.eql(u8, role, "tool")) {
            try foldToolResult(arena, &transcript, &call_names, m.object, text);
        } else {
            if (i == last_user_index) last_user = text;
            try transcript.print(arena, "User: {s}\n\n", .{text});
        }
    }
    const user = if (simple) last_user else try std.fmt.allocPrint(arena, "The conversation so far:\n\n{s}Continue as the assistant.", .{transcript.items});
    return .{ .system = system.items, .user = user, .image = image };
}

/// An assistant turn's tool calls into the transcript; their ids' names
/// into `call_names` (the tool results name the tool).
fn foldToolCalls(arena: std.mem.Allocator, transcript: *std.ArrayList(u8), call_names: *std.StringHashMapUnmanaged([]const u8), tcs: []const std.json.Value) !void {
    var calls: std.ArrayList(u8) = .empty;
    for (tcs) |tc| {
        if (tc != .object) continue;
        const f = tc.object.get("function") orelse continue;
        if (f != .object) continue;
        const name = if (f.object.get("name")) |n| (if (n == .string) n.string else "") else "";
        const args: []const u8 = if (f.object.get("arguments")) |a| (if (a == .string) a.string else try std.json.Stringify.valueAlloc(arena, a, .{})) else "{}";
        if (tc.object.get("id")) |id| if (id == .string) try call_names.put(arena, id.string, name);
        try calls.print(arena, "{s}{{\"name\":{f},\"arguments\":{s}}}", .{ if (calls.items.len > 0) "," else "", std.json.fmt(name, .{}), args });
    }
    try transcript.print(arena, "Assistant called tools: [{s}]\n\n", .{calls.items});
}

/// How a request samples unless it says otherwise: Settings → Built-in
/// models → Runner (by default Qwen's recommendation for thinking and tool
/// use, with a mild presence penalty). Near-greedy sampling (GhostPen's own
/// 0.2) makes a thinking model repeat itself, and an agent then calls the
/// same tool over and over.
pub const Defaults = struct {
    temperature: f64,
    sampling: local_llm.Sampling,

    pub fn of(l: settings.LocalLlm) Defaults {
        return .{ .temperature = l.temperature, .sampling = .{
            .top_p = @floatCast(l.topP),
            .top_k = @intCast(l.topK),
            .min_p = @floatCast(l.minP),
            .presence_penalty = @floatCast(l.presencePenalty),
            .frequency_penalty = @floatCast(l.frequencyPenalty),
            .repeat_penalty = @floatCast(l.repeatPenalty),
        } };
    }
};

/// The request's generation options: max_tokens, sampling (OpenAI's and
/// llama-server's names), thinking, response_format (overridden by tools),
/// keep_alive, context.
fn applyOptions(arena: std.mem.Allocator, obj: std.json.ObjectMap, chat: *local_llm.Chat) !void {
    if (obj.get("max_tokens") orelse obj.get("max_completion_tokens")) |v| switch (v) {
        .integer => |n| chat.max_tokens = @intCast(std.math.clamp(n, 1, 32768)),
        else => {},
    };
    if (number(obj, "temperature", 0, 2)) |f| chat.temperature = f;
    const sp = &chat.sampling;
    if (number(obj, "top_p", 0, 1)) |f| sp.top_p = @floatCast(f);
    if (number(obj, "top_k", 0, 1000)) |f| sp.top_k = @intFromFloat(f);
    if (number(obj, "min_p", 0, 1)) |f| sp.min_p = @floatCast(f);
    if (number(obj, "presence_penalty", -2, 2)) |f| sp.presence_penalty = @floatCast(f);
    if (number(obj, "frequency_penalty", -2, 2)) |f| sp.frequency_penalty = @floatCast(f);
    if (number(obj, "repeat_penalty", 0, 2) orelse number(obj, "repetition_penalty", 0, 2)) |f| sp.repeat_penalty = @floatCast(f);
    applyThinking(obj, chat);
    try applyResponseFormat(arena, obj, chat);
    chat.keep_alive_ms = keepAliveMs(obj);
    chat.ctx = requestedCtx(obj);
}

fn applyThinking(obj: std.json.ObjectMap, chat: *local_llm.Chat) void {
    // OpenAI's spelling (pi, Codex): "none" is off, any effort is on.
    if (obj.get("reasoning_effort")) |e| if (e == .string) {
        chat.think = !std.mem.eql(u8, e.string, "none");
    };
    if (obj.get("chat_template_kwargs")) |k| if (k == .object) if (k.object.get("enable_thinking")) |t| if (t == .bool) {
        chat.think = t.bool;
    };
    if (obj.get("think")) |t| if (t == .bool) {
        chat.think = t.bool; // Ollama's spelling
    };
}

fn applyResponseFormat(arena: std.mem.Allocator, obj: std.json.ObjectMap, chat: *local_llm.Chat) !void {
    if (obj.get("response_format")) |rf| if (rf == .object) {
        const kind = if (rf.object.get("type")) |t| (if (t == .string) t.string else "") else "";
        if (std.mem.eql(u8, kind, "json_schema")) {
            const js = rf.object.get("json_schema") orelse .null;
            const schema = if (js == .object) (js.object.get("schema") orelse .null) else .null;
            if (schema != .null) chat.schema = try std.json.Stringify.valueAlloc(arena, schema, .{});
        } else if (std.mem.eql(u8, kind, "json_object")) {
            chat.schema = "{\"type\":\"object\"}";
        }
    };
}

/// A numeric field clamped to `lo`..`hi`; null when absent or not a finite number.
fn number(obj: std.json.ObjectMap, field: []const u8, lo: f64, hi: f64) ?f64 {
    const f: f64 = switch (obj.get(field) orelse return null) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => return null,
    };
    return if (std.math.isFinite(f)) std.math.clamp(f, lo, hi) else null;
}

const ToolChoice = union(enum) { auto, none, required, function: []const u8 };

/// A message's text (text parts joined); its first data-URL image into
/// `image` when given. Null (with `err` set) on an image it can't take.
fn messageText(arena: std.mem.Allocator, m: std.json.Value, image: ?*?[]const u8, err: *[]const u8) !?[]const u8 {
    const content = m.object.get("content") orelse return "";
    var text: std.ArrayList(u8) = .empty;
    switch (content) {
        .string => |t| try text.appendSlice(arena, t),
        .array => |parts| for (parts.items) |part| {
            const p = switch (part) {
                .object => |o| o,
                else => continue,
            };
            const kind = if (p.get("type")) |t| (if (t == .string) t.string else "") else "";
            if (std.mem.eql(u8, kind, "text")) {
                if (p.get("text")) |t| if (t == .string) {
                    if (text.items.len > 0) try text.append(arena, '\n');
                    try text.appendSlice(arena, t.string);
                };
            } else if (std.mem.eql(u8, kind, "image_url")) {
                const slot = image orelse continue; // earlier turns: text only
                if (slot.* != null) continue; // the runner takes one image
                slot.* = try imageFromPart(arena, p) orelse {
                    err.* = "only data: image URLs (base64) are supported";
                    return null;
                };
            }
        },
        else => {},
    }
    return text.items;
}

fn toolName(t: std.json.Value) ?[]const u8 {
    if (t != .object) return null;
    const f = t.object.get("function") orelse return null;
    if (f != .object) return null;
    const n = f.object.get("name") orelse return null;
    return if (n == .string) n.string else null;
}

fn toolField(t: std.json.Value, field: []const u8) ?std.json.Value {
    const f = t.object.get("function") orelse return null;
    return if (f == .object) f.object.get(field) else null;
}

/// The grammar's JSON Schema for a tool answer: tool calls (each with one of
/// the offered tools' names and arguments matching its parameters) or, when
/// the choice allows, a final text answer.
pub fn toolSchema(arena: std.mem.Allocator, tools: []const std.json.Value, choice: ToolChoice) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    const o = &w.writer;
    try o.writeAll("{\"oneOf\":[{\"type\":\"object\",\"properties\":{\"tool_calls\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":8,\"items\":{\"oneOf\":[");
    var n: usize = 0;
    for (tools) |t| {
        const name = toolName(t) orelse continue;
        if (choice == .function and !std.mem.eql(u8, choice.function, name)) continue;
        const params = toolField(t, "parameters") orelse std.json.Value{ .null = {} };
        try o.print("{s}{{\"type\":\"object\",\"properties\":{{\"name\":{{\"const\":{f}}},\"arguments\":", .{ if (n > 0) "," else "", std.json.fmt(name, .{}) });
        if (params == .object) try std.json.Stringify.value(params, .{}, o) else try o.writeAll("{\"type\":\"object\"}");
        try o.writeAll("},\"required\":[\"name\",\"arguments\"],\"additionalProperties\":false}");
        n += 1;
    }
    try o.writeAll("]}}},\"required\":[\"tool_calls\"],\"additionalProperties\":false}");
    if (choice == .auto) try o.writeAll(",{\"type\":\"object\",\"properties\":{\"answer\":{\"type\":\"string\"}},\"required\":[\"answer\"],\"additionalProperties\":false}");
    try o.writeAll("]}");
    return w.written();
}

/// The system prompt's part about the tools and the answer's shape.
pub fn toolGuide(arena: std.mem.Allocator, tools: []const std.json.Value, choice: ToolChoice) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    const o = &w.writer;
    try o.writeAll("# Tools\n\nYou can call these tools:\n\n");
    for (tools) |t| {
        const name = toolName(t) orelse continue;
        if (choice == .function and !std.mem.eql(u8, choice.function, name)) continue;
        const desc = if (toolField(t, "description")) |d| (if (d == .string) d.string else "") else "";
        try o.print("- {s}: {s}\n  Parameters (JSON Schema): ", .{ name, desc });
        if (toolField(t, "parameters")) |p| try std.json.Stringify.value(p, .{}, o) else try o.writeAll("{}");
        try o.writeAll("\n");
    }
    try o.writeAll("\nAnswer with JSON only. To call tools: {\"tool_calls\":[{\"name\":\"<tool>\",\"arguments\":{...}}]} (their results come back in the next message).");
    if (choice == .auto) try o.writeAll(" When you have what you need, answer the user: {\"answer\":\"<your reply>\"}.");
    return w.written();
}

fn roleOf(m: std.json.Value) ?[]const u8 {
    if (m != .object) return null;
    const r = m.object.get("role") orelse return null;
    return if (r == .string) r.string else null;
}

/// The bytes of a `data:image/...;base64,...` URL part.
fn imageFromPart(arena: std.mem.Allocator, part: std.json.ObjectMap) !?[]const u8 {
    const iu = part.get("image_url") orelse return null;
    const url = switch (iu) {
        .string => |s| s,
        .object => |o| if (o.get("url")) |u| (if (u == .string) u.string else return null) else return null,
        else => return null,
    };
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    if (std.mem.indexOf(u8, url[0..comma], ";base64") == null) return null;
    const b64 = url[comma + 1 ..];
    const dec = std.base64.standard.Decoder;
    const size = dec.calcSizeForSlice(b64) catch return null;
    const bytes = try arena.alloc(u8, size);
    dec.decode(bytes, b64) catch return null;
    return bytes;
}

test parseDuration {
    try std.testing.expectEqual(@as(?u64, 30_000), parseDuration("30s"));
    try std.testing.expectEqual(@as(?u64, 300_000), parseDuration("5m"));
    try std.testing.expectEqual(@as(?u64, 250), parseDuration("250ms"));
    try std.testing.expectEqual(@as(?u64, 0), parseDuration("0"));
    try std.testing.expectEqual(@as(?u64, null), parseDuration("-1"));
    try std.testing.expectEqual(@as(?u64, null), parseDuration("soon"));
    // Out of range or not a number: clamped to a day, or the default.
    try std.testing.expectEqual(@as(?u64, max_keep_alive_ms), parseDuration("1e300h"));
    try std.testing.expectEqual(@as(?u64, max_keep_alive_ms), parseDuration("48h"));
    try std.testing.expectEqual(@as(?u64, null), parseDuration("nan"));
    try std.testing.expectEqual(@as(?u64, null), parseDuration("infs"));
    try std.testing.expectEqual(@as(?u64, null), parseDuration("inf"));
}

test keepAliveMs {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { json: []const u8, want: ?u64 }{
        .{ .json = "{\"keep_alive\":30}", .want = 30_000 },
        .{ .json = "{\"keep_alive\":0}", .want = 0 },
        .{ .json = "{\"keep_alive\":-1}", .want = null },
        .{ .json = "{\"keep_alive\":9223372036854775807}", .want = max_keep_alive_ms },
        .{ .json = "{\"keep_alive\":1.5}", .want = 1500 },
        .{ .json = "{\"keep_alive\":1e300}", .want = max_keep_alive_ms },
        .{ .json = "{\"keep_alive\":-0.5}", .want = null },
        .{ .json = "{\"keep_alive\":\"5m\"}", .want = 300_000 },
        .{ .json = "{\"keep_alive\":true}", .want = null },
        .{ .json = "{}", .want = null },
    };
    for (cases) |case| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.json, .{});
        try std.testing.expectEqual(case.want, keepAliveMs(v.object));
    }
}

test "parseChat: thinking on unless the request turns it off; one turn with tools isn't wrapped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: []const u8 = "";
    const msgs = "\"messages\":[{\"role\":\"developer\",\"content\":\"Be brief.\"},{\"role\":\"user\",\"content\":\"Read a.md\"}]";
    const tools = "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"parameters\":{\"type\":\"object\"}}}]";

    const plain = (try parseChat(arena, "{" ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(plain.chat.think);
    const high = (try parseChat(arena, "{\"reasoning_effort\":\"high\"," ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(high.chat.think);
    const none = (try parseChat(arena, "{\"reasoning_effort\":\"none\"," ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(!none.chat.think);
    const ollama = (try parseChat(arena, "{\"think\":false," ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(!ollama.chat.think);
    // An explicit switch wins over the effort.
    const kwarg = (try parseChat(arena, "{\"reasoning_effort\":\"high\",\"chat_template_kwargs\":{\"enable_thinking\":false}," ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(!kwarg.chat.think);

    const tooled = (try parseChat(arena, "{" ++ tools ++ "," ++ msgs ++ "}", .of(.{}), &err)).?;
    try std.testing.expect(tooled.tools);
    try std.testing.expectEqualStrings("Read a.md", tooled.chat.user);
    try std.testing.expect(tooled.chat.request.len > 0);

    // An image: the vision path (one system and one user turn), tools in the guide.
    const pic = (try parseChat(arena, "{" ++ tools ++ ",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"What is it?\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,aGVsbG8=\"}}]}]}", .of(.{}), &err)).?;
    try std.testing.expectEqualStrings("", pic.chat.request);
    try std.testing.expect(std.mem.indexOf(u8, pic.chat.system, "# Tools") != null);
}

test "parseChat: system, history folded, image, thinking and schema" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: []const u8 = "";
    const req = (try parseChat(arena,
        \\{"model":"x","stream":true,"max_tokens":300,"temperature":0,
        \\ "chat_template_kwargs":{"enable_thinking":false},
        \\ "response_format":{"type":"json_schema","json_schema":{"name":"f","schema":{"type":"object"}}},
        \\ "messages":[{"role":"system","content":"Be brief."},
        \\  {"role":"user","content":"Hi"},{"role":"assistant","content":"Hello!"},
        \\  {"role":"user","content":[{"type":"text","text":"What is this?"},
        \\   {"type":"image_url","image_url":{"url":"data:image/png;base64,aGVsbG8="}}]}]}
    , .of(.{}), &err)).?;
    try std.testing.expect(req.stream);
    try std.testing.expectEqualStrings("Be brief.", req.chat.system);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "User: Hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "Assistant: Hello!") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.chat.user, "User: What is this?\n\nContinue as the assistant.") != null);
    try std.testing.expectEqualStrings("hello", req.chat.image.?);
    try std.testing.expect(!req.chat.think);
    try std.testing.expectEqual(@as(u32, 300), req.chat.max_tokens);
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", req.chat.schema);
    try std.testing.expect(req.chat.ctx == null);

    const big = (try parseChat(arena, "{\"options\":{\"num_ctx\":65536},\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .of(.{}), &err)).?;
    try std.testing.expectEqual(@as(?u32, 65536), big.chat.ctx);

    try std.testing.expect((try parseChat(arena, "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"https://x/y.png\"}}]}]}", .of(.{}), &err)) == null);
}

test "parseChat: agents sample as Qwen recommends unless the request says otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: []const u8 = "";
    const plain = (try parseChat(arena, "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", .of(.{}), &err)).?;
    try std.testing.expectEqual(@as(f64, 0.6), plain.chat.temperature);
    try std.testing.expectEqual(@as(i32, 20), plain.chat.sampling.top_k);
    try std.testing.expectEqual(@as(f32, 0), plain.chat.sampling.min_p);
    try std.testing.expectEqual(@as(f32, 1.0), plain.chat.sampling.presence_penalty);

    const own = (try parseChat(arena,
        \\{"temperature":0.1,"top_p":0.8,"top_k":5000,"min_p":0.1,"presence_penalty":0,
        \\ "frequency_penalty":"high","repeat_penalty":1.1,"messages":[{"role":"user","content":"hi"}]}
    , .of(.{}), &err)).?;
    try std.testing.expectEqual(@as(f64, 0.1), own.chat.temperature);
    try std.testing.expectEqual(@as(f32, 0.8), own.chat.sampling.top_p);
    try std.testing.expectEqual(@as(i32, 1000), own.chat.sampling.top_k);
    try std.testing.expectEqual(@as(f32, 0.1), own.chat.sampling.min_p);
    try std.testing.expectEqual(@as(f32, 0), own.chat.sampling.presence_penalty);
    try std.testing.expectEqual(@as(f32, 0), own.chat.sampling.frequency_penalty);
    try std.testing.expectEqual(@as(f32, 1.1), own.chat.sampling.repeat_penalty);
}

test "parseChat: the same tool call with the same result again and again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: []const u8 = "";
    const Body = struct {
        /// A request whose agent ran `bash ls` once per result, then (`asked`) a user turn.
        fn of(a: std.mem.Allocator, results: []const []const u8, asked: bool) ![]const u8 {
            var b: std.ArrayList(u8) = .empty;
            try b.appendSlice(a, "{\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"parameters\":{\"type\":\"object\"}}}],\"messages\":[{\"role\":\"user\",\"content\":\"list\"}");
            for (results, 0..) |r, i| {
                try b.print(a, ",{{\"role\":\"assistant\",\"content\":\"Let me look.\",\"tool_calls\":[{{\"id\":\"c{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{\\\"cmd\\\":\\\"ls\\\"}}\"}}}}]}}", .{i});
                try b.print(a, ",{{\"role\":\"tool\",\"tool_call_id\":\"c{d}\",\"content\":\"{s}\"}}", .{ i, r });
            }
            if (asked) try b.appendSlice(a, ",{\"role\":\"user\",\"content\":\"again\"}");
            try b.appendSlice(a, "]}");
            return b.items;
        }
    };

    // Once: as it is.
    const once = try Body.of(arena, &.{"a.md"}, false);
    try std.testing.expectEqualStrings(once, (try parseChat(arena, once, .of(.{}), &err)).?.chat.request);

    // Twice with the same result: a note on the last result, tools still on.
    const r2 = (try parseChat(arena, try Body.of(arena, &.{ "a.md", "a.md" }, false), .of(.{}), &err)).?;
    try std.testing.expect(std.mem.indexOf(u8, r2.chat.request, "2 times in a row") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2.chat.request, "\"tools\"") != null);
    try std.testing.expect(r2.tools);

    // A poll whose result changes isn't a repeat.
    const poll = try Body.of(arena, &.{ "pending", "done" }, false);
    try std.testing.expectEqualStrings(poll, (try parseChat(arena, poll, .of(.{}), &err)).?.chat.request);

    // Three times: no tools, answer now.
    const r3 = (try parseChat(arena, try Body.of(arena, &.{ "a.md", "a.md", "a.md" }, false), .of(.{}), &err)).?;
    try std.testing.expect(std.mem.indexOf(u8, r3.chat.request, "Tools are off for this turn") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3.chat.request, "\"tools\"") == null);
    try std.testing.expect(!r3.tools);

    // A new user message starts over.
    const asked = try Body.of(arena, &.{ "a.md", "a.md" }, true);
    try std.testing.expectEqualStrings(asked, (try parseChat(arena, asked, .of(.{}), &err)).?.chat.request);
}
