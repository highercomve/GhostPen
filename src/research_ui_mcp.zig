//! Desktop Research commands for the MCP server: which collections its
//! clients may read, and the command line that starts it.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const app = @import("research_app.zig");

const ClientCommand = struct {
    command_line: []const u8,
    executable: []const u8,
    args: []const []const u8,
    database_override: ?[]const u8,
};

fn grant(arena: std.mem.Allocator, collection: []const u8, allowed: bool) !void {
    const db = try app.openLibrary(arena);
    defer db.close();
    if (!try db.setGrant(collection, allowed))
        return oriel.ipc.fail("That collection is no longer available.", .{});
}

fn quoteShell(arena: std.mem.Allocator, path: []const u8, windows: bool) ![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, arena, path, "'", if (windows) "''" else "'\\''");
    return std.fmt.allocPrint(arena, "'{s}'", .{escaped});
}

fn clientCommand(arena: std.mem.Allocator, executable: []const u8, id: i64, db_override: ?[]const u8, windows: bool) !ClientCommand {
    const collection = try std.fmt.allocPrint(arena, "{d}", .{id});
    const args = try arena.dupe([]const u8, &.{ "research", "mcp", "--collection", collection });
    const prefix = if (db_override) |path|
        try std.fmt.allocPrint(arena, "{s}{s}{s}", .{
            if (windows) "$env:GHOSTPEN_RESEARCH_DB = " else "GHOSTPEN_RESEARCH_DB=",
            try quoteShell(arena, path, windows),
            if (windows) "; " else " ",
        })
    else
        "";
    return .{
        .command_line = try std.fmt.allocPrint(arena, "{s}{s}{s} research mcp --collection {s}", .{
            prefix, if (windows) "& " else "", try quoteShell(arena, executable, windows), collection,
        }),
        .executable = executable,
        .args = args,
        .database_override = db_override,
    };
}

pub const Commands = struct {
    pub fn research_grant(arena: std.mem.Allocator, args: struct { collection: []const u8 }) !void {
        try grant(arena, args.collection, true);
    }

    pub fn research_revoke(arena: std.mem.Allocator, args: struct { collection: []const u8 }) !void {
        try grant(arena, args.collection, false);
    }

    pub fn research_mcp_command(arena: std.mem.Allocator, args: struct { collection: []const u8 }) !ClientCommand {
        const path = try app.databasePath(arena);
        std.Io.Dir.cwd().access(app.io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => return oriel.ipc.fail("Add a research source before configuring an MCP client.", .{}),
            else => return oriel.ipc.fail("Could not access the research library ({s}).", .{@errorName(err)}),
        };
        const db = try app.openLibrary(arena);
        defer db.close();
        const id = (try db.collectionId(args.collection)) orelse
            return oriel.ipc.fail("That collection is no longer available.", .{});
        const exe = try std.process.executablePathAlloc(app.io(), arena);
        const override = app.env().get("GHOSTPEN_RESEARCH_DB") orelse "";
        const db_path = if (override.len > 0) std.Io.Dir.cwd().realPathFileAlloc(app.io(), override, arena) catch path else null;
        return clientCommand(arena, exe, id, db_path, builtin.os.tag == .windows);
    }
};

test "MCP command quotes spaces and apostrophes in POSIX and PowerShell paths" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const posix = try clientCommand(arena, "/Ghost Pen's/ghostpen", 7, "/My DB's/research.db", false);
    try std.testing.expectEqualStrings("GHOSTPEN_RESEARCH_DB='/My DB'\\''s/research.db' '/Ghost Pen'\\''s/ghostpen' research mcp --collection 7", posix.command_line);
    const windows = try clientCommand(arena, "C:/Ghost Pen's/ghostpen.exe", 7, "C:/My DB's/research.db", true);
    try std.testing.expectEqualStrings("$env:GHOSTPEN_RESEARCH_DB = 'C:/My DB''s/research.db'; & 'C:/Ghost Pen''s/ghostpen.exe' research mcp --collection 7", windows.command_line);
}
