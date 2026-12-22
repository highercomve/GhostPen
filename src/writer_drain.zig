//! Forward Writer drain input in the order required by the vtable.
const std = @import("std");

pub fn forward(writer: *std.Io.Writer, data: []const []const u8, splat: usize, context: anytype, comptime put: anytype) std.Io.Writer.Error!usize {
    put(context, writer.buffered()) catch return error.WriteFailed;
    writer.end = 0;
    var count: usize = 0;
    for (data[0 .. data.len - 1]) |slice| {
        put(context, slice) catch return error.WriteFailed;
        count += slice.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| {
        put(context, last) catch return error.WriteFailed;
        count += last.len;
    }
    return count;
}

pub fn writeJsonLine(writer: *std.Io.Writer, value: anytype) void {
    std.json.Stringify.value(value, .{}, writer) catch return;
    writer.writeByte('\n') catch return;
    writer.flush() catch return;
}
