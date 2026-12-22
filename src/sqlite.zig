//! A thin wrapper over the SQLite C API (the pinned amalgamation that
//! build.zig compiles in, with FTS5): open, exec, prepared statements and
//! transactions. Errors are Zig errors; `Db.errmsg` carries SQLite's own
//! sentence for the last failure on that connection. Used by Research
//! (src/research_store.zig).

const std = @import("std");

const c = struct {
    const sqlite3 = opaque {};
    const sqlite3_stmt = opaque {};

    const OK = 0;
    const BUSY = 5;
    const LOCKED = 6;
    const READONLY = 8;
    const CANTOPEN = 14;
    const CONSTRAINT = 19;
    const ROW = 100;
    const DONE = 101;

    const OPEN_READONLY = 0x1;
    const OPEN_READWRITE = 0x2;
    const OPEN_CREATE = 0x4;
    const OPEN_FULLMUTEX = 0x10000;

    /// `SQLITE_TRANSIENT`: SQLite copies the bound bytes before returning.
    const TRANSIENT: isize = -1;

    extern fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*sqlite3, flags: c_int, vfs: ?[*:0]const u8) c_int;
    extern fn sqlite3_close(db: ?*sqlite3) c_int;
    extern fn sqlite3_close_v2(db: ?*sqlite3) c_int;
    extern fn sqlite3_errmsg(db: ?*sqlite3) [*:0]const u8;
    extern fn sqlite3_extended_errcode(db: ?*sqlite3) c_int;
    extern fn sqlite3_busy_timeout(db: *sqlite3, ms: c_int) c_int;
    extern fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, callback: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
    extern fn sqlite3_prepare_v2(db: *sqlite3, sql: [*]const u8, n: c_int, stmt: *?*sqlite3_stmt, tail: ?*?[*]const u8) c_int;
    extern fn sqlite3_finalize(stmt: ?*sqlite3_stmt) c_int;
    extern fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
    extern fn sqlite3_clear_bindings(stmt: *sqlite3_stmt) c_int;
    extern fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
    extern fn sqlite3_bind_int64(stmt: *sqlite3_stmt, index: c_int, value: i64) c_int;
    extern fn sqlite3_bind_null(stmt: *sqlite3_stmt, index: c_int) c_int;
    extern fn sqlite3_bind_text(stmt: *sqlite3_stmt, index: c_int, text: [*]const u8, n: c_int, destructor: isize) c_int;
    extern fn sqlite3_bind_blob(stmt: *sqlite3_stmt, index: c_int, data: [*]const u8, n: c_int, destructor: isize) c_int;
    extern fn sqlite3_column_blob(stmt: *sqlite3_stmt, col: c_int) ?[*]const u8;
    extern fn sqlite3_column_int64(stmt: *sqlite3_stmt, col: c_int) i64;
    extern fn sqlite3_column_text(stmt: *sqlite3_stmt, col: c_int) ?[*]const u8;
    extern fn sqlite3_column_bytes(stmt: *sqlite3_stmt, col: c_int) c_int;
    extern fn sqlite3_column_type(stmt: *sqlite3_stmt, col: c_int) c_int;
    extern fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
    extern fn sqlite3_changes(db: *sqlite3) c_int;
    extern fn sqlite3_libversion() [*:0]const u8;
};

pub const Error = error{
    /// Another connection holds the lock and `busy_timeout` ran out.
    SqliteBusy,
    /// A write through a read-only connection.
    SqliteReadOnly,
    /// The database file can't be opened (missing, or its folder is).
    SqliteCantOpen,
    /// UNIQUE, NOT NULL, CHECK or FOREIGN KEY refused the row.
    SqliteConstraint,
    /// A text longer than SQLite's API takes in one bind (2 GiB).
    SqliteTooBig,
    /// Anything else: read `Db.errmsg`.
    Sqlite,
};

fn check(rc: c_int) Error!void {
    return switch (rc & 0xff) {
        c.OK, c.ROW, c.DONE => {},
        c.BUSY, c.LOCKED => error.SqliteBusy,
        c.READONLY => error.SqliteReadOnly,
        c.CANTOPEN => error.SqliteCantOpen,
        c.CONSTRAINT => error.SqliteConstraint,
        else => error.Sqlite,
    };
}

/// The SQLite compiled in ("3.53.0").
pub fn version() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}

/// Why `Db.open` failed (the connection that knew is already closed).
pub const OpenDiag = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const OpenDiag) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Mode = enum {
    /// Read and write; the file is created when missing.
    read_write_create,
    /// Reads only: every write fails with `error.SqliteReadOnly`.
    read_only,
};

pub const Transaction = enum {
    /// Takes its read snapshot at the first statement.
    deferred,
    /// Takes the write lock now (waits up to `busy_timeout`).
    immediate,
};

/// One connection. Not shared between threads by its users, though the
/// library is compiled thread-safe.
pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: [:0]const u8, mode: Mode, diag: ?*OpenDiag) Error!Db {
        const flags: c_int = c.OPEN_FULLMUTEX | switch (mode) {
            .read_write_create => @as(c_int, c.OPEN_READWRITE | c.OPEN_CREATE),
            .read_only => @as(c_int, c.OPEN_READONLY),
        };
        var handle: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(path.ptr, &handle, flags, null);
        if (rc != c.OK) {
            // A handle comes back even on failure (unless out of memory): it
            // holds the message and must be closed.
            if (diag) |d| {
                const msg: []const u8 = if (handle != null) std.mem.span(c.sqlite3_errmsg(handle)) else "out of memory";
                d.len = @min(msg.len, d.buf.len);
                @memcpy(d.buf[0..d.len], msg[0..d.len]);
            }
            _ = c.sqlite3_close(handle);
            try check(rc);
            return error.Sqlite;
        }
        return .{ .handle = handle.? };
    }

    /// `close_v2`: with a statement left unfinalized the connection still
    /// goes away (once that statement does) instead of leaking for good,
    /// which plain `sqlite3_close` does by answering BUSY. Debug builds
    /// stop on any other answer.
    pub fn close(self: Db) void {
        const rc = c.sqlite3_close_v2(self.handle);
        std.debug.assert(rc == c.OK);
    }

    /// SQLite's sentence for the last failure on this connection; valid
    /// until the next call on it.
    pub fn errmsg(self: Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// How long a statement waits for another connection's lock.
    pub fn busyTimeout(self: Db, ms: u31) void {
        _ = c.sqlite3_busy_timeout(self.handle, ms);
    }

    /// Run one or more statements that return nothing and bind nothing.
    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        try check(c.sqlite3_exec(self.handle, sql.ptr, null, null, null));
    }

    pub fn prepare(self: Db, sql: []const u8) Error!Stmt {
        if (sql.len > std.math.maxInt(c_int)) return error.SqliteTooBig;
        var stmt: ?*c.sqlite3_stmt = null;
        try check(c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len), &stmt, null));
        // Empty SQL (or only a comment) prepares to nothing.
        return .{ .handle = stmt orelse return error.Sqlite };
    }

    pub fn begin(self: Db, kind: Transaction) Error!void {
        try self.exec(switch (kind) {
            .deferred => "BEGIN DEFERRED",
            .immediate => "BEGIN IMMEDIATE",
        });
    }

    pub fn commit(self: Db) Error!void {
        try self.exec("COMMIT");
    }

    /// Undo the open transaction; nothing to undo is not an error.
    pub fn rollback(self: Db) void {
        self.exec("ROLLBACK") catch {};
    }

    pub fn lastInsertRowId(self: Db) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }

    /// A single integer from a query without parameters (`PRAGMA
    /// user_version`, a COUNT); null when it returns no row.
    pub fn queryInt(self: Db, sql: []const u8) Error!?i64 {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        return if (try stmt.step()) stmt.columnInt(0) else null;
    }
};

/// A prepared statement. Parameters count from 1, columns from 0. Bound
/// text is copied by SQLite; column text is valid until the next `step`,
/// `reset` or `finalize`.
pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn finalize(self: Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    /// Ready to run again, with nothing bound.
    pub fn reset(self: Stmt) void {
        _ = c.sqlite3_reset(self.handle);
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    pub fn bindInt(self: Stmt, index: u15, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(self.handle, index, value));
    }

    pub fn bindNull(self: Stmt, index: u15) Error!void {
        try check(c.sqlite3_bind_null(self.handle, index));
    }

    pub fn bindText(self: Stmt, index: u15, text: []const u8) Error!void {
        if (text.len > std.math.maxInt(c_int)) return error.SqliteTooBig;
        // An empty slice may carry any pointer: SQLite reads a null one as NULL.
        const ptr: [*]const u8 = if (text.len == 0) "" else text.ptr;
        try check(c.sqlite3_bind_text(self.handle, index, ptr, @intCast(text.len), c.TRANSIENT));
    }

    pub fn bindBlob(self: Stmt, index: u15, bytes: []const u8) Error!void {
        if (bytes.len > std.math.maxInt(c_int)) return error.SqliteTooBig;
        const ptr: [*]const u8 = if (bytes.len == 0) "" else bytes.ptr;
        try check(c.sqlite3_bind_blob(self.handle, index, ptr, @intCast(bytes.len), c.TRANSIENT));
    }

    /// True with a row to read, false when the statement is done.
    pub fn step(self: Stmt) Error!bool {
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.ROW) return true;
        try check(rc);
        return false;
    }

    /// Run a statement that returns no rows, then reset it for the next.
    pub fn run(self: Stmt) Error!void {
        defer self.reset();
        _ = try self.step();
    }

    pub fn columnInt(self: Stmt, col: u15) i64 {
        return c.sqlite3_column_int64(self.handle, col);
    }

    pub fn columnIsNull(self: Stmt, col: u15) bool {
        return c.sqlite3_column_type(self.handle, col) == 5;
    }

    /// The column's bytes ("" for NULL or an empty blob), owned by the
    /// statement.
    pub fn columnBlob(self: Stmt, col: u15) []const u8 {
        const ptr = c.sqlite3_column_blob(self.handle, col) orelse return "";
        return ptr[0..@intCast(c.sqlite3_column_bytes(self.handle, col))];
    }

    /// The column's text ("" for NULL), owned by the statement.
    pub fn columnText(self: Stmt, col: u15) []const u8 {
        const ptr = c.sqlite3_column_text(self.handle, col) orelse return "";
        return ptr[0..@intCast(c.sqlite3_column_bytes(self.handle, col))];
    }
};

test "open in memory, bind, step and read back; FTS5 is compiled in" {
    const db = try Db.open(":memory:", .read_write_create, null);
    defer db.close();
    try db.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL); CREATE VIRTUAL TABLE f USING fts5(body);");
    const ins = try db.prepare("INSERT INTO t(name) VALUES (?1)");
    defer ins.finalize();
    try ins.bindText(1, "ghost");
    try ins.run();
    try ins.bindText(1, "");
    try ins.run();
    try std.testing.expectEqual(@as(i64, 2), db.lastInsertRowId());

    const sel = try db.prepare("SELECT id, name FROM t ORDER BY id");
    defer sel.finalize();
    try std.testing.expect(try sel.step());
    try std.testing.expectEqualStrings("ghost", sel.columnText(1));
    try std.testing.expect(try sel.step());
    try std.testing.expectEqualStrings("", sel.columnText(1));
    try std.testing.expect(!sel.columnIsNull(1));
    try std.testing.expect(!try sel.step());

    try db.exec("CREATE TABLE b(v BLOB NOT NULL)");
    const put = try db.prepare("INSERT INTO b(v) VALUES (?1)");
    defer put.finalize();
    const floats = [_]f32{ 0.5, -2, 3.25 };
    try put.bindBlob(1, std.mem.sliceAsBytes(&floats));
    try put.run();
    const get = try db.prepare("SELECT v FROM b");
    defer get.finalize();
    try std.testing.expect(try get.step());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&floats), get.columnBlob(0));
}

test "errors carry SQLite's message; a rollback undoes the transaction" {
    const db = try Db.open(":memory:", .read_write_create, null);
    defer db.close();
    try db.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE)");
    try std.testing.expectError(error.Sqlite, db.exec("SELEC 1"));
    try std.testing.expect(std.mem.indexOf(u8, db.errmsg(), "syntax error") != null);
    // SQLITE_DQS=0: a double-quoted string is an identifier, never a literal.
    try std.testing.expectError(error.Sqlite, db.exec("INSERT INTO t(name) VALUES (\"a\")"));

    try db.begin(.immediate);
    try db.exec("INSERT INTO t(name) VALUES ('a')");
    try std.testing.expectError(error.SqliteConstraint, db.exec("INSERT INTO t(name) VALUES ('a')"));
    db.rollback();
    try std.testing.expectEqual(@as(?i64, 0), try db.queryInt("SELECT count(*) FROM t"));

    var diag: OpenDiag = .{};
    try std.testing.expectError(error.SqliteCantOpen, Db.open("/nonexistent-dir/x.db", .read_only, &diag));
    try std.testing.expect(diag.message().len > 0);
}
