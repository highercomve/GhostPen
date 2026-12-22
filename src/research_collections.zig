//! Research's evidence store: collections. Their names, the grants that
//! let MCP clients read them, and the scopes every read is filtered by.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const types = @import("research_types.zig");
const Error = types.Error;
const Scope = types.Scope;
const Collection = types.Collection;

/// The most bytes a collection's name has.
pub const max_name_bytes = 100;

/// Why a name can't be a collection's.
pub const NameProblem = enum {
    /// Empty, longer than `max_name_bytes`, or holding a NUL.
    length,
    /// A number: `collectionId` reads numbers as collection IDs.
    number,
};

/// Null when `name` can be a collection's. Every front end asks here, so a
/// name one accepts is a name the others accept. The caller trims first
/// when its input may carry spaces.
pub fn nameProblem(name: []const u8) ?NameProblem {
    if (name.len == 0 or name.len > max_name_bytes or std.mem.indexOfScalar(u8, name, 0) != null) return .length;
    if (std.fmt.parseInt(i64, name, 10)) |_| return .number else |_| {}
    // Digits too many for an ID are still a number to the person reading.
    const digits = if (name[0] == '-' or name[0] == '+') name[1..] else name;
    if (digits.len > 0 and std.mem.indexOfNone(u8, digits, "0123456789") == null) return .number;
    return null;
}

/// The collection's ID, created when the name is new.
pub fn ensureCollection(db: sqlite.Db, name: []const u8) Error!i64 {
    const ins = try db.prepare("INSERT OR IGNORE INTO collections(name, created_at) VALUES (?1, unixepoch())");
    defer ins.finalize();
    try ins.bindText(1, name);
    try ins.run();
    return (try collectionId(db, name)) orelse error.Sqlite;
}

/// Let MCP clients read `collection` (true) or stop them (false); either
/// way the grant's epoch moves, so a response computed before the change
/// is refused. False when there is no such collection.
pub fn setGrant(db: sqlite.Db, collection: []const u8, granted: bool) Error!bool {
    try db.begin(.immediate);
    errdefer db.rollback();
    const id = (try collectionId(db, collection)) orelse {
        db.rollback();
        return false;
    };
    const up = try db.prepare(
        "INSERT INTO mcp_grants(collection_id, granted, epoch) VALUES (?1, ?2, 1) " ++
            "ON CONFLICT(collection_id) DO UPDATE SET granted = excluded.granted, epoch = epoch + 1",
    );
    defer up.finalize();
    try up.bindInt(1, id);
    try up.bindInt(2, @intFromBool(granted));
    try up.run();
    try db.commit();
    return true;
}

/// A collection by name, or by its number written out ("3").
pub fn collectionId(db: sqlite.Db, name_or_id: []const u8) Error!?i64 {
    const find = try db.prepare("SELECT id FROM collections WHERE name = ?1 OR id = ?2 ORDER BY name = ?1 DESC LIMIT 1");
    defer find.finalize();
    try find.bindText(1, name_or_id);
    try find.bindInt(2, std.fmt.parseInt(i64, name_or_id, 10) catch -1);
    return if (try find.step()) find.columnInt(0) else null;
}

/// Every collection, with whether MCP clients may read it.
pub fn collections(db: sqlite.Db, arena: std.mem.Allocator) Error![]Collection {
    const q = try db.prepare(
        \\SELECT c.id, c.name, coalesce(g.granted, 0),
        \\       (SELECT count(*) FROM memberships m WHERE m.collection_id = c.id)
        \\FROM collections c LEFT JOIN mcp_grants g ON g.collection_id = c.id
        \\ORDER BY c.id
    );
    defer q.finalize();
    var out: std.ArrayList(Collection) = .empty;
    while (try q.step()) try out.append(arena, .{
        .id = q.columnInt(0),
        .name = try arena.dupe(u8, q.columnText(1)),
        .granted = q.columnInt(2) != 0,
        .sources = q.columnInt(3),
    });
    return out.items;
}

/// Every collection, granted or not: the scope of the user's own
/// terminal (`ghostpen research search`), never of an MCP client.
pub fn everything(db: sqlite.Db, arena: std.mem.Allocator) Error!Scope {
    return scopeQuery(db, arena, "SELECT id, 0 FROM collections ORDER BY id", null);
}

/// What an MCP client may see now: the granted collections, cut down to
/// `requested` when the server was launched with `--collection`. No
/// grants, nothing visible.
pub fn grantedScope(db: sqlite.Db, arena: std.mem.Allocator, requested: ?[]const i64) Error!Scope {
    return scopeQuery(db, arena, "SELECT collection_id, epoch FROM mcp_grants WHERE granted = 1 ORDER BY collection_id", requested);
}

fn scopeQuery(db: sqlite.Db, arena: std.mem.Allocator, sql: []const u8, requested: ?[]const i64) Error!Scope {
    const q = try db.prepare(sql);
    defer q.finalize();
    var ids: std.ArrayList(i64) = .empty;
    var epochs: std.ArrayList(i64) = .empty;
    while (try q.step()) {
        const id = q.columnInt(0);
        if (requested) |r| if (std.mem.indexOfScalar(i64, r, id) == null) continue;
        try ids.append(arena, id);
        try epochs.append(arena, q.columnInt(1));
    }
    return .{ .ids = ids.items, .epochs = epochs.items };
}

test "nameProblem: 1 to 100 bytes, never a number" {
    const t = std.testing;
    try t.expectEqual(@as(?NameProblem, null), nameProblem("plants"));
    try t.expectEqual(@as(?NameProblem, null), nameProblem("3 plants"));
    try t.expectEqual(@as(?NameProblem, null), nameProblem("-"));
    try t.expectEqual(@as(?NameProblem, null), nameProblem("a" ** max_name_bytes));
    try t.expectEqual(@as(?NameProblem, .length), nameProblem(""));
    try t.expectEqual(@as(?NameProblem, .length), nameProblem("a" ** (max_name_bytes + 1)));
    try t.expectEqual(@as(?NameProblem, .length), nameProblem("a\x00b"));
    // What `collectionId` would read back as collection number 3.
    try t.expectEqual(@as(?NameProblem, .number), nameProblem("3"));
    try t.expectEqual(@as(?NameProblem, .number), nameProblem("+3"));
    try t.expectEqual(@as(?NameProblem, .number), nameProblem("-3"));
    try t.expectEqual(@as(?NameProblem, .number), nameProblem("1_000"));
    try t.expectEqual(@as(?NameProblem, .number), nameProblem("9" ** 40));
}
