//! Event payloads shared by the desktop services and app registration.
const std = @import("std");
const oriel = @import("oriel");
const ai = @import("ai.zig");
const llm_models = @import("llm_models.zig");

pub const ChatStatus = struct {
    id: []const u8,
    prompt: []const u8,
    stage: ai.telemetry.Stage,
    stats: ai.telemetry.Stats,
    prefilledTokens: ?u64 = null,
    prefillTotalTokens: ?u64 = null,
    part: usize = 0,
    parts: usize = 0,
};

pub const UpdateProgress = struct { downloaded: u64, total: ?u64 };

pub const AiProgress = struct {
    /// "loading" (the built-in model into memory), "reading" (the prompt),
    /// "writing" (the answer) or "waiting" (a connected service).
    stage: []const u8,
    model: []const u8,
    tokens: u32 = 0,
    tok_s: f32 = 0,
};

pub const Events = struct {
    @"ghostpen://show": struct {},
    /// Single-window mode: the app window goes to this page ("/settings", …).
    @"ghostpen://navigate": []const u8,
    @"ghostpen://chunk": []const u8,
    @"ghostpen://done": []const u8,
    @"ghostpen://error": []const u8,
    @"ghostpen://captions-show": struct {},
    /// A captions session started (any way): the overlay starts empty.
    @"ghostpen://captions-started": struct {},
    /// `speaker`: "me" for the microphone in meeting mode, else "".
    @"ghostpen://caption": struct { text: []const u8, translated: bool, speaker: []const u8 = "", name: []const u8 = "" },
    @"ghostpen://caption-error": []const u8,
    /// ~10 Hz audio level (0..1) while captions listen: the overlay's meter.
    @"ghostpen://caption-level": f32,
    /// `message`: an error that kept the dictated text ("" otherwise).
    @"ghostpen://dictation": struct { text: []const u8, state: []const u8, message: []const u8 = "" },
    @"ghostpen://dictation-level": f32,
    @"ghostpen://dictation-show": struct {},
    /// What a menu action is doing (to the menu): loading the built-in
    /// model, reading the text, writing (tokens so far), or waiting for a
    /// connected service.
    @"ghostpen://ai-progress": AiProgress,
    /// Local model downloads (to the Settings window).
    @"ghostpen://llm-download": llm_models.Progress,
    /// Speech (whisper) model downloads (Settings).
    @"ghostpen://whisper-download": llm_models.Progress,
    /// The built-in voice (oriel.tts): download progress, and what the
    /// reading is doing (oriel.tts's phases plus GhostPen's "downloading").
    @"tts:download": @FieldType(oriel.tts.Events, "tts:download"),
    @"tts:state": @FieldType(oriel.tts.Events, "tts:state"),
    /// Update download progress (Settings).
    @"ghostpen://update-progress": UpdateProgress,
    /// The summarize-link flow's state (to the Summary window); the
    /// accumulating markdown travels in summary-chunk.
    @"ghostpen://summary-status": struct { state: []const u8, title: []const u8, chars: usize, message: []const u8, thinking_requested: bool, revision: u64 },
    @"ghostpen://summary-chunk": struct { channel: ai.channels.Channel, text: []const u8, revision: u64 },
    /// A meeting's save pipeline (src/meetings.zig): its state and progress
    /// (0–1 within the state); `message` an error or a note.
    @"ghostpen://meeting": struct { id: []const u8, state: []const u8, progress: f64, message: []const u8 },
    @"ghostpen://meeting-answer": struct { id: []const u8, prompt: []const u8, text: []const u8, reset: bool },
    @"ghostpen://meeting-chat-progress": ChatStatus,
};

pub const events = oriel.App.events(Events);

// Keep Research payloads at the end of the frontend event registry without
// making the core emitters import Research.
pub fn withResearch(comptime Progress: type, comptime VideoProgress: type, comptime AnswerChunk: type, comptime TopicsProgress: type) type {
    const names = std.meta.fieldNames(Events).* ++ .{ "ghostpen://research-progress", "ghostpen://research-video", "ghostpen://research-answer", "ghostpen://research-topics" };
    var types: [names.len]type = undefined;
    for (std.meta.fields(Events), 0..) |field, index| types[index] = field.type;
    types[names.len - 4] = Progress;
    types[names.len - 3] = VideoProgress;
    types[names.len - 2] = AnswerChunk;
    types[names.len - 1] = TopicsProgress;
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}
