//! Lookup for static model catalogs.
const std = @import("std");

pub fn lookup(comptime Entry: type, entries: []const Entry, id: []const u8) ?Entry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}
