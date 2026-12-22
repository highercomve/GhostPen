//! Small helpers for cutting UTF-8 text by bytes without splitting a
//! character. Nothing here allocates.

const std = @import("std");

/// The first `max` bytes of `s`, cut back to a UTF-8 boundary.
pub fn truncate(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Which side of a line break or space a cut falls on.
pub const BreakSide = enum {
    /// The break starts the second piece.
    before,
    /// The break ends the first piece.
    after,
};

/// Where to cut `text` (longer than `max` bytes) so its first piece has at
/// most `max`: at the last line break in `text[from..max]`, else at the
/// last space there, else at `max` moved back to a character boundary.
/// `from` is at least 1 for `.before`, so the result is never 0.
pub fn cutPoint(text: []const u8, from: usize, max: usize, side: BreakSide) usize {
    std.debug.assert(max > 0 and max < text.len and from <= max);
    std.debug.assert(side == .after or from > 0);
    const window = text[from..max];
    const found = std.mem.lastIndexOfScalar(u8, window, '\n') orelse std.mem.lastIndexOfScalar(u8, window, ' ');
    if (found) |at| return from + at + @intFromBool(side == .after);
    var at = max;
    while (at > 1 and (text[at] & 0xc0) == 0x80) at -= 1;
    return at;
}

const testing = std.testing;

test "truncate: whole when it fits, never half a character" {
    try testing.expectEqualStrings("abc", truncate("abc", 3));
    try testing.expectEqualStrings("ab", truncate("abc", 2));
    try testing.expectEqualStrings("", truncate("abc", 0));
    // "é" is two bytes: a cut inside it backs off to before it.
    try testing.expectEqualStrings("a", truncate("a\u{e9}b", 2));
    try testing.expectEqualStrings("a\u{e9}", truncate("a\u{e9}b", 3));
}

test "cutPoint: a line break first, then a space, then a character boundary" {
    // The last line break in the window wins over a later space.
    try testing.expectEqual(@as(usize, 3), cutPoint("one\ntwo three four", 1, 12, .before));
    try testing.expectEqual(@as(usize, 4), cutPoint("one\ntwo three four", 1, 12, .after));
    // No line break: the last space.
    try testing.expectEqual(@as(usize, 7), cutPoint("one two three four", 1, 12, .before));
    try testing.expectEqual(@as(usize, 8), cutPoint("one two three four", 1, 12, .after));
    // A break before `from` is not looked at.
    try testing.expectEqual(@as(usize, 8), cutPoint("ab cdefghijk", 4, 8, .after));
    // Neither: the cap, moved off the middle of "é".
    try testing.expectEqual(@as(usize, 3), cutPoint("abc\u{e9}defgh", 1, 4, .before));
    try testing.expectEqual(@as(usize, 4), cutPoint("abcdefgh", 2, 4, .after));
}
