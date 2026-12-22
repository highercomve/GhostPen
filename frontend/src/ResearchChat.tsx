import { useEffect, useMemo, useRef, useState, useSyncExternalStore, type MouseEvent as ReactMouseEvent } from "react";
import {
  getStatus, researchAsk, researchAskStop, researchChat, researchDeleteAnswer,
  type ResearchAnswer, type ResearchAnswerChunk, type Status,
} from "./api";
import { listen } from "./events";
import { Icon } from "./icons";
import { renderMarkdown } from "./markdown";
import { ModelPill } from "./PageHeader";

/** The question being answered. It outlives the chat's view: leaving the page doesn't stop it. */
interface Asking { job: string; source: number | null; question: string; text: string; replace: number | null; error?: string }
let asking: Asking | null = null;
/** Counts saved answers, so an open chat reads its list again. */
let saved = 0;
let snapshot: { asking: Asking | null; saved: number } = { asking: null, saved: 0 };
const subscribers = new Set<() => void>();
let listening: Promise<unknown> | undefined;

function change(next: Asking | null, stored = false) {
  asking = next;
  if (stored) saved++;
  snapshot = { asking, saved };
  subscribers.forEach((notify) => notify());
}
const subscribe = (notify: () => void) => { subscribers.add(notify); return () => { subscribers.delete(notify); }; };
const current = () => snapshot;

async function ask(source: number | null, question: string, replace: number | null) {
  if (asking && !asking.error) return;
  const job = `ask-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
  change({ job, source, question, text: "", replace });
  try {
    listening ??= listen<ResearchAnswerChunk>("ghostpen://research-answer", ({ payload }) => {
      if (asking?.job === payload.job_id) change({ ...asking, text: payload.reset ? payload.text : asking.text + payload.text });
    }).catch((err) => { listening = undefined; throw err; });
    await listening;
    await researchAsk(job, question, source, replace);
    if (asking?.job === job) change(null, true);
  } catch (err) {
    if (asking?.job === job) change({ ...asking, error: err instanceof Error ? err.message : String(err) });
  }
}

const SOURCE_QUESTIONS = ["Summarize this in five points", "What are the main arguments?", "Which names, products and numbers are mentioned?"];
const VIDEO_QUESTION = "What is shown on screen, and when?";
const LIBRARY_QUESTIONS = ["What do my sources agree and disagree on?", "What are the key facts across my sources?", "Which source should I read first, and why?"];

/** The answer as HTML, its citations ("[3]", "[3, 7]") as buttons. The Markdown is escaped before. */
function answerHtml(answer: string, citations: ResearchAnswer["citations"]) {
  const known = new Map(citations.map((c) => [c.n, c]));
  const label = (text: string) => text.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  // Only between tags: a link's address can hold brackets too.
  return renderMarkdown(answer).split(/(<[^>]*>)/).map((part, i) => i % 2 ? part
    : part.replace(/\s?\[(\d+(?:\s*,\s*\d+)*)\]/g, (whole, list: string) => {
      const numbers = list.split(",").map(Number).filter((n) => known.has(n));
      if (!numbers.length) return whole;
      return numbers.map((n) => `<button type="button" class="research-ref" data-n="${n}" title="${label([known.get(n)!.title, known.get(n)!.place].filter(Boolean).join(" · "))}">${n}</button>`).join("");
    })).join("");
}

function Saved({ entry, library, open, copy, edit, busy }: {
  entry: ResearchAnswer; library: boolean; busy: boolean;
  open: (evidence: number) => void;
  copy: (text: string, label: string) => void;
  edit: () => void;
}) {
  const [confirming, setConfirming] = useState(false);
  const html = useMemo(() => answerHtml(entry.answer, entry.citations), [entry]);
  const follow = (event: ReactMouseEvent) => {
    const n = Number((event.target as HTMLElement).closest<HTMLElement>("[data-n]")?.dataset.n);
    const cited = entry.citations.find((c) => c.n === n);
    if (cited) open(cited.evidence_id);
  };
  const place = (c: ResearchAnswer["citations"][number]) => library ? [c.title, c.place].filter(Boolean).join(" · ") : c.place || `Passage ${c.n}`;
  const references = entry.citations.map((c) => `[${c.n}] ${[c.title, c.place].filter(Boolean).join(" · ")} (evidence ${c.evidence_id})`).join("\n");
  return <article className="mt-note">
    <div className="mt-note-head"><div className="mt-note-q">{entry.question}</div></div>
    <div className="mt-summary-body" onClick={follow} dangerouslySetInnerHTML={{ __html: html }} />
    {entry.citations.length > 0 && <div className="research-cited" aria-label="Passages cited">
      {entry.citations.map((c) => <button key={c.n} type="button" className="mt-chip" title={`Open: ${[c.title, c.place].filter(Boolean).join(" · ")}`}
        onClick={() => open(c.evidence_id)}><strong>{c.n}</strong> {place(c)}</button>)}
    </div>}
    <div className="mt-note-foot">
      <div className="mt-note-actions">
        <button className="mt-link" onClick={() => copy(`## ${entry.question}\n\n${entry.answer}${references ? `\n\n${references}` : ""}`, "Answer copied")}>Copy</button>
        <button className="mt-link" onClick={edit}>Edit</button>
        <button className="mt-link" disabled={busy} onClick={() => void ask(entry.source_id, entry.question, entry.id)}>Ask again</button>
        {confirming
          ? <button className="mt-link danger" onClick={() => void researchDeleteAnswer(entry.id).then(() => change(asking, true))}>Delete for good</button>
          : <button className="mt-link danger" onClick={() => setConfirming(true)}>Delete</button>}
      </div>
      <div className="mt-note-meta">{new Date(entry.created_at * 1000).toLocaleString()} · {entry.model}</div>
    </div>
  </article>;
}

/** Questions about one source, or (without one) about everything saved. */
export default function ResearchChat({ source, video = false, open, copy, error }: {
  source: number | null;
  video?: boolean;
  /** Show a cited passage in its source. */
  open: (evidence: number) => void;
  copy: (text: string, label: string) => void;
  error: (message: string) => void;
}) {
  const state = useSyncExternalStore(subscribe, current, current);
  const [entries, setEntries] = useState<ResearchAnswer[] | null>(null);
  const [draft, setDraft] = useState("");
  const [replace, setReplace] = useState<ResearchAnswer | null>(null);
  const [status, setStatus] = useState<Status | null>(null);
  const history = useRef<HTMLDivElement>(null);
  const input = useRef<HTMLTextAreaElement>(null);
  const atBottom = useRef(true);
  const mine = state.asking?.source === source ? state.asking : null;
  const busy = !!state.asking && !state.asking.error;

  useEffect(() => {
    let active = true;
    researchChat(source).then((all) => { if (active) setEntries(all); })
      .catch((err) => { if (active) { setEntries([]); error(err instanceof Error ? err.message : String(err)); } });
    return () => { active = false; };
  }, [source, state.saved]);
  useEffect(() => {
    getStatus().then(setStatus).catch(() => { /* the pill stays out */ });
    input.current?.focus();
  }, []);
  useEffect(() => {
    if (history.current && atBottom.current) history.current.scrollTop = history.current.scrollHeight;
  }, [entries, mine?.text, mine?.question]);

  function send() {
    const question = draft.trim();
    if (!question || busy) return;
    atBottom.current = true;
    void ask(source, question, replace?.id ?? null);
    setDraft("");
    setReplace(null);
  }
  const edit = (entry: ResearchAnswer) => { setReplace(entry); setDraft(entry.question); input.current?.focus(); };
  const questions = source === null ? LIBRARY_QUESTIONS : video ? [...SOURCE_QUESTIONS.slice(0, 2), VIDEO_QUESTION] : SOURCE_QUESTIONS;
  const placeholder = source === null ? "Ask about everything you saved…" : `Ask a question about this ${video ? "video" : "source"}…`;

  return <div className="mt-chat">
    <section className="mt-chat-shell" aria-label={source === null ? "Library chat" : "Source chat"}>
      <div className="mt-chat-history" role="log" aria-label="Conversation history" ref={history}
        onScroll={(e) => { const el = e.currentTarget; atBottom.current = el.scrollHeight - el.scrollTop - el.clientHeight < 80; }}>
        {entries?.length === 0 && !mine && <div className="mt-chat-empty">
          <span className="mt-empty-symbol"><Icon name="chat" /></span>
          <h3>{source === null ? "Ask your library" : `Ask about this ${video ? "video" : "source"}`}</h3>
          <p>{source === null
            ? "Answers come from the passages you saved, across all sources, and link to each one they use."
            : video ? "Answers come from the transcript and the frame descriptions, and link to the moments they use."
              : "Answers come from this source's text and images, and link to the passages they use."}</p>
          <div className="mt-chat-model"><span>Answered by</span>
            {status?.active_profile ? <ModelPill status={status} /> : <span>your active AI profile</span>}</div>
          <div className="mt-ask-suggest">{questions.map((q) =>
            <button key={q} className="mt-chip" onClick={() => { setDraft(q); input.current?.focus(); }}>{q}</button>)}</div>
        </div>}
        {entries?.filter(({ id }) => id !== mine?.replace).map((entry) =>
          <Saved key={entry.id} entry={entry} library={source === null} open={open} copy={copy} edit={() => edit(entry)} busy={busy} />)}
        {mine && <article className="mt-note">
          <div className="mt-note-head"><div className="mt-note-q">{mine.question}</div></div>
          {mine.text && <div className="mt-summary-body" dangerouslySetInnerHTML={{ __html: renderMarkdown(mine.text) }} />}
          {mine.error
            ? <div className="mt-error" role="alert"><span>{mine.error}</span>
              <button className="mt-btn" onClick={() => void ask(source, mine.question, mine.replace)}>Try again</button>
              <button aria-label="Dismiss" onClick={() => change(null)}>×</button></div>
            : <div className="row research-asking" role="status"><span className="spinner" />
              <span className="small muted">{mine.text ? "Writing…" : "Reading the passages…"}</span>
              <button className="mt-btn" onClick={() => { void researchAskStop(); input.current?.focus(); }}>Stop</button></div>}
        </article>}
      </div>
      <div className="mt-chat-composer">
        <form className="mt-ask-form" onSubmit={(e) => { e.preventDefault(); send(); }}>
          <textarea ref={input} className="mt-ask-input" aria-label={placeholder} placeholder={placeholder} maxLength={3000} rows={2} value={draft}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) { e.preventDefault(); send(); }
              if (e.key === "Escape" && replace) { setReplace(null); setDraft(""); }
            }} />
          <button className="mt-btn mt-ask-go" type="submit" disabled={!draft.trim() || busy}
            title={busy ? "Wait for the answer being written" : draft.trim() ? "Send (Enter)" : "Type a question first"}>{replace ? "Ask again" : "Send"}</button>
        </form>
        {replace && <div className="mt-hint">Replaces the answer to “{replace.question}”. Esc to cancel.</div>}
      </div>
    </section>
  </div>;
}
