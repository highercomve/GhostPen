//! The link summarizer's state, streaming, and export commands.
const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const ai = @import("ai.zig");
const pdf = @import("pdf.zig");
const web_page = @import("web_page.zig");
const services = @import("app_services.zig");
const windows = @import("app_windows.zig");
const actions = @import("app_actions.zig");
const events = @import("app_events.zig").events;
const gpa = std.heap.smp_allocator;
const log = std.log.scoped(.ghostpen);

// ---- the link summarizer ---------------------------------------------------------------

/// The "Summarize link" flow (src/web_page.zig): what gets reported to the
/// summary window. `markdown` is everything streamed so far — a page that
/// (re)opens mid-flow reads it here instead of the events it missed.
pub const SummaryState = struct {
    /// "fetching", "reading", "writing", "ready" or "error".
    state: []const u8 = "",
    /// The link (before fetching) or the page's title (after).
    title: []const u8 = "",
    /// The page's readable size: what the summary works from.
    chars: usize = 0,
    /// The failure's phrase (state "error").
    message: []const u8 = "",
    markdown: []const u8 = "",
    thinking: []const u8 = "",
    /// Captured when this run starts; a display toggle cannot change it mid-run.
    thinking_requested: bool = false,
    revision: u64 = 0,
    /// The page's readable text, for the read-aloud control (trimmed at a
    /// sane limit; "" when the summary came from beyond a page — empty only
    /// while no page was read).
    page_text: []const u8 = "",
};

var summary_mutex: std.Io.Mutex = .init;
var link_summary: SummaryState = .{};
var summary_markdown: std.ArrayList(u8) = .empty;
var summary_thinking: std.ArrayList(u8) = .empty;
var summary_page_text: []u8 = &.{};
/// `link_summary.title` and `.message` live here (owned by `gpa`): the
/// callers' strings belong to a request's arena, which is gone by the time
/// another request reads the state. `state` is always a literal.
var summary_title: []u8 = &.{};
var summary_message: []u8 = &.{};

/// Replace the state, copying `title` and `message`. With `summary_mutex` held.
fn summaryStoreLocked(state: []const u8, title: []const u8, chars: usize, message: []const u8) void {
    const t: []u8 = gpa.dupe(u8, title) catch |err| blk: {
        log.warn("summary: title not kept ({s})", .{@errorName(err)});
        break :blk &.{};
    };
    const m: []u8 = gpa.dupe(u8, message) catch |err| blk: {
        log.warn("summary: message not kept ({s})", .{@errorName(err)});
        break :blk &.{};
    };
    gpa.free(summary_title);
    gpa.free(summary_message);
    summary_title = t;
    summary_message = m;
    link_summary = .{ .state = state, .title = t, .chars = chars, .message = m, .markdown = summary_markdown.items, .thinking = summary_thinking.items, .thinking_requested = link_summary.thinking_requested, .revision = link_summary.revision + 1 };
}

fn summarySet(state: []const u8, title: []const u8, chars: usize, message: []const u8) void {
    summary_mutex.lockUncancelable(services.io());
    defer summary_mutex.unlock(services.io());
    summaryStoreLocked(state, title, chars, message);
    // The live update: the accumulating markdown travels separately.
    events.emitTo(windows.windowFor("summary"), .@"ghostpen://summary-status", .{
        .state = link_summary.state,
        .title = link_summary.title,
        .chars = link_summary.chars,
        .message = link_summary.message,
        .thinking_requested = link_summary.thinking_requested,
        .revision = link_summary.revision,
    }) catch {};
}

/// The summary window's page asks for the flow's state when it loads:
/// its listeners attach after the first event was broadcast, so here is
/// what happened so far (the stage, the page title and the markdown).
pub fn summary_state(arena: std.mem.Allocator) !SummaryState {
    summary_mutex.lockUncancelable(services.io());
    defer summary_mutex.unlock(services.io());
    // Copies: the globals change once the lock is released, before the
    // reply is serialized.
    var out = link_summary;
    out.title = arena.dupe(u8, link_summary.title) catch "";
    out.message = arena.dupe(u8, link_summary.message) catch "";
    out.markdown = arena.dupe(u8, summary_markdown.items) catch "";
    out.thinking = arena.dupe(u8, summary_thinking.items) catch "";
    // The read-aloud's whole page (kept under the TTS request limit).
    const limit = 200_000;
    out.page_text = arena.dupe(u8, summary_page_text[0..@min(summary_page_text.len, limit)]) catch "";
    return out;
}

/// Read a URL or a file on this machine (menu selection), summarize its
/// document with the active profile and stream the answer to the
/// summary window as Markdown.
/// Failures of the page or the model report to the window, not the menu
/// (the menu is already behind the window the user is looking at).
pub fn summarize_link(arena: std.mem.Allocator, args: struct { url: []const u8, level: ?[]const u8 = null, thinking: bool = false }) !void {
    const cancellation = @import("local_llm.zig").Cancellation.snapshot(&actions.summary_cancel);
    try actions.acquireBusy();
    defer services.context.?.busy.store(false, .release);
    const url = std.mem.trim(u8, args.url, " \t\r\n");
    if (url.len == 0) return oriel.ipc.fail("No link to summarize.", .{});

    {
        summary_mutex.lockUncancelable(services.io());
        defer summary_mutex.unlock(services.io());
        summary_markdown.clearRetainingCapacity();
        summary_thinking.clearRetainingCapacity();
        link_summary.thinking_requested = args.thinking;
        if (summary_page_text.len > 0) gpa.free(summary_page_text);
        summary_page_text = &.{};
    }
    summarySet("fetching", url, 0, "");
    windows.showWindow("summary", true);

    const pd = try readDocument(arena, url) orelse return;
    try summarizeDocument(arena, pd, url, args.level, args.thinking, cancellation);
}

fn readDocument(arena: std.mem.Allocator, url: []const u8) !?web_page.Page {
    var diag: web_page.Diag = .{};
    // A web link fetches; anything else (file://, ~/x, /x, ./x, .md …)
    // is a path on this machine. A bare "//host/x" was meant as a link.
    const is_http = std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
    if (!is_http and std.mem.startsWith(u8, url, "//")) {
        summarySet("error", url, 0, "Links need a scheme (https://…), or give a file path (~/docs/report.md).");
        log.warn("summarize: {s}: needs a scheme", .{url});
        return null;
    }
    return (if (is_http)
        web_page.read(services.io(), gpa, arena, url, &diag)
    else
        web_page.readPath(services.io(), arena, services.context.?.environ_map.*.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME"), url, &diag)) catch |err| blk: {
        const msg: []const u8 = switch (err) {
            error.AiFailed => diag.message,
            error.OutOfMemory => "Out of memory reading the page.",
        };
        summarySet("error", url, 0, msg);
        log.warn("summarize: {s}: {s}", .{ url, msg });
        break :blk null;
    };
}

fn summarizeDocument(arena: std.mem.Allocator, pd: web_page.Page, url: []const u8, level: ?[]const u8, thinking: bool, cancellation: @import("local_llm.zig").Cancellation) !void {
    {
        // Keep the readable text for the read-aloud (whole page).
        summary_mutex.lockUncancelable(services.io());
        defer summary_mutex.unlock(services.io());
        summary_page_text = gpa.dupe(u8, pd.text) catch "";
    }
    summarySet("reading", pd.title, pd.text.len, "");
    log.info("summarize: {s}: {s} ({d} chars)", .{ url, pd.title, pd.text.len });

    const Emit = struct {
        failed: bool = false,
        fn chunk(self: *@This(), delta: ai.channels.Delta) void {
            if (self.failed) return;
            summary_mutex.lockUncancelable(services.io());
            defer summary_mutex.unlock(services.io());
            const target = if (delta.channel == .answer) &summary_markdown else &summary_thinking;
            target.appendSlice(gpa, delta.text) catch {
                self.failed = true;
                return;
            };
            link_summary.markdown = summary_markdown.items;
            link_summary.thinking = summary_thinking.items;
            link_summary.revision += 1;
            events.emitTo(windows.windowFor("summary"), .@"ghostpen://summary-chunk", .{
                .channel = delta.channel,
                .text = delta.text,
                .revision = link_summary.revision,
            }) catch {};
        }
    };
    var emit: Emit = .{};
    summarySet("writing", pd.title, pd.text.len, "");
    var ai_diag: ai.Diag = .{};
    _ = ai.completeStreamChannels(services.io(), gpa, arena, .{ .req = .{
        .cancellation = cancellation,
        .profile = (try services.context.?.shared.get(services.io(), arena)).activeProfile(),
        .system = try web_page.summaryPrompt(arena, web_page.parseLevel(level)),
        .user = .{ .text = try pd.prompt(arena) },
    }, .thinking = thinking, .diag = &ai_diag }, &emit, Emit.chunk) catch |err| {
        const msg: []const u8 = if (err == error.AiFailed) ai_diag.message else @errorName(err);
        summarySet("error", pd.title, pd.text.len, msg);
        log.warn("summarize: the AI request failed: {s}", .{msg});
        return;
    };
    if (emit.failed) {
        summarySet("error", pd.title, pd.text.len, "Out of memory keeping the summary.");
        return;
    }
    summarySet("ready", pd.title, pd.text.len, "");
}

/// Export the summary through a save dialog: as Markdown, or as PDF
/// typeset from the Markdown (`src/pdf.zig`) with `images` carrying the
/// rendered Mermaid diagrams (the fence's source is its key). `""`
/// means the user backed out; the return is what the window flashes.
pub fn export_summary(arena: std.mem.Allocator, args: struct {
    title: []const u8,
    markdown: []const u8,
    images: []const pdf.Image = &.{},
    format: []const u8 = "markdown",
}) ![]const u8 {
    const is_pdf = std.mem.eql(u8, args.format, "pdf");
    if (std.mem.trim(u8, args.markdown, " \n\t").len == 0)
        return oriel.ipc.fail("Nothing to export yet: the summary isn't there.", .{});
    var data: []const u8 = args.markdown;
    if (is_pdf) {
        const day = @import("meeting_store.zig").localNow();
        data = pdf.render(arena, .{
            .title = args.title,
            .subtitle = try std.fmt.allocPrint(arena, "GhostPen summary · {d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, day.month, day.day }),
            .markdown = args.markdown,
            .images = args.images,
        }) catch |err| return oriel.ipc.fail("Could not typeset the summary ({s}).", .{@errorName(err)});
        for (args.images, 0..) |img, i| {
            const decoded = pdf.decode64(arena, img.jpeg) catch &.{};
            log.info("export image {d}: {d}x{d}, {d} b64 chars, {d} bytes", .{ i, img.width, img.height, img.jpeg.len, decoded.len });
            if (services.context.?.environ_map.*.get("GHOSTPEN_EXPORT_PATH") != null and decoded.len > 0) {
                const dumps = std.fmt.allocPrint(arena, "/tmp/ghostpen-export-{d}.jpg", .{i}) catch "";
                if (dumps.len > 0) {
                    const df = std.Io.Dir.cwd().createFile(services.io(), dumps, .{}) catch null;
                    if (df) |f| {
                        defer f.close(services.io());
                        f.writeStreamingAll(services.io(), decoded) catch {};
                    }
                }
            }
        }
    }
    const title = if (is_pdf) "Export the summary as PDF" else "Export the summary as Markdown";
    // Tests (GHOSTPEN_EXPORT_PATH) skip the dialog.
    const path = if (services.context.?.environ_map.*.get("GHOSTPEN_EXPORT_PATH")) |forced| (gpa.dupe(u8, forced) catch return error.OutOfMemory) else ((oriel.dialog.saveFile(gpa, .{ .title = title }) catch |err|
        return oriel.ipc.fail("Could not open the save dialog ({s}).", .{@errorName(err)})) orelse return "");
    errdefer gpa.free(path);
    oriel.dialog.writeFile(services.io(), path, data) catch |err|
        return oriel.ipc.fail("Could not write the file ({s}).", .{@errorName(err)});
    gpa.free(path);
    log.info("summary exported as {s} ({d} bytes)", .{ args.format, data.len });
    return if (is_pdf) "Exported as PDF" else "Exported as Markdown";
}
