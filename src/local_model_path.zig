//! Resolve the chosen local model and keep the caller's download guidance.
const std = @import("std");
const ai = @import("ai.zig");
const llm_models = @import("llm_models.zig");

pub fn require(io: std.Io, arena: std.mem.Allocator, dirs: llm_models.Dirs, selected: []const u8, comptime guidance: []const u8, diag: *ai.Diag) ai.Error![]const u8 {
    const model = if (selected.len > 0) selected else llm_models.default_id;
    return llm_models.resolve(io, arena, dirs, model) orelse {
        diag.message = std.fmt.allocPrint(arena, "The model \"{s}\" isn't downloaded" ++ guidance, .{model}) catch return error.OutOfMemory;
        return error.AiFailed;
    };
}
