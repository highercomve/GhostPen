// Research's topics: the subjects a source is filed under. The AI profile
// suggests them after an import; here the user adds, removes, renames,
// merges and deletes them.
import { useEffect, useRef, useState, useSyncExternalStore, type FormEvent } from "react";
import {
  researchAddTopic, researchDeleteTopic, researchRemoveTopic, researchRenameTopic, researchSuggestTopics,
  type ResearchTopic, type ResearchTopicsProgress,
} from "./api";
import { listen } from "./events";
import { Icon } from "./icons";

function message(err: unknown) {
  return err instanceof Error ? err.message : String(err);
}

/** What the model is doing for each source; outlives the reader showing it. */
let progress = { bySource: new Map<number, ResearchTopicsProgress>(), done: 0 };
const watchers = new Set<() => void>();
let subscription: Promise<() => void> | undefined;

function watch(notify: () => void) {
  watchers.add(notify);
  subscription ??= listen<ResearchTopicsProgress>("ghostpen://research-topics", ({ payload }) => {
    progress = {
      bySource: new Map(progress.bySource).set(payload.source_id, payload),
      done: progress.done + Number(payload.stage === "done"),
    };
    watchers.forEach((tell) => tell());
  }).catch((err) => { subscription = undefined; throw err; });
  subscription.catch(() => { /* topics show when the window is opened again */ });
  return () => { watchers.delete(notify); };
}

/** `done` counts up each time the model has given a source topics. */
export function useTopicsProgress() {
  return useSyncExternalStore(watch, () => progress, () => progress);
}

/** The topics of the open source, under its title. */
export function SourceTopics({ source, topics, all, filter, show, changed, error }: {
  source: number;
  topics: ResearchTopic[];
  all: ResearchTopic[];
  filter: number | null;
  show: (topic: number | null) => void;
  changed: () => void;
  error: (message: string) => void;
}) {
  const state = useTopicsProgress().bySource.get(source);
  const [adding, setAdding] = useState(false);
  const [name, setName] = useState("");
  const [busy, setBusy] = useState(false);
  const addButton = useRef<HTMLButtonElement>(null);
  const finding = state?.stage === "finding";
  useEffect(() => { setAdding(false); setName(""); }, [source]);

  async function act(work: () => Promise<unknown>) {
    setBusy(true);
    try { await work(); changed(); } catch (err) { error(message(err)); } finally { setBusy(false); }
  }

  function close() {
    setAdding(false);
    setName("");
    requestAnimationFrame(() => addButton.current?.focus());
  }

  function add(event: FormEvent) {
    event.preventDefault();
    if (!name.trim()) return close();
    void act(async () => { await researchAddTopic(source, name); setName(""); });
  }

  return <div className="research-topics" role="group" aria-label="Topics">
    {topics.map((topic) => <span key={topic.id} className={`research-topic${filter === topic.id ? " active" : ""}`}>
      <button className="research-topic-name" aria-pressed={filter === topic.id}
        title={filter === topic.id ? "Show every source again" : `Show the sources about ${topic.name}`}
        onClick={() => show(filter === topic.id ? null : topic.id)}>{topic.name}</button>
      <button className="research-topic-x" aria-label={`Remove the topic ${topic.name}`} title="Remove from this source" disabled={busy}
        onClick={() => void act(() => researchRemoveTopic(source, topic.id))}><Icon name="close" /></button>
    </span>)}
    {adding
      ? <form className="research-topic-form" onSubmit={add} onKeyDown={(event) => { if (event.key === "Escape") { event.stopPropagation(); close(); } }}>
        <input autoFocus aria-label="New topic" placeholder="Topic name" list="research-topic-names" maxLength={60} value={name}
          onChange={(event) => setName(event.target.value)} />
        <datalist id="research-topic-names">
          {all.filter(({ id }) => !topics.some((topic) => topic.id === id)).map((topic) => <option key={topic.id} value={topic.name} />)}
        </datalist>
        <button className="mt-link" type="submit" disabled={busy || !name.trim()}>Add</button>
        <button className="mt-link" type="button" onClick={close}>Done</button>
      </form>
      : <button className="research-topic-add" ref={addButton} onClick={() => setAdding(true)}>+ Add topic</button>}
    {finding
      ? <span className="research-topic-finding" role="status"><span className="spinner" /> Finding topics…</span>
      : <button className="research-topic-add" title="Ask the AI profile that describes pictures for topics"
        onClick={() => void researchSuggestTopics(source).catch((err) => error(message(err)))}>
        {topics.length > 0 ? "Suggest more" : "Suggest topics"}</button>}
    {state?.stage === "failed" && <span className="research-topic-failed" role="alert" title={state.message ?? undefined}>
      No topics found: {state.message ?? "the AI profile didn't answer."}</span>}
  </div>;
}

/** Every topic of the library: rename (or merge), delete, show its sources. */
export function TopicsPage({ topics, filter, show, changed, error }: {
  topics: ResearchTopic[];
  filter: number | null;
  show: (topic: number | null) => void;
  changed: () => void;
  error: (message: string) => void;
}) {
  const [editing, setEditing] = useState<{ id: number; name: string } | null>(null);
  const [deleting, setDeleting] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const wanted = editing?.name.trim().toLowerCase();
  const merge = editing && topics.find(({ id, name }) => id !== editing.id && name.toLowerCase() === wanted);

  async function act(work: () => Promise<unknown>) {
    setBusy(true);
    try { await work(); setEditing(null); setDeleting(null); changed(); }
    catch (err) { error(message(err)); } finally { setBusy(false); }
  }

  function rename(event: FormEvent) {
    event.preventDefault();
    if (!editing?.name.trim()) return;
    void act(async () => {
      const stays = await researchRenameTopic(editing.id, editing.name);
      if (filter === editing.id) show(stays);
    });
  }

  return <section className="research-pane"><div className="research-column">
    <h2 className="mt-title">Topics</h2>
    <p className="muted small">Topics group sources about the same subject. Give a topic the name of another to merge the two.</p>
    {topics.length === 0 && <div className="mt-placeholder"><h2>No topics yet</h2>
      <p>Open a source and choose Suggest topics, or add your own.</p></div>}
    {topics.length > 0 && <div className="card research-card"><ul className="research-list">
      {topics.map((topic) => <li key={topic.id} className="row research-spread">
        {editing?.id === topic.id
          ? <form className="row research-grow research-topic-edit" onSubmit={rename}
            onKeyDown={(event) => { if (event.key === "Escape") { event.stopPropagation(); setEditing(null); } }}>
            <input autoFocus aria-label={`New name for ${topic.name}`} maxLength={60} value={editing.name}
              onChange={(event) => setEditing({ id: topic.id, name: event.target.value })} />
            <button className="btn small primary" disabled={busy || !wanted}>{merge ? `Merge into ${merge.name}` : "Save"}</button>
            <button className="btn small" type="button" onClick={() => setEditing(null)}>Cancel</button>
          </form>
          : <>
            <div className="research-grow"><strong>{topic.name}</strong>
              <p className="small muted">{topic.sources} {topic.sources === 1 ? "source" : "sources"}</p></div>
            {deleting === topic.id
              ? <div className="row" role="group" aria-label={`Delete the topic ${topic.name}?`}>
                <span className="small">Delete it? The sources stay.</span>
                <button autoFocus className="btn small danger" disabled={busy} onClick={() => void act(async () => {
                  await researchDeleteTopic(topic.id);
                  if (filter === topic.id) show(null);
                })}>Delete</button>
                <button className="btn small" onClick={() => setDeleting(null)}>Keep it</button>
              </div>
              : <div className="row">
                <button className={`btn small${filter === topic.id ? " active" : ""}`} aria-pressed={filter === topic.id}
                  aria-label={`Show the sources about ${topic.name}`}
                  onClick={() => show(filter === topic.id ? null : topic.id)}>Show sources</button>
                <button className="btn small" aria-label={`Rename ${topic.name}`} onClick={() => { setDeleting(null); setEditing({ id: topic.id, name: topic.name }); }}>Rename</button>
                <button className="btn small" aria-label={`Delete ${topic.name}`} onClick={() => { setEditing(null); setDeleting(topic.id); }}>Delete</button>
              </div>}
          </>}
      </li>)}
    </ul></div>}
  </div></section>;
}
