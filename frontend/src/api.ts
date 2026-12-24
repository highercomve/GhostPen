// Wrappers over the Zig commands (src/main.zig). The command names, arguments
// and results are the same as the Tauri version's, so the components didn't
// change. The types below mirror the Zig structs (src/oriel.ts, generated
// from them, has the exact ones).
import { orielWindow } from "./oriel";
import { listen } from "./events";
import { singleWindow } from "./mode";

const invoke = <T>(cmd: string, args?: unknown): Promise<T> => window.oriel.invoke(cmd, args ?? null) as Promise<T>;

// ---- types (mirror the Rust DTOs) ----------------------------------------------------

export interface Profile {
  id: string;
  name: string;
  /** "openai" (an OpenAI-compatible endpoint) or "local" (built-in: GhostPen runs the model itself). */
  provider?: "openai" | "local" | "system";
  baseUrl: string;
  apiKey: string;
  model: string;
  temperature: number;
}

export interface CustomAction {
  id: string;
  label: string;
  prompt: string;
  model: string; // "" = use active profile's model
}

export interface CaptionsSettings {
  /** A floating bar (off, in single-window mode: a page of the app window). */
  float: boolean;
  model: string;
  language: string;
  whisperTranslate: boolean;
  aiTranslate: boolean;
  targetLang: string;
  chunkSeconds: number;
  device: string;
  fontSize: number;
}

export interface OcrSettings {
  maxDimension: number;
  systemPrompt: string;
  modelOverride: string;
}

export interface Settings {
  hotkey: string;
  dictationHotkey: string;
  captionsHotkey: string;
  /** Open the Meetings / Summary windows ("" = unbound). */
  meetingsHotkey?: string;
  summaryHotkey?: string;
  activeProfileId: string;
  profiles: Profile[];
  forceSynthetic: boolean;
  restoreDelayMs: number;
  /** After a menu action: paste over the selection, or show it in the menu. */
  afterAction?: "paste" | "show";
  customActions: CustomAction[];
  ocr: OcrSettings;
  captions: CaptionsSettings;
  dictation: DictationSettings;
  meetings?: MeetingsSettings;
  localLlm: LocalLlmSettings;
  /** Where the model & speech service listens (other local apps). */
  server?: ServerSettings;
  /** Check for updates in the background and install them where possible. */
  autoUpdate: boolean;
  /** "windows" or "single" (applies on the next start). */
  interfaceMode: "windows" | "single";
  /** Who reads aloud: "auto", "kokoro" or "system" (the device's voices, Android). */
  voiceEngine?: "auto" | "kokoro" | "system";
}

/** Meeting mode (MEETINGS.md): captions that record, keep and proofread. */
export interface MeetingsSettings {
  /** Captions start in meeting mode. */
  enabled: boolean;
  /** Where meetings are saved ("" = Documents/GhostPen/Meetings). */
  dir: string;
  /** Record the microphone too (the dictation microphone), as "Me". */
  mic: boolean;
  /** Proofread the transcript with the active profile when saving. */
  proofread: boolean;
  /** Summarize it too when saving (else from the Meetings window). */
  summary?: boolean;
  /** Tell the others apart by voice when saving (speaker model downloaded on first use). */
  speakers?: boolean;
  /** The speaker model ("" = the default). */
  speakerModel?: string;
  /** How many people besides you, when known (0 = find out). */
  expectedSpeakers?: number;
  /** Label speakers live in the captions too. */
  liveSpeakers?: boolean;
}

/** The model & speech service (built-in models and transcription, one endpoint). */
export interface ServerSettings {
  /** 127.0.0.1 = this machine only; 0.0.0.0 = reachable from the network. */
  host: string;
  port: number;
  /** Context window (tokens) for other apps' chat requests; 0 = the built-in model's setting. */
  ctxTokens?: number;
}

/** The built-in runner ("Built-in" profiles). */
export interface LocalLlmSettings {
  ctxTokens: number;
  gpu: boolean;
  /** MoE models: share of expert weights kept in system RAM, % of blocks (0 = all on the GPU). */
  moePct: number;
  idleMinutes: number;
  /** How other apps' requests to the model service sample unless they set their own. */
  temperature: number;
  topP: number;
  topK: number;
  minP: number;
  presencePenalty: number;
  frequencyPenalty: number;
  repeatPenalty: number;
}

export const isLocal = (p: Profile | undefined) => p?.provider === "local";
/** The device's own model (Gemini Nano on Android). */
export const isSystem = (p: Profile | undefined) => p?.provider === "system";

export interface SystemAiStatus {
  /** Built with it (Android). */
  built: boolean;
  state: "available" | "downloadable" | "downloading" | "unavailable";
  reason: string;
}
export const systemAiStatus = () => invoke<SystemAiStatus>("system_ai_status");
export const systemAiDownload = () => invoke<void>("system_ai_download");

export type SelectionInfo =
  | { kind: "empty" }
  /** `from_clipboard`: nothing was selected, this was on the clipboard before. */
  | { kind: "text"; text: string; from_clipboard?: boolean }
  | { kind: "image"; preview: string; width: number; height: number };

export interface CaptionsStatus {
  available: boolean;
  running: boolean;
  model_ready: boolean;
  model: string;
  /** Whether AI translation is currently on (mirrors settings.captions.aiTranslate). */
  translate: boolean;
  /** Target language for AI translation, for the overlay toggle label. */
  target_lang: string;
  /** Meeting mode for the next start. */
  meeting: boolean;
  /** The meeting being recorded, if any. */
  recording: { id: string; seconds: number } | null;
}

/** Payload of the `ghostpen://caption` event. */
export interface Caption {
  text: string;
  translated: boolean;
  /** "me" for the microphone in meeting mode, a speaker id once recognised, else "". */
  speaker?: string;
  /** The speaker's name to show ("" = none). */
  name?: string;
}

export interface Status {
  session: string;
  clipboard_backend: string;
  input_available: boolean;
  manual_mode: boolean;
  active_profile: string;
  active_model: string;
  /** No global shortcuts on this desktop: the commands are bound in it instead. */
  hotkeys_unavailable: boolean;
}

export interface ProcessResult {
  output: string;
  pasted: boolean;
  manual: boolean;
  /** Shown in the menu instead of pasted (Shift+action, or Settings). */
  shown?: boolean;
}

// ---- command wrappers ----------------------------------------------------------------

export const getSettings = () => invoke<Settings>("get_settings");
export const saveSettings = (settings: Settings) =>
  invoke<void>("save_settings", { settings });
export const fetchModels = (baseUrl: string, apiKey: string) =>
  invoke<string[]>("fetch_models", { baseUrl, apiKey });
export const getStatus = () => invoke<Status>("get_status");
export const getSelection = () => invoke<SelectionInfo>("get_selection");
export const extractImageText = (request: number) => invoke<string>("extract_image_text", { request });
export const copyText = (text: string) => invoke<void>("copy_text", { text });
/** Paste a result that was shown (not pasted) in the menu: clipboard + Ctrl+V into the app underneath. */
export const pasteResult = (text: string) => invoke<ProcessResult>("paste_result", { text });

// ---- built-in voice (oriel.tts, Kokoro) ------------------------------------------------

/** What a reading is doing: oriel.tts's "tts:state" ("loading" shows as
 *  "generating"), GhostPen's "downloading" before a first reading, and the
 *  download's progress (0–1) from "tts:download". */
export interface TtsState {
  phase: "idle" | "downloading" | "generating" | "playing" | "error";
  message: string;
  progress: number;
  voice: string;
}
interface TtsStateEvent { phase: string; message: string; voice: string }
/** Payload of "tts:download" (`done_mb == total_mb` at the end). */
export interface TtsDownload { id: string; done_mb: number; total_mb: number }

const voicePhase = (p: string): TtsState["phase"] =>
  p === "loading" ? "generating" : (["idle", "downloading", "generating", "playing", "error"].includes(p) ? p : "idle") as TtsState["phase"];
export const toTtsState = (s: TtsStateEvent, progress = 0): TtsState => ({ phase: voicePhase(s.phase), message: s.message, voice: s.voice, progress });

/** Follow the voice: `cb` gets every state change and download step. */
export function listenVoice(cb: (s: TtsState) => void): Promise<() => void> {
  let last: TtsState = { phase: "idle", message: "", progress: 0, voice: "" };
  const unState = listen<TtsStateEvent>("tts:state", (e) => cb((last = toTtsState(e.payload))));
  const unDownload = listen<TtsDownload>("tts:download", (e) => {
    if (last.phase !== "downloading" || e.payload.total_mb <= 0) return;
    cb((last = { ...last, progress: Math.min(1, e.payload.done_mb / e.payload.total_mb) }));
  });
  return Promise.all([unState, unDownload]).then(([a, b]) => () => { a(); b(); });
}

export const ttsState = () => invoke<TtsStateEvent>("tts_state").then((s) => toTtsState(s));
/** Load the voice ahead of a reading (nothing when it isn't downloaded). */
export const ttsWarmUp = (lang = "") => invoke<void>("tts_warm_up", { lang });
/** Settings → Voices: the models, voices, phoneme data and where it runs. */
export const ttsCatalog = () => invoke<TtsCatalog>("tts_catalog");
/** A model or voice; resolves when it's in place, progress as "tts:download". */
export const ttsDownload = (id: string) => invoke<void>("tts_download", { id });
export const ttsDelete = (id: string) => invoke<void>("tts_delete", { id });

export interface TtsCatalogEntry {
  id: string;
  label: string;
  /** Voices: the espeak language they read ("" for models). */
  lang?: string;
  note?: string;
  size: number;
  downloaded: boolean;
}
export interface TtsCatalog {
  models: TtsCatalogEntry[];
  voices: TtsCatalogEntry[];
  espeak_ready: boolean;
  espeak_source: string;
  /** "CPU", "Vulkan0", "CUDA0"… (the loaded model's, else the GPU ggml found). */
  backend: string;
  gpu: string | null;
  /** The model or voice downloading now, "" when none. */
  downloading: string;
  phase: string;
}
/** Read text through the built-in voice (`lang`: an espeak language like "en-us"
 *  or a translate target like "French"; a second call replaces the running one). */
export const ttsSpeak = (text: string, lang = "", voice = "", model = "") =>
  invoke<void>("tts_speak", { text, lang, voice, model });
export const ttsStop = () => invoke<void>("tts_stop");
export type Level = "subtle" | "balanced" | "strong";
export const LEVELS: Level[] = ["subtle", "balanced", "strong"];

export const processAiAction = (action: string, targetLang: string | null, level: Level, show: boolean, request: number) =>
  invoke<ProcessResult>("process_ai_action", { action, targetLang, level, show, request });
/** Freeform instruction (menu prompt bar) applied to the selection, pasted back like an action. */
export const processAiCustom = (instruction: string, show: boolean, request: number) =>
  invoke<ProcessResult>("process_ai_custom", { instruction, show, request });
/** Reads the URL, summarizes it and opens the summary window (the answer streams there).
 *  `level` is the summary's depth (web_page.Level): "brief", "standard" or "detailed".
 *  `thinking` requests exposed model thinking for this run. */
export const summarizeLink = (url: string, level?: string, thinking = false) => invoke<void>("summarize_link", { url, level, thinking });
/** The summarize-link flow's state: for the summary window's page to pick up what
 * it missed while loading (its listeners attach after the first events). */
export interface SummaryState {
  state: string;
  title: string;
  chars: number;
  message: string;
  markdown: string;
  thinking: string;
  thinking_requested: boolean;
  revision: number;
  /** The page's readable text: the read-aloud's whole-page source. */
  page_text?: string;
}
export interface SummaryDelta {
  channel: "answer" | "thinking";
  text: string;
  revision: number;
}
export type SummaryStatus = Pick<SummaryState, "state" | "title" | "chars" | "message" | "revision" | "page_text" | "thinking_requested">;
export const summaryState = () => invoke<SummaryState>("summary_state");
/** Save the summary through a save dialog, as Markdown or as a typeset PDF
 *  (the diagrams rasterize in). Resolves with an "Exported…" phrase; ""
 *  is the user backing out. */
export const exportSummary = (title: string, markdown: string, images: ExportDiagram[], format: "markdown" | "pdf") =>
  invoke<string>("export_summary", { title, markdown, images, format });
/** One rendered Mermaid diagram in the PDF export (the fence's source is its key). */
export interface ExportDiagram {
  key: string;
  jpeg: string;
  width: number;
  height: number;
}
/** The clipboard's text, when there is any (the summary window's prefill). */
export const clipboardText = () => invoke<string>("clipboard_text");
/** Playground: transform text directly, no clipboard involved. */
export const processText = (action: string, targetLang: string | null, level: Level, text: string) =>
  invoke<string>("process_text", { action, targetLang, level, text });
/** Streaming variant: emits ghostpen://chunk / ::done / ::error events.
 *  `instruction` (the prompt bar) replaces the action with a freeform one. */
export const processTextStream = (action: string, targetLang: string | null, level: Level, text: string, instruction?: string) =>
  invoke<void>("process_text_stream", { action, targetLang, level, text, instruction: instruction ?? null });
export const openPlayground = () => invoke<void>("open_playground");
/** Hide the window this page runs in (Oriel: the window API, no command).
 *  In the single app window a page doesn't hide the app: nothing happens. */
export const hideWindow = (): Promise<void> => (singleWindow ? Promise.resolve() : orielWindow.current().hide());
/** Close the menu without pasting: the clipboard gets back what it held before the trigger. */
export const dismissMenu = (): Promise<void> => {
  invoke<void>("menu_dismissed").catch((e) => console.warn("menu_dismissed:", e));
  return hideWindow().catch((e) => console.warn("hide the menu:", e));
};

/** The window the page runs in (ui_state in main.zig). */
export interface UiState {
  single: boolean;
  android: boolean;
  /** The page the app window should show ("/settings", …). */
  route: string;
  float_captions: boolean;
  float_dictation: boolean;
}
export const uiState = () => invoke<UiState>("ui_state");
export const openSettings = () => invoke<void>("open_settings");

// ---- captions (ADR-008) --------------------------------------------------------------

export const openCaptions = () => invoke<void>("open_captions");
export const captionsStatus = () => invoke<CaptionsStatus>("captions_status");
/** An audio source: `name` goes in the settings, `label` is shown. */
export interface AudioDevice {
  name: string;
  label: string;
  /** System audio (what the speakers play), not a microphone. */
  monitor: boolean;
}

export const captionsListDevices = () => invoke<AudioDevice[]>("captions_list_devices");
/** Start capturing + transcribing; resolves to the capture device name. */
export const captionsStart = () => invoke<string>("captions_start");
export const captionsStop = () => invoke<void>("captions_stop");
export const captionsSetClickThrough = (enable: boolean) =>
  invoke<void>("captions_set_click_through", { enable });
/** Toggle AI translation live (persists to settings; takes effect on the next chunk). */
export const captionsSetTranslate = (enable: boolean) =>
  invoke<void>("captions_set_translate", { enable });
/** Meeting mode for the next start (persists to settings). */
export const captionsSetMeeting = (enable: boolean) => invoke<void>("captions_set_meeting", { enable });
/** Download the configured (or a specific) whisper model. May take a while (~140MB for base). */
export const captionsDownloadModel = (model?: string) =>
  invoke<void>("captions_download_model", { model: model ?? null });

// ---- dictation (ADR-009) --------------------------------------------------------------

/** Dictation shares the whisper model with captions (`settings.captions.model`). */
export interface DictationSettings {
  /** A floating panel (off, in single-window mode: a page of the app window). */
  float: boolean;
  /** "auto" (Android: the device's recognizer when there is one), "whisper" or "system". */
  engine?: "auto" | "whisper" | "system";
  language: string;
  proofread: boolean;
  device: string;
  /** Paste at the cursor when finished (off: copy only). */
  paste?: boolean;
}

export interface DictationStatus {
  model_ready: boolean;
  model: string;
  proofread: boolean;
  /** Spoken language ("auto" or an ISO code) — mirrors settings.dictation.language. */
  language: string;
  /** A session is listening (the overlay may have missed its start event). */
  listening?: boolean;
}

/** Payload of the `ghostpen://dictation` event. */
export interface DictationUpdate {
  text: string;
  /** listening | transcribing | proofreading | done | cancelled | error */
  state: string;
  /** An error that kept the dictation: `text` is the dictated text (to copy), this says what failed. */
  message?: string;
}

/** Microphone candidates for the Settings picker (no monitor/loopback sources). */
export const dictationListDevices = () => invoke<AudioDevice[]>("dictation_list_devices");
export const dictationStatus = () => invoke<DictationStatus>("dictation_status");
/** Start listening; resolves to the capture device name. */
export const dictationStart = () => invoke<string>("dictation_start");
/** Stop & finalize (transcribe → proofread → paste); progress streams via events. */
export const dictationStop = () => invoke<void>("dictation_stop");
/** Discard the captured audio and hide the overlay. */
export const dictationCancel = () => invoke<void>("dictation_cancel");
/** Set the spoken language (persists; a running session picks it up on the next pass). */
export const dictationSetLanguage = (language: string) =>
  invoke<void>("dictation_set_language", { language });
/** Toggle AI proofread live (persists; a running session picks it up before the AI call). */
export const dictationSetProofread = (enabled: boolean) =>
  invoke<void>("dictation_set_proofread", { enabled });

// ---- speech (whisper) models: Settings → Speech models ---------------------------------

export interface WhisperModelState {
  id: string;
  size: number;
  speed: number;
  accuracy: number;
  note: string;
  /** Where it is ("" = not downloaded). */
  path: string;
  /** Found in another app's folder (reused; not removable here). */
  external: boolean;
  /** Bytes of an interrupted download (resumable). */
  partial: number;
}
export interface WhisperLocalFile {
  id: string;
  path: string;
  size: number;
  external: boolean;
}
export interface WhisperStatus {
  status: { models: WhisperModelState[]; others: WhisperLocalFile[] };
  downloading: boolean;
}
export const whisperModelsStatus = () => invoke<WhisperStatus>("whisper_models_status");
/** Resolves when done; progress arrives as `ghostpen://whisper-download` (an LlmProgress). */
export const whisperDownloadModel = (id: string) => invoke<void>("whisper_download_model", { id });
export const whisperCancelDownload = () => invoke<void>("whisper_cancel_download");
export const whisperDeleteModel = (id: string) => invoke<void>("whisper_delete_model", { id });

/** Compact bar meter like "▰▰▰▱▱" for a 1–5 score. */
export const scoreMeter = (n: number) => "▰".repeat(n) + "▱".repeat(5 - n);

// Whisper source-language codes (subset; "auto" detects).
export const CAPTION_LANGUAGES = [
  "auto", "en", "es", "fr", "de", "it", "pt", "nl", "zh", "ja", "ko", "ru", "ar",
];

// ---- presets (Settings UI starting points) -------------------------------------------

export interface Preset {
  name: string;
  baseUrl: string;
  keyNeeded: boolean;
  exampleModel: string;
}

export const PRESETS: Preset[] = [
  { name: "Ollama (local)", baseUrl: "http://localhost:11434/v1", keyNeeded: false, exampleModel: "gemma4:e4b" },
  { name: "LM Studio", baseUrl: "http://localhost:1234/v1", keyNeeded: false, exampleModel: "" },
  { name: "OpenAI", baseUrl: "https://api.openai.com/v1", keyNeeded: true, exampleModel: "gpt-4o-mini" },
  { name: "OpenRouter", baseUrl: "https://openrouter.ai/api/v1", keyNeeded: true, exampleModel: "google/gemma-3-27b-it" },
  { name: "Groq", baseUrl: "https://api.groq.com/openai/v1", keyNeeded: true, exampleModel: "llama-3.3-70b-versatile" },
  { name: "Custom", baseUrl: "", keyNeeded: false, exampleModel: "" },
];

export const TRANSLATE_LANGUAGES = [
  "English", "Spanish", "French", "German", "Italian", "Portuguese",
  "Dutch", "Chinese", "Japanese", "Korean", "Russian", "Arabic",
];

// ---- built-in models (GhostPen runs them) -----------------------------------------------------

export interface LlmModel {
  id: string;
  name: string;
  file: string;
  size: number;
  speed: number;
  quality: number;
  note: string;
  /** Where it is ("" = not downloaded). */
  path: string;
  /** Found in another app's folder (LM Studio, GhostReel): reused, not removable here. */
  external: boolean;
  /** Bytes of an interrupted download. */
  partial: number;
  /** It has an image projector (mmproj) to download. */
  vision_available: boolean;
  projector_size: number;
  /** The projector is there: it reads images (Extract Text). */
  vision: boolean;
  /** The context the model was trained for (0 = unknown): the window's maximum. */
  ctx_max: number;
}

/** A GGUF found on disk that isn't in the catalog (id = "file:<path>"). */
export interface LlmLocalFile {
  id: string;
  name: string;
  path: string;
  size: number;
  /** An mmproj next to it: it reads images. */
  vision: boolean;
  /** The context the model was trained for (0 = unknown). */
  ctx_max: number;
}

export interface LlmStatus {
  status: { dir: string; models: LlmModel[]; others: LlmLocalFile[] };
  downloading: boolean;
  loaded: boolean;
}

/** Payload of `ghostpen://llm-download`. */
export interface LlmProgress {
  id: string;
  state: "downloading" | "verifying" | "done" | "cancelled" | "error";
  done: number;
  total: number;
  message: string;
}

/** Stop the running request (built-in model only). */
/** The number the menu's next request passes along: `cancelAi` ends the requests with an earlier one. */
export const menuRequest = () => invoke<number>("menu_request");
export const cancelAi = (scope: "menu" | "summary" = "menu") => invoke<void>("cancel_ai", { scope });
export const llmModelsStatus = () => invoke<LlmStatus>("llm_models_status");
/** Resolves when the download finishes; progress arrives as `ghostpen://llm-download`. */
export const llmDownloadModel = (id: string) => invoke<void>("llm_download_model", { id });
export const llmCancelDownload = () => invoke<void>("llm_cancel_download");
export const llmDeleteModel = (id: string) => invoke<void>("llm_delete_model", { id });
/** Free the loaded model's memory now. */
export const llmUnload = () => invoke<void>("llm_unload");

export const formatBytes = (n: number) =>
  n >= 1e9 ? `${(n / 1e9).toFixed(1)} GB` : `${Math.max(1, Math.round(n / 1e6))} MB`;

/** The paste shortcut as the user types it: ⌘V on macOS, Ctrl+V elsewhere. */
export const PASTE_KEYS = /mac|iphone|ipad/i.test(navigator.platform || navigator.userAgent) ? "⌘V" : "Ctrl+V";

// ---- about & updates ------------------------------------------------------------------

/** What's running (Settings → About; system_info in main.zig). */
export interface SystemInfo {
  version: string;
  oriel: string;
  os: string;
  os_version: string;
  device: string;
  arch: string;
  abi: string;
  build: string;
  cpus: number;
  memory_mb: number;
  gpu: string;
  layout: "single" | "windows";
  session: string;
  system_ai: boolean;
  system_voice: boolean;
  speech_recognition: boolean;
}
export const systemInfo = () => invoke<SystemInfo>("system_info");
/** Start GhostPen again (desktop). */
export const restartApp = () => invoke<void>("restart_app");

export interface AppInfo {
  version: string;
  /** windows | appimage | macos_app | package | source */
  install_kind: string;
  /** GhostPen can replace itself (else: package manager or a new download). */
  can_install: boolean;
  releases_url: string;
  /** An update is installed and applies on restart. */
  installed_version: string | null;
}

export interface UpdateCheck {
  available: boolean;
  version: string | null;
  can_install: boolean;
  installed: boolean;
  releases_url: string;
}

export interface UpdateProgress {
  downloaded: number;
  total: number | null;
}

export const appInfo = () => invoke<AppInfo>("app_info");
export const updateCheck = () => invoke<UpdateCheck>("update_check");
/** Download and install; progress arrives as `ghostpen://update-progress`. */
export const updateInstall = () => invoke<void>("update_install");
export const updateRestart = () => invoke<void>("update_restart");

// ---- meetings (MEETINGS.md, src/meetings.zig) ------------------------------------------------

export interface MeetingSpeaker {
  id: string;
  name: string;
  /** A known voice this speaker was matched to or saved as ("" = none). */
  voice?: string;
  /** The speaker's voice (embedding centroid); empty until speakers are found by voice. */
  embedding?: number[];
}

export interface MeetingWord {
  start: number;
  end: number;
  text: string;
}

export interface MeetingSegment {
  /** Seconds from the start of the recording. */
  start: number;
  end: number;
  speaker: string;
  text: string;
  /** Each word and when it's said (the transcript's lines; not the clean text). */
  words?: MeetingWord[];
}

export type MeetingState = "recording" | "saving" | "transcribing" | "diarizing" | "proofreading" | "summarizing" | "asking" | "ready" | "error";

/** A question about the meeting and its answer. */
export interface MeetingNote {
  id: string;
  prompt: string;
  /** Markdown ("" while being answered). */
  answer: string;
  /** Milliseconds since the epoch. */
  askedAt: number;
  stats?: MeetingChatStats | null;
}

export interface MeetingChatStats {
  model: string; backend: string; contextTokens: number;
  elapsedMs: number; queueMs: number; conversationMs: number; loadMs: number;
  prefillMs: number | null; generationMs: number | null;
  promptTokens: number | null; evaluatedTokens: number | null; cachedTokens: number | null; generatedTokens: number | null;
  firstTokenMs: number | null; requests: number;
}
export interface MeetingChatProgress {
  id: string; prompt: string;
  stage: "loading_conversation" | "waiting" | "loading_model" | "prefilling" | "generating" | "complete";
  stats: MeetingChatStats;
  prefilledTokens: number | null; prefillTotalTokens: number | null;
  part: number; parts: number;
}

export interface Meeting {
  version: number;
  title: string;
  titleEdited: boolean;
  startedAt: number;
  startedLocal: string;
  durationMs: number;
  state: MeetingState;
  message: string;
  mic: boolean;
  language: string;
  model: string;
  /** The embedding space of the speakers' voices ("" = not found by voice). */
  voiceFamily?: string;
  speakers: MeetingSpeaker[];
  segments: MeetingSegment[];
  /** The proofread text, one entry per speaker turn. */
  final: MeetingSegment[];
  /** The AI summary (Markdown; "" until asked for). */
  summary?: string;
  /** The user's own questions and their answers, oldest first. */
  notes?: MeetingNote[];
}

export interface MeetingSummary {
  id: string;
  title: string;
  startedAt: number;
  startedLocal: string;
  durationMs: number;
  state: MeetingState;
  speakers: number;
  preview: string;
}

export interface MeetingDetail {
  id: string;
  meeting: Meeting;
  /** The audio's URL (127.0.0.1 media server); "" while recording. */
  audio: string;
  folder: string;
  /** Being recorded or processed: not editable yet. */
  busy: boolean;
  /** Personal Markdown notes, independent of AI questions and answers. */
  personalNotes?: string;
}

/** Payload of `ghostpen://meeting`: the save pipeline's progress (0–1 within the state). */
export interface MeetingProgress {
  id: string;
  state: MeetingState;
  progress: number;
  message: string;
}

export type MeetingEdit = Partial<Pick<Meeting, "title" | "speakers" | "segments" | "final" | "notes">>;
export type MeetingExport = "transcript" | "final" | "srt" | "text" | "summary";

export const openMeetings = () => invoke<void>("open_meetings");
export interface MeetingRecordingStatus {
  starting: boolean;
  stopping: boolean;
  captions_running: boolean;
  recording: { id: string; seconds: number } | null;
}
export const meetingsRecordingStatus = () => invoke<MeetingRecordingStatus>("meetings_recording_status");
export const meetingsStartRecording = () => invoke<MeetingRecordingStatus["recording"]>("meetings_start_recording");
export const meetingsStopRecording = () => invoke<void>("meetings_stop_recording");
export const meetingsList = (query = "") => invoke<MeetingSummary[]>("meetings_list", { query });
export const meetingsGet = (id: string) => invoke<MeetingDetail>("meetings_get", { id });
export const meetingsUpdate = (id: string, edit: MeetingEdit) => invoke<Meeting>("meetings_update", { id, ...edit });
export const meetingsSaveNotes = (id: string, text: string) => invoke<void>("meetings_save_notes", { id, text });
export const meetingsChatStatus = (id: string) => invoke<MeetingChatProgress | null>("meetings_chat_status", { id });
export const meetingsDelete = (id: string) => invoke<void>("meetings_delete", { id });
/** Run a step again: "transcribe" (and what follows), "speakers" or "proofread". */
export const meetingsStopTranscription = (id: string) => invoke<boolean>("meetings_stop_transcription", { id });
export const meetingsReprocess = (id: string, step: "transcribe" | "speakers" | "proofread" | "summary") =>
  invoke<void>("meetings_reprocess", { id, step });
/** Ask about a meeting; the answer is saved with it (`note`: replace that answer). */
export const meetingsAsk = (id: string, prompt: string, note = "") => invoke<void>("meetings_ask", { id, prompt, note });
export const meetingsExport = (id: string, format: MeetingExport) => invoke<string>("meetings_export", { id, format });
/** Open a meeting's folder (or, without an id, the meetings folder) in the file manager. */
export const meetingsOpenFolder = (id = "") => invoke<void>("meetings_open_folder", { id });
/** Stop serving the recordings (the window was hidden). */
export const meetingsReleaseAudio = () => invoke<void>("meetings_release_audio");
export const meetingsFolder = () => invoke<string>("meetings_folder");

export interface KnownVoice {
  name: string;
  /** How many meetings taught it. */
  meetings: number;
  family: string;
}
export const meetingsVoices = () => invoke<KnownVoice[]>("meetings_voices");
/** Remember a speaker's voice under their name: later meetings label them by it. */
export const meetingsRememberVoice = (id: string, speaker: string) => invoke<Meeting>("meetings_remember_voice", { id, speaker });
export const meetingsForgetVoice = (name: string) => invoke<void>("meetings_forget_voice", { name });

// ---- Research library ----------------------------------------------------

export type ResearchKind = "heading" | "paragraph" | "list" | "code" | "image" | "transcript" | "frame" | "subtitle";
export type ResearchProvenance = "original" | "generated" | "automated";

interface ResearchMedia {
  kind: ResearchKind;
  provenance: ResearchProvenance;
  start_ms: number | null;
  end_ms: number | null;
  speaker: string;
  media: string;
  alt: string;
}
export interface ResearchCollection {
  id: number;
  name: string;
  granted: boolean;
  sources: number;
}
export interface ResearchSource {
  source: {
    source_id: number;
    title: string;
    canonical_url: string;
    final_url: string;
    revision_id: number;
    captured_at: number;
    evidence_count: number;
  };
  first_evidence_id: number;
  video: boolean;
  topics: ResearchTopic[];
  /** Where running it again saves. */
  collection: string;
}
export interface ResearchTopic { id: number; name: string; sources: number }
export interface ResearchTopicsProgress { source_id: number; stage: "finding" | "done" | "failed"; message: string | null }
interface ResearchCitation extends ResearchMedia {
  source_id: number;
  source_title: string;
  final_url: string;
  revision_id: number;
  evidence_id: number;
  heading: string;
  anchor: string;
}
export interface ResearchHit extends ResearchMedia {
  citation: ResearchCitation;
  ordinal: number;
  snippet: string;
}
export interface ResearchBlock extends ResearchMedia {
  evidence_id: number;
  ordinal: number;
  text: string;
}
export interface ResearchEvidence extends ResearchMedia {
  citation: ResearchCitation;
  ordinal: number;
  text: string;
  captured_at: number;
  current: boolean;
  before: ResearchBlock[];
  after: ResearchBlock[];
}
export interface ResearchPublished {
  title: string;
  first_evidence_id: number;
  source_id: number;
  evidence_count: number;
  new_revision: boolean;
  skipped_images?: { figure: number; reason: string }[];
}
export interface ResearchClient {
  command_line: string;
  executable: string;
  args: string[];
  database_override: string | null;
}
export type ResearchSearchMode = "auto" | "keyword" | "hybrid";
export interface ResearchSearchResult {
  hits: ResearchHit[];
  search_mode: Exclude<ResearchSearchMode, "auto">;
  fallback: string | null;
}
export interface ResearchModelsStatus {
  vision_profiles: { id: string; name: string; model: string; service: string; remote: boolean }[];
  vision_profile: string;
  keep_media: boolean;
  auto_topics: boolean;
  embedding_model: string;
}
export const researchModelsStatus = () => invoke<ResearchModelsStatus>("research_models_status");
export const researchSetVisionProfile = (profile_id: string) =>
  invoke<void>("research_set_vision_profile", { profile_id });
export const researchTestVision = (profile_id: string) =>
  invoke<string>("research_test_vision", { profile_id });
export const researchSetKeepMedia = (keep: boolean) =>
  invoke<void>("research_set_keep_media", { keep });
export const researchSetAutoTopics = (on: boolean) => invoke<void>("research_set_auto_topics", { on });
export const researchTopics = () => invoke<ResearchTopic[]>("research_topics");
export const researchAddTopic = (source_id: number, name: string) => invoke<void>("research_add_topic", { source_id, name });
export const researchRemoveTopic = (source_id: number, topic_id: number) => invoke<void>("research_remove_topic", { source_id, topic_id });
/** Into another topic's name merges the two. The id of the one that stays. */
export const researchRenameTopic = (topic_id: number, name: string) => invoke<number>("research_rename_topic", { topic_id, name });
export const researchDeleteTopic = (topic_id: number) => invoke<void>("research_delete_topic", { topic_id });
/** Returns at once; the end comes as `ghostpen://research-topics`. */
export const researchSuggestTopics = (source_id: number) => invoke<void>("research_suggest_topics", { source_id });
export interface ResearchEmbeddingStatus {
  service: "ready" | "not_downloaded" | "service_not_running" | "unavailable";
  embedded: number;
  pending: number;
  reason: string | null;
}
export interface ResearchProgress {
  job_id: string;
  stage: "reading" | "describing_images" | "saving" | "embedding" | "ready" | "keyword_only";
  reason: string | null;
  published: ResearchPublished | null;
  image_index: number | null;
  image_total: number | null;
}
export const researchListCollections = () => invoke<ResearchCollection[]>("research_list_collections");
export const researchListSources = (collection_id: number | null = null) =>
  invoke<ResearchSource[]>("research_list_sources", { collection_id });
export const researchSearch = (query: string, collection_id: number | null, kinds: ResearchKind[] | null, mode: ResearchSearchMode, provenance: ResearchProvenance | null = null, topic_id: number | null = null) =>
  invoke<ResearchSearchResult>("research_search", { query, collection_id, topic_id, kinds, mode, provenance });
export const researchEmbeddingStatus = (collection_id: number | null) =>
  invoke<ResearchEmbeddingStatus>("research_embedding_status", { collection_id });
export const researchStopIndex = (job_id: string) => invoke<boolean>("research_stop_index", { job_id });
export const researchEmbedPending = (job_id: string, collection_id: number | null = null) =>
  invoke<void>("research_embed_pending", { job_id, collection_id });
/** One block and its neighbours; with `whole_source`, every block of its revision around it. */
export const researchReadEvidence = (evidence_id: number, context = 2, whole_source = false) =>
  invoke<ResearchEvidence | null>("research_read_evidence", { evidence_id, context, whole_source });
export interface ResearchAnswer {
  id: number;
  source_id: number | null;
  question: string;
  answer: string;
  citations: { n: number; evidence_id: number; title: string; place: string }[];
  model: string;
  created_at: number;
}
export interface ResearchAnswerChunk { job_id: string; text: string; reset: boolean }
export const researchChat = (source_id: number | null) => invoke<ResearchAnswer[]>("research_chat", { source_id });
/** Null when it was stopped. The text streams as `ghostpen://research-answer`. */
export const researchAsk = (job_id: string, question: string, source_id: number | null, replace: number | null) =>
  invoke<ResearchAnswer | null>("research_ask", { job_id, question, source_id, replace });
export const researchAskStop = () => invoke<void>("research_ask_stop");
export const researchDeleteAnswer = (id: number) => invoke<void>("research_delete_answer", { id });
export const researchImageData = (evidence_id: number) =>
  invoke<string | null>("research_image_data", { evidence_id });
export const researchDescribeMissing = (source_id?: number) =>
  invoke<{ described: number; skipped: number; first_evidence_id: number | null; skipped_images: ResearchPublished["skipped_images"] | null }>("research_describe_missing", { source_id });
export const researchAddUrl = (url: string, collection: string, job_id: string) =>
  invoke<ResearchPublished>("research_add_url", { url, collection, job_id });
export const researchAddFile = (collection: string, job_id: string, path: string | null = null) =>
  invoke<ResearchPublished | null>("research_add_file", { path, collection, job_id });
export const researchGrant = (collection: string) => invoke<void>("research_grant", { collection });
export const researchRevoke = (collection: string) => invoke<void>("research_revoke", { collection });
export const researchMcpCommand = (collection: string) =>
  invoke<ResearchClient>("research_mcp_command", { collection });
