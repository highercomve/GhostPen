//! Research's capture step: a web link or a local HTML/Markdown file read
//! into ordered evidence blocks, ready for `research_store.Store.publish`.
//!
//! The fetch and the HTML-to-text pass are src/web_page.zig's (size caps,
//! redirects checked hop by hop); here the first hop is checked too, so a
//! capture never reads this machine or the local network. The extracted
//! document is flat text: evidence is its paragraphs in order, each with
//! its byte offsets. Markdown keeps its structure, so headings, lists and
//! code fences are told apart and every block carries its heading path;
//! a web page's blocks are paragraphs without one.

const std = @import("std");
const builtin = @import("builtin");
const web_page = @import("web_page.zig");
const store = @import("research_store.zig");
const text_cut = @import("text.zig");

const Block = store.Block;

/// A block longer than this is cut in parts (at a line or a word), so one
/// evidence read stays small.
const max_block_bytes = 4_000;

pub const Diag = web_page.Diag;
pub const Error = web_page.Error;

/// Read `input` (an `http(s)://` link, else a file path) and shape it into
/// a capture. Everything returned lives in `arena`. On failure `diag`
/// carries a sentence for the user.
pub fn capture(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: ?[]const u8,
    input: []const u8,
    diag: *Diag,
) Error!store.Capture {
    const raw = std.mem.trim(u8, input, " \t\r\n");
    if (isWebLink(raw)) {
        const url = canonicalUrl(arena, raw) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidUrl => return fail(diag, "The link is not valid."),
        };
        const page = try web_page.readPublic(io, gpa, arena, url, diag);
        return finish(arena, .{ .submitted = raw, .canonical = url, .final = page.final_url orelse url, .page = page, .format = .plain }, diag);
    }

    const page = try web_page.readPath(io, arena, home, raw, diag);
    var path = raw;
    if (std.mem.startsWith(u8, path, "file://")) path = path["file://".len..];
    if (home) |h| if (std.mem.startsWith(u8, path, "~/")) {
        path = try std.fs.path.join(arena, &.{ h, path[2..] });
    };
    // The file's real path is its identity: the same file added through a
    // relative path or a symlink is one source.
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => try arena.dupeZ(u8, path),
    };
    const url = try std.fmt.allocPrint(arena, "file://{s}", .{real});
    const format: Format = if (std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown")) .markdown else .plain;
    return finish(arena, .{ .submitted = raw, .canonical = url, .final = url, .page = page, .format = format }, diag);
}

/// A document as it was read, before it is cut into blocks.
const Read = struct {
    /// What the user typed.
    submitted: []const u8,
    canonical: []const u8,
    /// Where the content came from.
    final: []const u8,
    page: web_page.Page,
    format: Format,
};

fn finish(arena: std.mem.Allocator, read: Read, diag: *Diag) Error!store.Capture {
    const submitted = read.submitted;
    const canonical = read.canonical;
    const page = read.page;
    const found = try blocks(arena, page.text, read.format);
    if (found.len == 0 and page.images.len == 0) return fail(diag, "No text or images were found in that document.");
    const original = if (page.images.len > 0) try withImages(arena, found, page.images, page.text.len) else null;
    return .{
        // A link with credentials in it is kept as its canonical form (no user info).
        .submitted_url = if (isWebLink(submitted) and hasUserInfo(submitted)) canonical else try arena.dupe(u8, submitted),
        .canonical_url = canonical,
        .final_url = read.final,
        .title = page.title,
        .blocks = found,
        .original_blocks = original,
    };
}

fn withImages(arena: std.mem.Allocator, text: []const Block, images: []const web_page.Image, text_len: usize) ![]Block {
    var ordered: std.ArrayList(Block) = .empty;
    var index: usize = 0;
    for (images, 1..) |image, figure| {
        const offset = @min(image.after, text_len);
        while (index < text.len and text[index].start < offset) : (index += 1)
            try ordered.append(arena, text[index]);
        const alt = try web_page.collapseAlt(arena, image.alt);
        try ordered.append(arena, .{
            .kind = .image,
            .media = image.url,
            .alt = if (alt.len > 0) alt else image.caption,
            .anchor = try std.fmt.allocPrint(arena, "figure-{d}", .{figure}),
            .text = try std.mem.join(arena, "\n", &.{ alt, image.caption }),
            .start = offset,
            .end = offset,
        });
    }
    try ordered.appendSlice(arena, text[index..]);
    return ordered.items;
}

fn fail(diag: *Diag, comptime message: []const u8) Error {
    diag.message = message;
    return error.AiFailed;
}

fn hasUserInfo(url: []const u8) bool {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return false;
    const rest = url[scheme_end + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    return std.mem.indexOfScalar(u8, rest[0..authority_end], '@') != null;
}

pub fn isWebLink(text: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, "http://") or std.ascii.startsWithIgnoreCase(text, "https://");
}

/// A link's canonical form, the identity of its source: the scheme and the
/// host in lower case, the fragment dropped, the path and the query kept as
/// they are (an empty path becomes "/").
pub fn canonicalUrl(arena: std.mem.Allocator, url: []const u8) error{ OutOfMemory, InvalidUrl }![]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return error.InvalidUrl;
    if (scheme_end == 0) return error.InvalidUrl;
    const rest = url[scheme_end + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    // User info (credentials) is dropped: Research reads public pages, and
    // an address is stored and shown to MCP clients.
    const host_start = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| at + 1 else 0;
    if (authority.len == host_start) return error.InvalidUrl;
    for (url) |ch| if (ch <= 0x20 or ch == 0x7f) return error.InvalidUrl;

    var tail = rest[authority_end..];
    if (std.mem.indexOfScalar(u8, tail, '#')) |hash| tail = tail[0..hash];

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, url.len + 1);
    for (url[0..scheme_end]) |ch| out.appendAssumeCapacity(std.ascii.toLower(ch));
    out.appendSliceAssumeCapacity("://");
    for (authority[host_start..]) |ch| out.appendAssumeCapacity(std.ascii.toLower(ch));
    if (tail.len == 0 or tail[0] != '/') out.appendAssumeCapacity('/');
    out.appendSliceAssumeCapacity(tail);
    return out.items;
}

pub const Format = enum {
    /// Paragraphs apart by a blank line: what `web_page.extract` writes.
    plain,
    /// Markdown: `#` headings, list items and fenced code are told apart.
    markdown,
};

/// Cut `text` into evidence blocks in reading order. Each block's text is
/// exactly `text[start..end]`, so offsets and content can't disagree.
pub fn blocks(arena: std.mem.Allocator, text: []const u8, format: Format) std.mem.Allocator.Error![]Block {
    var cutter: Cutter = .{ .arena = arena, .text = text };
    const markdown = format == .markdown;
    var fence: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const start = pos;
        pos = @min(line_end + 1, text.len);
        const line = std.mem.trimEnd(u8, text[start..line_end], " \t\r");
        const end = start + line.len;
        const body = std.mem.trimStart(u8, line, " \t");

        if (fence) |marker| {
            // Inside a code fence everything is code, blank lines too.
            cutter.extend(.code, start, end);
            if (std.mem.startsWith(u8, body, marker)) {
                try cutter.flush();
                fence = null;
            }
            continue;
        }
        if (body.len == 0) {
            try cutter.flush();
            continue;
        }
        if (markdown) {
            if (std.mem.startsWith(u8, body, "```") or std.mem.startsWith(u8, body, "~~~")) {
                try cutter.flush();
                fence = body[0..3];
                cutter.extend(.code, start, end);
                continue;
            }
            if (headingLevel(body)) |level| {
                try cutter.flush();
                try cutter.enterHeading(level, std.mem.trim(u8, body[level..], " \t#"));
                cutter.extend(.heading, start, end);
                try cutter.flush();
                continue;
            }
            if (isListItem(body)) {
                if (cutter.kind != .list) try cutter.flush();
                cutter.extend(.list, start, end);
                continue;
            }
            // An indented line under a list item continues it.
            if (cutter.kind == .list and cutter.open and body.len < line.len) {
                cutter.extend(.list, start, end);
                continue;
            }
            if (cutter.kind != .paragraph) try cutter.flush();
        }
        cutter.extend(.paragraph, start, end);
    }
    try cutter.flush();
    return cutter.out.items;
}

/// The block being gathered and the headings it sits under.
const Cutter = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    out: std.ArrayList(Block) = .empty,
    open: bool = false,
    kind: store.Kind = .paragraph,
    start: usize = 0,
    end: usize = 0,
    /// The current heading at each level (h1..h6), outermost first.
    levels: [6][]const u8 = @splat(""),
    heading: []const u8 = "",
    anchor: []const u8 = "",

    fn extend(self: *Cutter, kind: store.Kind, start: usize, end: usize) void {
        if (!self.open) {
            self.open = true;
            self.kind = kind;
            self.start = start;
        }
        self.end = end;
    }

    fn flush(self: *Cutter) !void {
        if (!self.open) return;
        self.open = false;
        var start = self.start;
        while (self.end - start > max_block_bytes) {
            // An over-long block is cut at the last line end within the cap,
            // else the last space, else the cap moved back to a character.
            const cut = text_cut.cutPoint(self.text[start..self.end], 1, max_block_bytes, .before);
            try self.emit(start, start + cut);
            start += cut;
            while (start < self.end and std.ascii.isWhitespace(self.text[start])) start += 1;
        }
        try self.emit(start, self.end);
    }

    fn emit(self: *Cutter, start: usize, end_raw: usize) !void {
        const end = start + std.mem.trimEnd(u8, self.text[start..end_raw], " \t\r\n").len;
        if (end == start) return;
        try self.out.append(self.arena, .{
            .kind = self.kind,
            .heading = self.heading,
            .anchor = self.anchor,
            .text = self.text[start..end],
            .start = start,
            .end = end,
        });
    }

    /// A heading of `level` (1..6) opens: deeper ones no longer apply.
    fn enterHeading(self: *Cutter, level: usize, title: []const u8) !void {
        self.levels[level - 1] = title;
        for (self.levels[level..]) |*deeper| deeper.* = "";
        var path: std.ArrayList(u8) = .empty;
        for (self.levels) |name| {
            if (name.len == 0) continue;
            if (path.items.len > 0) try path.appendSlice(self.arena, " > ");
            try path.appendSlice(self.arena, name);
        }
        self.heading = path.items;
        self.anchor = try slug(self.arena, title);
    }
};

/// 1..6 for an ATX heading ("## Title"), null for any other line.
fn headingLevel(line: []const u8) ?usize {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') level += 1;
    if (level == 0 or level > 6) return null;
    if (level == line.len) return null;
    return if (line[level] == ' ' or line[level] == '\t') level else null;
}

/// "- item", "* item", "+ item", "1. item", "1) item".
fn isListItem(line: []const u8) bool {
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and line[1] == ' ') return true;
    var digits: usize = 0;
    while (digits < line.len and std.ascii.isDigit(line[digits])) digits += 1;
    if (digits == 0 or digits > 9 or digits + 1 >= line.len) return false;
    return (line[digits] == '.' or line[digits] == ')') and line[digits + 1] == ' ';
}

/// A heading as a URL fragment, the way Markdown renderers write it:
/// lower case, spaces as hyphens, punctuation dropped.
fn slug(arena: std.mem.Allocator, title: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (title) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch >= 0x80 or ch == '_') {
            try out.append(arena, std.ascii.toLower(ch));
        } else if (ch == ' ' or ch == '-') {
            try out.append(arena, '-');
        }
    }
    return out.items;
}

// ---- tests ---------------------------------------------------------------

test "canonicalUrl: scheme and host lower case, fragment dropped, query kept" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("https://example.com/Path/Page?Q=Zig&b=1", try canonicalUrl(a, "HTTPS://Example.COM/Path/Page?Q=Zig&b=1#Section"));
    try std.testing.expectEqualStrings("https://example.com/", try canonicalUrl(a, "https://EXAMPLE.com"));
    try std.testing.expectEqualStrings("https://example.com/?q=A", try canonicalUrl(a, "https://example.com?q=A#x"));
    try std.testing.expectEqualStrings("http://example.com:8080/a", try canonicalUrl(a, "http://User:Pw@EXAMPLE.com:8080/a"));
    try std.testing.expectError(error.InvalidUrl, canonicalUrl(a, "https:///nohost"));
    try std.testing.expectError(error.InvalidUrl, canonicalUrl(a, "example.com/page"));
    try std.testing.expectError(error.InvalidUrl, canonicalUrl(a, "https://example.com/a b"));
}

test "markdown blocks: headings, lists and code with their heading path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const text =
        \\# Field Guide
        \\
        \\Intro line one
        \\continues here.
        \\
        \\## Where it grows
        \\- Florida
        \\  in the swamps
        \\- Cuba
        \\
        \\```zig
        \\const x = 1;
        \\
        \\# not a heading
        \\```
        \\After the code.
        \\# Second part
        \\Last words.
    ;
    const found = try blocks(arena_state.allocator(), text, .markdown);
    const want = [_]struct { store.Kind, []const u8, []const u8, []const u8 }{
        .{ .heading, "Field Guide", "field-guide", "# Field Guide" },
        .{ .paragraph, "Field Guide", "field-guide", "Intro line one\ncontinues here." },
        .{ .heading, "Field Guide > Where it grows", "where-it-grows", "## Where it grows" },
        .{ .list, "Field Guide > Where it grows", "where-it-grows", "- Florida\n  in the swamps\n- Cuba" },
        .{ .code, "Field Guide > Where it grows", "where-it-grows", "```zig\nconst x = 1;\n\n# not a heading\n```" },
        .{ .paragraph, "Field Guide > Where it grows", "where-it-grows", "After the code." },
        .{ .heading, "Second part", "second-part", "# Second part" },
        .{ .paragraph, "Second part", "second-part", "Last words." },
    };
    try std.testing.expectEqual(want.len, found.len);
    for (want, found) |w, got| {
        try std.testing.expectEqual(w[0], got.kind);
        try std.testing.expectEqualStrings(w[1], got.heading);
        try std.testing.expectEqualStrings(w[2], got.anchor);
        try std.testing.expectEqualStrings(w[3], got.text);
        try std.testing.expectEqualStrings(text[got.start..got.end], got.text);
    }
}

test "plain blocks: one paragraph per blank-line group; long ones are cut at a word" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const found = try blocks(a, "# kept as text\n\nFirst.\nStill first.\n\n\nSecond.", .plain);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("First.\nStill first.", found[1].text);
    for (found) |b| {
        try std.testing.expectEqual(store.Kind.paragraph, b.kind);
        try std.testing.expectEqualStrings("", b.anchor);
    }

    const long = try a.alloc(u8, 9_500);
    for (long, 0..) |*ch, i| ch.* = if (i % 10 == 9) ' ' else 'w';
    const parts = try blocks(a, long, .plain);
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    for (parts) |p| {
        try std.testing.expect(p.text.len <= max_block_bytes);
        try std.testing.expectEqualStrings(long[p.start..p.end], p.text);
        try std.testing.expect(p.text[0] == 'w' and p.text[p.text.len - 1] == 'w');
    }
}

test "capture: an HTML file through the store to a search hit and its citation" {
    const io = std.testing.io;
    var t = try store.TestDb.init();
    defer t.deinit();
    try t.tmp.dir.writeFile(io, .{ .sub_path = "orchid.html", .data = @embedFile("fixtures/research-orchid.html") });
    const dir = std.fs.path.dirname(t.path).?;
    const file = try std.fs.path.join(std.testing.allocator, &.{ dir, "orchid.html" });
    defer std.testing.allocator.free(file);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const cap = try capture(io, std.testing.allocator, arena, null, file, &diag);
    try std.testing.expectEqualStrings("The Ghost Orchid", cap.title);
    try std.testing.expect(std.mem.startsWith(u8, cap.canonical_url, "file:///"));
    try std.testing.expect(std.mem.endsWith(u8, cap.canonical_url, "/orchid.html"));
    try std.testing.expect(cap.blocks.len >= 4);
    // The page's script and navigation never become evidence.
    for (cap.blocks) |b| {
        try std.testing.expect(std.mem.indexOf(u8, b.text, "trackVisit") == null);
        try std.testing.expect(std.mem.indexOf(u8, b.text, "Site map") == null);
    }

    const db = try store.Store.open(t.path, null);
    defer db.close();
    const published = try db.publish(store.default_collection, cap);
    const scope = try db.everything(arena);
    const hits = try db.search(arena, scope, "sphinx moth", 5);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    const ev = (try db.readEvidence(arena, scope, hits[0].citation.evidence_id, 1)).?;
    try std.testing.expectEqualDeep(hits[0].citation, ev.citation);
    try std.testing.expectEqualStrings("The Ghost Orchid", ev.citation.source_title);
    try std.testing.expectEqualStrings(cap.final_url, ev.citation.final_url);
    try std.testing.expectEqual(published.revision_id, ev.citation.revision_id);
    try std.testing.expect(std.mem.indexOf(u8, ev.text, "giant sphinx moth") != null);
    try std.testing.expectEqual(@as(usize, 1), ev.before.len);

    // The same file again: the same source, no new revision.
    const again = try db.publish(store.default_collection, try capture(io, std.testing.allocator, arena, null, file, &diag));
    try std.testing.expect(!again.new_revision);
    try std.testing.expectEqual(published.source_id, again.source_id);
}

test "capture: links to this machine or a private network are refused before any request" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "http://127.0.0.1:8080/", "http://localhost/admin", "HTTP://192.168.1.1/", "http://[::1]/", "http://169.254.169.254/latest/meta-data/" }) |url| {
        var diag: Diag = .{};
        try std.testing.expectError(error.AiFailed, capture(io, std.testing.allocator, arena_state.allocator(), null, url, &diag));
        try std.testing.expect(std.mem.indexOf(u8, diag.message, "private network") != null);
    }
}
