//! Process state and desktop callbacks supplied by the app entry point.
const std = @import("std");
const builtin = @import("builtin");
const store = @import("store.zig");
const ai = @import("ai.zig");
const local_llm = @import("local_llm.zig");
const llm_models = @import("llm_models.zig");

pub const Settings = @import("settings.zig").Settings;

pub const Context = struct {
    io: *const std.Io,
    shared: *store.Shared,
    environ_map: *const *const std.process.Environ.Map,
    busy: *std.atomic.Value(bool),
    ensureMicrophone: *const fn () anyerror!void,
    windowFor: *const fn (label: []const u8) []const u8,
    showWindow: *const fn (label: []const u8, center: bool) void,
    translateText: *const fn (arena: std.mem.Allocator, text: []const u8, target: []const u8) anyerror![]const u8,
    proofread: *const fn (arena: std.mem.Allocator, text: []const u8) anyerror![]const u8,
    pasteFromWindow: *const fn (label: []const u8, output: []const u8, s: Settings) anyerror!bool,
    refreshTrayIcon: *const fn () void,
    builtinConfig: *const fn (arena: std.mem.Allocator, diag: *ai.Diag) ai.Error!local_llm.Config,
    builtinConfigForModel: *const fn (arena: std.mem.Allocator, model: []const u8, diag: *ai.Diag) ai.Error!local_llm.Config,
    llmDirs: *const fn (arena: std.mem.Allocator) anyerror!llm_models.Dirs,
};

pub var context: ?*const Context = null;

pub fn io() std.Io {
    if (context) |app| return app.io.*;
    if (builtin.is_test) return std.testing.io;
    unreachable;
}
