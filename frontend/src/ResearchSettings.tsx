import { useEffect, useState, type KeyboardEvent, type ReactNode } from "react";
import {
  copyText, researchEmbeddingStatus, researchGrant, researchListCollections, researchMcpCommand,
  researchModelsStatus, researchRevoke, researchSetAutoTopics, researchSetKeepMedia, researchSetVisionProfile, researchTestVision,
  type ResearchClient, type ResearchCollection, type ResearchEmbeddingStatus, type ResearchModelsStatus,
} from "./api";
import { VideoHelperRows } from "./ResearchVideo";
import "./Research.css";

const EMBEDDING_STATUS: Record<ResearchEmbeddingStatus["service"], string> = {
  ready: "Ready", not_downloaded: "Not downloaded", service_not_running: "Service not running", unavailable: "Unavailable",
};

function message(err: unknown) {
  return err instanceof Error ? err.message : String(err);
}



export function activateTab(event: KeyboardEvent<HTMLDivElement>) {
  if (!["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) return;
  const tabs = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>('[role="tab"]:enabled'));
  const current = tabs.findIndex((tab) => tab === event.target);
  if (current < 0) return;
  event.preventDefault();
  const next = event.key === "Home" ? 0 : event.key === "End" ? tabs.length - 1
    : (current + (event.key === "ArrowRight" ? 1 : -1) + tabs.length) % tabs.length;
  tabs[next].focus();
  tabs[next].click();
}

export function Card({ title, children }: { title: string; children: ReactNode }) {
  return <section className="card research-card"><h3>{title}</h3>{children}</section>;
}

export default function ResearchSettings({ collections, copy, error, refresh, embeddings, indexButton, embeddingRow, setupReason, indexMessage, heading = true }: {
  heading?: boolean;
  embeddingRow?: React.Ref<HTMLLIElement>;
  setupReason?: string | null;
  indexMessage?: string;
  embeddings: ResearchEmbeddingStatus | null;
  indexButton?: ReactNode;
  collections: ResearchCollection[];
  copy: (text: string, label: string) => void;
  error: (message: string) => void;
  refresh: () => void;
}) {
  const [models, setModels] = useState<ResearchModelsStatus | null>(null);
  const [savingProfile, setSavingProfile] = useState(false);

  const [testing, setTesting] = useState(false);
  const [testResult, setTestResult] = useState("");
  const [testFailed, setTestFailed] = useState(false);
  const [savingMedia, setSavingMedia] = useState(false);

  useEffect(() => {
    let active = true;
    researchModelsStatus().then((status) => { if (active) setModels(status); })
      .catch((err) => { if (active) error(message(err)); });
    return () => { active = false; };
  }, [error]);

  async function chooseVisionProfile(profileId: string) {
    setSavingProfile(true);
    setTestResult("");
    try {
      await researchSetVisionProfile(profileId);
      setModels((current) => current && { ...current, vision_profile: profileId });
    } catch (err) { error(message(err)); }
    finally { setSavingProfile(false); }
  }

  async function testVision(profileId: string) {
    setTesting(true);
    setTestResult("");
    setTestFailed(false);
    try { setTestResult(await researchTestVision(profileId)); }
    catch (err) {
      setTestFailed(true);
      setTestResult(message(err));
    } finally { setTesting(false); }
  }

  async function saveKeepMedia(keep: boolean) {
    setSavingMedia(true);
    try {
      await researchSetKeepMedia(keep);
      setModels((current) => current && { ...current, keep_media: keep });
    } catch (err) { error(message(err)); }
    finally { setSavingMedia(false); }
  }

  async function saveAutoTopics(on: boolean) {
    try {
      await researchSetAutoTopics(on);
      setModels((current) => current && { ...current, auto_topics: on });
    } catch (err) { error(message(err)); }
  }

  const vision = models?.vision_profiles.find(({ id }) => id === models.vision_profile);
  const [selected, setSelected] = useState<number | null>(null);
  const [client, setClient] = useState<ResearchClient | null>(null);
  const [format, setFormat] = useState<"cli" | "json">("cli");
  const [busy, setBusy] = useState<number | null>(null);
  const current = collections.find(({ id }) => id === selected) ?? collections.find(({ granted }) => granted)
    ?? collections.find(({ sources }) => sources > 0) ?? collections[0];
  const name = current?.name;
  useEffect(() => {
    setClient(null);
    if (!name) return;
    let active = true;
    researchMcpCommand(name).then((config) => { if (active) setClient(config); })
      .catch((err) => { if (active) error(message(err)); });
    return () => { active = false; };
  }, [name, error]);

  async function changeGrant(collection: ResearchCollection) {
    setBusy(collection.id);
    setSelected(collection.id);
    try {
      if (collection.granted) await researchRevoke(collection.name);
      else await researchGrant(collection.name);
      refresh();
    } catch (err) { error(message(err)); }
    finally { setBusy(null); }
  }

  const config = client && JSON.stringify({
    mcpServers: { "ghostpen-research": {
      command: client.executable, args: client.args,
      ...(client.database_override ? { env: { GHOSTPEN_RESEARCH_DB: client.database_override } } : {}),
    } },
  }, null, 2);

  return <section className="research-pane">
    {heading && <header className="settings-section-header"><h2>Research settings</h2></header>}
    <div className="research-split">
      <Card title="MCP access">
        <p className="muted small">Grant MCP clients read-only access to individual collections. Collection access is off by default.</p>
        <ul className="research-list">{collections.map((collection) => <li className="row research-spread" key={collection.id}>
          <div className="research-grow"><strong>{collection.name}</strong>
            <p className="muted small">{collection.sources} {collection.sources === 1 ? "source" : "sources"} · {collection.granted ? "Read access granted" : "Private"}</p></div>
          <label className="row research-grant"><input type="checkbox" checked={collection.granted}
            disabled={busy !== null} onChange={() => void changeGrant(collection)} /> Allow MCP access
            <span className="research-sr-only"> to {collection.name}</span></label>
        </li>)}</ul>
        {current && <div className="research-client">
          <h3>Client setup</h3>
          <label className="research-scope">Collection <select value={current.id} onChange={(e) => setSelected(Number(e.target.value))}>
            {collections.map(({ id, name: label }) => <option key={id} value={id}>{label}</option>)}
          </select></label>
          {!current.granted && <p className="small muted">Grant access before connecting a client.</p>}
          {client && config && <>
            <div className="row research-segmented" role="tablist" aria-label="Client setup format" onKeyDown={activateTab}>
              <button className={`btn small${format === "cli" ? " active" : ""}`} role="tab" aria-selected={format === "cli"} tabIndex={format === "cli" ? 0 : -1}
                onClick={() => setFormat("cli")}>CLI command</button>
              <button className={`btn small${format === "json" ? " active" : ""}`} role="tab" aria-selected={format === "json"} tabIndex={format === "json" ? 0 : -1}
                onClick={() => setFormat("json")}>JSON config</button>
            </div>
            <pre aria-label={format === "cli" ? "CLI command" : "MCP JSON config"} tabIndex={0}>{format === "cli" ? client.command_line : config}</pre>
            <button className="btn small" onClick={() => format === "cli"
              ? copy(client.command_line, "CLI command copied") : copy(config, "JSON config copied")}>
              {format === "cli" ? "Copy CLI command" : "Copy JSON config"}
            </button>
          </>}
        </div>}
      </Card>
      <div>
        <Card title="Models">
          <ul className="research-list">
            <li className="research-embedding-settings">
              <label>Vision profile · Describes images and video frames, suggests topics
                {models && <select value={models.vision_profile} disabled={savingProfile || testing}
                  title={vision && [vision.name, vision.service, vision.model].filter(Boolean).join(" · ")}
                  onChange={(event) => void chooseVisionProfile(event.target.value)}>
                  {models.vision_profiles.map(({ id, name, service, model }) =>
                    <option key={id} value={id}>{[name, service, model].filter(Boolean).join(" · ")}</option>)}
                </select>}
              </label>
              {vision?.remote && <p className="small muted">Images and video frames are sent to {vision.service}.</p>}
              <label className="checkbox"><input type="checkbox" checked={models?.auto_topics ?? false} disabled={!models}
                onChange={(event) => void saveAutoTopics(event.target.checked)} /> Suggest topics after each import</label>
              {vision?.remote && models?.auto_topics && <p className="small muted">For that, parts of each source's text or transcript are sent to {vision.service} too.</p>}
              <div className="row"><button className="btn small" disabled={!vision || savingProfile || testing}
                onClick={() => { if (vision) void testVision(vision.id); }}>{testing ? "Testing…" : "Test vision"}</button></div>
              {testResult && <p className="small" role={testFailed ? "alert" : "status"}>{testResult}</p>}
            </li>
            <li className="research-embedding-settings" ref={embeddingRow} tabIndex={-1}>
              <div><strong>Embedding model</strong>
                <p>{models?.embedding_model ?? "Loading model…"}</p>
                <p className="small muted">{embeddings
                  ? `${embeddings.embedded} / ${embeddings.embedded + embeddings.pending} passages with vectors`
                  : "Checking embeddings…"}</p>
                {embeddings?.reason && <p className="small muted">{embeddings.reason}</p>}
                {setupReason && setupReason !== embeddings?.reason && <p className="small muted">{setupReason}</p>}
                {indexButton && embeddings?.service === "not_downloaded" && <p className="small muted">
                  Place embeddinggemma-300M-Q8_0.gguf in a GhostPen model folder, restart GhostPen, then select Index now.
                </p>}
                {indexButton && embeddings?.service === "service_not_running" && <p className="small muted">
                  Start or restart the model service in Settings → Connections, then select Index now.
                </p>}
                {indexMessage && <p className="small muted" role="status">{indexMessage}</p>}
              </div>
              <div className="row research-spread">
                {embeddings && <span className={`mt-badge ${embeddings.service === "ready" ? "research-ready" : "research-original"}`}>
                  {EMBEDDING_STATUS[embeddings.service]}
                </span>}
                {indexButton}
              </div>
            </li>
          </ul>
        </Card>
        <Card title="Import helpers">
          <ul className="research-list">
            <VideoHelperRows />
            <li><label className="checkbox"><input type="checkbox" checked={models?.keep_media ?? false}
              disabled={!models || savingMedia} onChange={(event) => void saveKeepMedia(event.target.checked)} />
              Keep downloaded videos</label></li>
          </ul>
        </Card>
      </div>
    </div>
  </section>;
}


export function ResearchSettingsPanel() {
  const [collections, setCollections] = useState<ResearchCollection[]>([]);
  const [embeddings, setEmbeddings] = useState<ResearchEmbeddingStatus | null>(null);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [revision, setRevision] = useState(0);
  useEffect(() => {
    let active = true;
    researchListCollections().then((data) => { if (active) setCollections(data); })
      .catch((err) => { if (active) setError(message(err)); });
    researchEmbeddingStatus(null).then((data) => { if (active) setEmbeddings(data); })
      .catch((err) => { if (active) setError(message(err)); });
    return () => { active = false; };
  }, [revision]);

  function copy(text: string, label: string) {
    copyText(text).then(() => setNotice(label)).catch((err) => setError(message(err)));
  }

  return <>
    {error && <p role="alert">{error}</p>}
    {notice && <p role="status">{notice}</p>}
    <ResearchSettings collections={collections} embeddings={embeddings} copy={copy} error={setError}
      refresh={() => setRevision((value) => value + 1)} heading={false} />
  </>;
}
