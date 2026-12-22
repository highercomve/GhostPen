//! The local LLM runner: GhostPen's own executable started as
//! `ghostpen --llm-helper --model <file.gguf> [--mmproj <file.gguf>] [--embed-model <file.gguf>]
//! [--ctx N] [--min-ctx N] [--kv-type f16|q8_0|q4_0] [--flash-attn auto|on|off] [--moe-pct N] [--cpu]` by
//! `local_llm.zig`. A separate process so a crash or an out-of-memory in
//! llama.cpp can't take the app down, Stop can always kill it, and the
//! model's memory is returned when it exits.
//!
//! `--measure [--measure-ctx 65536,131072,262144]` checks the GPU planner
//! instead of serving: for each context and prompt-batch step, one JSON line
//! with the planner's estimate (`Estimate`) beside llama.cpp's own
//! accounting of the same load with every layer on the GPU. The model loads
//! `no_alloc`, so nothing is allocated and any model at any context can be
//! measured, whatever memory is free (scripts/estimator-check.sh).
//!
//! Protocol: JSON lines. Once the model is loaded the helper prints
//!
//!     {"ready":true,"ctx":8192,"gpu":"NVIDIA GeForce RTX 4070","vision":true,"load_ms":2140}
//!
//! then reads requests from stdin, one at a time:
//!
//!     {"id":1,"cmd":"chat","system":"…","user":"…","max_tokens":2048,"temperature":0.2,"think":false}
//!     {"cmd":"cancel"}                        stop the running request
//!
//! With `--mmproj` (the model's vision projector) a chat can carry an image,
//! `"image":"<base64 PNG/JPEG>"`: llama.cpp's mtmd turns it into tokens
//! placed before the user's text.
//!
//! A chat can also carry `"schema":"<JSON Schema>"`: the answer is then JSON
//! matching it (llama.cpp's grammar sampler). With `"think":true` the grammar
//! binds only once the reasoning block is over, so the model reasons freely
//! first. Like GhostReel's runner, a token is drawn as usual and only checked
//! against the grammar; the grammar goes over the whole vocabulary only when
//! that token is rejected (checking every token of a 250k vocabulary at every
//! step is ~2.5x slower).
//!
//! and answers each with progress lines (the prompt's size after its eval,
//! then the generation's count every 250 ms — what `metrics.zig` records for
//! the model service's `/metrics`), deltas and one final line:
//!
//!     {"id":1,"prompt_tokens":52,"prompt_ms":8}
//!     {"id":1,"gen_tokens":37,"gen_ms":250}
//!     {"id":1,"delta":"Hel"}  {"id":1,"delta":"lo"}
//!     {"id":1,"done":true,"prompt_tokens":52,"gen_tokens":9,"prompt_ms":8,"gen_ms":92,"truncated":false,"cancelled":false}
//!     {"id":1,"error":"…"}
//!
//! With `--embed-model` (a small embedding model, e.g. embeddinggemma-300M,
//! with its own context: it runs while a chat is generating):
//!
//!     {"id":2,"cmd":"embed","texts":["a","b"]}
//!     {"id":2,"done":true,"embeddings":[[…],[…]],"model":"embeddinggemma-300M-Q8_0",
//!      "tokens":[3,3],"truncated":[false,false],"n_ctx":2048,"digest":"sha256:…"}
//!
//! `tokens` is each text's length in the model's tokens, `n_ctx` what the
//! model reads and `digest` the SHA-256 of the model file. A longer text is
//! embedded from its first `n_ctx` tokens and marked `truncated`; with
//! `"reject_overflow":true` in the request it fails the request instead:
//!
//!     {"id":2,"error":"…","overflow":{"index":0,"tokens":2311,"n_ctx":2048}}
//!
//! A chat can instead carry `"request":"<OpenAI chat request JSON>"` (the
//! model service's agents): the model's own chat template renders its
//! messages, tool calls and results, and tools (llama.cpp's common/chat.cpp,
//! as llama-server does), the template's lazy tool-call grammar samples, and
//! the answer streams as what each token adds, then the parsed message:
//!
//!     {"id":1,"reasoning":"The user wants"}  {"id":1,"content":"Hi"}
//!     {"id":1,"done":true,…,"message":"{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"…\",\"tool_calls\":[{\"name\":\"read\",\"arguments\":\"{…}\"}]}"}
//!
//! It exits when stdin closes (GhostPen quit or unloaded it). llama.cpp's
//! errors go to stderr, which GhostPen keeps for its error messages.

pub const main = @import("llm_runner.zig").main;
pub const trainedCtx = @import("gguf_context.zig").trainedCtx;
