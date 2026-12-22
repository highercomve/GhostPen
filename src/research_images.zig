//! Optional vision evidence for captured HTML pages.
const std = @import("std");
const page_capture = @import("research_capture.zig");
const store = @import("research_store.zig");
const web_page = @import("web_page.zig");
const vision = @import("research_vision.zig");
const png = @import("image.zig");
const video = @import("research_video.zig");

const max_images = 5;
const page_budget_ms = 180_000;
const fetch_timeout_ms = 10_000;
const preview_side = 512;
const preview_bytes = 2 * 1024 * 1024;

pub const Report = struct {
    described_images: usize = 0,
    kept_missing_images: bool = true,
    skipped_images: []const Skip = &.{},
};

pub const Skip = struct {
    figure: usize,
    reason: []const u8,
};

pub const Progress = struct {
    job_id: []const u8 = "",
    emit: ?*const fn ([]const u8, usize, usize) void = null,
};

/// Where image work runs: what it reaches the world through, and the
/// folder its offline previews are kept in (`cacheDir`).
pub const Env = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cache_dir: []const u8,
};

/// One picture: the document it is in and its address there.
pub const Ref = struct { source: []const u8, url: []const u8 };

const Describer = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, std.mem.Allocator, store.Block, *vision.Diag) anyerror![]const u8,
};

pub fn enrich(ctx: Env, arena: std.mem.Allocator, model: ?vision.Profile, page: *store.Capture, progress: Progress) !Report {
    const io = ctx.io;
    const gpa = ctx.gpa;
    if (page.original_blocks == null) return .{};
    const unavailable: ?[]const u8 = if (model == null)
        "No vision profile is available"
    else
        null;
    var figure: usize = 0;
    for (page.original_blocks.?) |block| {
        if (block.kind != .image) continue;
        figure += 1;
        if (figure > max_images) break;
        if (block.provenance == .generated or page_capture.isWebLink(block.media)) continue;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var diag: vision.Diag = .{};
        const ref: Ref = .{ .source = page.canonical_url, .url = block.media };
        const image = loadSource(ctx, a, ref, 0, &diag) catch continue;
        cacheImage(ctx, a, ref, image) catch {};
    }
    var service: Service = .{
        .ctx = ctx,
        .model = model,
        .source = page.canonical_url,
        .started = .now(io, .awake),
    };
    return apply(arena, page, .{ .ctx = &service, .run = Service.run }, unavailable, progress);
}

fn apply(arena: std.mem.Allocator, page: *store.Capture, describer: Describer, unavailable: ?[]const u8, progress: Progress) !Report {
    const originals = page.original_blocks orelse return .{};
    var total: usize = 0;
    for (originals) |block| if (block.kind == .image) {
        total += 1;
    };
    var output: std.ArrayList(store.Block) = .empty;
    var skipped: std.ArrayList(Skip) = .empty;
    var described: usize = 0;
    var figure: usize = 0;
    var service_failure = unavailable;
    for (originals) |block| {
        if (block.kind != .image) {
            try output.append(arena, block);
            continue;
        }
        figure += 1;
        if (figure > max_images or block.provenance == .generated) {
            try output.append(arena, block);
            continue;
        }
        var diag: vision.Diag = .{};
        const description = if (service_failure) |reason| result: {
            diag.message = reason;
            break :result error.VisionUnavailable;
        } else result: {
            if (progress.emit) |emit| emit(progress.job_id, figure, @min(total, max_images));
            break :result describer.run(describer.ctx, arena, block, &diag);
        };
        if (description) |value| {
            var evidence = block;
            evidence.text = value;
            evidence.provenance = .generated;
            try output.append(arena, evidence);
            described += 1;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const reason = if (diag.message.len > 0) diag.message else @errorName(err);
            if (err == error.VisionUnavailable) service_failure = reason;
            try skipped.append(arena, .{ .figure = figure, .reason = reason });
            try output.append(arena, block);
        }
    }
    if (total > max_images) {
        try skipped.append(arena, .{
            .figure = max_images + 1,
            .reason = try std.fmt.allocPrint(arena, "{d} additional image(s) exceeded the five-image limit", .{total - max_images}),
        });
    }
    const report: Report = .{ .described_images = described, .skipped_images = skipped.items };
    page.blocks = output.items;
    page.meta = try std.json.Stringify.valueAlloc(arena, report, .{});
    return report;
}

const Service = struct {
    ctx: Env,
    model: ?vision.Profile,
    source: []const u8,
    started: std.Io.Clock.Timestamp,

    fn remaining(self: Service) u32 {
        const elapsed = self.started.durationTo(.now(self.ctx.io, .awake)).raw.toMilliseconds();
        return @intCast(@max(0, page_budget_ms - elapsed));
    }

    fn run(ctx: *anyopaque, arena: std.mem.Allocator, block: store.Block, diag: *vision.Diag) ![]const u8 {
        const self: *Service = @ptrCast(@alignCast(ctx));
        if (self.remaining() == 0) {
            diag.message = "The page's image processing budget expired";
            return error.VisionUnavailable;
        }
        var scratch: std.heap.ArenaAllocator = .init(self.ctx.gpa);
        defer scratch.deinit();
        const ref: Ref = .{ .source = self.source, .url = block.media };
        const image = loadSource(self.ctx, scratch.allocator(), ref, @min(self.remaining(), fetch_timeout_ms), diag) catch |err| {
            diag.message = try arena.dupe(u8, diag.message);
            return err;
        };
        cacheImage(self.ctx, scratch.allocator(), ref, image) catch {};
        const timeout = @min(self.remaining(), vision.timeout_ms);
        if (timeout == 0) {
            diag.message = "The page's image processing budget expired";
            return error.VisionUnavailable;
        }
        const client: vision.Client = .{ .io = self.ctx.io, .gpa = self.ctx.gpa, .profile = self.model.?, .timeout_ms = timeout };
        const description = vision.describe(client, scratch.allocator(), .{ .bytes = image.bytes, .mime = image.mime, .hint = block.text }, diag) catch |err| {
            diag.message = try arena.dupe(u8, diag.message);
            return err;
        };
        return arena.dupe(u8, description);
    }
};

const ImageBytes = struct { bytes: []const u8, mime: []const u8 };

fn load(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, url: []const u8, timeout: u32, diag: *vision.Diag) !ImageBytes {
    if (!page_capture.isWebLink(url) and !std.ascii.startsWithIgnoreCase(url, "data:")) return error.InvalidImageUrl;
    if (std.ascii.startsWithIgnoreCase(url, "data:")) {
        const data = web_page.imageData(url) orelse return error.InvalidImageData;
        const bytes = try arena.alloc(u8, data.size);
        try std.base64.standard.Decoder.decode(bytes, data.payload);
        return validate(bytes, data.mime, diag);
    }
    var sink: std.Io.Writer.Allocating = .init(arena);
    var fetch_diag: web_page.Diag = .{};
    const response = web_page.fetchImage(io, gpa, arena, .{ .url = url, .sink = &sink.writer, .limit = vision.max_image_bytes + 1, .timeout_ms = timeout }, &fetch_diag) catch |err| {
        diag.message = fetch_diag.message;
        return err;
    };
    if (response.status != .ok) {
        diag.message = "The image server did not return an image";
        return error.ImageFetchFailed;
    }
    return validate(sink.written(), response.mime, diag);
}

fn loadSource(ctx: Env, arena: std.mem.Allocator, ref: Ref, timeout: u32, diag: *vision.Diag) !ImageBytes {
    const io = ctx.io;
    const source = ref.source;
    const url = ref.url;
    if (std.ascii.startsWithIgnoreCase(url, "file:")) return loadLocal(io, arena, source, url, diag);
    if (page_capture.isWebLink(url) and !page_capture.isWebLink(source)) {
        diag.message = "Remote images in local documents are skipped";
        return error.RemoteImageInLocalDocument;
    }
    return load(io, ctx.gpa, arena, url, timeout, diag);
}

fn loadLocal(io: std.Io, arena: std.mem.Allocator, source: []const u8, url: []const u8, diag: *vision.Diag) !ImageBytes {
    if (!std.mem.startsWith(u8, source, "file://")) return error.LocalImage;
    const folder = std.fs.path.dirname(source["file://".len..]) orelse return error.LocalImage;
    const uri = try std.Uri.parse(url);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file") or (uri.host != null and !uri.host.?.isEmpty())) return error.LocalImage;
    const path = try uri.path.toRawMaybeAlloc(arena);
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    const relative = try std.fs.path.relative(arena, folder, null, folder, real);
    var segments = std.mem.tokenizeAny(u8, relative, std.fs.path.sep_str);
    if (std.fs.path.isAbsolute(relative) or std.mem.eql(u8, segments.next() orelse "", "..")) return error.LocalImage;
    const dir = std.Io.Dir.cwd();
    if ((try dir.statFile(io, real, .{})).kind != .file) return error.LocalImage;
    var file = try dir.openFile(io, real, .{ .allow_directory = false, .follow_symlinks = false });
    defer file.close(io);
    const info = try file.stat(io);
    if (info.kind != .file) return error.LocalImage;
    if (info.size > vision.max_image_bytes) return error.ImageTooLarge;
    const bytes = try arena.alloc(u8, @intCast(info.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidImageData;
    return validate(bytes, vision.sniff(bytes) orelse return error.InvalidImageMime, diag);
}

pub fn cacheDir(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ std.fs.path.dirname(db_path) orelse ".", "page-images" });
}

fn cachePath(arena: std.mem.Allocator, dir: []const u8, source: []const u8, url: []const u8) ![]const u8 {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(source);
    sha.update(&.{0});
    sha.update(url);
    const name = std.fmt.bytesToHex(sha.finalResult(), .lower);
    return std.fs.path.join(arena, &.{ dir, &name });
}

fn cacheImage(ctx: Env, arena: std.mem.Allocator, ref: Ref, image: ImageBytes) !void {
    const io = ctx.io;
    const dir = ctx.cache_dir;
    const path = try cachePath(arena, dir, ref.source, ref.url);
    const cwd = std.Io.Dir.cwd();
    if (cwd.access(io, path, .{})) |_| return else |_| {}
    try cwd.createDirPath(io, dir);
    const dims = vision.dimensions(image.bytes, image.mime) orelse return error.InvalidImageDimensions;
    const small = dims.width <= preview_side and dims.height <= preview_side and image.bytes.len <= preview_bytes;
    // Without a working thumbnail decoder, keep the validated, byte-capped
    // original so the reader still has an offline preview.
    const bytes = if (small) image.bytes else thumbnail(io, arena, ctx.env, dir, image) catch image.bytes;
    var atomic = try cwd.createFileAtomic(io, path, .{});
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    atomic.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn thumbnail(io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, dir: []const u8, image: ImageBytes) ![]const u8 {
    if (std.mem.eql(u8, image.mime, "image/png")) {
        if (png.fitWithin(arena, image.bytes, preview_side)) |bytes| {
            if (bytes.len <= preview_bytes) return bytes;
        } else |_| {}
    }
    // Reuse Research's optional ffmpeg installation for large JPEG, GIF and
    // WebP previews. Decode one frame, using only the checked local input file.
    const ffmpeg = if (try video.findFfmpeg(io, arena, env)) |tools| tools.ffmpeg else env.get("GHOSTPEN_FFMPEG") orelse (try video.findOnPath(io, arena, env, "ffmpeg")) orelse return error.ImagePreviewUnavailable;
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const suffix = std.fmt.bytesToHex(nonce, .lower);
    const path = try std.fs.path.join(arena, &.{ dir, &suffix });
    const cwd = std.Io.Dir.cwd();
    var staging = try cwd.createFile(io, path, .{ .exclusive = true });
    defer cwd.deleteFile(io, path) catch {};
    staging.writeStreamingAll(io, image.bytes) catch |err| {
        staging.close(io);
        return err;
    };
    staging.close(io);
    const format: []const u8 = if (std.mem.eql(u8, image.mime, "image/jpeg")) "jpeg_pipe" else if (std.mem.eql(u8, image.mime, "image/gif")) "gif" else if (std.mem.eql(u8, image.mime, "image/webp")) "webp_pipe" else "png_pipe";
    const converted = try @import("process_tree.zig").run(arena, io, .{
        .argv = &.{ ffmpeg, "-nostdin", "-loglevel", "error", "-protocol_whitelist", "file,pipe", "-f", format, "-i", path, "-vf", "scale=w='min(512,iw)':h='min(512,ih)':force_original_aspect_ratio=decrease", "-frames:v", "1", "-c:v", "png", "-f", "image2pipe", "pipe:1" },
        .stdout_limit = .limited(preview_bytes),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
    });
    if (converted.term != .exited or converted.term.exited != 0 or converted.stdout.len > preview_bytes)
        return error.ImagePreviewUnavailable;
    var diag: vision.Diag = .{};
    return (try validate(converted.stdout, "image/png", &diag)).bytes;
}

pub fn readerImage(ctx: Env, arena: std.mem.Allocator, ref: Ref) ![]const u8 {
    const io = ctx.io;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var diag: vision.Diag = .{};
    const path = try cachePath(a, ctx.cache_dir, ref.source, ref.url);
    const image: ImageBytes = if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(vision.max_image_bytes))) |bytes|
        try validate(bytes, vision.sniff(bytes) orelse return error.InvalidImageMime, &diag)
    else |_| image: {
        if (page_capture.isWebLink(ref.url)) return error.ImageNotSaved;
        const loaded = try loadSource(ctx, a, ref, 0, &diag);
        try cacheImage(ctx, a, ref, loaded);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(vision.max_image_bytes));
        break :image try validate(bytes, vision.sniff(bytes) orelse return error.InvalidImageMime, &diag);
    };
    return dataUrl(arena, image.mime, image.bytes);
}

/// `bytes` as a `data:` URL the window can show (it may not load `file:`).
pub fn dataUrl(arena: std.mem.Allocator, mime: []const u8, bytes: []const u8) error{OutOfMemory}![]const u8 {
    const size = std.base64.standard.Encoder.calcSize(bytes.len);
    const prefix = try std.fmt.allocPrint(arena, "data:{s};base64,", .{mime});
    const data = try arena.alloc(u8, prefix.len + size);
    @memcpy(data[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(data[prefix.len..], bytes);
    return data;
}

pub const Backfill = struct { described: usize = 0, skipped: usize = 0 };

/// What became of a source whose current capture is from before missing
/// image references were kept.
const Recovered = union(enum) {
    page: store.Capture,
    /// The document can't be read as it was captured: nothing to describe.
    skipped,
    /// It now leads elsewhere, or holds no images: not counted.
    ignored,
};

/// Older captures dropped missing image references. Recover only their
/// metadata from the document and reuse saved descriptions.
fn recoverLegacy(ctx: Env, a: std.mem.Allocator, saved: store.Store.ImageSource) !Recovered {
    var diag: page_capture.Diag = .{};
    var page = page_capture.capture(ctx.io, ctx.gpa, a, null, saved.capture.canonical_url, &diag) catch return .skipped;
    if (!std.mem.eql(u8, page.canonical_url, saved.capture.canonical_url)) return .ignored;
    const originals = page.original_blocks orelse return .ignored;
    if (!std.mem.eql(u8, &store.contentHash(originals), saved.content_hash)) return .skipped;
    const blocks = try a.dupe(store.Block, originals);
    for (blocks) |*block| {
        if (block.kind != .image) continue;
        const old = describedBefore(saved.capture.blocks, block.*) orelse continue;
        block.text = old.text;
        block.provenance = .generated;
    }
    page.original_blocks = blocks;
    page.expected_revision = saved.capture.expected_revision;
    return .{ .page = page };
}

/// The saved, model-described block of the same picture as `image`.
fn describedBefore(saved: []const store.Block, image: store.Block) ?store.Block {
    for (saved) |old| {
        if (old.kind == .image and old.provenance == .generated and
            std.mem.eql(u8, old.anchor, image.anchor) and std.mem.eql(u8, old.media, image.media)) return old;
    }
    return null;
}

pub fn describeMissing(ctx: Env, arena: std.mem.Allocator, db: store.Store, scope: store.Scope, source_id: ?i64, model: ?vision.Profile) !Backfill {
    const ids = try db.imageSources(arena, scope, source_id);
    if (ids.len == 0) return .{};
    if (model == null) return error.VisionUnavailable;
    var result: Backfill = .{};
    for (ids) |id| {
        var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const saved = (try db.imageSource(a, id)) orelse continue;
        var page = saved.capture;
        if (saved.legacy) switch (try recoverLegacy(ctx, a, saved)) {
            .page => |recovered| page = recovered,
            .skipped => {
                result.skipped += 1;
                continue;
            },
            .ignored => continue,
        };
        const report = try enrich(ctx, a, model, &page, .{});
        result.skipped += report.skipped_images.len;
        if (report.described_images == 0) continue;
        const published = db.publish(saved.collection, page) catch |err| switch (err) {
            error.ResearchStaleCapture => {
                result.skipped += report.described_images;
                continue;
            },
            else => return err,
        };
        if (published.new_revision) result.described += report.described_images;
    }
    return result;
}

fn validate(bytes: []const u8, header: []const u8, diag: *vision.Diag) !ImageBytes {
    if (bytes.len > vision.max_image_bytes) {
        diag.message = "The image exceeds 8 MiB";
        return error.ImageTooLarge;
    }
    const mime = vision.sniff(bytes) orelse {
        diag.message = "The response does not contain a supported image";
        return error.InvalidImageMime;
    };
    const declared = std.mem.trim(u8, header[0 .. std.mem.indexOfScalar(u8, header, ';') orelse header.len], " \t");
    if (!vision.isSupported(mime) or !std.ascii.eqlIgnoreCase(mime, declared)) {
        diag.message = "The declared image type does not match the image bytes";
        return error.InvalidImageMime;
    }
    const dims = vision.dimensions(bytes, mime) orelse return error.InvalidImageDimensions;
    if (dims.width == 0 or dims.height == 0) return error.InvalidImageDimensions;
    if (!vision.dimensionsAllowed(dims)) {
        diag.message = "The image exceeds 24 megapixels or 8192 pixels per side";
        return error.ImageTooLarge;
    }
    if (dims.width == 1 and dims.height == 1) {
        diag.message = "The image is a tracking pixel";
        return error.TrackingPixel;
    }
    return .{ .bytes = bytes, .mime = mime };
}

test "a private image URL is refused before a request" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var diag: vision.Diag = .{};
    try std.testing.expectError(error.AiFailed, load(std.testing.io, std.testing.allocator, scratch.allocator(), "http://127.0.0.1:1/image.png", 500, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message, "private") != null);
}

test "the declared type and sniffed bytes must identify the same supported image" {
    var diag: vision.Diag = .{};
    try std.testing.expectEqualStrings("image/png", (try validate("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x80\x00\x00\x00\x80", "image/PNG; q=1", &diag)).mime);
    try std.testing.expectEqualStrings("image/jpeg", vision.sniff("\xff\xd8\xff").?);
    try std.testing.expectEqualStrings("image/webp", vision.sniff("RIFF....WEBP").?);
    try std.testing.expectEqualStrings("image/gif", vision.sniff("GIF89a").?);
    try std.testing.expectError(error.InvalidImageMime, validate("GIF89a", "image/png", &diag));
    try std.testing.expectError(error.InvalidImageMime, validate("<svg/>", "image/png", &diag));
    try std.testing.expectError(error.TrackingPixel, validate("GIF89a\x01\x00\x01\x00", "image/gif", &diag));
}

test "five images described before publishing, searchable description and stable revision hash" {
    const Fake = struct {
        calls: usize = 0,
        answer: []const u8 = "Crepuscular rays",
        fn run(ctx: *anyopaque, _: std.mem.Allocator, image: store.Block, _: *vision.Diag) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            try std.testing.expectEqualStrings("Publisher caption", image.text);
            return self.answer;
        }
    };
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const anchor = "https://example.org/figures";
    var blocks: [8]store.Block = undefined;
    for (blocks[0..7], 1..) |*block, n| {
        block.* = .{
            .kind = .image,
            .media = try std.fmt.allocPrint(arena, "https://example.org/{d}.png", .{n}),
            .alt = "Publisher caption",
            .text = "Publisher caption",
            .start = 0,
            .end = 0,
        };
    }
    blocks[7] = .{ .kind = .paragraph, .text = "Trailing text", .start = 0, .end = 13 };
    var capture: store.Capture = .{ .title = "Figures", .submitted_url = anchor, .canonical_url = anchor, .final_url = anchor, .blocks = &.{}, .original_blocks = &blocks };
    var fake: Fake = .{};
    const describer: Describer = .{ .ctx = &fake, .run = Fake.run };
    const report = try apply(arena, &capture, describer, null, .{});
    try std.testing.expectEqual(@as(usize, 5), fake.calls);
    try std.testing.expectEqual(@as(usize, 5), report.described_images);
    try std.testing.expectEqual(@as(usize, 1), report.skipped_images.len);
    try std.testing.expectEqual(@as(usize, 8), capture.blocks.len);
    try std.testing.expectEqualStrings("Trailing text", capture.blocks[7].text);

    var temp = try store.TestDb.init();
    defer temp.deinit();
    const db = try store.Store.open(temp.path, null);
    defer db.close();
    const saved = try db.publish(store.default_collection, capture);
    const scope = try db.everything(arena);
    const hits = try db.search(arena, scope, "crepuscular", 1);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(store.Kind.image, hits[0].kind);
    try std.testing.expectEqual(store.Provenance.generated, hits[0].citation.provenance);
    try std.testing.expectEqualStrings(blocks[0].media, hits[0].media);
    fake.answer = "Reworded description";
    _ = try apply(arena, &capture, describer, null, .{});
    const recaptured = try db.publish(store.default_collection, capture);
    try std.testing.expect(!recaptured.new_revision);
    try std.testing.expectEqual(saved.revision_id, recaptured.revision_id);
    blocks[0].alt = "An updated publisher caption";
    try std.testing.expect((try db.publish(store.default_collection, capture)).new_revision);
}

test "image dimensions reject oversized headers across supported formats" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x4e\x20\x00\x00\x4e\x20", "image/png" },
        .{ "GIF89a\x88\x13\x88\x13", "image/gif" },
        .{ "\xff\xd8\xff\xe0\x00\x02\xff\xcf\x00\x08\x08\x20\x01\x00\x20\x01", "image/jpeg" },
        .{ "RIFF....WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x20\x00\x00\x01\x00", "image/webp" },
        .{ "RIFF....WEBPVP8L\x05\x00\x00\x00\x2f\x00\x20\x00\x00", "image/webp" },
        .{ "RIFF....WEBPVP8 \x0a\x00\x00\x00\x00\x00\x00\x9d\x01\x2a\x01\x20\x20\x00", "image/webp" },
    };
    for (cases) |item| {
        var diag: vision.Diag = .{};
        try std.testing.expectError(error.ImageTooLarge, validate(item[0], item[1], &diag));
    }
    var diag: vision.Diag = .{};
    try std.testing.expectError(error.InvalidImageDimensions, validate("RIFF....WEBPVP8X", "image/webp", &diag));
}

test "data images use the same MIME, byte and dimension checks" {
    const gpa = std.testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var diag: vision.Diag = .{};
    const gif = "data:image/gif;base64,R0lGODlhEAAQAA==";
    try std.testing.expectEqualStrings("GIF89a\x10\x00\x10\x00", (try load(std.testing.io, gpa, a, gif, 0, &diag)).bytes);
    try std.testing.expectError(error.InvalidImageMime, load(std.testing.io, gpa, a, "data:image/png;base64,R0lGODlhEAAQAA==", 0, &diag));
    try std.testing.expectError(error.InvalidImageData, load(std.testing.io, gpa, a, "data:image/svg+xml;base64,PHN2Zy8+", 0, &diag));
    var no_env = std.process.Environ.Map.init(a);
    const ctx: Env = .{ .io = std.testing.io, .gpa = gpa, .env = &no_env, .cache_dir = "" };
    try std.testing.expectError(error.RemoteImageInLocalDocument, loadSource(ctx, a, .{ .source = "file:///a.html", .url = "https://example.org/image.gif" }, 0, &diag));
    const oversized = try a.alloc(u8, vision.max_image_bytes + 1);
    try std.testing.expectError(error.ImageTooLarge, validate(oversized, "image/png", &diag));
    const prefix = "data:image/png;base64,";
    const data = try a.alloc(u8, prefix.len + std.base64.standard.Encoder.calcSize(oversized.len));
    @memcpy(data[0..prefix.len], prefix);
    @memset(data[prefix.len..], 'A');
    try std.testing.expectError(error.InvalidImageData, load(std.testing.io, gpa, a, data, 0, &diag));
}

test "an unavailable describer can be backfilled without refetching a described figure" {
    const Fake = struct {
        calls: usize = 0,
        fn run(ptr: *anyopaque, _: std.mem.Allocator, block: store.Block, _: *vision.Diag) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            try std.testing.expectEqualStrings("figure-2", block.anchor);
            return "A contour map of the floodplain";
        }
    };
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var temp = try store.TestDb.init();
    defer temp.deinit();
    const db = try store.Store.open(temp.path, null);
    defer db.close();
    const url = "https://example.org/backfill";
    const blocks: []const store.Block = &.{
        .{ .kind = .image, .provenance = .generated, .text = "Aerial wetlands", .anchor = "figure-1", .media = "https://example.org/1.gif", .start = 0, .end = 0 },
        .{ .kind = .image, .text = "Publisher caption", .anchor = "figure-2", .media = "https://example.org/2.gif", .start = 0, .end = 0 },
    };
    var page: store.Capture = .{ .title = "Figures", .submitted_url = url, .canonical_url = url, .final_url = url, .blocks = &.{}, .original_blocks = blocks };
    var fake: Fake = .{};
    const describer: Describer = .{ .ctx = &fake, .run = Fake.run };
    _ = try apply(a, &page, describer, "Vision is unavailable", .{});
    const saved = try db.publish(store.default_collection, page);
    const scope = try db.everything(a);
    try std.testing.expectEqual(@as(usize, 0), (try db.search(a, scope, "floodplain", 2)).len);
    try std.testing.expectEqualSlices(i64, &.{saved.source_id}, try db.imageSources(a, scope, null));
    var retry = (try db.imageSource(a, saved.source_id)).?.capture;
    _ = try apply(a, &retry, describer, null, .{});
    const published = try db.publish(store.default_collection, retry);
    try std.testing.expect(published.new_revision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), (try db.search(a, scope, "floodplain", 2)).len);
    try std.testing.expectEqual(@as(usize, 1), (try db.search(a, scope, "wetlands", 2)).len);
    try std.testing.expectEqual(@as(usize, 0), (try db.imageSources(a, scope, null)).len);
    try std.testing.expectError(error.ResearchStaleCapture, db.publish(store.default_collection, retry));
}
