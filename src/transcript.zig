//! The whisper transcription wire types, shared by the client (src/models.zig)
//! and the runner (src/whisper_helper.zig) so the JSON line between them can't
//! drift: one definition, both sides. src/meeting_store.zig reuses `Word` for
//! its stored transcripts (its `Segment` adds a speaker, so it stays local).

/// One spoken word and when it is said (whisper's token timestamps).
pub const Word = struct { start: f64 = 0, end: f64 = 0, text: []const u8 = "" };

/// A span of transcribed text, with its words when asked for.
pub const Segment = struct {
    /// Seconds from the start of the audio.
    start: f64,
    end: f64,
    text: []const u8,
    /// When asked for: the words and their times (whisper's token timestamps).
    words: []const Word = &.{},
};

/// One request to the whisper runner (a JSON line on its stdin).
pub const Request = struct {
    id: u64 = 0,
    cmd: []const u8,
    model: []const u8 = "",
    language: []const u8 = "auto",
    translate: bool = false,
    segments: bool = false,
    /// Each segment's words with their times (whisper's token timestamps).
    words: bool = false,
    vad: ?[]const u8 = null,
    samples: u64 = 0,
};
