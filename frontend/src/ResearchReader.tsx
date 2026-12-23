import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import {
  researchImageData,
  type ResearchBlock, type ResearchEvidence, type ResearchKind, type ResearchProvenance, type ResearchSource,
} from "./api";
import ResearchChat from "./ResearchChat";
import { frameFile, type RerunParts } from "./ResearchVideo";

export const KINDS: Record<ResearchKind, string> = {
  heading: "Heading", paragraph: "Paragraph", list: "List", code: "Code",
  image: "Image", transcript: "Transcript", frame: "Frame", subtitle: "Subtitles",
};
export const PROVENANCE: Record<ResearchProvenance, string> = {
  original: "Original", generated: "Model-generated", automated: "Automated transcript",
};
const PICTURES: ResearchKind[] = ["image", "frame"];
const TIMED: ResearchKind[] = ["transcript", "subtitle", "frame"];

export function timestamp(ms: number | null) {
  const seconds = Math.floor(Math.max(0, ms ?? 0) / 1000);
  const [h, m, s] = [Math.floor(seconds / 3600), Math.floor(seconds / 60) % 60, seconds % 60];
  return [...(h ? [h] : []), String(m).padStart(2, "0"), String(s).padStart(2, "0")].join(":");
}

export function figureNumber(anchor: string, ordinal: number) {
  return /^figure-(\d+)$/.exec(anchor)?.[1] ?? ordinal + 1;
}

export function shortDate(seconds: number) {
  return new Date(seconds * 1000).toLocaleDateString(undefined, { dateStyle: "medium" });
}

/** What a source is and where it came from: "Video · youtube.com". */
export function sourceLabel(url: string, video: boolean) {
  if (url.startsWith("file:")) return video ? "Local video" : "Local file";
  let host = url;
  try { host = new URL(url).hostname.replace(/^www\./, ""); } catch { /* show it as it is */ }
  return `${video ? "Video" : "Web page"} · ${host}`;
}

/** The address that plays a YouTube source from `ms`; null for any other source. */
function playUrl(source: string, ms: number | null) {
  if (ms == null) return null;
  try {
    const url = new URL(source);
    if (!/^(www\.|m\.)?youtube\.com$/.test(url.hostname) || !url.searchParams.has("v")) return null;
    url.searchParams.set("t", `${Math.floor(ms / 1000)}s`);
    return url.href;
  } catch { return null; }
}

/** Loads a picture once it comes near the screen; its place is kept, so the text around it doesn't jump. */
function LazyPicture({ load, alt, id }: { load: () => Promise<string | null>; alt: string; id: string }) {
  const box = useRef<HTMLDivElement>(null);
  const loader = useRef(load);
  loader.current = load;
  const [src, setSrc] = useState<string | null | undefined>(undefined);
  useEffect(() => {
    let active = true;
    const fetch = () => void loader.current().then((data) => { if (active) setSrc(data); }).catch(() => { if (active) setSrc(null); });
    if (!box.current || typeof IntersectionObserver === "undefined") { fetch(); return () => { active = false; }; }
    const seen = new IntersectionObserver((entries) => {
      if (!entries.some((entry) => entry.isIntersecting)) return;
      seen.disconnect();
      fetch();
    }, { rootMargin: "600px" });
    seen.observe(box.current);
    return () => { active = false; seen.disconnect(); };
  }, [id]);
  return <div className="research-picture" ref={box}>
    {src ? <img src={src} alt={alt} onError={() => setSrc(null)} />
      : src === null && <span className="small muted">Picture unavailable</span>}
  </div>;
}

function marked(text: string, find: string): ReactNode {
  if (!find) return text;
  const parts: ReactNode[] = [];
  const lower = text.toLowerCase();
  let from = 0;
  // Lower-casing can change a text's length (İ): then the places don't line up, so mark nothing.
  if (lower.length !== text.length) return text;
  for (let at = lower.indexOf(find); at >= 0; at = lower.indexOf(find, from)) {
    parts.push(text.slice(from, at), <mark key={at}>{text.slice(at, at + find.length)}</mark>);
    from = at + find.length;
  }
  return [...parts, text.slice(from)];
}

function BlockText({ block, find }: { block: Pick<ResearchBlock, "kind" | "text">; find: string }) {
  if (block.kind === "heading") return <h3>{marked(block.text, find)}</h3>;
  if (block.kind === "code") return <pre>{marked(block.text, find)}</pre>;
  const items = block.text.split("\n");
  if (block.kind === "list" && items.every((item) => item.startsWith("- ")))
    return <ul>{items.map((item, i) => <li key={i}>{marked(item.slice(2), find)}</li>)}</ul>;
  return <p>{marked(block.text, find)}</p>;
}

/** Who talked how much, most first; the colours follow that order, as in Meetings. */
function speakerShares(blocks: ResearchBlock[]) {
  const spoken = new Map<string, number>();
  for (const { speaker, start_ms, end_ms } of blocks)
    if (speaker) spoken.set(speaker, (spoken.get(speaker) ?? 0) + Math.max(0, (end_ms ?? 0) - (start_ms ?? 0)));
  const total = [...spoken.values()].reduce((sum, ms) => sum + ms, 0);
  return [...spoken].sort((a, b) => b[1] - a[1])
    .map(([name, ms], i) => ({ name, ms, color: (i + 1) % 8, share: total ? Math.round(ms / total * 100) : 0 }));
}

/** One thing to make again; `locked` says why it can't be changed now. */
function Part({ label, on, set, locked }: { label: string; on: boolean; set: (on: boolean) => void; locked?: string }) {
  return <label className={`research-part${on ? " on" : ""}${locked ? " locked" : ""}`}>
    <input type="checkbox" checked={on} disabled={!!locked} onChange={(event) => set(event.target.checked)} />
    <span>{label}</span>{locked && <span className="research-part-note">{locked}</span>}
  </label>;
}

/** What running a video again with these parts does. */
function againText({ transcript, frames, descriptions }: RerunParts, web: boolean, pictures: number) {
  if (!transcript && !frames && !descriptions) return "Choose what to make again.";
  const old = `${pictures} saved ${pictures === 1 ? "frame" : "frames"}`;
  const does = [
    transcript && "makes a new transcript",
    frames ? "takes new frames and describes them" : descriptions && `describes the ${old} again`,
  ].filter(Boolean).join(" and ");
  const how = transcript || frames ? `${web ? "Downloads" : "Reads"} the ${frames ? "video" : "sound"} again, ` : "Without a download, ";
  const kept = [!transcript && "the transcript", !frames && !descriptions && pictures > 0 && "the frames"].filter(Boolean).join(" and ");
  return `${how}${does}. ${kept ? `Keeps ${kept}. ` : ""}What you have now stays until the new version is saved.`;
}

/** A whole saved source, with the opened passage marked and ready to cite. */
export default function ResearchReader({ evidence, source, topics, rerun, running, back, copy, launch, select, describing, describe, error }: {
  evidence: ResearchEvidence;
  source?: ResearchSource;
  topics: ReactNode;
  rerun: (source: ResearchSource, parts: RerunParts) => void;
  /** This source is being imported now. */
  running: boolean;
  back: ReactNode;
  copy: (text: string, label: string) => void;
  launch: (url: string) => void;
  select: (id: number) => void;
  describing: boolean;
  describe: () => void;
  error: (message: string) => void;
}) {
  const c = evidence.citation;
  const [tab, setTab] = useState<"all" | "text" | "pictures" | "chat">("all");
  const [find, setFind] = useState("");
  /** The question before running it again: what to make. */
  const [again, setAgain] = useState<RerunParts | null>(null);
  const [at, setAt] = useState(-1);
  /** A passage the chat cited, to bring into view once the text is back. */
  const goTo = useRef<number | null>(null);
  const list = useRef<HTMLDivElement>(null);
  const findBox = useRef<HTMLInputElement>(null);

  const blocks = useMemo<ResearchBlock[]>(() =>
    [...evidence.before, { ...evidence, evidence_id: evidence.citation.evidence_id }, ...evidence.after], [evidence]);
  const timed = source?.video ?? blocks.some(({ kind }) => TIMED.includes(kind));
  const shares = useMemo(() => speakerShares(blocks), [blocks]);
  const pictures = blocks.filter(({ kind }) => PICTURES.includes(kind)).length;
  const shown = blocks.filter(({ kind }) => tab === "all" || tab === "chat" || PICTURES.includes(kind) === (tab === "pictures"));
  const wanted = find.trim().toLowerCase();
  const matches = wanted ? shown.filter(({ text }) => text.toLowerCase().includes(wanted)) : [];
  const length = Math.max(0, ...blocks.map(({ start_ms, end_ms }) => end_ms ?? start_ms ?? 0));

  function reveal(id: number, block: ScrollLogicalPosition = "center") {
    list.current?.querySelector(`[data-id="${id}"]`)?.scrollIntoView({ block });
  }
  // The whole source is on the page: bring the passage it was opened at into view, once.
  useEffect(() => { if (evidence.before.length > 0) reveal(c.evidence_id); }, []);
  useEffect(() => {
    if (tab === "chat" || goTo.current !== c.evidence_id) return;
    goTo.current = null;
    reveal(c.evidence_id);
  }, [evidence, tab]);
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "f") {
        if (!findBox.current) return;
        event.preventDefault();
        findBox.current.focus();
        findBox.current.select();
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  function nextMatch(step: number) {
    if (!matches.length) return;
    const next = (at + step + matches.length) % matches.length;
    setAt(next);
    reveal(matches[next].evidence_id);
  }

  const everything = !!again && again.transcript && again.frames;
  const web = /^https?:\/\//i.test(c.final_url);
  const url = c.anchor && evidence.kind !== "image" ? `${c.final_url}#${encodeURIComponent(c.anchor)}` : c.final_url;
  const figure = figureNumber(c.anchor, evidence.ordinal);
  const range = evidence.start_ms == null ? ""
    : [timestamp(evidence.start_ms), ...(evidence.end_ms == null ? [] : [timestamp(evidence.end_ms)])].join("–");
  const location = [c.heading, evidence.kind === "image" ? `Figure ${figure}`
    : [range, evidence.speaker].filter(Boolean).join(" · ") || `${KINDS[evidence.kind]} ${evidence.ordinal + 1}`].filter(Boolean).join(", ");
  const address = web ? url : `local file: ${c.final_url.split(/[\\/]/).pop()}`;
  const citation = `${c.source_title} · ${address} · Revision ${c.revision_id} · Captured ${shortDate(evidence.captured_at)} · ${location} · Evidence ${c.evidence_id}`;

  function copyAll() {
    copy(shown.map((block) => [
      [block.start_ms == null ? "" : timestamp(block.start_ms), block.speaker || (PICTURES.includes(block.kind) ? KINDS[block.kind] : "")].filter(Boolean).join(" "),
      block.text,
    ].filter(Boolean).join("\n")).join("\n\n"), "Text copied");
  }

  function body(block: ResearchBlock, active: boolean) {
    if (!PICTURES.includes(block.kind)) return <BlockText block={block} find={wanted} />;
    return <div className="research-shot">
      {block.kind === "frame"
        ? block.media && <LazyPicture id={block.media} load={() => frameFile(block.media)} alt={block.alt} />
        : <LazyPicture id={String(block.evidence_id)} load={() => researchImageData(block.evidence_id)} alt={block.alt} />}
      <div className="research-shot-text">
        {active && block.kind === "image" && <strong>Figure {figure}</strong>}
        {active && block.alt && block.alt !== block.text && <p><span className="mt-badge research-original">Original</span> {block.alt}</p>}
        <BlockText block={block} find={wanted} />
      </div>
    </div>;
  }

  function line(block: ResearchBlock) {
    const active = block.evidence_id === c.evidence_id;
    const play = playUrl(c.final_url, block.start_ms);
    const time = block.start_ms == null ? "" : timestamp(block.start_ms);
    const color = shares.find(({ name }) => name === block.speaker)?.color ?? 0;
    return <div key={block.evidence_id} data-id={block.evidence_id} aria-current={active || undefined}
      className={`${timed ? "mt-line turn" : ""} research-block ${block.kind}${active ? " active" : ""}`}>
      {timed && (play
        ? <button className="mt-time" title={`Play the video from ${time} in your browser`} onClick={() => launch(play)}>{time}</button>
        : <span className="research-time">{time}</span>)}
      {timed && <div className="mt-who">{block.speaker
        ? <span className={`research-who c${color}`} title={block.speaker}>{block.speaker}</span>
        : <span className="research-who muted">{KINDS[block.kind]}</span>}</div>}
      <div className="research-body">
        <div className="mt-text" role="button" tabIndex={0} title={active ? undefined : "Select this passage to cite it"}
          onClick={() => { if (!active && !window.getSelection()?.toString()) select(block.evidence_id); }}
          onKeyDown={(event) => { if (!active && event.key === "Enter") select(block.evidence_id); }}>
          {body(block, active)}
        </div>
        {active && <div className="research-cite">
          <span className={`mt-badge research-${evidence.provenance}`}>{PROVENANCE[evidence.provenance]}</span>
          <span className="research-grow" title={citation}>{location} · Evidence {c.evidence_id}</span>
          <button className="mt-btn" onClick={() => copy(citation, "Citation copied")}>Copy citation</button>
        </div>}
      </div>
    </div>;
  }

  return <>
    <header className="mt-head">
      <div className="mt-head-text">
        {back}
        <h2 className="mt-title">{c.source_title}</h2>
        <div className="mt-meta">
          {[sourceLabel(c.final_url, timed), length > 0 && timestamp(length), `Captured ${shortDate(evidence.captured_at)}`,
            `${blocks.length} ${blocks.length === 1 ? "passage" : "passages"}`,
            `Revision ${c.revision_id}${evidence.current ? "" : " (earlier)"}`].filter(Boolean).join(" · ")}
        </div>
        {topics}
      </div>
      <div className="mt-actions">
        {evidence.current && !timed && <button className="mt-btn" disabled={describing} onClick={describe}>
          {describing ? "Describing images…" : "Describe missing images"}</button>}
        {source && evidence.current && <button className="mt-btn" disabled={running} aria-expanded={!!again}
          title="Import this source again" onClick={() => setAgain(again ? null : { transcript: blocks.length === pictures, frames: pictures > 0, descriptions: pictures > 0 })}>{running ? "Running…" : "Run again"}</button>}
        <button className="mt-btn" onClick={copyAll}>Copy text</button>
        {web && <button className="mt-btn" title={c.final_url} onClick={() => launch(url)}
          onAuxClick={(event) => { if (event.button === 1) { event.preventDefault(); launch(url); } }}>Open original ↗</button>}
      </div>
    </header>
    {again && source && !running && <div className="research-again" role="group" aria-label="Run this source again">
      {source.video && <fieldset className="research-again-parts">
        <legend>What to make again</legend>
        <Part label="Everything" on={everything} set={(on) => setAgain({ transcript: on, frames: on, descriptions: on })} />
        <span className="research-again-line" aria-hidden="true" />
        <Part label="Transcript" on={again.transcript} set={(transcript) => setAgain({ ...again, transcript })} />
        <Part label="Frames" on={again.frames} set={(frames) => setAgain({ ...again, frames })} />
        <Part label="Descriptions" on={again.frames || again.descriptions} set={(descriptions) => setAgain({ ...again, descriptions })}
          locked={again.frames ? "with frames" : pictures === 0 ? "no frames yet" : undefined} />
      </fieldset>}
      <div className="research-again-foot">
        <p>{source.video ? againText(again, web, pictures) : "Reads the page again and describes its pictures. What you have now stays until the new version is saved."}</p>
        <div>
          <button className="btn small" onClick={() => setAgain(null)}>Cancel</button>
          <button autoFocus className="btn small primary" disabled={source.video && !again.transcript && !again.frames && !again.descriptions}
            onClick={() => { setAgain(null); rerun(source, again); }}>Run again</button>
        </div>
      </div>
    </div>}
    {shares.length > 1 && <div className="mt-speakers-wrap"><div className="mt-share">
      <div className="mt-share-top"><span className="mt-share-caption">Share of speech</span>
        <div className="mt-share-bar" role="img" aria-label={`Share of speech: ${shares.map(({ name, share }) => `${name} ${share}%`).join(", ")}`}>
          {shares.map(({ name, ms, color, share }) => <span key={name} className={`c${color}`} style={{ flexGrow: ms }} title={`${name} ${share}%`} />)}
        </div></div>
      <div className="mt-share-legend" aria-hidden="true">
        {shares.slice(0, 5).map(({ name, color, share }) => <span key={name} className={`mt-share-key c${color}`}><span className="mt-dot" />{name} {share < 1 ? "<1" : share}%</span>)}
        {shares.length > 5 && <span className="mt-share-key">+{shares.length - 5} more</span>}
      </div>
    </div></div>}
    <div className="mt-toolbar">
      <div className="mt-tabs" role="group" aria-label="Show">
        {([["all", "Everything", blocks.length], ["text", timed ? "Transcript" : "Text", blocks.length - pictures],
          ["pictures", timed ? "Frames" : "Images", pictures]] as const)
          .filter(([id, , count]) => id === "all" || (count > 0 && count < blocks.length))
          .map(([id, label, count]) => <button key={id} aria-pressed={tab === id} className={tab === id ? "active" : ""}
            onClick={() => { setTab(id); setAt(-1); }}>{label} <span className="research-count">{count}</span></button>)}
        <button aria-pressed={tab === "chat"} className={tab === "chat" ? "active" : ""} onClick={() => setTab("chat")}>Chat</button>
      </div>
      {tab !== "chat" && <div className="mt-find">
        <input ref={findBox} type="search" placeholder="Find (Ctrl+F)" aria-label="Find in this source" value={find}
          onChange={(event) => { setFind(event.target.value); setAt(-1); }}
          onKeyDown={(event) => { if (event.key === "Enter") nextMatch(event.shiftKey ? -1 : 1); }} />
        {wanted && <span className="mt-find-count" role="status">{at >= 0 ? `${at + 1}/` : ""}{matches.length}</span>}
      </div>}
    </div>
    {tab === "chat" ? <ResearchChat source={c.source_id} video={timed} copy={copy} error={error}
      open={(id) => { goTo.current = id; setTab("all"); select(id); }} />
    : <div className={`mt-lines${timed ? "" : " research-page"}`} ref={list}>
      {timed ? shown.map(line) : <article className="research-paper">{shown.map(line)}</article>}
    </div>}
  </>;
}
