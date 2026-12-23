//! Desktop Research commands for topics: the ones the AI profile suggests
//! after an import, and the user's own changes to them.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const topics = @import("research_topics.zig");
const ai = @import("ai.zig");
const app = @import("research_app.zig");
const settings = @import("research_ui_settings.zig");

const log = std.log.scoped(.research);
const gpa = std.heap.smp_allocator;

/// Topics for one source: the model is looking, is done, or failed.
pub const TopicsProgress = struct {
    source_id: i64,
    stage: enum { finding, done, failed },
    message: ?[]const u8 = null,
};
const events = oriel.App.events(struct { @"ghostpen://research-topics": TopicsProgress });

fn emit(progress: TopicsProgress) void {
    events.emit(.@"ghostpen://research-topics", progress);
}

/// One source at a time: each sees the topics given before it.
var finding: std.Io.Mutex = .init;

fn find(arena: std.mem.Allocator, source_id: i64) !void {
    const path = try app.databasePath(arena);
    const profile = blk: {
        const db = try app.openLibrary(arena);
        defer db.close();
        break :blk (try settings.captureVisionProfile(arena, db)) orelse
            return emit(.{ .source_id = source_id, .stage = .failed, .message = "Choose an AI profile in Research settings." });
    };
    var diag: ai.Diag = .{};
    _ = topics.suggest(app.io(), gpa, arena, path, source_id, profile, &diag) catch |err| {
        const message = if (diag.message.len > 0) diag.message else @errorName(err);
        log.warn("topics: {s}", .{message});
        return emit(.{ .source_id = source_id, .stage = .failed, .message = message });
    };
    emit(.{ .source_id = source_id, .stage = .done });
}

fn worker(source_id: i64) void {
    finding.lockUncancelable(app.io());
    defer finding.unlock(app.io());
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    find(scratch.allocator(), source_id) catch |err|
        emit(.{ .source_id = source_id, .stage = .failed, .message = if (err == error.CommandFailed) oriel.ipc.errorText(err) else @errorName(err) });
}

fn start(source_id: i64) !void {
    emit(.{ .source_id = source_id, .stage = .finding });
    const thread = std.Thread.spawn(.{}, worker, .{source_id}) catch |err| {
        emit(.{ .source_id = source_id, .stage = .failed });
        return err;
    };
    thread.detach();
}

/// After an import: suggest topics in the background for a source that
/// never had any, unless the user turned that off.
pub fn afterImport(arena: std.mem.Allocator, db: store.Store, source_id: i64) void {
    if (builtin.is_test) return;
    const wanted = (topics.automatic(db, arena) catch return) and (topics.untouched(db.db, source_id) catch return);
    if (wanted) start(source_id) catch {};
}

fn checkName(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    return (try topics.cleanName(arena, raw)) orelse
        oriel.ipc.fail("A topic is 1 to {d} bytes of text.", .{topics.max_name_bytes});
}

pub const Commands = struct {
    pub fn research_topics(arena: std.mem.Allocator) ![]const topics.Topic {
        const db = try app.openLibrary(arena);
        defer db.close();
        return topics.list(db.db, arena);
    }

    pub fn research_add_topic(arena: std.mem.Allocator, args: struct { source_id: i64, name: []const u8 }) !void {
        const name = try checkName(arena, args.name);
        const db = try app.openLibrary(arena);
        defer db.close();
        if (!try topics.add(db.db, args.source_id, &.{name})) return oriel.ipc.fail("This source is no longer in the library.", .{});
    }

    pub fn research_remove_topic(arena: std.mem.Allocator, args: struct { source_id: i64, topic_id: i64 }) !void {
        const db = try app.openLibrary(arena);
        defer db.close();
        try topics.remove(db.db, args.source_id, args.topic_id);
    }

    /// Rename a topic, or merge it into the one that has the name already.
    /// Returns the id of the topic that stays.
    pub fn research_rename_topic(arena: std.mem.Allocator, args: struct { topic_id: i64, name: []const u8 }) !i64 {
        const name = try checkName(arena, args.name);
        const db = try app.openLibrary(arena);
        defer db.close();
        return (try topics.rename(db.db, args.topic_id, name)) orelse oriel.ipc.fail("That topic is no longer in the library.", .{});
    }

    pub fn research_delete_topic(arena: std.mem.Allocator, args: struct { topic_id: i64 }) !void {
        const db = try app.openLibrary(arena);
        defer db.close();
        try topics.delete(db.db, args.topic_id);
    }

    /// Ask the model for topics now. Returns at once; the end comes as
    /// `ghostpen://research-topics`.
    pub fn research_suggest_topics(_: std.mem.Allocator, args: struct { source_id: i64 }) !void {
        start(args.source_id) catch return oriel.ipc.fail("Could not start looking for topics.", .{});
    }

    pub fn research_set_auto_topics(arena: std.mem.Allocator, args: struct { on: bool }) !void {
        const db = try app.openLibrary(arena);
        defer db.close();
        try topics.setAutomatic(db, args.on);
    }
};
