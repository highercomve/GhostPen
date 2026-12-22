//! Markdown blocks and diagram lookup for the PDF renderer.
const std = @import("std");

pub const Image = struct {
    key: []const u8,
    jpeg: []const u8,
    width: u32 = 0,
    height: u32 = 0,
};

pub const Error = error{OutOfMemory};

// ---- the Markdown subset ----------------------------------------------------------------

pub const Block = struct {
    kind: Kind,
    /// List items: the marker as written ("•", "·", "5."); others empty.
    marker: []const u8 = "",
    /// Headings: 1-3 (deeper ones flatten); lists: the nesting depth (0-3).
    level: u8 = 0,
    text: []const u8,
    /// An image block: the embedded JPEG (decoded), its size in samples
    /// and the object number it went into.
    image: EmbeddedImage = .{},

    pub const Kind = enum { heading, para, list, quote, code, rule, image };
};

pub const EmbeddedImage = struct {
    jpeg: []const u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// Its XObject number (the images' objects start at 7, in the order
    /// they came in the options).
    object: usize = 0,
    /// The XObject name to draw with (/Im0, /Im1...).
    name: []const u8 = "Im0",
};

pub fn blocks(arena: std.mem.Allocator, markdown: []const u8, images: []const Image) Error![]Block {
    const lines = try std.mem.replaceOwned(u8, arena, markdown, "\r\n", "\n");
    var parser: Parser = .{ .arena = arena, .images = images };
    var split = std.mem.splitScalar(u8, lines, '\n');
    while (split.next()) |raw| try parser.line(raw);
    try parser.closeFence();
    try parser.flushRuns();
    return parser.out.items;
}

const Fence = struct {
    code: std.ArrayList(u8) = .empty,
    mermaid: bool,
};

const Parser = struct {
    arena: std.mem.Allocator,
    images: []const Image,
    out: std.ArrayList(Block) = .empty,
    para: std.ArrayList(u8) = .empty,
    quote: std.ArrayList(u8) = .empty,
    fence: ?Fence = null,

    fn appendRun(self: *Parser, run: *std.ArrayList(u8), kind: Block.Kind) Error!void {
        if (std.mem.trim(u8, run.items, " ").len > 0) {
            try self.out.append(self.arena, .{ .kind = kind, .text = try plain(self.arena, run.items) });
        }
        run.clearRetainingCapacity();
    }

    fn flushRuns(self: *Parser) Error!void {
        try self.appendRun(&self.para, .para);
        try self.appendRun(&self.quote, .quote);
    }

    fn closeFence(self: *Parser) Error!void {
        const fence = self.fence orelse return;
        self.fence = null;
        if (fence.code.items.len == 0) return;
        const crop = fence.code.items[0 .. fence.code.items.len - 1];
        if (fence.mermaid) {
            if (matched(self.arena, self.images, crop)) |img| {
                return self.out.append(self.arena, .{ .kind = .image, .image = img, .text = "" });
            }
        }
        try self.out.append(self.arena, .{ .kind = .code, .text = try self.arena.dupe(u8, crop) });
    }

    fn line(self: *Parser, raw: []const u8) Error!void {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            if (self.fence != null) return self.closeFence();
            try self.flushRuns();
            var info = std.mem.tokenizeAny(u8, trimmed[3..], " \t");
            self.fence = .{ .mermaid = std.ascii.eqlIgnoreCase(info.next() orelse "", "mermaid") };
            return;
        }
        if (self.fence) |*fence| {
            try fence.code.appendSlice(self.arena, raw);
            return fence.code.append(self.arena, '\n');
        }
        if (headingOf(raw)) |h| {
            try self.flushRuns();
            return self.out.append(self.arena, .{
                .kind = .heading,
                .level = @min(h.level, 3),
                .text = try plain(self.arena, h.text),
            });
        }
        if (isRule(raw)) {
            try self.flushRuns();
            return self.out.append(self.arena, .{ .kind = .rule, .text = "" });
        }
        if (std.mem.startsWith(u8, trimmed, ">")) {
            try self.appendRun(&self.para, .para);
            try self.quote.appendSlice(self.arena, std.mem.trimStart(u8, trimmed[1..], " "));
            return self.quote.append(self.arena, ' ');
        }
        if (listOf(raw)) |item| return self.appendListItem(item);
        if (trimmed.len == 0) return self.flushRuns();

        try self.appendRun(&self.quote, .quote);
        try self.para.appendSlice(self.arena, trimmed);
        try self.para.append(self.arena, ' ');
    }

    fn appendListItem(self: *Parser, item: ListItem) Error!void {
        try self.flushRuns();
        const depth = @divTrunc(item.indent, 2);
        const marker = if (item.marker.len != 0 and !std.ascii.isDigit(item.marker[0]))
            (if (depth == 0) "•" else "·")
        else
            item.marker;
        try self.out.append(self.arena, .{
            .kind = .list,
            .marker = marker,
            .level = @min(depth, 3),
            .text = try plain(self.arena, item.text),
        });
    }
};

/// The image whose key is the fence's source, with its JPEG decoded.
fn matched(arena: std.mem.Allocator, images: []const Image, crop: []const u8) ?EmbeddedImage {
    const key = std.mem.trim(u8, crop, " \t\r\n");
    for (images, 0..) |img, i| {
        if (!validImageDimensions(img)) continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, img.key, " \t\r\n"), key)) continue;
        var out = EmbeddedImage{ .width = img.width, .height = img.height, .object = 7 + i };
        out.jpeg = decode64(arena, img.jpeg) catch continue;
        out.name = std.fmt.allocPrint(arena, "Im{d}", .{i}) catch continue;
        return out;
    }
    return null;
}

pub fn validImageDimensions(img: Image) bool {
    return img.width > 0 and img.height > 0 and img.width <= 16384 and img.height <= 16384 and
        @as(u64, img.width) * img.height <= 32 * 1024 * 1024;
}

/// The base64 of `payload` decoded; a data-url prefix comes off first.
pub fn decode64(arena: std.mem.Allocator, payload: []const u8) Error![]u8 {
    const prefix = "data:image/jpeg;base64,";
    const b64 = if (std.mem.startsWith(u8, payload, prefix)) payload[prefix.len..] else payload;
    const Decoder = std.base64.standard.Decoder;
    const n = Decoder.calcSizeForSlice(b64) catch return error.OutOfMemory;
    const bytes = arena.alloc(u8, n) catch return error.OutOfMemory;
    Decoder.decode(bytes, b64) catch return error.OutOfMemory;
    return bytes;
}

const Heading = struct { level: usize, text: []const u8 };

fn headingOf(raw: []const u8) ?Heading {
    var i: usize = 0;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
    if (i >= raw.len or raw[i] != '#') return null;
    var level: usize = 0;
    while (i < raw.len and raw[i] == '#') : (i += 1) level += 1;
    if (level > 6 or i >= raw.len or (raw[i] != ' ' and raw[i] != '\t')) return null;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
    return .{ .level = level, .text = raw[i..] };
}

fn isRule(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len < 3) return false;
    for (t) |c| switch (c) {
        '-', '_', '*' => {},
        else => return false,
    };
    return true;
}

const ListItem = struct { marker: []const u8, indent: usize, text: []const u8 };

fn listOf(raw: []const u8) ?ListItem {
    var indent: usize = 0;
    while (indent < raw.len and (raw[indent] == ' ' or raw[indent] == '\t')) : (indent += 1) {}
    const rest = raw[indent..];
    if (rest.len < 2) return null;
    const marker_len: usize = switch (rest[0]) {
        '-', '*', '+' => 1,
        '0'...'9' => blk: {
            var k: usize = 0;
            while (k < rest.len and rest[k] >= '0' and rest[k] <= '9') : (k += 1) {}
            if (k >= rest.len or (rest[k] != '.' and rest[k] != ')')) return null;
            break :blk k + 1;
        },
        else => return null,
    };
    if (rest.len <= marker_len or rest[marker_len] != ' ') return null;
    return .{
        .marker = rest[0..marker_len],
        .indent = indent,
        .text = rest[marker_len + 1 ..],
    };
}

/// The line's text without its inline markers: `**bold**`, `*em*` and
/// `` `code` `` stay readable, and `[label](url)` reads "label (url)"
/// unless the label is the url. Marker pairs that never close keep
/// whatever was after them.
fn plain(arena: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const s = std.mem.trim(u8, raw, " \t");
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '`') {
            const close = std.mem.indexOfScalarPos(u8, s, i + 1, '`') orelse s.len;
            try out.appendSlice(arena, s[i + 1 .. close]);
            i = close + 1;
            continue;
        }
        if (c == '[') {
            if (std.mem.indexOfScalarPos(u8, s, i + 1, ']')) |br| {
                if (br + 1 < s.len and s[br + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, s, br + 2, ')')) |par| {
                        const label = s[i + 1 .. br];
                        const url = s[br + 2 .. par];
                        try out.appendSlice(arena, label);
                        if (!std.ascii.eqlIgnoreCase(label, url)) {
                            try out.appendSlice(arena, " (");
                            try out.appendSlice(arena, url);
                            try out.append(arena, ')');
                        }
                        i = par + 1;
                        continue;
                    }
                }
            }
        }
        if (c == '*' or c == '_') {
            const double = i + 1 < s.len and s[i + 1] == c;
            const open = i + (if (double) @as(usize, 2) else 1);
            const needle = if (double) s[i .. i + 2] else s[i .. i + 1];
            if (std.mem.indexOfPos(u8, s, open, needle)) |at| {
                try out.appendSlice(arena, s[open..at]);
                i = at + (if (double) @as(usize, 2) else 1);
                continue;
            }
        }
        try out.append(arena, c);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " ");
}
