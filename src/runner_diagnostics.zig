//! Diagnostics from model runner stderr.
const std = @import("std");

pub fn gpuLoadError(text: []const u8) bool {
    for ([_][]const u8{ "CUDA error", "out of memory", "cudaMalloc", "Metal", "GGML_ASSERT(buffer)", "failed to allocate", "ErrorOutOfDeviceMemory" }) |marker| {
        if (std.mem.indexOf(u8, text, marker) != null) return true;
    }
    return false;
}

/// A crash reporter may append unrelated warnings after the actual failure.
/// Preserve the GPU failure so both the user and the CPU fallback see it.
pub fn diagnosticLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var last: []const u8 = "";
    var gpu: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (line.len > 0) last = line;
        if (gpuLoadError(line)) gpu = line;
    }
    return gpu orelse last;
}

test "GPU fallback survives trailing crash reporter warnings" {
    const diagnostic = diagnosticLine("cudaMalloc failed: out of memory\nGGML_ASSERT(buffer) failed\nwarning: terminal does not support styling\n");
    try std.testing.expect(gpuLoadError(diagnostic));
    try std.testing.expectEqualStrings("GGML_ASSERT(buffer) failed", diagnostic);
    try std.testing.expectEqualStrings("unsupported model file", diagnosticLine("loading\nunsupported model file\n"));
    try std.testing.expect(!gpuLoadError("unsupported model file"));
}

/// Bounded stderr history, kept up to date by the runner's drain thread.
pub const Tail = struct {
    mutex: std.Io.Mutex = .init,
    buffer: [2048]u8 = undefined,
    len: usize = 0,

    pub fn clear(self: *Tail, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.len = 0;
    }

    pub fn drain(self: *Tail, io: std.Io, file: std.Io.File, log_line: *const fn ([]const u8) void) void {
        var buffer: [4096]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    reader.interface.toss(reader.interface.buffered().len);
                    continue;
                },
                else => return,
            } orelse return;
            log_line(line);
            self.append(io, line);
        }
    }

    fn append(self: *Tail, io: std.Io, line: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const keep = @min(line.len + 1, self.buffer.len);
        if (self.len + keep > self.buffer.len) {
            const drop = self.len + keep - self.buffer.len;
            std.mem.copyForwards(u8, self.buffer[0 .. self.len - drop], self.buffer[drop..self.len]);
            self.len -= drop;
        }
        @memcpy(self.buffer[self.len..][0 .. keep - 1], line[line.len - (keep - 1) ..]);
        self.buffer[self.len + keep - 1] = '\n';
        self.len += keep;
    }
};

test "runner stderr tail discards the oldest bytes" {
    var tail: Tail = .{};
    tail.append(std.testing.io, "old");
    const last = "x" ** 2047;
    tail.append(std.testing.io, last);
    try std.testing.expectEqualStrings(last ++ "\n", tail.buffer[0..tail.len]);
}
