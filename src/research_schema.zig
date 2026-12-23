//! Research's evidence store: the schema, as the migrations that build it.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const Error = @import("research_types.zig").Error;

/// `PRAGMA user_version` of a current database: the count of `migrations`.
pub const schema_version: i64 = migrations.len;
/// The oldest version a reader (search, the MCP server) can use as it is:
/// it can't migrate, and what came after 4 (the chat, topics) only the desktop reads.
pub const oldest_readable: i64 = 4;

/// Each entry takes the schema from its index to the next version.
pub const migrations = [_][:0]const u8{
    \\CREATE TABLE collections(
    \\  id INTEGER PRIMARY KEY,
    \\  name TEXT NOT NULL UNIQUE,
    \\  created_at INTEGER NOT NULL
    \\);
    \\CREATE TABLE sources(
    \\  id INTEGER PRIMARY KEY,
    \\  canonical_url TEXT NOT NULL UNIQUE,
    \\  submitted_url TEXT NOT NULL,
    \\  title TEXT NOT NULL,
    \\  current_revision_id INTEGER REFERENCES revisions(id),
    \\  created_at INTEGER NOT NULL
    \\);
    \\CREATE TABLE revisions(
    \\  id INTEGER PRIMARY KEY,
    \\  source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    \\  content_sha256 TEXT NOT NULL,
    \\  captured_at INTEGER NOT NULL,
    \\  final_url TEXT NOT NULL
    \\);
    \\CREATE INDEX revisions_source ON revisions(source_id);
    \\CREATE TABLE evidence(
    \\  id INTEGER PRIMARY KEY,
    \\  revision_id INTEGER NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
    \\  ordinal INTEGER NOT NULL,
    \\  kind TEXT NOT NULL CHECK (kind IN ('heading','paragraph','list','code')),
    \\  heading TEXT NOT NULL,
    \\  anchor TEXT NOT NULL,
    \\  text TEXT NOT NULL,
    \\  char_start INTEGER NOT NULL,
    \\  char_end INTEGER NOT NULL,
    \\  UNIQUE (revision_id, ordinal)
    \\);
    \\CREATE TABLE memberships(
    \\  collection_id INTEGER NOT NULL REFERENCES collections(id) ON DELETE CASCADE,
    \\  source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    \\  PRIMARY KEY (collection_id, source_id)
    \\) WITHOUT ROWID;
    \\CREATE INDEX memberships_source ON memberships(source_id);
    \\CREATE TABLE mcp_grants(
    \\  collection_id INTEGER PRIMARY KEY REFERENCES collections(id) ON DELETE CASCADE,
    \\  granted INTEGER NOT NULL,
    \\  epoch INTEGER NOT NULL
    \\);
    \\CREATE VIRTUAL TABLE evidence_fts USING fts5(
    \\  text, heading,
    \\  content='evidence', content_rowid='id',
    \\  tokenize='unicode61 remove_diacritics 2'
    \\);
    \\INSERT INTO collections(name, created_at) VALUES ('default', unixepoch());
    ,
    // 2: vectors. A generation is the manifest its vectors were made with.
    // A block longer than the model reads has several chunks, so a vector's
    // key is (evidence, generation, chunk); `vector` is `dims` little-endian
    // f32, L2-normalised.
    \\CREATE TABLE generations(
    \\  id INTEGER PRIMARY KEY,
    \\  model TEXT NOT NULL,
    \\  model_digest TEXT NOT NULL,
    \\  prefix_version INTEGER NOT NULL,
    \\  chunker_version INTEGER NOT NULL,
    \\  dims INTEGER NOT NULL,
    \\  normalisation TEXT NOT NULL,
    \\  status TEXT NOT NULL CHECK (status IN ('building','active','retired')),
    \\  created_at INTEGER NOT NULL,
    \\  UNIQUE (model_digest, prefix_version, chunker_version, dims, normalisation)
    \\);
    \\CREATE UNIQUE INDEX generations_active ON generations(status) WHERE status = 'active';
    \\CREATE TABLE evidence_vectors(
    \\  evidence_id INTEGER NOT NULL REFERENCES evidence(id) ON DELETE CASCADE,
    \\  generation INTEGER NOT NULL REFERENCES generations(id) ON DELETE CASCADE,
    \\  chunk INTEGER NOT NULL,
    \\  char_start INTEGER NOT NULL,
    \\  char_end INTEGER NOT NULL,
    \\  tokens INTEGER NOT NULL,
    \\  vector BLOB NOT NULL,
    \\  UNIQUE (evidence_id, generation, chunk)
    \\);
    ,
    // 3: per-library Research preferences.
    \\CREATE TABLE research_settings(
    \\  key TEXT PRIMARY KEY,
    \\  value TEXT NOT NULL
    \\) WITHOUT ROWID;
    ,
    // 4: media evidence. Images (their model-generated descriptions, with
    // the publisher's alt text kept apart), transcript segments, sampled
    // video frames and subtitle cues; who produced the text (`provenance`);
    // where it sits in the media (`start_ms`/`end_ms`, `speaker`); and what
    // it points at (`media`: an image URL, a frame's managed file). The
    // table is rebuilt (a CHECK can't be altered) with the same ids, so the
    // FTS rows and vectors that point at them stay valid; `migrate` turns
    // foreign keys off around it so the drop doesn't cascade.
    // `revisions.meta` holds acquisition provenance (JSON: the tool and
    // model versions, a YouTube video id, duration).
    \\CREATE TABLE evidence_new(
    \\  id INTEGER PRIMARY KEY,
    \\  revision_id INTEGER NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
    \\  ordinal INTEGER NOT NULL,
    \\  kind TEXT NOT NULL CHECK (kind IN ('heading','paragraph','list','code','image','transcript','frame','subtitle')),
    \\  heading TEXT NOT NULL,
    \\  anchor TEXT NOT NULL,
    \\  text TEXT NOT NULL,
    \\  char_start INTEGER NOT NULL,
    \\  char_end INTEGER NOT NULL,
    \\  provenance TEXT NOT NULL DEFAULT 'original' CHECK (provenance IN ('original','generated','automated')),
    \\  start_ms INTEGER,
    \\  end_ms INTEGER,
    \\  speaker TEXT NOT NULL DEFAULT '',
    \\  media TEXT NOT NULL DEFAULT '',
    \\  alt TEXT NOT NULL DEFAULT '',
    \\  UNIQUE (revision_id, ordinal)
    \\);
    \\INSERT INTO evidence_new(id, revision_id, ordinal, kind, heading, anchor, text, char_start, char_end)
    \\  SELECT id, revision_id, ordinal, kind, heading, anchor, text, char_start, char_end FROM evidence;
    \\DROP TABLE evidence;
    \\ALTER TABLE evidence_new RENAME TO evidence;
    \\ALTER TABLE revisions ADD COLUMN meta TEXT NOT NULL DEFAULT '{}';
    ,
    // 5: the desktop chat. Questions about one source, or about the whole
    // library (no source), with the answer and the passages it cites (JSON:
    // src/research_chat.zig `Citation`). Never read by the MCP server.
    \\CREATE TABLE research_answers(
    \\  id INTEGER PRIMARY KEY,
    \\  source_id INTEGER REFERENCES sources(id) ON DELETE CASCADE,
    \\  question TEXT NOT NULL,
    \\  answer TEXT NOT NULL,
    \\  citations TEXT NOT NULL,
    \\  model TEXT NOT NULL,
    \\  created_at INTEGER NOT NULL
    \\);
    \\CREATE INDEX research_answers_source ON research_answers(source_id);
    ,
    // 6: topics, the subjects a source is filed under
    // (src/research_topics.zig). `topics_given`: it had some once, so the
    // model doesn't suggest them again by itself.
    \\CREATE TABLE topics(
    \\  id INTEGER PRIMARY KEY,
    \\  name TEXT NOT NULL UNIQUE COLLATE NOCASE
    \\);
    \\CREATE TABLE source_topics(
    \\  source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    \\  topic_id INTEGER NOT NULL REFERENCES topics(id) ON DELETE CASCADE,
    \\  position INTEGER NOT NULL,
    \\  PRIMARY KEY (source_id, topic_id)
    \\) WITHOUT ROWID;
    \\CREATE INDEX source_topics_topic ON source_topics(topic_id);
    \\ALTER TABLE sources ADD COLUMN topics_given INTEGER NOT NULL DEFAULT 0;
    ,
};

/// Bring a database from its `user_version` up to `schema_version`, each
/// step in its own transaction with the version it reaches.
pub fn migrate(db: sqlite.Db) Error!void {
    // SQLite's procedure for rebuilding a table: foreign keys off (a no-op
    // inside a transaction, so set here), checked before each commit.
    try db.exec("PRAGMA foreign_keys=OFF");
    defer db.exec("PRAGMA foreign_keys=ON") catch {};
    while (true) {
        try db.begin(.immediate);
        errdefer db.rollback();
        // Read under the write lock: another process may have just migrated.
        const version = (try db.queryInt("PRAGMA user_version")) orelse 0;
        if (version == schema_version) {
            db.rollback();
            return;
        }
        if (version < 0 or version > schema_version) return error.ResearchSchemaMismatch;
        try db.exec(migrations[@intCast(version)]);
        var buf: [48]u8 = undefined;
        try db.exec(std.fmt.bufPrintZ(&buf, "PRAGMA user_version = {d}", .{version + 1}) catch unreachable);
        if (try db.queryInt("SELECT count(*) FROM pragma_foreign_key_check")) |broken| if (broken != 0) return error.ResearchSchemaMismatch;
        try db.commit();
    }
}
