import { useEffect, useRef, useState, useSyncExternalStore } from "react";
import {
  copyText, researchAddFile, researchAddUrl, researchListCollections,
  researchEmbeddingStatus, researchEmbedPending, researchStopIndex, researchListSources, researchReadEvidence, researchSearch,
  researchDescribeMissing, researchTopics,
  type ResearchCollection, type ResearchEvidence,
  type ResearchEmbeddingStatus, type ResearchKind, type ResearchProgress, type ResearchPublished, type ResearchSearchMode,
  type ResearchProvenance, type ResearchSearchResult, type ResearchSource, type ResearchTopic,
} from "./api";
import { listen } from "./events";
import { Icon, type IconName } from "./icons";
import { openExternal } from "./oriel";
import {
  cancelVideo, importVideo, reattachVideo, videoJobId, videoNeedsFile, videoRetryable,
  VideoImport, type RerunParts, type VideoRequest, type VideoUpdate,
} from "./ResearchVideo";
import ResearchChat from "./ResearchChat";
import ResearchReader, { figureNumber, KINDS, PROVENANCE, shortDate, sourceLabel, timestamp } from "./ResearchReader";
import ResearchSettings, { activateTab, Card } from "./ResearchSettings";
import { SourceTopics, TopicsPage, useTopicsProgress } from "./ResearchTopics";
import "./Research.css";

type View = "ask" | "topics" | "empty" | "new" | "activity" | "search" | "reader" | "settings";
type Mode = "google" | "web" | "video";
type JobStage = "queued" | "choosing" | "reading" | "describing_images" | "saving" | "embedding" | "ready" | "keyword_only" | "failed";
interface Job {
  id: string;
  input: string | null;
  collection: string;
  stage: JobStage;
  detail?: string;
  published?: ResearchPublished;
  index?: boolean;
  embeddingReason?: string | null;
  imageProgress?: string;
  /** A video import (ResearchVideo.tsx): what was asked, for Cancel and Retry. */
  video?: VideoRequest;
  /** Why a video import failed: Retry and Attach the file depend on it. */
  failure?: VideoUpdate["failure"];
}

const MODES: { id: Mode; label: string; hint: string; icon: IconName }[] = [
  { id: "google", label: "Google search", hint: "Search in your browser and bring back the result links you choose.", icon: "search" },
  { id: "web", label: "Web page", hint: "Capture a public page with citations to individual sections.", icon: "link" },
  { id: "video", label: "Video", hint: "Import a video or subtitles to search by timestamp.", icon: "video" },
];
const BACK_TO: Partial<Record<View, string>> = { activity: "Activity", ask: "Ask" };
const JOB_STAGES: Record<JobStage, string> = {
  queued: "Queued", choosing: "Choosing file", reading: "Capturing", describing_images: "Describing images", saving: "Saving", embedding: "Waiting for embeddings",
  ready: "Ready", keyword_only: "Keyword only", failed: "Capture failed",
};

function jobFinished(stage: JobStage) {
  return stage === "ready" || stage === "keyword_only" || stage === "failed";
}

function publishedDetails(saved: ResearchPublished | null): Partial<Job> {
  if (typeof saved?.new_revision !== "boolean") return {};
  return {
    published: saved,
    detail: saved.new_revision ? `${saved.evidence_count} searchable passages` : "Source already up to date",
  };
}

let activity = { jobs: [] as Job[], revision: 0 };
let nextJob = 0;
let queue = Promise.resolve();
const activitySubscribers = new Set<() => void>();
let progressSubscription: Promise<() => void> | undefined;

function setJobs(update: (jobs: Job[]) => Job[], refresh = false) {
  activity = { jobs: update(activity.jobs), revision: activity.revision + Number(refresh) };
  activitySubscribers.forEach((notify) => notify());
}

function subscribeActivity(notify: () => void) {
  activitySubscribers.add(notify);
  return () => { activitySubscribers.delete(notify); };
}

function getActivity() { return activity; }

function listenForProgress() {
  progressSubscription ??= listen<ResearchProgress>("ghostpen://research-progress", ({ payload }) => {
    setJobs((all) => all.map((job) => {
      if (job.id === payload.job_id) {
        if (jobFinished(job.stage)) return { ...job, ...publishedDetails(payload.published) };
        return {
          ...job, ...publishedDetails(payload.published), stage: payload.stage, embeddingReason: payload.reason,
          imageProgress: payload.stage === "describing_images" ? `Describing images ${payload.image_index}/${payload.image_total}` : undefined,
        };
      }
      if (payload.stage === "ready" && job.stage === "keyword_only" && !job.index
        && all.some((entry) => entry.id === payload.job_id && entry.index))
        return { ...job, stage: "ready", embeddingReason: null };
      return job;
    }), jobFinished(payload.stage));
  }).catch((err) => {
    progressSubscription = undefined;
    throw err;
  });
  return progressSubscription;
}

/** Where in its source a match is: "12:33", "Figure 2", "Paragraph 14". */
function hitPlace(kind: ResearchKind, ordinal: number, anchor: string, start: number | null) {
  if (kind === "image") return `Figure ${figureNumber(anchor, ordinal)}`;
  return start == null ? `${KINDS[kind]} ${ordinal + 1}` : timestamp(start);
}

function shortReason(reason: string) {
  if (/too old/i.test(reason)) return "Hybrid needs the updated model service";
  if (/not running|isn't running|connection refused/i.test(reason)) return "Embedding model not running";
  return reason.length > 44 ? "Hybrid search unavailable" : reason;
}

function message(err: unknown) {
  return err instanceof Error ? err.message : String(err);
}

function captureUrl(input: string): string | null {
  try {
    let url = new URL(input);
    if (/^(www\.)?google\.com$/.test(url.hostname) && url.pathname === "/url") {
      const target = url.searchParams.get("url") || url.searchParams.get("q");
      if (target) url = new URL(target);
    }
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password) return null;
    url.hash = "";
    return url.href;
  } catch { return null; }
}

function highlights(snippet: string) {
  return snippet.split(/(\uE000[^\uE000\uE001]+\uE001)/).map((part, i) =>
    i % 2 ? <mark key={i}>{part.slice(1, -1)}</mark> : part);
}

export default function Research() {
  const [view, setView] = useState<View>("empty");
  const [mode, setMode] = useState<Mode>("google");
  const [collections, setCollections] = useState<ResearchCollection[]>([]);
  const [sources, setSources] = useState<ResearchSource[]>([]);
  const [loaded, setLoaded] = useState(false);
  const { jobs, revision } = useSyncExternalStore(subscribeActivity, getActivity, getActivity);
  const [scope, setScope] = useState<number | null>(null);
  const [topics, setTopics] = useState<ResearchTopic[]>([]);
  /** Only sources with this topic: in the sidebar and in Search. */
  const [topicFilter, setTopicFilter] = useState<number | null>(null);
  const [topicChanges, setTopicChanges] = useState(0);
  const { done: topicsFound } = useTopicsProgress();
  const [destination, setDestination] = useState("");
  const [collectionName, setCollectionName] = useState("");
  const [topic, setTopic] = useState("");
  const [webUrl, setWebUrl] = useState("");
  const [googleUrls, setGoogleUrls] = useState("");
  const [query, setQuery] = useState("");
  const [kind, setKind] = useState<ResearchKind | "all">("all");
  const [provenance, setProvenance] = useState<ResearchProvenance | "all">("all");
  const [searchMode, setSearchMode] = useState<ResearchSearchMode>("auto");
  const [searchResult, setSearchResult] = useState<ResearchSearchResult | null>(null);
  const [embeddings, setEmbeddings] = useState<ResearchEmbeddingStatus | null>(null);
  const currentIndex = jobs.find((job) => job.index && !jobFinished(job.stage));
  const embeddingRow = useRef<HTMLLIElement>(null);
  const [setupReason, setSetupReason] = useState<string | null>(null);
  const [searchError, setSearchError] = useState("");
  const [searching, setSearching] = useState(false);
  const [evidence, setEvidence] = useState<ResearchEvidence | null>(null);
  const [reading, setReading] = useState(false);
  const [describing, setDescribing] = useState(false);
  const returnTo = useRef<View>("search");
  const request = useRef(0);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");

  useEffect(() => {
    let active = true;
    researchListCollections().then((all) => {
      if (!active) return;
      setCollections(all);
      setLoaded(true);
      if (all.some((collection) => collection.sources > 0)) setView((current) => current === "empty" ? "search" : current);
    }).catch((err) => { if (active) setError(message(err)); });
    return () => { active = false; };
  }, [revision]);

  useEffect(() => {
    let active = true;
    researchListSources(scope).then((all) => { if (active) setSources(all); })
      .catch((err) => { if (active) setError(message(err)); });
    return () => { active = false; };
  }, [scope, revision, topicChanges, topicsFound]);

  useEffect(() => {
    let active = true;
    researchTopics().then((all) => {
      if (!active) return;
      setTopics(all);
      setTopicFilter((id) => all.some((topic) => topic.id === id) ? id : null);
    }).catch((err) => { if (active) setError(message(err)); });
    return () => { active = false; };
  }, [revision, topicChanges, topicsFound]);

  useEffect(() => {
    let active = true;
    void listenForProgress().catch((err) => { if (active) setError(message(err)); });
    // A video import that was running when this view last closed: its row
    // comes back, with Cancel still naming that import.
    void reattachVideo(
      (jobId) => activity.jobs.some(({ id }) => id === jobId),
      (jobId, change) => { setJobs((all) => all.map((entry) => entry.id === jobId ? { ...entry, ...change } : entry), change.stage === "embedding"); },
    ).then((running) => {
      if (!running) return;
      const request: VideoRequest = { input: running.input, describe: running.describe_frames, confirmed: true, again: running.again };
      setJobs((all) => all.some(({ id }) => id === running.job_id) ? all
        : [{ id: running.job_id, input: running.input, collection: running.collection, stage: "reading", video: request, ...running.update }, ...all]);
    }).catch(() => { /* no import to show */ });
    return () => { active = false; };
  }, []);

  const embeddingScope = view === "search" ? scope : null;
  useEffect(() => {
    setEmbeddings(null);
    if (view !== "search" && view !== "activity" && view !== "settings") return;
    let active = true;
    researchEmbeddingStatus(embeddingScope).then((status) => { if (active) setEmbeddings(status); })
      .catch((err) => { if (active) setError(message(err)); });
    return () => { active = false; };
  }, [view, embeddingScope, revision]);

  useEffect(() => {
    let active = true;
    setSearchResult(null);
    setSearchError("");
    const shouldSearch = view === "search" && query.trim() !== "";
    setSearching(shouldSearch);
    if (!shouldSearch) return;
    const timer = window.setTimeout(() => {
      researchSearch(query.trim(), scope, kind === "all" ? null : [kind], searchMode, provenance === "all" ? null : provenance, topicFilter).then((results) => {
        if (active) setSearchResult(results);
      }).catch((err) => { if (active) setSearchError(message(err)); })
        .finally(() => { if (active) setSearching(false); });
    }, 160);
    return () => { active = false; window.clearTimeout(timer); };
  }, [view, query, scope, kind, revision, searchMode, provenance, topicFilter]);

  const hasSources = collections.some((collection) => collection.sources > 0);
  const collection = collections.find(({ name }) => destination === name)?.name ?? collectionName.trim();
  const validCollection = collection.length > 0 && new TextEncoder().encode(collection).length <= 100
    && !/^[+-]?\d+$/.test(collection);
  const links = googleUrls.split(/\r?\n/).map((input, index) => ({ input: input.trim(), index }))
    .filter(({ input }) => input).map((row) => ({ ...row, url: captureUrl(row.input) }));
  const newUrls = [...new Set(links.flatMap(({ url }) => url ? [url] : []))];
  const pending = jobs.filter(({ stage }) => !jobFinished(stage)).length;
  const hits = searchResult?.hits ?? [];
  const lastIndex = jobs.find((job) => job.index && jobFinished(job.stage));
  const hybridReason = searchResult?.fallback ?? embeddings?.reason;
  const hybridAvailable = searchResult?.search_mode === "hybrid" || (!!embeddings && !hybridReason && embeddings.embedded > 0);
  async function indexEmbeddings() {
    const job: Job = {
      id: String(++nextJob), input: null, collection: "All collections", stage: "queued", index: true,
    };
    setJobs((all) => [job, ...all]);
    try {
      await listenForProgress();
      await researchEmbedPending(job.id);
    } catch (err) {
      setJobs((all) => all.map((entry) => entry.id === job.id ? { ...entry, stage: "failed", detail: message(err) } : entry));
    }
  }

  function openEmbeddingSettings() {
    setSetupReason(hybridReason ?? null);
    go("settings");
    requestAnimationFrame(() => {
      embeddingRow.current?.focus({ preventScroll: true });
      embeddingRow.current?.scrollIntoView({ block: "center" });
    });
  }

  const stopIndex = (jobId: string) => void researchStopIndex(jobId).catch((err) => setError(message(err)));
  const indexButton = currentIndex
    ? <button className="btn small" disabled={currentIndex.stage !== "embedding"} onClick={() => stopIndex(currentIndex.id)}>Stop indexing</button>
    : <button className="btn small" disabled={!embeddings}
        onClick={() => embeddings?.service === "ready" ? void indexEmbeddings() : openEmbeddingSettings()}>
        {embeddings?.service === "ready" ? "Index now" : "Set up model"}
      </button>;

  function go(next: View) {
    request.current++;
    setError("");
    setNotice("");
    setView(next);
  }

  function openNew(next: Mode, newCollection = false) {
    setMode(next);
    setDestination(newCollection ? "" : (collections.find(({ id }) => id === scope) ?? collections[0])?.name ?? "");
    if (newCollection) setCollectionName("");
    go("new");
  }

  async function openEvidence(id: number, back: View) {
    go("reader");
    returnTo.current = back;
    const current = request.current;
    setEvidence(null);
    setReading(true);
    try {
      const result = await researchReadEvidence(id, 0, true);
      if (current === request.current) setEvidence(result);
    } catch (err) {
      if (current === request.current) setError(message(err));
    } finally {
      if (current === request.current) setReading(false);
    }
  }

  /** Mark another passage of the source being read: nothing on the page moves. */
  async function selectPassage(id: number) {
    const current = ++request.current;
    setNotice("");
    try {
      const result = await researchReadEvidence(id, 0, true);
      if (current === request.current && result) setEvidence(result);
    } catch (err) {
      if (current === request.current) setError(message(err));
    }
  }

  async function describeMissing(source: number) {
    const current = request.current;
    setDescribing(true);
    setError("");
    try {
      const result = await researchDescribeMissing(source);
      setJobs((all) => all.map((job) => {
        if (job.published?.source_id !== source) return job;
        return { ...job, published: {
          ...job.published,
          first_evidence_id: result.first_evidence_id ?? job.published.first_evidence_id,
          skipped_images: result.skipped_images ?? job.published.skipped_images,
        } };
      }), true);
      if (current === request.current) {
        if (view === "reader" && result.described > 0 && result.first_evidence_id)
          await openEvidence(result.first_evidence_id, returnTo.current);
        setNotice(result.described > 0
          ? `Described ${result.described} missing image${result.described === 1 ? "" : "s"}.`
          : result.skipped > 0 ? "The remaining images could not be described." : "No missing image descriptions to retry.");
      }
    } catch (err) {
      if (current === request.current) setError(message(err));
    } finally {
      setDescribing(false);
    }
  }

  function start(inputs: (string | null)[], saveTo: string) {
    const batch = inputs.map((input): Job => ({
      id: String(++nextJob), input, collection: saveTo, stage: "queued",
    }));
    setJobs((all) => [...batch, ...all]);
    go("activity");
    queue = queue.then(async () => {
      for (const job of batch) {
        const update = (change: Partial<Job>) =>
          setJobs((all) => all.map((entry) => entry.id === job.id ? { ...entry, ...change } : entry));
        update({ stage: job.input === null ? "choosing" : "reading" });
        try {
          await listenForProgress();
          const saved = job.input === null || !/^https?:/i.test(job.input)
            ? await researchAddFile(job.collection, job.id, job.input)
            : await researchAddUrl(job.input, job.collection, job.id);
          if (!saved) {
            setJobs((all) => all.filter(({ id }) => id !== job.id));
            continue;
          }
          setJobs((all) => all.map((entry) => entry.id === job.id ? {
            ...entry,
            stage: jobFinished(entry.stage) ? entry.stage : "embedding",
            ...publishedDetails(saved),
          } : entry), true);
        } catch (err) { update({ stage: "failed", detail: message(err) }); }
      }
    });
  }

  function startVideo(request: VideoRequest, saveTo: string) {
    // An id of its own: Cancel names this import and no other, also after
    // the window was closed and opened again.
    const job: Job = { id: videoJobId(), input: request.input, collection: saveTo, stage: request.input === null ? "choosing" : "reading", video: request };
    const update = (change: VideoUpdate) =>
      setJobs((all) => all.map((entry) => entry.id === job.id ? { ...entry, ...change } : entry), change.stage === "embedding");
    setJobs((all) => [job, ...all]);
    go("activity");
    listenForProgress().then(() => importVideo(job.id, saveTo, request, update)).then((started) => {
      if (!started) setJobs((all) => all.filter(({ id }) => id !== job.id));
    }).catch((err) => update({ stage: "failed", detail: message(err) }));
  }

  /** Import a saved source again: its new version takes the old one's place once it is saved. */
  function rerun({ source, video, collection: saveTo }: ResearchSource, parts: RerunParts) {
    const input = source.canonical_url.replace(/^file:\/\//, "");
    if (video) startVideo({ input, describe: true, confirmed: true, again: { source_id: source.source_id, ...parts } }, saveTo); else start([input], saveTo);
  }

  function copy(text: string, label: string) {
    void copyText(text).then(() => setNotice(label)).catch((err) => setError(message(err)));
  }

  function launch(url: string) {
    void openExternal(url).catch((err) => setError(message(err)));
  }

  const libraryButton = (label: string, page: View, icon: IconName, enabled: boolean, count = 0) =>
    <button className={`mt-item research-nav${view === page ? " active" : ""}`} type="button" title={enabled ? undefined : "Add a source first"}
      aria-current={view === page && (page !== "search" || scope === null) ? "page" : undefined} disabled={!enabled}
      onClick={() => { if (page === "search") setScope(null); go(page); }}>
      <Icon name={icon} /><span className="mt-item-title">{label}</span>{count > 0 && <span className="mt-badge">{count}</span>}
    </button>;
  const usedCollections = collections.filter(({ sources: count }) => count > 0);
  const topicChanged = () => setTopicChanges((n) => n + 1);
  const topicName = topics.find(({ id }) => id === topicFilter)?.name;
  const shownSources = topicFilter === null ? sources : sources.filter((entry) => entry.topics.some(({ id }) => id === topicFilter));
  // The ones on most sources; the rest are on the Topics page.
  const sideTopics = [...topics].sort((a, b) => Number(b.id === topicFilter) - Number(a.id === topicFilter) || b.sources - a.sources).slice(0, 10);
  const readSource = sources.find(({ source }) => source.source_id === evidence?.citation.source_id);

  return <div className="meetings research-workspace">
    <header className="page-header mt-page-head">
      <div className="page-header-text"><h1 className="page-header-title">Research</h1>
        <p className="page-header-sub">Save pages and videos, then search them and cite the exact passage.</p></div>
      <div className="page-header-side">
        <button className="btn primary" onClick={() => openNew("google")}>＋ New research</button>
      </div>
    </header>
    <aside className="mt-side">
      <div className="mt-side-head"><h2>Library</h2>
        <button className="mt-icon-btn" aria-label="New collection" title="New collection" onClick={() => openNew("google", true)}>＋</button></div>
      <nav className="mt-list" aria-label="Research navigation">
        {libraryButton("Search", "search", "search", hasSources)}
        {libraryButton("Ask", "ask", "chat", hasSources)}
        {libraryButton("Activity", "activity", "concise", hasSources || jobs.length > 0, pending)}
        {usedCollections.length > 1 && <div className="settings-nav-group">Collections</div>}
        {usedCollections.length > 1 && usedCollections.map(({ id, name, sources: count }) => <button type="button"
          className={`mt-item research-nav${scope === id && view === "search" ? " active" : ""}`} key={id}
          aria-current={scope === id && view === "search" ? "page" : undefined}
          onClick={() => { setScope(id); go("search"); }}>
          <Icon name="folder" /><span className="mt-item-title">{name}</span><span className="research-count">{count}</span>
        </button>)}
        {topics.length > 0 && <div className="settings-nav-group research-group">Topics
          <button className="mt-link" aria-current={view === "topics" ? "page" : undefined} onClick={() => go("topics")}>Manage</button></div>}
        {topics.length > 0 && <div className="research-side-topics" role="group" aria-label="Show only the sources about">
          {sideTopics.map(({ id, name, sources: count }) => <button key={id} type="button" className={`research-topic${topicFilter === id ? " active" : ""}`}
            aria-pressed={topicFilter === id} title={`${name}: ${count} ${count === 1 ? "source" : "sources"}`}
            onClick={() => setTopicFilter(topicFilter === id ? null : id)}><span>{name}</span> <span className="research-count">{count}</span></button>)}
          {topics.length > sideTopics.length && <button type="button" className="research-topic-add" onClick={() => go("topics")}>+{topics.length - sideTopics.length} more</button>}
        </div>}
        {loaded && !hasSources && <div className="mt-empty">Nothing saved yet</div>}
        {sources.length > 0 && <div className="settings-nav-group research-group"><span>{scope === null ? "Sources" : `Sources in ${collections.find(({ id }) => id === scope)?.name ?? "this collection"}`}{topicName && ` about ${topicName}`}</span>
          {topicName && <button className="mt-link" onClick={() => setTopicFilter(null)}>Show all</button>}</div>}
        {sources.length > 0 && shownSources.length === 0 && <div className="mt-empty">None in this collection</div>}
        {shownSources.map(({ source, first_evidence_id, video }) => <button
          className={`mt-item${view === "reader" && evidence?.citation.source_id === source.source_id ? " active" : ""}`} key={source.source_id}
          disabled={!first_evidence_id} onClick={() => void openEvidence(first_evidence_id, "empty")}>
          <span className="mt-item-title" title={source.title}>{source.title}</span>
          <span className="mt-item-meta">{sourceLabel(source.final_url, video)}</span>
          <span className="mt-item-meta">{shortDate(source.captured_at)} · {source.evidence_count} {source.evidence_count === 1 ? "passage" : "passages"}</span>
        </button>)}
      </nav>
      <div className="mt-side-foot">
        <button className="mt-voices-btn" aria-current={view === "settings" ? "page" : undefined}
          onClick={() => { setSetupReason(hybridReason ?? null); go("settings"); }}>
          <span className="mt-voices-glyph" aria-hidden="true"><Icon name="settings" /></span> Research settings</button>
      </div>
    </aside>
    <main className="mt-main">
      {error && <div className="mt-error" role="alert">{error}<button aria-label="Dismiss error" onClick={() => setError("")}>×</button></div>}
      {notice && <div className="mt-notice" role="status">{notice}</div>}
      {view === "empty" && <section className="research-empty" aria-label="Empty library">
        <div className="mt-placeholder">
          <span className="mt-empty-symbol"><Icon name="library" /></span>
          <h2>Add your first source</h2>
          <p>Sources land in a collection you can name. Search saved evidence and open any match in context.</p>
          <div className="research-mode-grid">
            {MODES.map(({ id, label, hint, icon }) => <button className="action" type="button" key={id} onClick={() => openNew(id)}>
              <Icon className="action-icon" name={icon} /><span className="action-text research-grow"><span className="action-label">{label}</span>
                <span className="action-hint">{hint}</span></span><span aria-hidden="true">›</span>
            </button>)}
          </div>
        </div>
      </section>}
      {view === "new" && <section className="research-pane"><div className="research-column research-form">
        <h2 className="mt-title">New research</h2>
        <div className="mt-tabs" role="tablist" aria-label="Collection modes" onKeyDown={activateTab}>
          {MODES.map(({ id, label }) => <button type="button" className={mode === id ? "active" : ""}
            role="tab" aria-selected={mode === id} tabIndex={mode === id ? 0 : -1} onClick={() => setMode(id)} key={id}>{label}</button>)}
        </div>
        <div className="research-destination">
          <label>Save to collection<select value={destination} onChange={(e) => setDestination(e.target.value)}>
            {collections.map(({ id, name }) => <option key={id} value={name}>{name}</option>)}
            <option value="">+ New collection…</option>
          </select></label>
          {!destination && <label>Collection name<input value={collectionName} maxLength={100}
            placeholder="Name your collection" onChange={(e) => setCollectionName(e.target.value)} /></label>}
        </div>
        {mode === "google" && <>
          <Card title="Search for a topic">
            <label>Topic<input value={topic} onChange={(e) => setTopic(e.target.value)} /></label>
            <div className="row"><button className="btn" onClick={() => launch(`https://www.google.com/search?q=${encodeURIComponent(topic.trim())}`)}
              disabled={!topic.trim()}>Open Google in your browser ↗</button><span className="small muted">Choose the results you want to save.</span></div>
          </Card>
          <Card title="Import result links">
            <label>Paste or drop result links, one URL per line<textarea rows={3} spellCheck={false} value={googleUrls}
              onChange={(e) => setGoogleUrls(e.target.value)} /></label>
            {links.length > 0 && <ul className="research-list" aria-label="Result links">
              {links.map(({ input, url, index }) => {
                const duplicate = url !== null && links.find(({ url: link }) => link === url)?.index !== index;
                return <li className="row" key={index}><span className="research-grow">{url ?? input}</span>
                  <span className={`mt-badge ${!url ? "error" : duplicate ? "research-original" : "research-ready"}`}>
                    {!url ? "Enter a public HTTP or HTTPS URL" : duplicate ? "Duplicate" : "New"}</span>
                  <button className="btn quiet small" aria-label={`Remove link ${index + 1}`}
                    onClick={() => setGoogleUrls((value) => value.split(/\r?\n/).filter((_, i) => i !== index).join("\n"))}>×</button></li>;
              })}
            </ul>}
          </Card>
        </>}
        {mode === "web" && <Card title="Capture a web page">
          <label>Public page URL<input type="url" placeholder="https://example.com/page" value={webUrl}
            onChange={(e) => setWebUrl(e.target.value)} /></label>
          <div className="row research-spread">
            <span className="muted small">{captureUrl(webUrl.trim()) ? `Submitted origin · ${new URL(captureUrl(webUrl.trim())!).origin}` : "Enter a public URL or choose a local document."}</span>
            <button className="btn" disabled={!validCollection} onClick={() => start([null], collection)}>Choose local file…</button>
          </div>
        </Card>}
        {mode === "video" && <Card title="Import a video">
          <VideoImport valid={validCollection} begin={(request) => startVideo(request, collection)} />
        </Card>}
        <div className="row research-spread">
          <span className="small muted">{mode === "google" && links.length > 0
            ? `${newUrls.length} new · ${links.length - newUrls.length} skipped` : ""}</span>
          <div className="row"><button className="btn quiet" onClick={() => go(hasSources ? "search" : "empty")}>Cancel</button>
            {mode === "google" && <button className="btn primary" disabled={!validCollection || !newUrls.length}
              onClick={() => { start(newUrls, collection); setGoogleUrls(""); }}>Capture {newUrls.length || ""} {newUrls.length === 1 ? "source" : "sources"}</button>}
            {mode === "web" && <button className="btn primary" disabled={!validCollection || !captureUrl(webUrl.trim())}
              onClick={() => { const url = captureUrl(webUrl.trim()); if (url) { start([url], collection); setWebUrl(""); } }}>Start capture</button>}
          </div>
        </div>
      </div></section>}
      {view === "activity" && <section className="research-pane"><div className="research-column">
        <div className="row research-spread"><h2 className="mt-title">Activity</h2>
          <span className="small muted">{pending} in progress · {jobs.filter(({ stage }) => stage === "failed").length} need attention</span></div>
        {indexButton}
        {jobs.length === 0 && <p className="muted">No capture activity in this session.</p>}
        {[
          { title: "Needs attention", jobs: jobs.filter(({ stage }) => stage === "failed") },
          { title: "In progress", jobs: jobs.filter(({ stage }) => !jobFinished(stage)) },
          { title: "Recent", jobs: jobs.filter(({ stage }) => stage === "ready" || stage === "keyword_only") },
        ].filter((group) => group.jobs.length > 0).map((group) => <Card key={group.title} title={group.title}>
          <ul className="research-list">{group.jobs.map((job) => {
            const saved = job.published;
            return <li className="row" key={job.id}>
              <div className="research-grow"><strong>{saved?.title ?? (job.index ? "Index embeddings" : job.input ?? "Local file")}</strong>
                <p className="small muted">{job.collection}{job.detail ? ` · ${job.detail}` : ""}</p>
                {job.embeddingReason && <p className="small muted">{job.embeddingReason}</p>}
                {saved?.skipped_images?.map(({ figure, reason }) =>
                  <p key={figure} className="small muted">Skipped image {figure} · {reason}</p>)}
                {saved?.skipped_images?.some(({ figure }) => figure <= 5) && <button className="btn small" disabled={describing}
                  onClick={() => void describeMissing(saved.source_id)}>Describe missing images</button>}</div>
              {(job.stage === "reading" || job.stage === "describing_images" || job.stage === "saving" || job.stage === "embedding") && <progress aria-label={JOB_STAGES[job.stage]} />}
              <span className={`mt-badge ${job.stage === "failed" ? "error" : job.stage === "ready" ? "research-ready" : ""}`}>{job.index && job.stage === "failed" ? "Indexing failed" : job.imageProgress ?? JOB_STAGES[job.stage]}</span>
              {job.stage === "embedding" && <button className="btn small" onClick={() => stopIndex(job.id)}>Stop indexing</button>}
              {job.video && (job.stage === "reading" || job.stage === "saving") && <button className="btn small"
                onClick={() => void cancelVideo(job.id).catch((err) => setError(message(err)))}>Cancel</button>}
              {job.stage === "failed" && job.video && videoNeedsFile(job.failure) && job.input && /^https?:\/\//i.test(job.input) && <button className="btn small" onClick={() => {
                setJobs((all) => all.filter(({ id }) => id !== job.id));
                startVideo({ ...job.video!, input: null, again: null }, job.collection);
              }}>Attach the file…</button>}
              {job.stage === "failed" && job.input && (!job.video || videoRetryable(job.failure)) && <button className="btn small" onClick={() => {
                setJobs((all) => all.filter(({ id }) => id !== job.id));
                if (job.video) startVideo({ ...job.video, input: job.input }, job.collection); else start([job.input], job.collection);
              }}>Retry</button>}
              {saved?.first_evidence_id ? <button className="btn small" onClick={() => void openEvidence(saved.first_evidence_id, "activity")}>Open source</button> : null}
            </li>;
          })}</ul>
        </Card>)}
      </div></section>}
      {view === "search" && <section className="research-pane"><div className="research-column">
        <div className="research-search">
          <label className="summary-label" htmlFor="research-query">Search your library</label>
          <div className="summary-url-field">
            <Icon name="search" />
            <input id="research-query" className="summary-url" type="search" autoFocus placeholder="Words, a name, or a question…"
              value={query} onChange={(e) => setQuery(e.target.value)} />
          </div>
          <div className="summary-options">
            <div className="summary-level" role="group" aria-label="Search mode">
              {(["auto", "keyword", "hybrid"] as const).map((value) => <button key={value} type="button"
                className={`summary-level-btn${searchMode === value ? " active" : ""}`} aria-pressed={searchMode === value}
                title={{ auto: "By meaning when it's available, by words otherwise", keyword: "Only the words you type", hybrid: "By words and by meaning" }[value]}
                disabled={value === "hybrid" && !hybridAvailable} onClick={() => setSearchMode(value)}>
                {{ auto: "Auto", keyword: "Keyword", hybrid: "Hybrid" }[value]}
              </button>)}
            </div>
            <div className="research-selects">
              {(usedCollections.length > 1 || scope !== null) && <select aria-label="Collection" value={scope ?? ""}
                onChange={(e) => setScope(e.target.value ? Number(e.target.value) : null)}>
                <option value="">All collections</option>{collections.map(({ id, name }) => <option key={id} value={id}>{name}</option>)}
              </select>}
              {topics.length > 0 && <select aria-label="Topic" value={topicFilter ?? ""}
                onChange={(e) => setTopicFilter(e.target.value ? Number(e.target.value) : null)}>
                <option value="">All topics</option>{topics.map(({ id, name }) => <option key={id} value={id}>{name}</option>)}
              </select>}
              <select aria-label="Type of passage" value={kind} onChange={(e) => setKind(e.target.value as ResearchKind | "all")}>
                <option value="all">All types</option>
                {Object.entries(KINDS).map(([value, label]) => <option value={value} key={value}>{label}</option>)}
              </select>
              <select aria-label="Provenance" value={provenance} onChange={(e) => setProvenance(e.target.value as ResearchProvenance | "all")}>
                <option value="all">Any provenance</option>
                {Object.entries(PROVENANCE).map(([value, label]) => <option value={value} key={value}>{label}</option>)}
              </select>
            </div>
          </div>
        </div>
        <div className="row research-spread research-status small muted">
          <span role="status">{searching ? "Searching…" : query.trim() && !searchError ? `${hits.length} ${hits.length === 1 ? "match" : "matches"}` : ""}</span>
          <span role="status" title={hybridReason ?? undefined}>
            {(hybridReason ? shortReason(hybridReason) : null) ?? (!embeddings && !searchResult ? "Checking embeddings…" : null)}
            {searchResult && searchMode !== "keyword" && (searchResult.search_mode === "hybrid"
              ? "Hybrid search" : hybridReason ? " · Keyword only" : "Keyword search")}
          </span>
        </div>
        {searchError && <div className="mt-error" role="alert">{searchError}</div>}
        {!query.trim() && <div className="mt-placeholder">
          <span className="mt-empty-symbol"><Icon name="search" /></span>
          <h2>Find the passage, not just the page</h2>
          <p>Search every transcript, page and picture description you saved. A match opens at its place in the source, ready to cite.</p>
        </div>}
        {query.trim() && !searching && !searchError && hits.length === 0 && <div className="mt-placeholder">
          <h2>No matches</h2><p>Try other words{kind !== "all" || provenance !== "all" || scope !== null || topicFilter !== null ? ", or clear the filters above" : ""}.</p></div>}
        <ol className="research-results">
          {hits.map(({ citation: c, kind: blockKind, ordinal, snippet, provenance: origin, start_ms, speaker }) => <li key={c.evidence_id}>
            <button type="button" className="research-hit" onClick={() => void openEvidence(c.evidence_id, "search")}>
              <span className="research-hit-head">
                <strong>{hitPlace(blockKind, ordinal, c.anchor, start_ms)}</strong>
                <span>{[speaker || (start_ms == null ? "" : KINDS[blockKind]), c.source_title, c.heading].filter(Boolean).join(" · ")}</span>
                {origin === "generated" && <span className="mt-badge research-generated">{PROVENANCE.generated}</span>}
              </span>
              <span className="research-snippet">{highlights(snippet)}</span>
            </button>
          </li>)}
        </ol>
      </div></section>}
      {view === "topics" && <TopicsPage topics={topics} filter={topicFilter} show={setTopicFilter} changed={topicChanged} error={setError} />}
      {view === "ask" && <ResearchChat source={null} copy={copy} error={setError} open={(id) => void openEvidence(id, "ask")} />}
      {view === "reader" && (!evidence ? <section className="research-pane"><p className="mt-empty" role="status">
        {reading ? "Loading source…" : "This passage is unavailable."}</p></section>
        : <ResearchReader evidence={evidence} source={readSource} copy={copy} rerun={rerun}
          running={jobs.some((job) => !jobFinished(job.stage) && !!job.input && job.input === readSource?.source.canonical_url.replace(/^file:\/\//, ""))}
          topics={<SourceTopics source={evidence.citation.source_id} topics={readSource?.topics ?? []} all={topics} filter={topicFilter}
            show={setTopicFilter} changed={topicChanged} error={setError} />} launch={launch}
          select={(id) => void selectPassage(id)} describing={describing} describe={() => void describeMissing(evidence.citation.source_id)} error={setError}
          back={returnTo.current !== "empty" && <button className="mt-link research-back" onClick={() => go(returnTo.current)}>‹ {BACK_TO[returnTo.current] ?? "Search results"}</button>} />)}
      {view === "settings" && <ResearchSettings collections={collections} copy={copy} error={setError}
        embeddings={embeddings} indexButton={currentIndex ? indexButton : <button className="btn small" disabled={!embeddings}
          onClick={() => void indexEmbeddings()}>Index now</button>} embeddingRow={embeddingRow}
        setupReason={setupReason} indexMessage={lastIndex && (lastIndex.stage === "ready"
          ? "Embeddings are up to date." : lastIndex.embeddingReason ?? lastIndex.detail)} refresh={() => setJobs((all) => all, true)} />}
    </main>
  </div>;
}
