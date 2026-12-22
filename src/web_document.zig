//! HTML extraction and the document representation.
const std = @import("std");
const tags = @import("web_tags.zig");
const attribute = tags.attribute;
const findClose = tags.findClose;
const inList = tags.inList;
const tagEnd = tags.tagEnd;
const tagNameEnd = tags.tagNameEnd;

/// The document text cap fed to the model (about 30k tokens).
const max_text_bytes = 120_000;
/// The title kept from `<title>` (an unclosed one would swallow the page).
const max_title_bytes = 300;

pub const Image = struct {
    url: []const u8,
    alt: []const u8,
    caption: []const u8,
    after: usize,
};

pub const Page = struct {
    images: []const Image = &.{},
    final_url: ?[]const u8 = null,
    title: []const u8,
    text: []const u8,

    /// The document as one prompt block: the title first, then the body.
    pub fn prompt(self: Page, arena: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "Document: {s}\n\n{s}", .{ self.title, self.text });
    }
};

pub fn capText(trimmed: []const u8) []const u8 {
    var text = trimmed;
    if (text.len > max_text_bytes) {
        const head = text[0..max_text_bytes];
        text = if (std.mem.lastIndexOfScalar(u8, head, '\n')) |cut| head[0..cut] else head;
        text = std.mem.trim(u8, text, "\n ");
    }
    return text;
}

// ---- the HTML-to-text extraction --------------------------------------------------------

/// The tags whose whole region is skipped (from `<tag` to the matching
/// `</tag`): active content, embeds and the page's chrome. (Not the head:
/// its walk is harmless and <title> is in it; not the header: articles put
/// their h1 there. Void elements — input, source, embed, img, meta — have
/// no close tag and must never be here.)
const skip_tags = [_][]const u8{ "script", "style", "svg", "template", "noscript", "iframe", "object", "form", "select", "option", "textarea", "button", "label", "video", "audio", "nav", "footer", "aside" };
/// The tags that end a paragraph (their closing tag emits a blank line).
const para_tags = [_][]const u8{ "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "ul", "ol", "table", "dd", "dt", "dl", "blockquote", "section", "article", "figure", "figcaption", "main", "pre", "details", "summary", "hr" };
/// Which tags emit which separators, on which side.
const Kind = enum { none, inline_sep, soft, para };
const Sides = struct { open: Kind = .none, close: Kind = .none };

fn sidesFor(name: []const u8) Sides {
    // void elements open on their own; the rest break when they close.
    if (std.ascii.eqlIgnoreCase(name, "figure") or std.ascii.eqlIgnoreCase(name, "figcaption")) return .{ .open = .para, .close = .para };
    if (std.ascii.eqlIgnoreCase(name, "br")) return .{ .open = .soft };
    if (std.mem.eql(u8, name, "tr")) return .{ .close = .soft };
    if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') return .{ .close = .para };
    for (para_tags) |t| {
        if (std.ascii.eqlIgnoreCase(t, name)) return .{ .close = .para };
    }
    return .{ .open = .inline_sep, .close = .inline_sep };
}

/// Text runs hold no '<', so these sentinels are free to direct whitespace;
/// the last two also mark where a link's text starts and ends.
const sep: u8 = 0;
const link_open: u8 = 1;
const link_close: u8 = 2;
const line_spaces = " \t\r\x0b\x0c" ++ [_]u8{ sep, link_open, link_close };

/// The least text of a page's marked main content for it to stand for the
/// page: an app's empty `<main>` must not hide what is around it.
const min_main_text = 300;

/// The document: the page's title (or a stand-in) and the body text.
pub fn extract(arena: std.mem.Allocator, html: []const u8) !Page {
    return extractAt(arena, html, null);
}

/// The page's title with the text of its main content when it marks one of
/// some length (at least a fifth of the page's text), else all its text.
pub fn extractAt(arena: std.mem.Allocator, html: []const u8, base: ?[]const u8) !Page {
    const whole = try extractRegion(arena, html, base);
    const region = tags.mainRegion(html) orelse return whole;
    const main = try extractRegion(arena, region, base);
    if (main.text.len < min_main_text or main.text.len < whole.text.len / 5) return whole;
    return .{ .title = whole.title, .text = main.text, .images = main.images, .final_url = base };
}

fn extractRegion(arena: std.mem.Allocator, html: []const u8, base: ?[]const u8) !Page {
    var parser: HtmlParser = .{
        .arena = arena,
        .base = base,
        .body = .init(arena),
        .title = .init(arena),
    };
    var offset: usize = 0;
    while (offset < html.len) offset = try parser.advance(html, offset);
    try parser.finishCaption();
    const text = try collapseBody(arena, parser.body.written(), parser.images.items);
    const title_raw = std.mem.trim(u8, parser.title.written(), " \t\r\n");
    const final_title: []const u8 = blk: {
        if (title_raw.len > 0) break :blk title_raw;
        if (text.len > 0) {
            if (firstHost(arena, text)) |h| break :blk h;
        }
        break :blk "The page";
    };
    return .{ .title = final_title, .text = text, .images = parser.images.items, .final_url = base };
}

const ImageTag = enum { figure, figcaption, picture, source, img, other };

fn imageTag(name: []const u8) ImageTag {
    inline for (.{ ImageTag.figure, ImageTag.figcaption, ImageTag.picture, ImageTag.source, ImageTag.img }) |tag| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(tag))) return tag;
    }
    return .other;
}

const HtmlParser = struct {
    arena: std.mem.Allocator,
    base: ?[]const u8,
    body: std.Io.Writer.Allocating,
    title: std.Io.Writer.Allocating,
    images: std.ArrayList(Image) = .empty,
    figure_start: ?usize = null,
    caption_start: ?usize = null,
    caption: []const u8 = "",
    picture: ?Candidate = null,
    in_picture: bool = false,
    in_title: bool = false,

    fn advance(self: *HtmlParser, html: []const u8, i: usize) !usize {
        const c = html[i];
        if (c != '<') {
            const end = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            try self.writeText(html[i..end]);
            return end;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            return if (std.mem.indexOfPos(u8, html, i + 4, "-->")) |e| e + 3 else html.len;
        }
        if (std.mem.startsWith(u8, html[i..], "<!")) {
            return if (std.mem.indexOfScalarPos(u8, html, i, '>')) |e| e + 1 else html.len;
        }
        // The tag's name.
        var j = i + 1;
        if (j < html.len and html[j] == '/') j += 1;
        const name_start = j;
        j = tagNameEnd(html, j);
        const name = html[name_start..j];
        if (name.len == 0) {
            // A stray '<' in text.
            (if (self.in_title) &self.title.writer else &self.body.writer).writeByte('<') catch return error.OutOfMemory;
            return i + 1;
        }
        const closing = i + 1 < html.len and html[i + 1] == '/';
        // Skipped regions: to the matching close (the literal; script bodies
        // contain '>' freely, so searching for it would not do).
        if (!closing and inList(&skip_tags, name)) {
            var close_buf: [32]u8 = undefined;
            const close = std.fmt.bufPrint(&close_buf, "</{s}", .{name}) catch return html.len;
            return findClose(html, j, close) orelse html.len;
        }
        return self.readTag(html, name, closing);
    }

    /// A tag that isn't skipped whole; `name` is the part of `html` with its name.
    fn readTag(self: *HtmlParser, html: []const u8, name: []const u8, closing: bool) !usize {
        const j = @intFromPtr(name.ptr) - @intFromPtr(html.ptr) + name.len;
        const tag_end = tagEnd(html, j) orelse return html.len;
        if (!closing) if (try self.afterChrome(html, name, .{ .start = j, .end = tag_end })) |end| return end;
        try self.markLink(name, closing);
        try self.readImageTag(imageTag(name), closing, html[j..tag_end]);
        if (std.ascii.eqlIgnoreCase(name, "title")) {
            self.in_title = !closing;
        } else {
            try self.writeTagSpacing(name, closing);
        }
        return tag_end + 1;
    }

    /// Past the element this tag opens, when it is chrome that closes.
    fn afterChrome(self: *HtmlParser, html: []const u8, name: []const u8, attrs: struct { start: usize, end: usize }) !?usize {
        if (!tags.isChrome(name, html[attrs.start..attrs.end])) return null;
        const end = tags.elementEnd(html, name, attrs.end + 1) orelse return null;
        try self.writeTagSpacing(name, true);
        return end;
    }

    fn markLink(self: *HtmlParser, name: []const u8, closing: bool) !void {
        if (!std.ascii.eqlIgnoreCase(name, "a")) return;
        self.body.writer.writeByte(if (closing) link_close else link_open) catch return error.OutOfMemory;
    }

    fn writeText(self: *HtmlParser, run: []const u8) !void {
        // A text run: entities decoded on the way into its buffer.
        if (self.in_title) {
            // An unclosed <title> runs to the end: keep its start only.
            const room = max_title_bytes -| self.title.written().len;
            if (room > 0) _ = try decode(run[0..@min(run.len, room)], &self.title.writer);
        } else if (!isBlank(run)) {
            _ = try decode(run, &self.body.writer);
        }
    }

    fn writeTagSpacing(self: *HtmlParser, name: []const u8, closing: bool) !void {
        const sides = sidesFor(name);
        const kind: Kind = if (closing) sides.close else sides.open;
        switch (kind) {
            .none => {},
            .inline_sep => self.body.writer.writeByte(sep) catch return error.OutOfMemory,
            .soft, .para => {
                self.body.writer.writeByte('\n') catch return error.OutOfMemory;
                if (kind == .para) self.body.writer.writeByte('\n') catch return error.OutOfMemory;
            },
        }
    }

    fn finishCaption(self: *HtmlParser) !void {
        if (self.figure_start) |first| if (self.caption_start) |start| {
            const pending = try collapseCaption(self.arena, self.body.written()[start..]);
            for (self.images.items[first..]) |*img| img.caption = pending;
        };
    }

    fn readImageTag(self: *HtmlParser, kind: ImageTag, closing: bool, attrs: []const u8) !void {
        if (kind == .figure or (kind == .figcaption and self.figure_start != null)) {
            try self.readCaptionTag(kind, closing);
        } else if (kind == .picture) {
            self.picture = null;
            self.in_picture = !closing;
        } else if (!closing and kind == .source and self.in_picture) {
            if (largest(attribute(attrs, "srcset") orelse "", attribute(attrs, "src") orelse "")) |candidate| {
                if (self.picture == null or candidate.size > self.picture.?.size) self.picture = candidate;
            }
        } else if (!closing and kind == .img) {
            try self.addImage(attrs);
        } else if (self.in_picture and kind != .source) {
            self.picture = null;
            self.in_picture = false;
        }
    }

    fn readCaptionTag(self: *HtmlParser, kind: ImageTag, closing: bool) !void {
        if (kind == .figure) {
            try self.finishCaption();
            self.figure_start = if (closing) null else self.images.items.len;
            self.caption = "";
            self.caption_start = null;
        } else if (kind == .figcaption and self.figure_start != null) {
            if (!closing) {
                self.caption_start = self.body.written().len;
            } else if (self.caption_start) |start| {
                self.caption = try collapseCaption(self.arena, self.body.written()[start..]);
                for (self.images.items[self.figure_start.?..]) |*img| img.caption = self.caption;
                self.caption_start = null;
            }
        }
    }

    fn addImage(self: *HtmlParser, attrs: []const u8) !void {
        const src = largest(attribute(attrs, "srcset") orelse "", attribute(attrs, "src") orelse "");
        const candidate = if (self.picture != null and (src == null or self.picture.?.size >= src.?.size)) self.picture else src;
        self.picture = null;
        self.in_picture = false;
        if (candidate) |chosen| {
            if (try discoverImage(self.arena, self.base, attrs, chosen.url, .{ .in_figure = self.figure_start != null, .caption = self.caption, .offset = self.body.written().len })) |image|
                try self.images.append(self.arena, image);
        }
    }
};

/// A line of the collapsed text and how much of it is link text.
const Line = struct {
    text: []const u8,
    /// Newlines before it: 2 starts a paragraph.
    gap: usize,
    linked: usize,

    /// A sentence or more of the page's own words.
    fn isProse(self: Line) bool {
        return self.text.len - @min(self.linked, self.text.len) >= 80;
    }

    fn isLinks(self: Line) bool {
        return self.linked * 10 >= self.text.len * 9;
    }
};

/// Drop the link-only lines before the first prose and after the last:
/// language lists, breadcrumbs, categories. A page without prose, or one
/// that is mostly such links, is an index and keeps them all.
fn withoutEdgeLinks(arena: std.mem.Allocator, lines: []const Line) ![]const bool {
    const keep = try arena.alloc(bool, lines.len);
    @memset(keep, true);
    const first = for (lines, 0..) |line, i| {
        if (line.isProse()) break i;
    } else return keep;
    var last = lines.len - 1;
    while (!lines[last].isProse()) last -= 1;
    var total: usize = 0;
    var dropped: usize = 0;
    for (lines, keep, 0..) |line, *kept, i| {
        total += line.text.len;
        if ((i < first or i > last) and line.isLinks()) {
            kept.* = false;
            dropped += line.text.len;
        }
    }
    if (dropped * 2 > total) @memset(keep, true);
    return keep;
}

fn collapseBody(arena: std.mem.Allocator, raw: []const u8, images: []Image) ![]const u8 {
    // Collapse: words one space apart, paragraphs each their line, extra
    // gaps capped at one blank line.
    var lines: std.ArrayList(Line) = .empty;
    // The line each image follows: its number, 0 before the first line.
    const image_lines = try arena.alloc(usize, images.len);
    var blanks: usize = 0;
    var raw_lines = std.mem.splitScalar(u8, raw, '\n');
    var image_index: usize = 0;
    var raw_position: usize = 0;
    var in_link = false;
    while (raw_lines.next()) |line_raw| {
        const line_start = raw_position;
        const line_end = line_start + line_raw.len;
        raw_position = line_end + 1;
        while (image_index < images.len and images[image_index].after <= line_end) : (image_index += 1) {
            const prefix = line_raw[0 .. images[image_index].after - line_start];
            if (std.mem.trim(u8, prefix, line_spaces).len > 0) break;
            image_lines[image_index] = lines.items.len;
        }
        var line: std.ArrayList(u8) = .empty;
        var linked: usize = 0;
        var from: usize = 0;
        while (std.mem.indexOfNonePos(u8, line_raw, from, line_spaces)) |start| {
            for (line_raw[from..start]) |c| in_link = if (c == link_open) true else if (c == link_close) false else in_link;
            const end = std.mem.indexOfAnyPos(u8, line_raw, start, line_spaces) orelse line_raw.len;
            const before = line.items.len;
            if (before > 0) try line.append(arena, ' ');
            try line.appendSlice(arena, line_raw[start..end]);
            if (in_link) linked += line.items.len - before;
            from = end;
        }
        for (line_raw[from..]) |c| in_link = if (c == link_open) true else if (c == link_close) false else in_link;
        if (line.items.len == 0) {
            blanks += 1;
            continue;
        }
        try lines.append(arena, .{ .text = line.items, .gap = @min(blanks + 1, 2), .linked = linked });
        blanks = 0;
        while (image_index < images.len and images[image_index].after <= line_end) : (image_index += 1)
            image_lines[image_index] = lines.items.len;
    }
    return joinLines(arena, lines.items, images, image_lines[0..image_index]);
}

/// The kept lines as one text, each image's place moved to its line's end.
fn joinLines(arena: std.mem.Allocator, lines: []const Line, images: []Image, image_lines: []const usize) ![]const u8 {
    const keep = try withoutEdgeLinks(arena, lines);
    const ends = try arena.alloc(usize, lines.len + 1);
    ends[0] = 0;
    var final: std.ArrayList(u8) = .empty;
    var gap: usize = 0;
    for (lines, keep, ends[1..]) |line, kept, *end| {
        gap = @max(gap, line.gap);
        if (kept) {
            if (final.items.len > 0) try final.appendNTimes(arena, '\n', gap);
            try final.appendSlice(arena, line.text);
            gap = 0;
        }
        end.* = final.items.len;
    }
    for (images[0..image_lines.len], image_lines) |*image, line| image.after = ends[line];
    return capText(std.mem.trim(u8, final.items, "\n "));
}

const Candidate = struct { url: []const u8, size: f64 };

fn largest(set: []const u8, fallback: []const u8) ?Candidate {
    var best: ?Candidate = null;
    var rest = std.mem.trimStart(u8, set, " \t\r\n,");
    while (rest.len > 0) {
        const separators = if (std.ascii.startsWithIgnoreCase(rest, "data:")) " \t\r\n" else " \t\r\n,";
        const end = std.mem.indexOfAny(u8, rest, separators) orelse rest.len;
        const url = rest[0..end];
        rest = rest[end..];
        const trimmed_url = std.mem.trimEnd(u8, url, ",");
        if (trimmed_url.len != url.len) {
            if (best == null or best.?.size < 1024) best = .{ .url = trimmed_url, .size = 1024 };
            rest = std.mem.trimStart(u8, rest, " \t\r\n,");
            continue;
        }
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        const descriptor = std.mem.trim(u8, rest[0..comma], " \t\r\n");
        // Compare widths and densities using a nominal 1024px slot, since
        // capture has no browser viewport or layout to resolve sizes against.
        const size = if (descriptor.len == 0) @as(f64, 1024) else candidateSize(descriptor);
        if (size > 0 and (best == null or size > best.?.size)) best = .{ .url = url, .size = size };
        rest = std.mem.trimStart(u8, rest[comma..], " \t\r\n,");
    }
    return best orelse if (fallback.len > 0) Candidate{ .url = fallback, .size = 0 } else null;
}

fn candidateSize(descriptor: []const u8) f64 {
    if (descriptor.len < 2) return 0;
    const number = descriptor[0 .. descriptor.len - 1];
    const size: f64 = switch (descriptor[descriptor.len - 1]) {
        'w' => @floatFromInt(std.fmt.parseInt(u32, number, 10) catch return 0),
        'x' => (std.fmt.parseFloat(f64, number) catch return 0) * 1024,
        else => return 0,
    };
    return if (std.math.isFinite(size)) size else 0;
}

pub const max_image_bytes = 8 * 1024 * 1024;

pub fn imageData(url: []const u8) ?struct { mime: []const u8, payload: []const u8, size: usize } {
    if (!std.ascii.startsWithIgnoreCase(url, "data:")) return null;
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    if (comma < 5) return null;
    const header = url[5..comma];
    if (!std.ascii.endsWithIgnoreCase(header, ";base64")) return null;
    const mime = header[0 .. header.len - ";base64".len];
    if (!inList(&.{ "image/png", "image/jpeg", "image/gif", "image/webp" }, mime)) return null;
    const payload = url[comma + 1 ..];
    const size = std.base64.standard.Decoder.calcSizeForSlice(payload) catch return null;
    if (size == 0 or size > max_image_bytes) return null;
    return .{ .mime = mime, .payload = payload, .size = size };
}

pub fn collapseAlt(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var space = false;
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const end = @min(i + len, raw.len);
        const part = raw[i..end];
        i = end;
        const cp = std.unicode.utf8Decode(part) catch {
            space = result.items.len != 0;
            continue;
        };
        switch (cp) {
            0...0x20, 0x7f...0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {
                space = result.items.len != 0;
                continue;
            },
            else => {},
        }
        if (space) try result.append(arena, ' ');
        try result.appendSlice(arena, part);
        space = false;
    }
    return result.items;
}

fn collapseCaption(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    return collapseAlt(arena, raw);
}

fn decodedAttribute(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    _ = try decode(raw, &out.writer);
    return std.mem.trim(u8, out.written(), " \t\r\n");
}

const ImagePlacement = struct {
    in_figure: bool,
    caption: []const u8,
    offset: usize,
};

fn discoverImage(arena: std.mem.Allocator, base: ?[]const u8, attrs: []const u8, raw: []const u8, place: ImagePlacement) !?Image {
    const in_figure = place.in_figure;
    const caption = place.caption;
    const offset = place.offset;
    const alt = try collapseAlt(arena, try decodedAttribute(arena, attribute(attrs, "alt") orelse ""));
    if (alt.len == 0 and !in_figure) return null;
    for ([_][]const u8{ "width", "height" }) |name| {
        const value = std.mem.trim(u8, attribute(attrs, name) orelse "", " \t");
        const number = if (std.ascii.endsWithIgnoreCase(value, "px")) value[0 .. value.len - 2] else value;
        if (std.fmt.parseFloat(f64, number)) |px| {
            if (px < 64) return null;
        } else |_| {}
    }
    const url = try decodedAttribute(arena, raw);
    if (url.len == 0) return null;
    const labels = [_][]const u8{ url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len], alt, attribute(attrs, "class") orelse "", attribute(attrs, "id") orelse "", attribute(attrs, "role") orelse "" };
    for (labels) |label| {
        var words = std.mem.tokenizeAny(u8, label, " /._-:()\t");
        while (words.next()) |word| {
            if (inList(&.{ "icon", "favicon", "logo", "avatar", "pixel", "spacer", "tracking", "presentation" }, word))
                return null;
        }
    }
    const resolved = if (std.ascii.startsWithIgnoreCase(url, "data:")) blk: {
        if (imageData(url) == null) return null;
        break :blk url;
    } else try resolveImage(arena, base, url) orelse return null;
    return .{ .url = resolved, .alt = alt, .caption = caption, .after = offset };
}

fn resolveImage(arena: std.mem.Allocator, base: ?[]const u8, url: []const u8) !?[]const u8 {
    var uri = std.Uri.parse(url) catch blk: {
        const origin = std.Uri.parse(base orelse return null) catch return null;
        if (url.len > 8192) return null;
        var storage: [16 * 1024]u8 = undefined;
        @memcpy(storage[0..url.len], url);
        var aux: []u8 = &storage;
        const resolved = origin.resolveInPlace(url.len, &aux) catch return null;
        break :blk std.Uri.parse(try std.fmt.allocPrint(arena, "{f}", .{resolved})) catch return null;
    };
    if (uri.user != null or uri.password != null) return null;
    if (!inList(&.{ "http", "https", "file" }, uri.scheme)) return null;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "file") and (base == null or !std.mem.startsWith(u8, base.?, "file:"))) return null;
    uri.fragment = null;
    return try std.fmt.allocPrint(arena, "{f}", .{uri});
}

fn isBlank(run: []const u8) bool {
    for (run) |c| switch (c) {
        ' ', '\t', '\r', '\n', 0xa0 => {},
        else => return false,
    };
    return true;
}

/// The first http(s)://... host in the text: a title fallback that still
/// points somewhere.
fn firstHost(arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, "://") orelse return null;
    const start = if (at < 8) 0 else std.mem.lastIndexOfAny(u8, text[0..at], " \n\t") orelse 0;
    var end: usize = @min(at + 4, text.len);
    while (end < text.len and text[end] != ' ' and text[end] != '\n' and text[end] != '\t') : (end += 1) {}
    const full = text[start..end];
    const host = if (std.mem.indexOf(u8, full, "//")) |s| full[@min(s + 2, full.len)..] else full;
    const cut = std.mem.indexOfScalar(u8, host, '/') orelse host.len;
    return arena.dupe(u8, host[0..cut]) catch null;
}

/// A text run with its entities decoded straight into `w`; returns how
/// many entities were decoded (0: nothing to do).
fn decode(run: []const u8, w: *std.Io.Writer) !usize {
    var wrote: usize = 0;
    var i: usize = 0;
    while (i < run.len) {
        const amp = std.mem.indexOfScalarPos(u8, run, i, '&') orelse {
            w.writeAll(run[i..]) catch return error.OutOfMemory;
            break;
        };
        w.writeAll(run[i..amp]) catch return error.OutOfMemory;
        i = amp + 1;
        const semi = std.mem.indexOfScalarPos(u8, run, i, ';') orelse {
            w.writeByte('&') catch return error.OutOfMemory;
            continue;
        };
        if (semi == i or semi > i + 12) {
            // Not entity-shaped: the '&' is literal text.
            w.writeByte('&') catch return error.OutOfMemory;
            continue;
        }
        const name = run[i..semi];
        var scratch: [4]u8 = undefined;
        if (decodedEntity(name, &scratch)) |value| {
            w.writeAll(value) catch return error.OutOfMemory;
            wrote += 1;
            i = semi + 1;
        } else {
            // Unknown or invalid: keep the ampersand and read on normally.
            w.writeByte('&') catch return error.OutOfMemory;
        }
    }
    return wrote;
}

fn decodedEntity(name: []const u8, scratch: *[4]u8) ?[]const u8 {
    if (name.len <= 1 or name[0] != '#') return entityValue(name);
    const hex = name.len > 2 and (name[1] == 'x' or name[1] == 'X');
    const codepoint = if (hex)
        std.fmt.parseInt(u21, name[2..], 16) catch return null
    else
        std.fmt.parseInt(u21, name[1..], 10) catch return null;
    if (codepoint == 0) return null;
    const len = std.unicode.utf8Encode(codepoint, scratch) catch return null;
    return scratch[0..len];
}

const entity_pairs = [_]struct { n: []const u8, v: []const u8 }{
    .{ .n = "amp", .v = "&" },
    .{ .n = "lt", .v = "<" },
    .{ .n = "gt", .v = ">" },
    .{ .n = "quot", .v = "\"" },
    .{ .n = "apos", .v = "'" },
    .{ .n = "nbsp", .v = " " },
    .{ .n = "ndash", .v = "\u{2013}" },
    .{ .n = "mdash", .v = "\u{2014}" },
    .{ .n = "hellip", .v = "\u{2026}" },
    .{ .n = "rsquo", .v = "\u{2019}" },
    .{ .n = "lsquo", .v = "\u{2018}" },
    .{ .n = "ldquo", .v = "\u{201c}" },
    .{ .n = "rdquo", .v = "\u{201d}" },
    .{ .n = "copy", .v = "\u{00a9}" },
    .{ .n = "reg", .v = "\u{00ae}" },
    .{ .n = "trade", .v = "\u{2122}" },
    .{ .n = "times", .v = "\u{00d7}" },
    .{ .n = "middot", .v = "\u{00b7}" },
    .{ .n = "laquo", .v = "\u{00ab}" },
    .{ .n = "raquo", .v = "\u{00bb}" },
    .{ .n = "deg", .v = "\u{00b0}" },
    .{ .n = "eacute", .v = "\u{00e9}" },
    .{ .n = "egrave", .v = "\u{00e8}" },
    .{ .n = "aacute", .v = "\u{00e1}" },
    .{ .n = "uacute", .v = "\u{00fa}" },
};

fn entityValue(name: []const u8) ?[]const u8 {
    for (entity_pairs) |p| {
        if (std.mem.eql(u8, p.n, name)) return p.v;
    }
    return null;
}

test "article extraction: title, chrome, entities and paragraphs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const html =
        \\<!DOCTYPE html>
        \\<html lang="en"><head><meta charset="utf-8">
        \\<title>I went hands-on with Google Books &mdash; a review</title>
        \\<script>let o = { a: 1 };</script>
        \\<style>.x { color: red }</style></head><body>
        \\<nav>Menu Home About Apps Games Downloads</nav>
        \\<h1>I went hands-on with Google&mdash;books&hellip;</h1>
        \\<p>First paragraph &quot;quoted&quot; with an <a href="/x">important link</a> inside.</p>
        \\<div>Second block<br />with a break</div>
        \\<!-- the comment's text never shows -->
        \\<p>Third</p>
        \\<p>&amp;&lt;&gt;&#39;&#x201C;unicode&#x201D;</p>
        \\<footer>Privacy &middot; Terms &middot; (c) site</footer>
    ;
    const page = try extract(arena, html);
    try std.testing.expectEqualStrings("I went hands-on with Google Books \u{2014} a review", page.title);
    try std.testing.expectEqualStrings(
        "I went hands-on with Google\u{2014}books\u{2026}\n\nFirst paragraph \"quoted\" with an important link inside.\n\nSecond block\nwith a break\n\nThird\n\n&<>'\u{201c}unicode\u{201d}",
        page.text,
    );
}

test "a title-less page falls back to the first link's host" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try extract(arena, "<div>No title here</div><p>first https://example.com/docs/article one</p>");
    try std.testing.expectEqualStrings("example.com", page.title);
    try std.testing.expectEqualStrings("No title here\n\nfirst https://example.com/docs/article one", page.text);
}

test "an unclosed title is capped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const html = "<title>" ++ "word " ** 1000;
    const page = try extract(arena, html);
    try std.testing.expect(page.title.len <= max_title_bytes + 8);
}

test "entities decode, unknown ones stay" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try std.testing.expectEqual(@as(usize, 0), try decode("plain words", &w));
    try std.testing.expectEqualStrings("plain words", buf[0..w.end]);
    w.end = 0;
    try std.testing.expectEqual(@as(usize, 2), try decode("a&amp;b&gt;c", &w));
    try std.testing.expectEqualStrings("a&b>c", buf[0..w.end]);
    w.end = 0;
    _ = try decode("&weirdname; &notreally &#xzz &#38;", &w);
    try std.testing.expectEqualStrings("&weirdname; &notreally &#xzz &", buf[0..w.end]);
}

test "figure discovery keeps publisher metadata, placement and the largest picture candidate" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const page = try extractAt(scratch.allocator(), @embedFile("fixtures/research-figures.html"), "https://example.org/articles/field.html");
    try std.testing.expectEqual(@as(usize, 2), page.images.len);
    const first = page.images[0];
    try std.testing.expectEqualStrings("https://example.org/articles/maps/channel-large.webp", first.url);
    try std.testing.expectEqualStrings("Survey map of the river & wetlands", first.alt);
    try std.testing.expectEqualStrings("Survey boundaries and monitoring stations.", first.caption);
    try std.testing.expect(std.mem.endsWith(u8, page.text[0..first.after], "mapped the restored channel in March."));
    try std.testing.expectEqualStrings("https://example.org/photographs/gravel.jpg", page.images[1].url);
}

test "image discovery collapses alt, ignores decorative images and ends malformed picture state" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const page = try extractAt(scratch.allocator(),
        \\<img src="unlabelled.png">
        \\<picture><source srcset="high.png 3x, wide.png 960w">
        \\<img src="fallback.png" alt="High&#10;  density&#127;photo">
        \\<img src="next.png" alt="Next page image">
        \\<figure><figcaption>Map <img src="map.png"> of the delta</figcaption></figure>
        \\<img src="data:image/svg+xml;base64,PHN2Zy8+" alt="SVG">
    , "https://example.org/a");
    try std.testing.expectEqual(@as(usize, 3), page.images.len);
    try std.testing.expectEqualStrings("https://example.org/high.png", page.images[0].url);
    try std.testing.expectEqualStrings("High density photo", page.images[0].alt);
    try std.testing.expectEqualStrings("https://example.org/next.png", page.images[1].url);
    try std.testing.expectEqualStrings("Map of the delta", page.images[2].caption);
}

test "a page's main content is read without the menus around and inside it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prose = "The ghost orchid is a rare perennial epiphyte from the orchid family, native to Florida and Cuba, and it has no leaves at all. ";
    const page = try extractAt(arena, "<title>Orchid</title><div><a href=/>Log in</a></div><main><ul><li><a href=es>Español</a></li><li><a href=fr>Français</a></li></ul>" ++
        "<h1>Ghost orchid</h1><p>" ++ prose ** 3 ++ "</p><h2>See also<span class=mw-editsection>[edit]</span></h2><p><a href=a>Cypripedium</a></p><p>" ++ prose ++
        "</p><div class=catlinks>Categories: Orchids</div><p><a href=c>Orchids of Cuba</a></p></main><div>Terms</div>", null);
    try std.testing.expectEqualStrings("Orchid", page.title);
    try std.testing.expect(std.mem.startsWith(u8, page.text, "Ghost orchid\n\nThe ghost orchid is"));
    try std.testing.expect(std.mem.endsWith(u8, page.text, "no leaves at all."));
    // Links between the paragraphs belong to the article.
    try std.testing.expect(std.mem.indexOf(u8, page.text, "\n\nSee also\n\nCypripedium\n\n") != null);
}

test "an index page keeps its links, and an empty main doesn't hide the page" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const index = try extractAt(arena, "<p><a href=1>First story</a></p><p><a href=2>Second story</a></p>", null);
    try std.testing.expectEqualStrings("First story\n\nSecond story", index.text);
    const app = try extractAt(arena, "<main></main><p>The text is outside.</p>", null);
    try std.testing.expectEqualStrings("The text is outside.", app.text);
}
