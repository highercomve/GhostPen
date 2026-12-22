//! Place Whisper word timestamps within speech spans.
const std = @import("std");
const models = @import("models.zig");
const store = @import("meeting_store.zig");
const rate = models.sample_rate;

pub fn placeWords(arena: std.mem.Allocator, seg: models.Segment, offset: f64, window: []const f32) ![]const store.Word {
    const placed = try placeInSegment(arena, seg);
    const span = speechSpan(window, seg.start, seg.end);
    // Stretched: a word starts inside a long silence. Else whisper's word
    // times stand; only the last word stops where the sound does.
    var stretched = false;
    for (placed) |w| stretched = stretched or span.inSilence(seg.start, w.start);
    for (placed, 0..) |*w, i| {
        if (stretched) {
            w.start = span.squeeze(seg.start, seg.end, w.start);
            w.end = span.squeeze(seg.start, seg.end, w.end);
        } else if (i == placed.len - 1) {
            w.end = @max(w.start + 0.1, @min(w.end, span.soundEnd(seg.start, w.start)));
        }
        w.start += offset;
        w.end += offset;
    }
    return placed;
}

fn placeInSegment(arena: std.mem.Allocator, seg: models.Segment) ![]store.Word {
    const out = try arena.alloc(store.Word, seg.words.len);
    var inside = true;
    for (seg.words) |w| inside = inside and w.start >= seg.start - 0.5 and w.end <= seg.end + 0.5 and w.end >= w.start;
    var chars: usize = 0;
    for (seg.words) |w| chars += w.text.len + 1;
    var at: usize = 0;
    for (out, seg.words) |*o, w| {
        const text = try arena.dupe(u8, w.text);
        if (inside) {
            o.* = .{ .start = w.start, .end = w.end, .text = text };
        } else {
            const len = seg.end - seg.start;
            const f0 = @as(f64, @floatFromInt(at)) / @as(f64, @floatFromInt(@max(chars, 1)));
            at += w.text.len + 1;
            const f1 = @as(f64, @floatFromInt(at)) / @as(f64, @floatFromInt(@max(chars, 1)));
            o.* = .{ .start = seg.start + f0 * len, .end = seg.start + f1 * len, .text = text };
        }
    }
    return out;
}

/// Which 50 ms frames of a segment are speech (loud enough), to map times
/// spread over the segment onto its speech only.
const SpeechSpan = struct {
    frames: [max_frames]bool = undefined,
    n: usize = 0,
    loud: usize = 0,

    const frame_s = 0.05;
    const max_frames = 2400; // 2 minutes
    /// A silence this long (frames) is a pause between sentences, not inside words.
    const long_quiet = 20;

    fn frameAt(self: *const SpeechSpan, start: f64, t: f64) usize {
        const i: usize = @intFromFloat(@max(0, (t - start) / frame_s));
        return @min(i, self.n -| 1);
    }

    /// `t` falls well inside (0.4 s or more from where the sound stopped) a
    /// quiet stretch of a second or more: a word there was stretched, not
    /// just timed a little late.
    fn inSilence(self: *const SpeechSpan, start: f64, t: f64) bool {
        if (self.n == 0 or self.loud == self.n) return false;
        const i = self.frameAt(start, t);
        if (self.frames[i]) return false;
        var a = i;
        while (a > 0 and !self.frames[a - 1]) a -= 1;
        var b = i;
        while (b + 1 < self.n and !self.frames[b + 1]) b += 1;
        return b - a + 1 >= long_quiet and i - a >= 8;
    }

    /// Where the sound that `t` is in ends; `t` itself (and a little) when
    /// the sound had already stopped (a word timed just after it).
    fn soundEnd(self: *const SpeechSpan, start: f64, t: f64) f64 {
        if (self.n == 0 or self.loud == self.n) return std.math.inf(f64);
        var i = self.frameAt(start, t);
        if (!self.frames[i]) return t + 0.3;
        while (i < self.n and self.frames[i]) i += 1;
        return start + @as(f64, @floatFromInt(i)) * frame_s;
    }

    /// `t` (seconds, in `[start, end]`) as the same share of the speech:
    /// e.g. halfway through the segment → halfway through what's said in it.
    fn squeeze(self: *const SpeechSpan, start: f64, end: f64, t: f64) f64 {
        if (self.n == 0 or self.loud == 0 or self.loud == self.n or end <= start) return t;
        const f = std.math.clamp((t - start) / (end - start), 0, 1);
        const want = f * @as(f64, @floatFromInt(self.loud));
        var seen: f64 = 0;
        for (self.frames[0..self.n], 0..) |is_loud, i| {
            if (!is_loud) continue;
            if (seen + 1 >= want) return start + (@as(f64, @floatFromInt(i)) + (want - seen)) * frame_s;
            seen += 1;
        }
        return start + @as(f64, @floatFromInt(self.n)) * frame_s;
    }
};

fn speechSpan(window: []const f32, start: f64, end: f64) SpeechSpan {
    var span: SpeechSpan = .{};
    const per: usize = @intFromFloat(SpeechSpan.frame_s * @as(f64, rate));
    const from: usize = @intFromFloat(@max(start, 0) * @as(f64, rate));
    const to: usize = @min(window.len, @as(usize, @intFromFloat(@max(end, 0) * @as(f64, rate))));
    if (to <= from) return span;
    // Loud: over a tenth of the segment's loudest frames' level (quiet
    // speech in a loud segment still counts), and over a floor for hiss.
    var peak: f32 = 0;
    var at = from;
    while (at + per <= to and span.n < SpeechSpan.max_frames) : (at += per) {
        const r = rms(window[at..][0..per]);
        peak = @max(peak, r);
        span.n += 1;
    }
    const floor = @max(0.01, peak * 0.1);
    at = from;
    for (span.frames[0..span.n]) |*f| {
        f.* = rms(window[at..][0..per]) > floor;
        at += per;
    }
    // A short burst at the very end after a silence: the next speaker
    // starting, not this segment's speech.
    var tail = span.n;
    while (tail > 0 and span.frames[tail - 1]) tail -= 1;
    if (tail < span.n and span.n - tail <= 10) {
        var quiet_before: usize = 0;
        while (tail > quiet_before and !span.frames[tail - 1 - quiet_before]) quiet_before += 1;
        if (quiet_before >= 10) @memset(span.frames[tail..span.n], false);
    }
    // Remap only across a real silence (a second or more): within ordinary
    // speech whisper's times are right, and squeezing them would distort them.
    var quiet: usize = 0;
    var longest: usize = 0;
    for (span.frames[0..span.n]) |f| {
        quiet = if (f) 0 else quiet + 1;
        longest = @max(longest, quiet);
        span.loud += @intFromBool(f);
    }
    if (longest < SpeechSpan.long_quiet) span.loud = span.n;
    return span;
}

fn rms(x: []const f32) f32 {
    var s: f32 = 0;
    for (x) |v| s += v * v;
    return @sqrt(s / @as(f32, @floatFromInt(@max(x.len, 1))));
}

test "words spread over a segment's silence go back onto its speech" {
    // 3 s of sound, then 6 s of silence; whisper spread 3 words over all 9 s.
    const samples = try std.testing.allocator.alloc(f32, 9 * rate);
    defer std.testing.allocator.free(samples);
    for (samples, 0..) |*x, i| x.* = if (i < 3 * rate) @sin(@as(f32, @floatFromInt(i)) * 0.05) * 0.3 else 0;
    const span = speechSpan(samples, 0, 9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), span.squeeze(0, 9, 0), 0.06);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), span.squeeze(0, 9, 4.5), 0.06);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), span.squeeze(0, 9, 9), 0.06);
}
