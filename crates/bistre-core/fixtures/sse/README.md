# SSE wire fixtures

One directory per `ProviderDialect::as_str()` value; each `<name>.sse` file is a complete
response body exactly as the provider streams it (LF line endings, blank line after each event).
Tests load them with `test_support::sse_fixture(dialect, name)` and serve them through
`test_support::MockServer`.

| File | Shape |
|---|---|
| `openai/text.sse` | Responses API: `response.created`, two `response.output_text.delta`, `response.completed` with usage |
| `anthropic/text.sse` | Messages API: `message_start`, text block with `ping`, `message_delta` (`end_turn`), `message_stop` |
| `google_gemini/text_interactions.sse` | Interactions API: two `step.delta` text events, `interaction.completed` with usage |
| `google_gemini/text_generate_content.sse` | `streamGenerateContent?alt=sse`: two candidate chunks, `finishReason: STOP`, `usageMetadata` |
| `custom_openai/text.sse` | Chat Completions: two chunks, usage-only chunk, `[DONE]` |
| `custom_openai/quirk_sse_event_error_502.sse` | SSE `event: error` + `id:` header with numeric `code: 502` payload |
| `custom_openai/quirk_openrouter_finish_error_and_redacted.sse` | OpenRouter `reasoning: "[REDACTED]"` placeholder + `finish_reason: "error"` |
| `custom_openai/quirk_string_error_429.sse` | HTTP 200 string error envelope with 429 rate-limit message |
| `custom_openai/quirk_tool_index_reset_and_repeated_prefix.sse` | Reset `index: 0` sequential tool calls, repeated-prefix name chunks, JSON repair, and non-object rejection without `[DONE]` |
| `openai/quirk_response_error_429.sse` | Responses API `response.error` event with numeric `code: 429` |
| `openai/quirk_completed_pending_slots.sse` | Responses API pending tool slots finalized at `response.completed` with repair and primitive rejection |
| `anthropic/quirk_dup_index_and_eof_tool.sse` | Duplicate `index: 0` flushing prior signed thinking block and EOF finalizing valid `tool_use` without `content_block_stop` |
| `google_gemini/quirk_nested_partial_args.sse` | Classic `streamGenerateContent` nested `$.a.b` `partialArgs` JSONPaths |

Provenance: written by hand from each provider's published streaming reference, not captured
from a live account. They are `[UNVERIFIED]` against the live docs until a live provider pass
re-checks every event name and field.
