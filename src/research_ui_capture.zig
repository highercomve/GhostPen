//! Desktop Research commands that add a page or a document and describe
//! its images.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const store = @import("research_store.zig");
const images = @import("research_images.zig");
const capture = @import("research_capture.zig");
const app = @import("research_app.zig");
const indexing = @import("research_ui_index.zig");
const settings = @import("research_ui_settings.zig");
const topics = @import("research_ui_topics.zig");

fn isLink(text: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, "http://") or std.ascii.startsWithIgnoreCase(text, "https://");
}

fn imageProgress(job_id: []const u8, index: usize, total: usize) void {
    if (job_id.len > 0) app.events.emit(.@"ghostpen://research-progress", .{
        .job_id = job_id,
        .stage = .describing_images,
        .image_index = index,
        .image_total = total,
    });
}

fn add(arena: std.mem.Allocator, input: []const u8, name: []const u8, job_id: []const u8) !app.Published {
    const gpa = std.heap.smp_allocator;
    const collection = try app.checkCollection(name);
    const home = app.env().get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
    app.progress(job_id, .reading);
    var diag: capture.Diag = .{};
    var page = capture.capture(app.io(), gpa, arena, home, input, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.AiFailed => return oriel.ipc.fail("{s}", .{diag.message}),
    };
    const db = try app.openLibrary(arena);
    defer db.close();
    const model = if (page.original_blocks != null) settings.captureVisionProfile(arena, db) catch null else null;
    const image_report = try images.enrich(.{ .io = app.io(), .gpa = gpa, .env = app.env(), .cache_dir = try app.imageCacheDir(arena) }, arena, model, &page, .{ .job_id = job_id, .emit = imageProgress });
    app.progress(job_id, .saving);
    const saved = db.publish(collection, page) catch |err|
        return oriel.ipc.fail("Could not save the source ({s}).", .{@errorName(err)});
    const first = try db.db.prepare("SELECT id FROM evidence WHERE revision_id = ?1 ORDER BY ordinal LIMIT 1");
    defer first.finalize();
    try first.bindInt(1, saved.revision_id);
    const published: app.Published = .{
        .source_id = saved.source_id,
        .revision_id = saved.revision_id,
        .collection_id = saved.collection_id,
        .new_revision = saved.new_revision,
        .evidence_count = saved.evidence_count,
        .title = page.title,
        .skipped_images = image_report.skipped_images,
        .first_evidence_id = if (try first.step()) first.columnInt(0) else 0,
    };
    if (job_id.len > 0) app.events.emit(.@"ghostpen://research-progress", .{
        .job_id = job_id,
        .stage = .embedding,
        .published = published,
    });
    topics.afterImport(arena, db, published.source_id);
    if (builtin.is_test) return published;
    indexing.startIndex(published.collection_id, job_id) catch {
        if (job_id.len > 0) app.events.emit(.@"ghostpen://research-progress", .{
            .job_id = job_id,
            .stage = .keyword_only,
            .reason = "Could not start indexing. Try Index now.",
        });
    };
    return published;
}

pub const Commands = struct {
    pub fn research_add_url(arena: std.mem.Allocator, args: struct {
        url: []const u8,
        collection: []const u8 = store.default_collection,
        job_id: []const u8 = "",
    }) !app.Published {
        const url = std.mem.trim(u8, args.url, " \t\r\n");
        if (!isLink(url)) return oriel.ipc.fail("Enter a public HTTP or HTTPS page URL.", .{});
        return add(arena, url, args.collection, args.job_id);
    }

    pub fn research_add_file(arena: std.mem.Allocator, args: struct {
        path: ?[]const u8 = null,
        collection: []const u8 = store.default_collection,
        job_id: []const u8 = "",
    }) !?app.Published {
        const path = args.path orelse (oriel.dialog.openFile(arena, .{ .title = "Choose a research source" }) catch |err|
            return oriel.ipc.fail("Could not open the file picker ({s}).", .{@errorName(err)})) orelse return null;
        const input = std.mem.trim(u8, path, " \t\r\n");
        if (isLink(input)) return oriel.ipc.fail("Select a local file.", .{});
        return try add(arena, input, args.collection, args.job_id);
    }

    pub fn research_describe_missing(arena: std.mem.Allocator, args: struct { source_id: ?i64 = null }) !struct {
        described: usize,
        skipped: usize,
        first_evidence_id: ?i64 = null,
        skipped_images: ?[]const images.Skip = null,
    } {
        const db = try app.openLibrary(arena);
        defer db.close();
        const model = try settings.captureVisionProfile(arena, db);
        const result = images.describeMissing(.{ .io = app.io(), .gpa = std.heap.smp_allocator, .env = app.env(), .cache_dir = try app.imageCacheDir(arena) }, arena, db, try db.everything(arena), args.source_id, model) catch |err| switch (err) {
            error.VisionUnavailable => return oriel.ipc.fail("Choose an available AI profile in Research settings.", .{}),
            else => return err,
        };
        if (result.described > 0) indexing.startIndex(null, "") catch {};
        var first: ?i64 = null;
        var skipped: ?[]const images.Skip = null;
        if (args.source_id) |id| {
            const q = try db.db.prepare(
                "SELECT e.id, r.meta FROM sources s JOIN revisions r ON r.id = s.current_revision_id " ++
                    "JOIN evidence e ON e.revision_id = r.id WHERE s.id = ?1 ORDER BY e.ordinal LIMIT 1",
            );
            defer q.finalize();
            try q.bindInt(1, id);
            if (try q.step()) {
                first = q.columnInt(0);
                const report = std.json.parseFromSliceLeaky(images.Report, arena, q.columnText(1), .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch null;
                if (report) |value| skipped = value.skipped_images;
            }
        }
        return .{ .described = result.described, .skipped = result.skipped, .first_evidence_id = first, .skipped_images = skipped };
    }
};

test "capture validates collection names before reading the source" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_][]const u8{ " 12 ", "+" ++ "9" ** 30, "a" ** 101 }) |name| {
        const request = try std.json.Stringify.valueAlloc(arena, .{
            .cmd = "research_add_file",
            .args = .{ .path = "missing.html", .collection = name },
        }, .{});
        const response = oriel.ipc.dispatch(Commands, arena, request, std.testing.io);
        try std.testing.expectError(error.CommandFailed, response);
        const expected = if (name.len > 100) "1 to 100 bytes" else "more than a number";
        try std.testing.expect(std.mem.indexOf(u8, oriel.ipc.errorText(error.CommandFailed), expected) != null);
    }
}
