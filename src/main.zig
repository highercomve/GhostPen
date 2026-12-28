//! GhostPen on Oriel: AI text editing anywhere on the desktop.
//!
//! Highlight text in any app, press the hotkey (or click the tray icon),
//! pick an action; the result is pasted back in place. Also a Playground,
//! OCR of clipboard images, live captions and voice dictation.
//!
//! The commands and events keep the Tauri version's names and JSON shapes,
//! so the React frontend is GhostPen's own.

const std = @import("std");
const builtin = @import("builtin");
const oriel = @import("oriel");
const app = @import("oriel_app");
const ai = @import("ai.zig");
const settings_mod = @import("settings.zig");
const store = @import("store.zig");
const captions = @import("captions.zig");
const dictation = @import("dictation.zig");
const meetings = @import("meetings.zig");
const research_ui = @import("research_ui.zig");
const local_llm = @import("local_llm.zig");
const tts = @import("tts.zig");
const llm_models = @import("llm_models.zig");
const llm_helper = @import("llm_helper.zig");
const updates = @import("updates.zig");
const child_guard = @import("child_guard.zig");

const App = oriel.App;
const services = @import("app_services.zig");
const service_events = @import("app_events.zig");
const system = @import("app_system.zig");
const actions = @import("app_actions.zig");
const summaries = @import("app_summary.zig");
const app_windows = @import("app_windows.zig");
const windowFor = app_windows.windowFor;
const showWindow = app_windows.showWindow;
const triggerMenuFlow = actions.triggerMenuFlow;
const probeInput = actions.probeInput;

/// Logs go to stderr and to a file: `~/.local/share/<id>/app.log` (Linux),
/// `%LOCALAPPDATA%\<id>\app.log` (Windows), `~/Library/Logs/<id>/app.log`
/// (macOS), where an app started from the desktop leaves them.
pub const std_options: std.Options = .{ .logFn = oriel.log.logFn };
pub const Settings = settings_mod.Settings;
const log = std.log.scoped(.ghostpen);
pub const app_allocator = oriel.gpa;
const gpa = app_allocator;

// ---- shared state ----------------------------------------------------------------------

pub var io: std.Io = undefined;
pub var shared: store.Shared = .init(gpa);

/// One AI operation at a time (the Tauri app's busy guard).
pub var busy: std.atomic.Value(bool) = .init(false);

// ---- types sent to the page (the Tauri DTOs) --------------------------------------------

const Status = struct {
    session: []const u8,
    clipboard_backend: []const u8,
    input_available: bool,
    manual_mode: bool,
    active_profile: []const u8,
    active_model: []const u8,
    /// This desktop lets no app register global shortcuts (no
    /// GlobalShortcuts portal, e.g. ChromeOS's Linux): bind the commands there.
    hotkeys_unavailable: bool,
};

pub const Events = service_events.withResearch(research_ui.Progress, research_ui.VideoProgress, research_ui.AnswerChunk, research_ui.TopicsProgress);

/// The typed emitter for `Events` (any thread).
pub const events = App.events(Events);

/// GhostPen's own "tts:state" (before oriel.tts speaks): to every window.
fn ttsStateChanged(s: tts.State) void {
    events.emit(.@"tts:state", s);
}

// ---- built-in models (GhostPen runs them) -------------------------------------------------------

pub var environ_map: *const std.process.Environ.Map = undefined;
/// This executable (the runner is it, in helper mode).
var self_exe: ?[]const u8 = null;

pub fn llmDirs(arena: std.mem.Allocator) !llm_models.Dirs {
    const base = try oriel.paths.appData(arena, .{ .name = "GhostPen" });
    return llm_models.dirs(arena, try std.fs.path.join(arena, &.{ base, "models" }), environ_map);
}

/// `ai.local_resolver`: the runner's configuration for a local profile.
fn resolveLocal(arena: std.mem.Allocator, profile: settings_mod.Profile, diag: *ai.Diag) ai.Error!local_llm.Config {
    const s = shared.get(io, arena) catch Settings{};
    const d = llmDirs(arena) catch return error.OutOfMemory;
    const path = try @import("local_model_path.zig").require(io, arena, d, profile.model, ": download it in Settings → Built-in models.", diag);
    const exe = self_exe orelse {
        diag.message = "Can't find GhostPen's executable to start the built-in model.";
        return error.AiFailed;
    };
    return .{
        .exe = exe,
        .model = path,
        .mmproj = llm_models.projector(io, arena, d, path),
        // Always, so the app and the model service share one runner (a
        // different configuration would restart it).
        .embed_model = llm_models.embeddingModel(io, arena, d),
        .ctx = s.localLlm.ctxTokens,
        .gpu = s.localLlm.gpu,
        .moe_pct = s.localLlm.moePct,
        .idle_minutes = s.localLlm.idleMinutes,
    };
}

/// The built-in model's runner configuration, whatever profile is active:
/// the first Built-in profile's model, else the default one. What the model
/// service shares with other apps.
pub fn builtinConfig(arena: std.mem.Allocator, diag: *ai.Diag) ai.Error!local_llm.Config {
    const s = shared.get(io, arena) catch Settings{};
    // The active profile when it's a built-in one, else the first built-in
    // profile whose model is here (one whose model was deleted is skipped:
    // /props and /slots would fail and clients fall back to a tiny context).
    const active = s.activeProfile();
    if (active.isLocal()) {
        if (resolveLocal(arena, active, diag)) |cfg| return serviceCtx(s, cfg) else |_| {}
    }
    for (s.profiles) |p| if (p.isLocal()) {
        if (resolveLocal(arena, p, diag)) |cfg| return serviceCtx(s, cfg) else |_| {}
    };
    return serviceCtx(s, try resolveLocal(arena, .{ .id = "this-computer", .name = "Built-in", .provider = "local", .model = llm_models.default_id }, diag));
}

/// The model service's own context setting (Settings → Model & speech
/// service), when set, over the built-in model's.
fn serviceCtx(s: Settings, cfg: local_llm.Config) local_llm.Config {
    var out = cfg;
    if (s.server.ctxTokens > 0) out.ctx = s.server.ctxTokens;
    return out;
}

/// The model service's configuration for a model selected by an API client.
/// `llm_models.resolve` accepts catalog IDs and installed `file:` models.
pub fn builtinConfigForModel(arena: std.mem.Allocator, model: []const u8, diag: *ai.Diag) ai.Error!local_llm.Config {
    const s = shared.get(io, arena) catch Settings{};
    return serviceCtx(s, try resolveLocal(arena, .{ .id = "model-service", .name = "Model service", .provider = "local", .model = model }, diag));
}

// ---- commands ----------------------------------------------------------------------------

pub const Commands = struct {
    pub const async_commands = .{
        "get_selection",             "extract_image_text",        "process_ai_action",      "process_ai_custom",
        "process_text",              "process_text_stream",       "fetch_models",           "captions_start",
        "captions_download_model",   "dictation_start",           "captions_list_devices",  "dictation_list_devices",
        "llm_models_status",         "llm_download_model",        "llm_delete_model",       "llm_unload",
        "menu_dismissed",            "update_check",              "update_install",         "whisper_models_status",
        "whisper_download_model",    "whisper_delete_model",      "summarize_link",         "summary_state",
        "export_summary",            "system_ai_status",          "system_ai_download",     "tts_speak",
        "tts_state",                 "tts_catalog",               "tts_download",           "tts_delete",
        "tts_warm_up",               "paste_result",              "meetings_list",          "meetings_get",
        "meetings_update",           "meetings_delete",           "meetings_reprocess",     "meetings_export",
        "meetings_open_folder",      "meetings_release_audio",    "meetings_folder",        "meetings_voices",
        "meetings_remember_voice",   "meetings_forget_voice",     "meetings_ask",           "meetings_start_recording",
        "meetings_stop_recording",   "meetings_recording_status", "meetings_save_notes",    "meetings_chat_status",
        "research_list_collections", "research_list_sources",     "research_search",        "research_read_evidence",
        "research_image_data",       "research_describe_missing", "research_add_url",       "research_add_file",
        "research_grant",            "research_revoke",           "research_models_status", "research_set_vision_profile",
        "research_test_vision",      "research_set_keep_media",   "research_mcp_command",   "research_embedding_status",
        "research_embed_pending",    "research_add_video",        "research_video_helpers", "research_chat",
        "research_ask",              "research_delete_answer",    "research_topics",        "research_add_topic",
        "research_remove_topic",     "research_rename_topic",     "research_delete_topic",  "research_suggest_topics",
        "research_set_auto_topics",  "research_run_again",        "clipboard_text",
    };

    pub fn get_settings(arena: std.mem.Allocator) !Settings {
        return shared.get(io, arena);
    }

    pub fn save_settings(arena: std.mem.Allocator, args: struct { settings: Settings }) !void {
        // Settings save as they change: the hotkeys are registered again
        // only when one of them changed (on Wayland each is a portal call).
        const before = shared.get(io, arena) catch null;
        shared.set(io, gpa, args.settings) catch |err| return oriel.ipc.fail("Could not save the settings ({s}).", .{@errorName(err)});
        // Switched to an endpoint (a local server may need the GPU memory):
        // the built-in model goes now, not after its idle timeout. Off the
        // main thread: unloading waits for an answer still being written.
        if (!args.settings.activeProfile().isLocal() and local_llm.loaded()) {
            if (std.Thread.spawn(.{}, local_llm.unload, .{io})) |t| t.detach() else |_| {}
        }
        captions.settingsChanged();
        dictation.settingsChanged();
        tts.setEngine(args.settings.voiceEngine);
        tts.setDefaultVoice(args.settings.voice);
        if (before) |b| if (sameHotkeys(b, args.settings)) return;
        const failed = registerHotkeys(arena, args.settings);
        if (failed.len > 0) return oriel.ipc.fail("Settings saved, but a hotkey wasn't registered: {s}", .{failed});
    }

    pub fn fetch_models(arena: std.mem.Allocator, args: struct { baseUrl: []const u8, apiKey: []const u8 = "" }) ![]const []const u8 {
        var diag: ai.Diag = .{};
        return ai.listModels(io, gpa, arena, args.baseUrl, args.apiKey, &diag) catch |err| switch (err) {
            error.AiFailed => oriel.ipc.fail("{s}", .{diag.message}),
            else => err,
        };
    }

    pub const clipboard_text = actions.clipboard_text;

    pub fn get_status(arena: std.mem.Allocator) !Status {
        const s = try shared.get(io, arena);
        const p = s.activeProfile();
        return .{
            .session = system.sessionName(),
            .clipboard_backend = "oriel",
            .input_available = actions.inputAvailable(),
            .manual_mode = !actions.useSynthetic(s),
            .active_profile = p.name,
            .active_model = if (p.isLocal()) actions.localModelName(p.model) else p.model,
            .hotkeys_unavailable = hotkeys_unavailable.load(.acquire),
        };
    }

    pub const get_selection = actions.get_selection;
    pub const extract_image_text = actions.extract_image_text;
    pub const copy_text = actions.copy_text;

    /// The built-in voice reads text (`lang`: an espeak language like "en-us"
    /// or a translate target like "French", "" to guess it; `voice`
    /// optional). Returns at once; "tts:state" follows the reading. One
    /// reading at a time: a second `tts_speak` replaces the first.
    pub fn tts_speak(_: std.mem.Allocator, args: struct { text: []const u8, lang: []const u8 = "", voice: []const u8 = "", model: []const u8 = "" }) !void {
        tts.speak(.{ .text = args.text, .lang = args.lang, .voice = args.voice, .model = args.model });
    }

    /// Not async: it must run while a download or a reading is busy on a worker.
    pub fn tts_stop(_: std.mem.Allocator) void {
        tts.stop();
    }

    /// The voice's state now (a window gets it on load; updates come by event).
    pub fn tts_state(arena: std.mem.Allocator) !tts.State {
        return tts.statusAlloc(arena);
    }

    /// Load the voice ahead of a reading (the reader opened); nothing when
    /// it isn't downloaded.
    pub fn tts_warm_up(_: std.mem.Allocator, args: struct { lang: []const u8 = "" }) !void {
        tts.warmUp(args.lang);
    }

    // Settings → Voices: the catalog, downloads ("tts:download" reports
    // them, SHA-256 verified) and deletes, for models and voices alike.

    pub fn tts_catalog(arena: std.mem.Allocator) !tts.CatalogInfo {
        return tts.catalog(arena) catch |err| oriel.ipc.fail("The voice is unavailable ({s}).", .{@errorName(err)});
    }

    pub fn tts_download(_: std.mem.Allocator, args: struct { id: []const u8 }) !void {
        tts.download(args.id) catch |err| {
            if (err == error.AlreadyDownloading) return oriel.ipc.fail("Another voice download is running.", .{});
            return oriel.ipc.fail("{s}", .{tts.downloadMessage(err)});
        };
    }

    pub fn tts_delete(_: std.mem.Allocator, args: struct { id: []const u8 }) !void {
        tts.delete(args.id) catch |err| {
            if (err == error.Downloading) return oriel.ipc.fail("It is downloading: wait for it to finish.", .{});
            return oriel.ipc.fail("Could not delete it ({s}).", .{@errorName(err)});
        };
    }

    pub const paste_result = actions.paste_result;
    pub const process_ai_action = actions.process_ai_action;
    pub const process_ai_custom = actions.process_ai_custom;
    pub const process_text = actions.process_text;
    pub const process_text_stream = actions.process_text_stream;

    pub const summary_state = summaries.summary_state;
    pub const summarize_link = summaries.summarize_link;
    pub const export_summary = summaries.export_summary;

    // ---- built-in models (Settings → Built-in models) ----

    pub const LlmStatus = struct {
        status: llm_models.Status,
        downloading: bool,
        loaded: bool,
    };

    pub fn llm_models_status(arena: std.mem.Allocator) !LlmStatus {
        const d = try llmDirs(arena);
        const st = try llm_models.status(io, arena, d);
        // The context each model was trained for (metadata only): what the
        // context window may be raised to.
        for (st.models) |*m| if (m.path.len > 0) {
            m.ctx_max = llm_helper.trainedCtx(io, m.path);
        };
        for (st.others) |*o| {
            o.ctx_max = llm_helper.trainedCtx(io, o.path);
        }
        return .{
            .status = st,
            .downloading = llm_models.isDownloading(),
            .loaded = local_llm.loaded(),
        };
    }

    /// Progress goes to the Settings window as `ghostpen://llm-download`.
    pub fn llm_download_model(arena: std.mem.Allocator, args: struct { id: []const u8 }) !void {
        const d = try llmDirs(arena);
        const downloads = @import("app_downloads.zig");
        const emit = downloads.Emitter(.llm).progress;
        var status: std.http.Status = .ok;
        const result = llm_models.download(io, gpa, arena, .{ .d = d, .id = args.id, .status_out = &status }, {}, emit);
        return downloads.finish(arena, args.id, status, result, emit);
    }

    pub fn llm_cancel_download(_: std.mem.Allocator) void {
        llm_models.cancelDownload();
    }

    pub fn llm_delete_model(arena: std.mem.Allocator, args: struct { id: []const u8 }) !void {
        local_llm.unload(io); // it may be the loaded one
        const d = try llmDirs(arena);
        llm_models.remove(io, arena, d, args.id) catch |err| return if (err == error.Busy)
            oriel.ipc.fail("Wait for the download to finish (or pause it) first.", .{})
        else
            oriel.ipc.fail("Could not delete the model ({s}).", .{@errorName(err)});
    }

    pub const menu_dismissed = actions.menu_dismissed;
    /// Not async, like cancel_ai: they must run in the page's order.
    pub const menu_request = actions.menu_request;
    pub const cancel_ai = actions.cancel_ai;

    /// Free the built-in model's memory now.
    pub fn llm_unload(_: std.mem.Allocator) void {
        local_llm.unload(io);
    }

    // Updates live in updates.zig.
    pub const app_info = updates.Commands.app_info;
    pub const update_check = updates.Commands.update_check;
    pub const update_install = updates.Commands.update_install;
    pub const update_restart = updates.Commands.update_restart;

    pub fn open_playground(_: std.mem.Allocator) void {
        showWindow("playground", false);
    }

    pub fn open_settings(_: std.mem.Allocator) void {
        showWindow("settings", false);
    }

    /// Start GhostPen again (a window layout change applies at start).
    pub fn restart_app(_: std.mem.Allocator) !void {
        if (comptime builtin.abi.isAndroid()) return oriel.ipc.fail("Not on Android.", .{});
        const exe = self_exe orelse return oriel.ipc.fail("Can't find GhostPen's program to restart it.", .{});
        oriel.updater.restart(io, exe) catch |err| return oriel.ipc.fail("Can't restart: {s}", .{@errorName(err)});
    }

    /// What's running, for Settings → About (and bug reports): versions,
    /// system, CPU, memory, the GPU backend, the window layout and the
    /// on-device engines this build has.
    pub const system_info = system.system_info;
    pub const system_ai_status = system.system_ai_status;
    pub const system_ai_download = system.system_ai_download;

    pub const ui_state = app_windows.ui_state;

    // Captions and dictation live in their own modules.
    pub const open_captions = captions.Commands.open_captions;
    pub const captions_status = captions.Commands.captions_status;
    pub const captions_list_devices = captions.Commands.captions_list_devices;
    pub const captions_start = captions.Commands.captions_start;
    pub const captions_stop = captions.Commands.captions_stop;
    pub const captions_set_click_through = captions.Commands.captions_set_click_through;
    pub const captions_set_translate = captions.Commands.captions_set_translate;
    pub const captions_download_model = captions.Commands.captions_download_model;
    pub const whisper_models_status = captions.Commands.whisper_models_status;
    pub const whisper_download_model = captions.Commands.whisper_download_model;
    pub const whisper_cancel_download = captions.Commands.whisper_cancel_download;
    pub const whisper_delete_model = captions.Commands.whisper_delete_model;
    pub const dictation_list_devices = dictation.Commands.dictation_list_devices;
    pub const dictation_status = dictation.Commands.dictation_status;
    pub const dictation_start = dictation.Commands.dictation_start;
    pub const dictation_stop = dictation.Commands.dictation_stop;
    pub const dictation_cancel = dictation.Commands.dictation_cancel;
    pub const dictation_set_language = dictation.Commands.dictation_set_language;
    pub const dictation_set_proofread = dictation.Commands.dictation_set_proofread;
    pub const captions_set_meeting = captions.Commands.captions_set_meeting;
    pub const research_list_collections = research_ui.Commands.research_list_collections;
    pub const research_list_sources = research_ui.Commands.research_list_sources;
    pub const research_search = research_ui.Commands.research_search;
    pub const research_models_status = research_ui.Commands.research_models_status;
    pub const research_set_vision_profile = research_ui.Commands.research_set_vision_profile;
    pub const research_test_vision = research_ui.Commands.research_test_vision;
    pub const research_set_keep_media = research_ui.Commands.research_set_keep_media;
    pub const research_embedding_status = research_ui.Commands.research_embedding_status;
    pub const research_embed_pending = research_ui.Commands.research_embed_pending;
    pub const research_stop_index = research_ui.Commands.research_stop_index;
    pub const research_read_evidence = research_ui.Commands.research_read_evidence;
    pub const research_image_data = research_ui.Commands.research_image_data;
    pub const research_describe_missing = research_ui.Commands.research_describe_missing;
    pub const research_add_url = research_ui.Commands.research_add_url;
    pub const research_add_file = research_ui.Commands.research_add_file;
    pub const research_add_video = research_ui.Commands.research_add_video;
    pub const research_run_again = research_ui.Commands.research_run_again;
    pub const research_cancel_video = research_ui.Commands.research_cancel_video;
    pub const research_video_active = research_ui.Commands.research_video_active;
    pub const research_frame_file = research_ui.Commands.research_frame_file;
    pub const research_video_helpers = research_ui.Commands.research_video_helpers;
    pub const research_grant = research_ui.Commands.research_grant;
    pub const research_revoke = research_ui.Commands.research_revoke;
    pub const research_mcp_command = research_ui.Commands.research_mcp_command;
    pub const research_chat = research_ui.Commands.research_chat;
    pub const research_ask = research_ui.Commands.research_ask;
    pub const research_ask_stop = research_ui.Commands.research_ask_stop;
    pub const research_delete_answer = research_ui.Commands.research_delete_answer;
    pub const research_topics = research_ui.Commands.research_topics;
    pub const research_add_topic = research_ui.Commands.research_add_topic;
    pub const research_remove_topic = research_ui.Commands.research_remove_topic;
    pub const research_rename_topic = research_ui.Commands.research_rename_topic;
    pub const research_delete_topic = research_ui.Commands.research_delete_topic;
    pub const research_suggest_topics = research_ui.Commands.research_suggest_topics;
    pub const research_set_auto_topics = research_ui.Commands.research_set_auto_topics;

    pub const open_meetings = meetings.Commands.open_meetings;
    pub const meetings_recording_status = captions.Commands.meetings_recording_status;
    pub const meetings_start_recording = captions.Commands.meetings_start_recording;
    pub const meetings_stop_recording = captions.Commands.meetings_stop_recording;
    pub const meetings_list = meetings.Commands.meetings_list;
    pub const meetings_get = meetings.Commands.meetings_get;
    pub const meetings_update = meetings.Commands.meetings_update;
    pub const meetings_save_notes = meetings.Commands.meetings_save_notes;
    pub const meetings_chat_status = meetings.Commands.meetings_chat_status;
    pub const meetings_delete = meetings.Commands.meetings_delete;
    pub const meetings_reprocess = meetings.Commands.meetings_reprocess;
    pub const meetings_stop_transcription = meetings.Commands.meetings_stop_transcription;
    pub const meetings_export = meetings.Commands.meetings_export;
    pub const meetings_open_folder = meetings.Commands.meetings_open_folder;
    pub const meetings_release_audio = meetings.Commands.meetings_release_audio;
    pub const meetings_folder = meetings.Commands.meetings_folder;
    pub const meetings_voices = meetings.Commands.meetings_voices;
    pub const meetings_remember_voice = meetings.Commands.meetings_remember_voice;
    pub const meetings_forget_voice = meetings.Commands.meetings_forget_voice;
    pub const meetings_ask = meetings.Commands.meetings_ask;
};

/// The working selection; when the menu hasn't read one, the clipboard
/// (as the Tauri app does). Runs on a worker thread (clipboard reads block).
// ---- hotkeys, tray, launch flags -------------------------------------------------------

/// Triggers of the registered hotkeys (the registration keeps pointers to them).
var hotkey_arena: std.heap.ArenaAllocator = .init(gpa);

/// (Re)register the three hotkeys; returns the failures ("" when none).
/// No global shortcuts on this desktop (see `Status.hotkeys_unavailable`).
var hotkeys_unavailable: std.atomic.Value(bool) = .init(false);

/// Register the hotkeys; the ones that failed, as text ("" when all
/// did). A desktop without the GlobalShortcuts portal isn't a failure of a
/// hotkey: `hotkeys_unavailable` says so once, and Settings explains it.
fn sameHotkeys(a: Settings, b: Settings) bool {
    const eql = std.mem.eql;
    return eql(u8, a.hotkey, b.hotkey) and eql(u8, a.dictationHotkey, b.dictationHotkey) and eql(u8, a.captionsHotkey, b.captionsHotkey) and
        eql(u8, a.meetingsHotkey, b.meetingsHotkey) and eql(u8, a.summaryHotkey, b.summaryHotkey);
}

fn registerHotkeys(arena: std.mem.Allocator, s: Settings) []const u8 {
    const binds = [_]struct { id: []const u8, trigger: []const u8 }{
        .{ .id = "menu", .trigger = s.hotkey },
        .{ .id = "dictation", .trigger = s.dictationHotkey },
        .{ .id = "captions", .trigger = s.captionsHotkey },
        .{ .id = "meetings", .trigger = s.meetingsHotkey },
        .{ .id = "summary", .trigger = s.summaryHotkey },
    };
    for (binds) |b| _ = oriel.global_shortcut.unregister(b.id);
    _ = hotkey_arena.reset(.retain_capacity);
    var failed: std.ArrayList(u8) = .empty;
    for (binds) |b| {
        if (std.mem.trim(u8, b.trigger, " ").len == 0) continue;
        const trigger = hotkey_arena.allocator().dupe(u8, b.trigger) catch continue;
        oriel.global_shortcut.register(gpa, .{ .id = b.id, .description = b.id, .trigger = trigger }, &onHotkey) catch |err| {
            if (err == error.PortalUnavailable) {
                hotkeys_unavailable.store(true, .release);
                continue;
            }
            failed.print(arena, "{s}{s} ({s}: {s})", .{ if (failed.items.len > 0) "; " else "", b.trigger, b.id, @errorName(err) }) catch {};
        };
    }
    return failed.items;
}

fn onHotkey(id: []const u8) void {
    if (std.mem.eql(u8, id, "menu")) {
        triggerMenuFlow();
    } else if (std.mem.eql(u8, id, "dictation")) {
        dictation.toggle();
    } else if (std.mem.eql(u8, id, "captions")) {
        captions.toggle();
    } else if (std.mem.eql(u8, id, "meetings") or std.mem.eql(u8, id, "summary")) {
        const Open = struct {
            fn run(label: []const u8) void {
                showWindow(label, false);
            }
        };
        App.runOnMain(if (std.mem.eql(u8, id, "meetings")) "meetings" else "summary", Open.run);
    }
}

/// No tray on Android (the app window is the app there).
const has_tray = oriel.tray.available;
var tray: if (has_tray) ?*oriel.tray.Tray else ?*anyopaque = null;

/// The tray glyph as a monochrome template image for macOS: AppKit
/// recolours it for the menu bar's theme itself (black on a light one,
/// white on a dark one). A coloured icon reads as a blob there.
const tray_mono_png = @embedFile("assets/tray-mono.png");

/// The tray glyph with a red dot: a meeting is recording. In colour on
/// macOS too (a template image would lose the red).
const tray_recording_png = @embedFile("assets/tray-recording.png");

/// Linux: the ghost cut out of the app icon, without its dark tile, which
/// vanishes into the dark panels most desktops use (GNOME's even in light
/// mode). Derived from icon.png, as is the recording one.
const tray_dark_png = @embedFile("assets/tray-dark.png");
const tray_recording_dark_png = @embedFile("assets/tray-recording-dark.png");

/// The usual tray icon, set by `setup` (the app's icon is only there in
/// the app's build, not the tests').
var tray_idle_icon: if (has_tray) oriel.tray.Icon else void = if (has_tray) .{ .template_png = tray_mono_png } else {};

fn trayIcon(recording: bool) oriel.tray.Icon {
    if (recording) return .{ .png = if (builtin.os.tag == .linux) tray_recording_dark_png else tray_recording_png };
    return tray_idle_icon;
}

/// Show on the tray icon whether a meeting is recording (any thread: the
/// icon is set on the main one, from the state at that point, so calls
/// that land out of order still end on the right icon).
pub fn refreshTrayIcon() void {
    if (!has_tray) return;
    App.runOnMain({}, struct {
        fn run(_: void) void {
            const t = tray orelse return;
            const recording = meetings.isRecording();
            t.setIcon(trayIcon(recording)) catch |err| log.warn("tray icon: {s}", .{@errorName(err)});
            t.setTooltip(if (recording) "GhostPen: recording a meeting" else "GhostPen") catch {};
        }
    }.run);
}

const Shortcut = enum { trigger, dictate, captions, settings, playground, summary, meetings, research, quit };

const tray_shortcuts = std.StaticStringMap(Shortcut).initComptime(.{
    .{ "show", .trigger },      .{ "dictate", .dictate },       .{ "captions", .captions },
    .{ "settings", .settings }, .{ "playground", .playground }, .{ "summary", .summary },
    .{ "meetings", .meetings }, .{ "research", .research },     .{ "quit", .quit },
});

const launch_shortcuts = std.StaticStringMap(Shortcut).initComptime(.{
    .{ "--trigger", .trigger },   .{ "--voice-input", .dictate },   .{ "--captions", .captions },
    .{ "--settings", .settings }, .{ "--playground", .playground }, .{ "--summary", .summary },
    .{ "--meetings", .meetings }, .{ "--research", .research },
});

fn runShortcut(shortcut: Shortcut, from_tray: bool) void {
    switch (shortcut) {
        .trigger => triggerMenuFlow(),
        .dictate => dictation.toggle(),
        .captions => if (from_tray) captions.open() else captions.toggle(),
        .quit => App.quit(0),
        .settings, .playground, .summary, .meetings, .research => showWindow(@tagName(shortcut), false),
    }
}

fn onTrayMenu(id: []const u8, _: ?bool) void {
    if (tray_shortcuts.get(id)) |shortcut| runShortcut(shortcut, true);
}

/// Apply the flags from the first launch or a later instance.
fn handleArgs(args: []const []const u8) void {
    for (args) |arg| {
        if (launch_shortcuts.get(arg)) |shortcut| runShortcut(shortcut, false);
    }
}

var launch_args: []const []const u8 = &.{};

fn setup() !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const s = try shared.get(io, arena.allocator());

    // The other windows: declared now, created hidden the first time they're
    // shown (each is a web view: a WebKit process and a page load), hidden
    // again when closed.
    const windows = [_]App.WindowOptions{
        .{ .label = "settings", .title = "GhostPen Settings", .url = "index.html#/settings", .width = 540, .height = 680, .visible = false, .hide_on_close = true },
        .{ .label = "playground", .title = "GhostPen Playground", .url = "index.html#/playground", .width = 640, .height = 620, .visible = false, .hide_on_close = true },
        .{ .label = "meetings", .title = "GhostPen Meetings", .url = "index.html#/meetings", .width = 1040, .height = 760, .visible = false, .hide_on_close = true },
        .{ .label = "research", .title = "GhostPen Research", .url = "index.html#/research", .width = 1100, .height = 760, .visible = false, .hide_on_close = true },
        .{ .label = "summary", .title = "GhostPen Summary", .url = "index.html#/summary", .width = 780, .height = 850, .visible = false, .hide_on_close = true },
        // Dictation needs the keyboard immediately for Enter/Esc. On Wayland,
        // a non-focusing layer surface only accepts keys after pointer entry.
        .{ .label = "dictation", .title = "GhostPen Dictation", .url = "index.html#/dictation", .width = 560, .height = 170, .resizable = false, .decorations = false, .visible = false, .transparent = true, .always_on_top = true, .skip_taskbar = true, .placement = .{ .anchor = .bottom, .margin = 64 }, .hide_on_close = true, .focus_on_show = true },
        .{ .label = "captions", .title = "GhostPen Captions", .url = "index.html#/captions", .width = 900, .height = 170, .decorations = false, .visible = false, .transparent = true, .always_on_top = true, .skip_taskbar = true, .placement = .{ .anchor = .bottom, .margin = 64 }, .hide_on_close = true, .focus_on_show = false },
    };
    for (windows) |w| {
        // Single-window mode: the pages live in the app window; only the
        // overlays set to float get windows of their own.
        if (!std.mem.eql(u8, windowFor(w.label), w.label)) continue;
        App.registerWindow(w) catch |err| log.err("window {s}: {s}", .{ w.label, @errorName(err) });
    }

    if (has_tray) setUpTray();

    const failed = registerHotkeys(arena.allocator(), s);
    if (failed.len > 0) log.warn("hotkeys not registered: {s} (bind `ghostpen --trigger` in your desktop instead)", .{failed});
    if (hotkeys_unavailable.load(.acquire)) log.info("this desktop has no global shortcuts (no GlobalShortcuts portal): bind `ghostpen --trigger`, `--voice-input` and `--captions` in it", .{});

    // macOS gates synthetic keystrokes behind Accessibility: ask once (the
    // prompt lists GhostPen; elsewhere this is already granted).
    switch (oriel.permissions.status(.accessibility)) {
        .granted => {},
        .denied => log.info("Accessibility is off for GhostPen: synthetic copy/paste won't work (System Settings → Privacy & Security → Accessibility)", .{}),
        .prompt, .unknown => _ = oriel.permissions.request(.accessibility),
    }

    // Synthetic input available? (Probed off the UI thread: it may talk to the compositor.)
    if (std.Thread.spawn(.{}, probeInput, .{})) |t| t.detach() else |_| {}

    captions.init();
    dictation.init();
    meetings.init();
    // The model service (chat, vision, embeddings, transcription) for other
    // local apps: stt_server.zig, model_server.zig.
    @import("stt_server.zig").maybeStart(io, environ_map);
    updates.init(environ_map);
    // Single-window mode is an app: its window opens at start (`--tray`, the
    // autostart, keeps it in the tray), unless a flag picks the page.
    if (app_windows.isSingle() and !hasArg(launch_args, "--tray") and !hasPageArg(launch_args)) showWindow("main", false);
    handleArgs(launch_args);
}

/// models.free_gpu: the idle built-in model makes room for speech.
fn freeGpuForSpeech(proc_io: std.Io) bool {
    if (!local_llm.loaded() or local_llm.busyNow()) return false;
    local_llm.unload(proc_io);
    return true;
}

fn hasArg(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, flag)) return true;
    return false;
}

/// A flag that opens a page or an overlay (handleArgs shows it).
fn hasPageArg(args: []const []const u8) bool {
    for ([_][]const u8{ "--trigger", "--settings", "--playground", "--summary", "--meetings", "--research", "--captions", "--voice-input" }) |f|
        if (hasArg(args, f)) return true;
    return false;
}

/// The tray icon and its menu (desktop; Android has none).
fn setUpTray() void {
    tray_idle_icon = switch (builtin.os.tag) {
        // macOS: a template image follows the menu bar's light/dark
        // theme without any detection on our side.
        .macos => .{ .template_png = tray_mono_png },
        .linux => .{ .png = tray_dark_png },
        else => .{ .png = app.build.icon.? },
    };
    tray = oriel.tray.Tray.create(gpa, .{
        .id = settings_mod.app_id,
        .title = "GhostPen",
        .tooltip = "GhostPen",
        .icon = trayIcon(false),
        .menu = &.{
            .{ .item = .{ .id = "show", .label = "Show menu" } },
            .{ .item = .{ .id = "dictate", .label = "Dictation" } },
            .{ .item = .{ .id = "captions", .label = "Captions" } },
            .{ .item = .{ .id = "meetings", .label = "Meetings" } },
            .{ .item = .{ .id = "research", .label = "Research" } },
            .{ .item = .{ .id = "summary", .label = "Summarize a link" } },
            .{ .item = .{ .id = "playground", .label = "Playground" } },
            .{ .item = .{ .id = "settings", .label = "Settings" } },
            .separator,
            .{ .item = .{ .id = "quit", .label = "Quit" } },
        },
        .on_menu = onTrayMenu,
        .on_activate = triggerMenuFlow,
    }) catch |err| blk: {
        log.warn("no tray icon ({s}); use the hotkeys or `ghostpen --trigger`", .{@errorName(err)});
        break :blk null;
    };
}

const desktop_services: services.Context = .{
    .io = &io,
    .shared = &shared,
    .environ_map = &environ_map,
    .busy = &busy,
    .ensureMicrophone = &system.ensureMicrophone,
    .windowFor = &windowFor,
    .showWindow = &showWindow,
    .translateText = &actions.translateText,
    .proofread = &actions.proofread,
    .pasteFromWindow = &actions.pasteFromWindow,
    .refreshTrayIcon = &refreshTrayIcon,
    .builtinConfig = &builtinConfig,
    .builtinConfigForModel = &builtinConfigForModel,
    .llmDirs = &llmDirs,
};

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    environ_map = init.environ_map;
    services.context = &desktop_services;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (try runHelper(init, args)) |code| return code;
    // Android: models and voices in the app's storage for large files.
    if (builtin.abi.isAndroid()) {
        if (oriel.paths.appExternal(init.arena.allocator(), .{ .name = "GhostPen" })) |dir| {
            llm_models.android_data_dir = std.fs.path.dirname(dir);
        } else |err| log.warn("no app storage for models: {s}", .{@errorName(err)});
    }
    // The built-in voice (oriel.tts) in <data dir>/GhostPen/tts.
    const tts_ready = tts.setUp(io, gpa, init.arena.allocator(), init.environ_map);
    self_exe = std.process.executablePathAlloc(io, init.arena.allocator()) catch null;
    @import("models.zig").helper_exe = self_exe;
    child_guard.configure(io, init.arena.allocator(), self_exe);
    @import("models.zig").free_gpu = &freeGpuForSpeech;
    ai.local_resolver = &resolveLocal;
    if (oriel.system_ai.available) ai.system_generate = &system.systemGenerate;
    // Whisper models other apps (GhostReel) downloaded are reused.
    if (llmDirs(init.arena.allocator())) |d| {
        @import("models.zig").search_dirs = d.others;
    } else |_| {}
    // `ghostpen say [TEXT...]` (src/say.zig): speak aloud, for scripts and agents.
    if (args.len > 1 and std.mem.eql(u8, args[1], "say")) {
        // The default voice (Settings' `voice`) when speaking here.
        shared.load(io, gpa);
        if (shared.get(io, init.arena.allocator())) |s| tts.setDefaultVoice(s.voice) else |_| {}
        return @import("say.zig").run(io, gpa, init.arena.allocator(), init.environ_map, args[2..], tts_ready);
    }
    if (@import("app_launch.zig").earlyExit(gpa, args, tts_ready)) |code| return code;
    const code = try runDesktop(init, args[1..]);
    // Returning from `main` frees the environment, the arena and `io`, which
    // detached threads (the model service's connections, an update check) may
    // be using: end the process instead. On Android it stays, for the next
    // launch.
    if (!builtin.abi.isAndroid()) std.process.exit(code);
    return code;
}

/// The commands that run before any of the app is set up: the helper
/// programs GhostPen starts itself, `logs` and `research`. Null when
/// `args` is none of them.
fn runHelper(init: std.process.Init, args: []const [:0]const u8) !?u8 {
    if (args.len < 2) return null;
    const command = args[1];
    // Supervise a helper tree before initializing the desktop app.
    if (std.mem.eql(u8, command, child_guard.flag)) {
        const words = try init.arena.allocator().alloc([]const u8, args.len - 2);
        for (words, args[2..]) |*word, arg| word.* = arg;
        return child_guard.main(io, words);
    }
    if (std.mem.eql(u8, command, "logs"))
        return try @import("logs.zig").run(init, args[2..], app.build.id);
    // `ghostpen research …` (src/research_cli.zig): the evidence store and
    // its read-only MCP server. No GUI.
    if (std.mem.eql(u8, command, "research")) {
        const uses_models = args.len > 2 and (std.mem.eql(u8, args[2], "add") or
            std.mem.eql(u8, args[2], "describe") or std.mem.eql(u8, args[2], "add-video"));
        if (uses_models) {
            if (!std.mem.eql(u8, args[2], "add-video")) shared.load(io, gpa);
            self_exe = std.process.executablePathAlloc(io, init.arena.allocator()) catch null;
            child_guard.configure(io, init.arena.allocator(), self_exe);
            @import("models.zig").helper_exe = self_exe;
            ai.local_resolver = &resolveLocal;
        }
        return @import("research_cli.zig").run(init, gpa, @import("ghostpen_build").version, args[2..], research_ui.cli_host);
    }
    // The built-in model runner (started by local_llm.zig): no GUI.
    if (std.mem.eql(u8, command, "--llm-helper"))
        return @import("llm_helper.zig").main(io, gpa, args[2..]);
    // The whisper runner (started by models.zig): no GUI.
    if (std.mem.eql(u8, command, "--whisper-helper"))
        return @import("whisper_helper.zig").main(io, gpa, args[2..]);
    return null;
}

fn runDesktop(init: std.process.Init, args: []const []const u8) !u8 {
    launch_args = args;
    // The reading's own states (downloading, errors in words) go to every window.
    tts.emit = &ttsStateChanged;

    // Test hook: $GHOSTPEN_TEST_AUDIO (16 kHz mono PCM16 WAV) replaces the
    // sound server for captions and dictation.
    if (init.environ_map.get("GHOSTPEN_TEST_AUDIO")) |wav| {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, wav, init.arena.allocator(), .limited(256 << 20));
        @import("models.zig").test_audio = try @import("models.zig").decodeWav(init.arena.allocator(), data);
    }

    // The model service's discovery file goes with the app (a stale one is
    // also ignored: its pid is gone).
    defer @import("model_server.zig").removeDiscovery(io, environ_map);
    // Logoff, shutdown or quit: the process can be killed before `oriel.main`
    // returns, so the deferred cleanup above runs on `terminating` too.
    try oriel.lifecycle.subscribe(onLifecycle);
    // What a video import of an earlier run left behind (a crash, a kill).
    research_ui.videoStartup();
    defer research_ui.videoShutdown();
    // The settings now: the interface mode picks the main window.
    shared.load(io, gpa);
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (shared.get(io, arena.allocator())) |s| {
            app_windows.configure(s);
            tts.setEngine(s.voiceEngine);
            tts.setDefaultVoice(s.voice);
        } else |_| {}
    }
    app_windows.applyPlatformPolicy();
    // Android has one window and no overlays: always single.
    if (builtin.abi.isAndroid()) return runApp(init, app_windows.single_config);
    if (app_windows.isSingle()) return runApp(init, app_windows.single_config);
    return runApp(init, app_windows.windows_config);
}

fn runApp(init: std.process.Init, comptime window: App.WindowOptions) !u8 {
    return oriel.main(init, .{ .commands = Commands, .events = Events }, .{
        .app = app.build,
        .window = window,
        .setup = &setup,
        .on_second_instance = &handleArgs,
    });
}

fn onLifecycle(event: oriel.lifecycle.Event) void {
    if (event != .terminating) return;
    @import("model_server.zig").removeDiscovery(io, environ_map);
    // A video import ends with the app: its download is killed and its
    // job folder deleted before the process goes.
    research_ui.videoShutdown();
}

test "commands that read the clipboard run on a worker" {
    // On the main thread `oriel.clipboard.readText` is error.WouldBlockMainThread.
    for ([_][]const u8{ "clipboard_text", "get_selection", "menu_dismissed" }) |name| {
        var on_worker = false;
        inline for (Commands.async_commands) |async_name| {
            on_worker = on_worker or std.mem.eql(u8, async_name, name);
        }
        try std.testing.expect(on_worker);
    }
}
