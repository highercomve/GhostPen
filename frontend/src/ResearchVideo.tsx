// Research's Video tab (src/research_video.zig): a YouTube link downloaded
// with the user's own yt-dlp, or a local video/audio file, becomes a
// transcript with speakers and times plus descriptions of sampled frames.
// The import runs on a worker in the app; its stages arrive as
// `ghostpen://research-video` events and are shown in Activity.
import { useCallback, useEffect, useRef, useState } from "react";
import { researchModelsStatus, type ResearchModelsStatus, type ResearchPublished } from "./api";
import { listen } from "./events";

const invoke = <T,>(cmd: string, args?: unknown): Promise<T> => window.oriel.invoke(cmd, args ?? null) as Promise<T>;

type VideoFailure = "helper_missing" | "helper_outdated" | "blocked" | "network" | "ffmpeg_missing" | "bad_input" | "cancelled" | "failed";

interface VideoProgress {
  job_id: string;
  stage: "acquiring" | "probing" | "transcribing" | "diarizing" | "describing" | "publishing" | "saved" | "failed";
  percent: number | null;
  index: number;
  total: number;
  failure: VideoFailure | null;
  message: string | null;
  published: ResearchPublished | null;
  frames_described: number;
  skipped: string[];
  input: string | null;
}

export interface VideoHelpers {
  helpers: {
    ytdlp: "ok" | "missing" | "outdated";
    ytdlp_version: string;
    ytdlp_path: string;
    ytdlp_message: string;
    min_ytdlp_version: string;
    ffmpeg: boolean;
    ffmpeg_path: string;
    js_runtime: string;
  };
  whisper_model: string;
  whisper_downloaded: boolean;
}

/** What the user asked for: `input` null opens the file picker. */
export interface VideoRequest {
  input: string | null;
  describe: boolean;
  confirmed: boolean;
  /** A saved source run again; null or absent for a new import. */
  again?: VideoAgain | null;
}
/** What to make again; the rest stays as it is. New frames are always described. */
export interface RerunParts { transcript: boolean; frames: boolean; descriptions: boolean }
interface VideoAgain extends RerunParts { source_id: number }

/** A change to the import's row in Activity. */
export interface VideoUpdate {
  stage?: "reading" | "saving" | "embedding" | "failed";
  detail?: string;
  published?: ResearchPublished;
  input?: string;
  /** Why it failed: what the row offers next depends on it. */
  failure?: VideoFailure;
}

/** The import that is running in the app, for a window opened again. */
export interface ActiveVideo {
  job_id: string;
  input: string;
  collection: string;
  describe_frames: boolean;
  again: VideoAgain | null;
  progress: VideoProgress;
}

const videoHelpers = () => invoke<VideoHelpers>("research_video_helpers");
/** Cancel the import of Activity's row `jobId`, and no other. */
export const cancelVideo = (jobId: string) => invoke<boolean>("research_cancel_video", { job_id: jobId });
const activeVideo = () => invoke<ActiveVideo | null>("research_video_active");

/** Trying the same link again can work after these; after the others it can't. */
export function videoRetryable(failure: VideoFailure | undefined) {
  return failure === undefined || failure === "network" || failure === "helper_missing" || failure === "helper_outdated" ||
    failure === "ffmpeg_missing" || failure === "failed" || failure === "cancelled";
}

/** A YouTube import that stopped for a reason a local file gets around. */
export function videoNeedsFile(failure: VideoFailure | undefined) {
  return failure === "blocked" || failure === "helper_missing" || failure === "helper_outdated";
}

/** A job id no other window, reload or import of this app has used. */
export function videoJobId() {
  return `video-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
}

const frameFiles = new Map<string, Promise<string | null>>();

/** A frame's picture as a `data:` URL (its `media` is a name inside the research folder); null when it has none. */
export function frameFile(media: string) {
  let found = frameFiles.get(media);
  if (!found) {
    found = invoke<string | null>("research_frame_file", { media });
    frameFiles.set(media, found);
    found.catch(() => frameFiles.delete(media));
  }
  return found;
}

const handlers = new Map<string, (update: VideoUpdate) => void>();
let subscription: Promise<() => void> | undefined;

/** The row's change for one event; it names what is imported whenever the event does. */
function stageUpdate(p: VideoProgress): VideoUpdate {
  const change = stageChange(p);
  return p.input ? { ...change, input: p.input } : change;
}

function stageChange(p: VideoProgress): VideoUpdate {
  switch (p.stage) {
    // Video and audio come down one after the other, each with its own
    // count: the second isn't the first starting over.
    case "acquiring": return { stage: "reading", detail: p.index > 1 ? `Downloading part ${p.index} · ${p.percent ?? 0}%` : `Downloading ${p.percent ?? 0}%` };
    case "probing": return { stage: "reading", detail: "Reading the media" };
    case "transcribing": return { stage: "reading", detail: `Transcribing ${p.percent ?? 0}%` };
    case "diarizing": return { stage: "reading", detail: "Telling the speakers apart" };
    case "describing": return { stage: "reading", detail: `Describing frames ${p.index}/${p.total}` };
    case "publishing": return { stage: "saving", detail: "Saving" };
    case "saved": {
      const saved = p.published;
      const parts = saved?.new_revision === false ? ["Source already up to date"] : [
        `${saved?.evidence_count ?? 0} searchable passages`,
        `${p.frames_described} ${p.frames_described === 1 ? "frame" : "frames"} described`,
      ];
      return { stage: "embedding", published: saved ?? undefined, detail: [...parts, ...p.skipped.map((why) => `Left out: ${why}`)].join(" · ") };
    }
    case "failed": return { stage: "failed", failure: p.failure ?? "failed", detail: p.message ?? "The video import failed." };
  }
}

/**
 * The import running in the app, when this view doesn't show it yet (the
 * window was closed and opened again): `update` then gets its stages.
 */
export async function reattachVideo(known: (jobId: string) => boolean, update: (jobId: string, change: VideoUpdate) => void) {
  await listenForVideo();
  const active = await activeVideo();
  if (!active || known(active.job_id) || handlers.has(active.job_id)) return null;
  handlers.set(active.job_id, (change) => update(active.job_id, change));
  return { ...active, update: stageUpdate(active.progress) };
}

function listenForVideo() {
  subscription ??= listen<VideoProgress>("ghostpen://research-video", ({ payload }) => {
    // Activity's rows live as long as the window (not the Research view),
    // so a row's handler is never stale; an event for no row is dropped.
    const update = handlers.get(payload.job_id);
    if (!update) return;
    if (payload.stage === "saved" || payload.stage === "failed") handlers.delete(payload.job_id);
    update(stageUpdate(payload));
  }).catch((err) => {
    subscription = undefined;
    throw err;
  });
  return subscription;
}

/**
 * Start a video import for Activity's job `jobId`; `update` gets each stage
 * and how it ended. Resolves false when the file picker was cancelled.
 */
export async function importVideo(jobId: string, collection: string, request: VideoRequest, update: (change: VideoUpdate) => void) {
  await listenForVideo();
  handlers.set(jobId, update);
  try {
    const { again } = request;
    type Started = { input: string; youtube: boolean } | null;
    const started = again
      ? await invoke<Started>("research_run_again", { ...again, job_id: jobId })
      : await invoke<Started>("research_add_video", {
        input: request.input, collection, job_id: jobId, describe_frames: request.describe, confirmed: request.confirmed,
      });
    if (!started) handlers.delete(jobId);
    else update({ input: started.input });
    return started !== null;
  } catch (err) {
    handlers.delete(jobId);
    throw err;
  }
}

function useVideoHelpers() {
  const [status, setStatus] = useState<VideoHelpers | null>(null);
  const [failure, setFailure] = useState("");
  const [checking, setChecking] = useState(false);
  // The view this check belongs to, and the newest check: an answer that
  // comes after the view closed, or after a newer check, is dropped.
  const mounted = useRef(true);
  const latest = useRef(0);
  const check = useCallback(() => {
    const mine = ++latest.current;
    const current = () => mounted.current && latest.current === mine;
    setChecking(true);
    videoHelpers().then((next) => { if (current()) { setStatus(next); setFailure(""); } })
      .catch((err) => { if (current()) setFailure(err instanceof Error ? err.message : String(err)); })
      .finally(() => { if (current()) setChecking(false); });
  }, []);
  useEffect(() => {
    mounted.current = true;
    check();
    return () => { mounted.current = false; };
  }, [check]);
  return { status, failure, checking, check };
}

function ytdlpBadge(helpers: VideoHelpers["helpers"]) {
  if (helpers.ytdlp === "ok") return { label: `yt-dlp ${helpers.ytdlp_version}`, ready: true };
  return { label: helpers.ytdlp === "outdated" ? "Update needed" : "Not installed", ready: false };
}

/** How to get yt-dlp working, shown when it is missing or too old. */
function YtdlpSetup({ helpers, check, checking }: { helpers: VideoHelpers["helpers"]; check: () => void; checking: boolean }) {
  const outdated = helpers.ytdlp === "outdated";
  return <details className="research-client" open>
    <summary><strong>{outdated ? "Update yt-dlp" : "Set up yt-dlp"}</strong></summary>
    {helpers.ytdlp_message && <p className="small">{helpers.ytdlp_message}</p>}
    <ol className="small">
      {outdated
        ? <li>Update it the way you installed it: <code>yt-dlp -U</code>, <code>pipx upgrade yt-dlp</code>, <code>brew upgrade yt-dlp</code> or <code>winget upgrade yt-dlp</code>. GhostPen needs {helpers.min_ytdlp_version} or newer.</li>
        : <li>Install it: <code>pipx install yt-dlp</code> (Linux), <code>brew install yt-dlp</code> (macOS) or <code>winget install yt-dlp</code> (Windows). GhostPen uses the one on your PATH and doesn't bundle its own.</li>}
      {!helpers.js_runtime && <li>Install <code>deno</code> too: YouTube needs a JavaScript runtime for yt-dlp.</li>}
      <li>Come back and check again.</li>
    </ol>
    <div className="row"><button className="btn small" disabled={checking} onClick={check}>{checking ? "Checking…" : "Check again"}</button>
      <span className="small muted">Or download the video yourself and use Local file.</span></div>
  </details>;
}

/** The Video tab of New research: `begin` starts the import in Activity. */
export function VideoImport({ valid, begin }: { valid: boolean; begin: (request: VideoRequest) => void }) {
  const { status, failure, checking, check } = useVideoHelpers();
  const [models, setModels] = useState<ResearchModelsStatus | null>(null);
  const [fromFile, setFromFile] = useState(false);
  const [url, setUrl] = useState("");
  const [confirmed, setConfirmed] = useState(false);
  const [describe, setDescribe] = useState(true);

  useEffect(() => {
    let active = true;
    researchModelsStatus().then((next) => { if (active) setModels(next); }).catch(() => { /* frames stay off */ });
    return () => { active = false; };
  }, []);

  const helpers = status?.helpers;
  const vision = models?.vision_profiles.find(({ id }) => id === models.vision_profile);
  const link = url.trim();
  // The app validates the link again; this only tells typos from links.
  const isVideoLink = /^https?:\/\/((www\.|m\.)?youtube\.com\/(watch\?\S*\bv=|shorts\/)|youtu\.be\/)[\w-]{11}/i.test(link);
  // Without the speech model a video still gets its frames described.
  const ready = valid && !!helpers?.ffmpeg && (!!status?.whisper_downloaded || (describe && !!vision));
  const request = (input: string | null): VideoRequest => ({ input, describe: describe && !!vision, confirmed });

  return <>
    <div className="row research-segmented" role="group" aria-label="Video input">
      <button className={`btn${fromFile ? "" : " active"}`} aria-pressed={!fromFile} onClick={() => setFromFile(false)}>YouTube link</button>
      <button className={`btn${fromFile ? " active" : ""}`} aria-pressed={fromFile} onClick={() => setFromFile(true)}>Local file</button>
    </div>
    {failure && <p className="small error" role="alert">{failure}</p>}
    {!status && !failure && <p className="small muted" role="status">Checking the import helpers…</p>}
    {helpers && !helpers.ffmpeg && <p className="small error" role="alert">
      ffmpeg isn't installed. Video import needs ffmpeg and ffprobe on your PATH: install ffmpeg, then check again.{" "}
      <button className="btn small" disabled={checking} onClick={check}>Check again</button></p>}
    {status && !status.whisper_downloaded && <p className={`small ${describe && vision ? "muted" : "error"}`} role={describe && vision ? "status" : "alert"}>
      The speech model “{status.whisper_model}” isn't downloaded{describe && vision
        ? ": the import will describe frames only, with no transcript. Download it in Settings for the speech too."
        : ". Download it in Settings, then check again."}{" "}
      <button className="btn small" disabled={checking} onClick={check}>Check again</button></p>}

    {!fromFile && <>
      <label>YouTube video link<input type="url" value={url} placeholder="https://www.youtube.com/watch?v=…"
        onChange={(e) => setUrl(e.target.value)} /></label>
      {link && !isVideoLink && <p className="small muted">Enter the link of one YouTube video (not a playlist or a channel).</p>}
      {helpers && <p className="small muted row">
        <span className={`mt-badge ${ytdlpBadge(helpers).ready ? "research-ready" : "error"}`}>{ytdlpBadge(helpers).label}</span>
        {helpers.ytdlp === "ok" && (helpers.js_runtime
          ? <span>Downloads with your yt-dlp and {helpers.js_runtime}, up to 720p.</span>
          : <span>No JavaScript runtime found: install deno if YouTube downloads fail.</span>)}
      </p>}
      {helpers && helpers.ytdlp !== "ok" && <YtdlpSetup helpers={helpers} check={check} checking={checking} />}
      <label className="row"><input type="checkbox" checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />
        <span>I'm allowed to download this video: it is mine, its licence permits it, or I have the owner's permission.</span></label>
    </>}
    {fromFile && <p className="small muted">Choose a video or audio file on this computer. It is read where it is and never copied or changed.</p>}

    <label className="row"><input type="checkbox" checked={describe && !!vision} disabled={!vision}
      onChange={(e) => setDescribe(e.target.checked)} />
      <span>{vision ? <>Describe frames with <strong>{vision.name}</strong></> : "Describe frames"}</span></label>
    <p className="small muted">{vision
      ? "A frame is taken whenever the picture changes, and at least every 10 seconds (up to 600). Frames that look the same are skipped. This profile describes the rest, and they become searchable."
      : "Choose a vision profile in Research settings to describe frames."}</p>
    <p className="small muted">{status && !status.whisper_downloaded ? "No transcript will be made." : <>The transcript is made on this computer{status ? ` with ${status.whisper_model}` : ""}, with speakers told apart by voice.</>}
      {!fromFile && (models?.keep_media ? " The downloaded video is kept." : " The downloaded video is deleted afterwards.")}</p>

    <div className="row">
      {fromFile
        ? <button className="btn primary" disabled={!ready} onClick={() => begin(request(null))}>Choose media file…</button>
        : <button className="btn primary" disabled={!ready || !isVideoLink || !confirmed || helpers?.ytdlp !== "ok"}
          onClick={() => { begin(request(link)); setUrl(""); setConfirmed(false); }}>Download and import</button>}
    </div>
  </>;
}

/** Research settings → Import helpers: what video import found on this computer. */
export function VideoHelperRows() {
  const { status, failure, checking, check } = useVideoHelpers();
  const helpers = status?.helpers;
  if (!helpers) return <li className="small muted" role="status">{failure || "Checking the import helpers…"}</li>;
  const ytdlp = ytdlpBadge(helpers);
  return <>
    <li className="row research-spread"><div><strong>yt-dlp</strong>
      <p className="small muted">{helpers.ytdlp_path || "Downloads YouTube videos you are allowed to download"}</p></div>
      <span className={`mt-badge ${ytdlp.ready ? "research-ready" : "error"}`}>{ytdlp.label}</span></li>
    {helpers.ytdlp !== "ok" && <li><YtdlpSetup helpers={helpers} check={check} checking={checking} /></li>}
    <li className="row research-spread"><div><strong>ffmpeg</strong>
      <p className="small muted">{helpers.ffmpeg_path || "Reads video and audio: install ffmpeg and ffprobe"}</p></div>
      <span className={`mt-badge ${helpers.ffmpeg ? "research-ready" : "error"}`}>{helpers.ffmpeg ? "Found" : "Not installed"}</span></li>
    <li className="row research-spread"><div><strong>JavaScript runtime</strong>
      <p className="small muted">yt-dlp needs deno or node for YouTube</p></div>
      <span className={`mt-badge ${helpers.js_runtime ? "research-ready" : "research-original"}`}>{helpers.js_runtime || "Not found"}</span></li>
    <li className="row research-spread"><span className="small muted">Speech model: {status.whisper_model}{status.whisper_downloaded ? "" : " (not downloaded)"}</span>
      <button className="btn small" disabled={checking} onClick={check}>{checking ? "Checking…" : "Check again"}</button></li>
  </>;
}
