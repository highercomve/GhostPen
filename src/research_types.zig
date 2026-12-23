//! Research's evidence store: the types every part of it shares (a capture's
//! blocks, citations, scopes, generations, search results), its limits, and
//! the two row helpers every reader uses. No SQL statements live here: see
//! src/research_store.zig for the store itself.

const std = @import("std");
const sqlite = @import("sqlite.zig");

/// The collection sources go to when none is named.
pub const default_collection = "default";

/// Rows one search may return, whatever the caller asks for.
pub const max_search_limit = 50;
/// Neighbouring blocks on each side that one evidence read may return.
pub const max_context = 5;
/// Blocks on each side the desktop reader loads when it shows a whole source.
pub const max_source_blocks = 20_000;
/// Sources one listing returns.
pub const max_sources = 500;
/// What every vector has: embeddinggemma's size (GhostReel's `EMBED_DIM`).
pub const vector_dims = 768;
/// Reciprocal rank fusion's constant: GhostReel's `RRF_K`.
pub const rrf_k: f64 = 60;
/// The best rows each of the keyword and vector rankings gives to the
/// fusion: GhostReel's `CANDIDATES`.
pub const hybrid_candidates = 200;
/// The least cosine for a block to match a query by meaning, and the least
/// share of the best block's. Measured with EmbeddingGemma on ten sites and a
/// video: queries about nothing saved peak at 0.2 to 0.3, what answers a
/// query scores 0.33 to 0.7. Matches by words need neither.
pub const min_cosine = 0.30;
pub const min_cosine_share = 0.65;

pub const Error = sqlite.Error || std.mem.Allocator.Error || error{
    /// The file was written by a newer GhostPen, or (read-only) never set up.
    ResearchSchemaMismatch,
    /// A capture with no evidence blocks: nothing to publish.
    ResearchEmptyCapture,
    ResearchStaleCapture,
    /// `Store.fail_after_evidence` fired (tests).
    ResearchInjectedFault,
    /// A vector that isn't the generation's size.
    ResearchBadVector,
};

pub const Kind = enum {
    heading,
    paragraph,
    list,
    code,
    /// A picture on a page: `text` is its model-generated description,
    /// `alt` the publisher's alt text or caption, `media` its URL.
    image,
    /// A stretch of speech: `text` as transcribed, with `speaker` and times.
    transcript,
    /// A sampled video frame: `text` its description, `media` the frame file.
    frame,
    /// A cue from an imported subtitle file.
    subtitle,

    pub fn parse(text: []const u8) Kind {
        return std.meta.stringToEnum(Kind, text) orelse .paragraph;
    }
};

/// One evidence block of a captured document, in reading order.
/// Who wrote a block's text: the source itself, a model describing it
/// (image and frame descriptions), or speech recognition.
pub const Provenance = enum { original, generated, automated };

pub const Block = struct {
    kind: Kind,
    provenance: Provenance = .original,
    /// Milliseconds into the media (transcript, frame, subtitle); null for pages.
    start_ms: ?i64 = null,
    end_ms: ?i64 = null,
    /// The speaker's label within this source ("Speaker 1"), or empty.
    speaker: []const u8 = "",
    /// What the block points at: an image URL or a managed frame file.
    media: []const u8 = "",
    /// The publisher's alt text or caption, kept apart from a generated description.
    alt: []const u8 = "",
    /// The headings above the block, outermost first ("Guide > Install");
    /// empty when the document has none.
    heading: []const u8 = "",
    /// The nearest heading as a URL fragment ("install"); empty without one.
    anchor: []const u8 = "",
    text: []const u8,
    /// Byte offsets of the block in the extracted document text.
    start: usize,
    end: usize,
};

/// A captured document ready to publish (src/research_capture.zig).
pub const Capture = struct {
    /// What the user typed.
    submitted_url: []const u8,
    /// The source's identity: one row per canonical URL.
    canonical_url: []const u8,
    /// Where the content came from, for citations.
    final_url: []const u8,
    title: []const u8,
    blocks: []const Block,
    /// Source content before optional media descriptions are added.
    original_blocks: ?[]const Block = null,
    expected_revision: ?i64 = null,
    /// The current revision with its descriptions written anew: a new
    /// revision of the same content, and so with the same hash.
    reworded: bool = false,
    /// Asked for again: a new revision also when the content is the same.
    renewed: bool = false,
    /// Acquisition provenance as a JSON object (tool and model versions, a
    /// YouTube video id, duration): stored with the revision.
    meta: []const u8 = "{}",
};

pub const Published = struct {
    source_id: i64,
    revision_id: i64,
    collection_id: i64,
    /// False when the content matched the current revision: nothing written
    /// but the collection membership.
    new_revision: bool,
    evidence_count: usize,
};

/// The collections a reader may see, with the grant epoch of each. Two
/// scopes are equal only when no grant in them was given, taken away or
/// given again in between.
pub const Scope = struct {
    ids: []const i64 = &.{},
    epochs: []const i64 = &.{},

    pub fn eql(a: Scope, b: Scope) bool {
        return std.mem.eql(i64, a.ids, b.ids) and std.mem.eql(i64, a.epochs, b.epochs);
    }

    pub fn contains(self: Scope, id: i64) bool {
        return std.mem.indexOfScalar(i64, self.ids, id) != null;
    }

    /// The scope cut down to one collection (empty when it isn't in it).
    pub fn only(self: Scope, id: i64) Scope {
        const at = std.mem.indexOfScalar(i64, self.ids, id) orelse return .{};
        return .{ .ids = self.ids[at .. at + 1], .epochs = self.epochs[at .. at + 1] };
    }
};

/// Where a piece of evidence comes from: everything a citation needs.
pub const Citation = struct {
    kind: Kind = .paragraph,
    provenance: Provenance = .original,
    start_ms: ?i64 = null,
    end_ms: ?i64 = null,
    speaker: []const u8 = "",
    media: []const u8 = "",
    alt: []const u8 = "",
    source_id: i64,
    source_title: []const u8,
    final_url: []const u8,
    revision_id: i64,
    evidence_id: i64,
    heading: []const u8,
    anchor: []const u8,
};

pub const Hit = struct {
    provenance: Provenance = .original,
    start_ms: ?i64 = null,
    end_ms: ?i64 = null,
    speaker: []const u8 = "",
    media: []const u8 = "",
    alt: []const u8 = "",
    citation: Citation,
    ordinal: i64,
    kind: Kind,
    /// An excerpt of the block's text with the matched terms in [brackets].
    snippet: []const u8,
};

pub const Neighbour = struct {
    provenance: Provenance = .original,
    start_ms: ?i64 = null,
    end_ms: ?i64 = null,
    speaker: []const u8 = "",
    media: []const u8 = "",
    alt: []const u8 = "",
    evidence_id: i64,
    ordinal: i64,
    kind: Kind,
    heading: []const u8,
    text: []const u8,
};

pub const Evidence = struct {
    provenance: Provenance = .original,
    start_ms: ?i64 = null,
    end_ms: ?i64 = null,
    speaker: []const u8 = "",
    media: []const u8 = "",
    alt: []const u8 = "",
    citation: Citation,
    ordinal: i64,
    kind: Kind,
    text: []const u8,
    char_start: i64,
    char_end: i64,
    captured_at: i64,
    /// False when the source has been captured again since: the citation
    /// still reads, from the revision it was made on.
    current: bool,
    /// The blocks around it in the same revision, in reading order.
    before: []const Neighbour,
    after: []const Neighbour,
};

pub const Source = struct {
    source_id: i64,
    title: []const u8,
    canonical_url: []const u8,
    final_url: []const u8,
    revision_id: i64,
    captured_at: i64,
    evidence_count: i64,
};

pub const Collection = struct {
    id: i64,
    name: []const u8,
    granted: bool,
    sources: i64,
};

/// What a generation's vectors were made with: vectors of two manifests
/// are never compared.
pub const Manifest = struct {
    /// The model's name, for people ("embeddinggemma-300M-Q8_0").
    model: []const u8,
    /// "sha256:<hex>" of the model file.
    model_digest: []const u8,
    /// The document and query prefixes (research_embed.prefix_version).
    prefix_version: u32,
    /// How blocks are cut into chunks (research_embed.chunker_version).
    chunker_version: u32,
    dims: u32 = vector_dims,
    normalisation: []const u8 = "l2",
};

pub const GenerationStatus = enum {
    /// Being filled beside the active one; search doesn't read it yet.
    building,
    /// What search reads. At most one.
    active,
    /// Replaced: its vectors are gone and late work for it is discarded.
    retired,
};

pub const Generation = struct {
    id: i64,
    status: GenerationStatus,
    manifest: Manifest,
};

/// An evidence block of a current revision that has no vector yet.
pub const Pending = struct {
    evidence_id: i64,
    revision_id: i64,
    text: []const u8,
};

/// One chunk's vector, ready to attach. Every chunk of a block comes in
/// the same `attachVectors` call.
pub const VectorRow = struct {
    evidence_id: i64,
    /// The revision the text was read from: checked again at the write.
    revision_id: i64,
    chunk: u32 = 0,
    /// Byte offsets of the chunk in the block's text.
    char_start: usize,
    char_end: usize,
    tokens: usize,
    vector: []const f32,
};

pub const Attached = struct {
    /// Blocks whose vectors were written.
    attached: usize = 0,
    /// Blocks dropped: their revision is no longer the source's current
    /// one (captured again, or purged) since the text was read.
    discarded: usize = 0,
    /// The generation was retired meanwhile: nothing was written.
    generation_retired: bool = false,
};

/// How far the vectors of a scope are (for `research embed` and the UI).
pub const Coverage = struct {
    /// Null before the first vector was ever attached.
    generation: ?Generation,
    /// Blocks of current revisions in the scope with vectors in it.
    embedded: i64,
    /// Blocks of current revisions in the scope without.
    pending: i64,
};

pub const SearchMode = enum { keyword, hybrid };

/// Why a search that could have been hybrid was keyword only.
pub const Fallback = enum {
    none,
    /// The caller had no query vector: the model service is off or busy.
    embeddings_unavailable,
    /// Nothing was embedded yet (`ghostpen research embed`).
    no_vectors,
    /// The query was embedded by another model than the vectors.
    model_changed,

    pub fn message(self: Fallback) []const u8 {
        return switch (self) {
            .none => "",
            .embeddings_unavailable => "embeddings unavailable: the GhostPen model service didn't answer, so this is keyword search only",
            .no_vectors => "embeddings unavailable: nothing is embedded yet (run `ghostpen research embed`), so this is keyword search only",
            .model_changed => "embeddings unavailable: the embedding model changed since the sources were embedded (run `ghostpen research embed`), so this is keyword search only",
        };
    }
};

/// A query's embedding, with the model that made it.
pub const QueryVector = struct {
    vector: []const f32,
    /// "sha256:<hex>" of the model file: must be the active generation's.
    model_digest: []const u8,
};

pub const Search = struct {
    hits: []Hit,
    /// What ranked `hits`.
    mode: SearchMode,
    /// Set when `mode` is keyword though a hybrid search was possible.
    fallback: Fallback = .none,
};

/// One row of a fused ranking.
pub const Fused = struct { id: i64, score: f64 };

/// What narrows a search besides its words.
pub const Filter = struct {
    /// A JSON array of kind names (`["image","frame"]`); null = every kind.
    kinds_json: ?[]const u8 = null,
    /// Mark matched terms with private-use characters (the desktop app
    /// styles them) instead of [brackets].
    desktop_markers: bool = false,
    /// Only blocks written this way; null = any.
    provenance: ?Provenance = null,
    /// Only this source's blocks.
    source_id: ?i64 = null,
    /// Only these sources' blocks: a JSON array of ids.
    sources_json: ?[]const u8 = null,
};

/// One search: the words, the most rows wanted and, for a hybrid search,
/// the query's embedding.
pub const Query = struct {
    text: []const u8,
    limit: usize,
    vector: ?QueryVector = null,
    filter: Filter = .{},
    /// A question rather than search words: any of its longer words matches,
    /// not all of them.
    any_word: bool = false,
    /// Keep matches by meaning however far they are (`min_cosine`).
    any_distance: bool = false,
};

/// The scope's collection IDs as a JSON array, for `json_each`.
pub fn scopeJson(arena: std.mem.Allocator, scope: Scope) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (scope.ids, 0..) |id, i| {
        if (i > 0) try out.append(arena, ',');
        try out.print(arena, "{d}", .{id});
    }
    try out.append(arena, ']');
    return out.items;
}

/// Fill `result`'s media fields from the six columns starting at `col`:
/// provenance, start_ms, end_ms, speaker, media, alt.
pub fn readMedia(arena: std.mem.Allocator, q: sqlite.Stmt, col: u15, result: anytype) Error!void {
    result.provenance = std.meta.stringToEnum(Provenance, q.columnText(col)) orelse .original;
    result.start_ms = if (q.columnIsNull(col + 1)) null else q.columnInt(col + 1);
    result.end_ms = if (q.columnIsNull(col + 2)) null else q.columnInt(col + 2);
    result.speaker = try arena.dupe(u8, q.columnText(col + 3));
    result.media = try arena.dupe(u8, q.columnText(col + 4));
    result.alt = try arena.dupe(u8, q.columnText(col + 5));
}

/// The columns a citation is read from, for a query over `evidence e`,
/// `revisions r` and `sources s`: `readCited` reads them from column 0, and
/// a query's own columns follow from `cited_columns_len` on.
pub const cited_columns =
    \\e.id, e.revision_id, e.ordinal, e.kind, e.heading, e.anchor, s.id, s.title, r.final_url,
    \\e.provenance, e.start_ms, e.end_ms, e.speaker, e.media, e.alt
;
pub const cited_columns_len = 15;

/// A row's citation and where the block stands in its revision.
pub const Cited = struct { citation: Citation, ordinal: i64 };

/// Read `cited_columns` from the current row of `q`.
pub fn readCited(arena: std.mem.Allocator, q: sqlite.Stmt) Error!Cited {
    return .{
        .citation = .{
            .evidence_id = q.columnInt(0),
            .revision_id = q.columnInt(1),
            .kind = .parse(q.columnText(3)),
            .heading = try arena.dupe(u8, q.columnText(4)),
            .anchor = try arena.dupe(u8, q.columnText(5)),
            .source_id = q.columnInt(6),
            .source_title = try arena.dupe(u8, q.columnText(7)),
            .final_url = try arena.dupe(u8, q.columnText(8)),
            .provenance = std.meta.stringToEnum(Provenance, q.columnText(9)) orelse .original,
            .start_ms = if (q.columnIsNull(10)) null else q.columnInt(10),
            .end_ms = if (q.columnIsNull(11)) null else q.columnInt(11),
            .speaker = try arena.dupe(u8, q.columnText(12)),
            .media = try arena.dupe(u8, q.columnText(13)),
            .alt = try arena.dupe(u8, q.columnText(14)),
        },
        .ordinal = q.columnInt(2),
    };
}

/// Copy a citation's media fields onto the result that carries it (`Hit`,
/// `Evidence`): both say the same.
pub fn mediaFromCitation(result: anytype) void {
    result.kind = result.citation.kind;
    inline for (.{ "provenance", "start_ms", "end_ms", "speaker", "media", "alt" }) |field|
        @field(result, field) = @field(result.citation, field);
}
