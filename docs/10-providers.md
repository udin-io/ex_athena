# 10 · Providers — Talking to LLMs

> **What this answers:** how does ExAthena run the same agent code across Ollama / OpenAI / Claude / Gemini / llamacpp? What does the `Provider` behaviour guarantee?
> **Audience:** consumers configuring providers; contributors adding a new backend.

---

## The provider abstraction

```mermaid
flowchart TD
  caller([Loop / ReAct / Structured]) --> beh{Provider behaviour}
  beh -- query/2 --> q[one-shot · returns Response]
  beh -- stream/3 --> s[streaming · callback per Event · returns Response]
  beh -- capabilities/0 --> c[capability map]

  beh -.implementations.-> req[Providers.ReqLLM]
  beh -.implementations.-> mock[Providers.Mock]
  beh -.you can also implement.-> custom[Custom module]

  req --> ollama[Ollama]
  req --> openai[OpenAI / OpenRouter / vLLM / LM Studio / Together / Groq]
  req --> claude[Anthropic Claude]
  req --> gemini[Google Gemini]
  req --> llamacpp[llama.cpp]

  classDef beh fill:#bfdbfe,stroke:#1e40af;
  class beh beh;
```

Source: [`ExAthena.Provider`](../lib/ex_athena/provider.ex). The contract:

```elixir
@callback query(Request.t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
@callback stream(Request.t(), (Streaming.Event.t() -> term()), keyword()) ::
            {:ok, Response.t()} | {:error, term()}
@callback capabilities() :: Capabilities.t()
@callback embed(String.t() | [String.t()], keyword()) ::
            {:ok, Embedding.t()} | {:error, term()}
@callback list_models(keyword()) :: {:ok, [Model.t()]} | {:error, term()}

@optional_callbacks [
  stream: 3, capabilities: 1, list_models: 0, list_models: 1, embed: 2
]
```

The Loop calls `stream/3` when `:on_event` is set, `query/2` otherwise.

`embed/2` sits outside the loop — it serves `ExAthena.embed/2` for retrieval
layers, not inference. It is optional because not every provider is an
inference endpoint (`:claude_code` is a self-contained agent CLI); providers
that implement it advertise `embeddings: true` so callers can feature-detect
before building on it. See the [Embeddings guide](../guides/embeddings.md).

`list_models/1` likewise sits outside the loop — it serves
`ExAthena.list_models/2` for model pickers. It takes opts because *which*
models exist depends on where the provider is pointed: two Ollama daemons hold
different models, and an API key narrows a cloud catalog to what the account can
actually call. `list_models/0` is the older, config-blind form; a provider
implements whichever it can answer and advertises `model_listing: true`.
`ExAthena.list_models/2` prefers arity 1, falls back to arity 0, and lifts that
form's bare strings into `ExAthena.Model` structs so callers see one shape.

---

## Request → Response normalisation

```mermaid
sequenceDiagram
  autonumber
  participant M as Mode
  participant P as Provider
  participant L as req_llm
  participant API as Remote API

  M->>P: query(%Request{}, opts)
  P->>P: build wire payload (provider-specific)
  P->>L: req_llm.run(payload)
  L->>API: HTTP / SDK call
  API-->>L: provider-native response
  L-->>P: normalised partial
  P->>P: parse → {text, tool_calls, usage, finish_reason}
  P-->>M: {:ok, %Response{}} or {:error, %Error{}}
```

`Request`, `Response`, `Streaming.Event`, and `Error` are the canonical types ([`lib/ex_athena/request.ex`](../lib/ex_athena/request.ex), [`response.ex`](../lib/ex_athena/response.ex), [`streaming.ex`](../lib/ex_athena/streaming.ex), [`error.ex`](../lib/ex_athena/error.ex)).

A `Response` carries `text`, `tool_calls`, `usage`, `finish_reason`, `model`, `provider`. Streaming `Event`s flow as deltas while accumulating into the same final `Response`.

---

## Capabilities

Every provider declares a capabilities map at compile time:

```elixir
%{
  max_tokens: 128_000,
  native_tool_calls: true,
  streaming: true,
  multimodal: %{image_inline: true, image_url: true, file: false},
  supports_response_format_json_schema: true,
  …
}
```

Source schema: [`lib/ex_athena/capabilities.ex`](../lib/ex_athena/capabilities.ex).

The Loop reads these to decide:

- **Tool-call parser tier**: `native_tool_calls: false` triggers TextTagged augmentation ([06](06-messages-and-tool-calls.md)).
- **Compaction trigger**: `max_tokens` feeds the estimate ([12](12-compaction.md)).
- **Multimodal forwarding**: which `ContentPart` types are passed through vs. text-encoded.
- **Streaming**: `stream/3` is only attempted when `streaming: true`.

Pass `capabilities: %{…}` to `Loop.run/2` to override per-call.

---

## ReqLLM — the multi-backend adapter

```mermaid
flowchart LR
  req[Providers.ReqLLM] --> mux{backend opt}
  mux -- :ollama --> oll[Ollama HTTP API]
  mux -- :openai_compatible --> oai[OpenAI-style chat completions<br/>+ streaming SSE]
  mux -- :claude --> ant[Anthropic Messages API]
  mux -- :gemini --> gem[Google Gemini API]
  mux -- :llamacpp --> llc[llama.cpp server]
```

Source: [`lib/ex_athena/providers/req_llm.ex`](../lib/ex_athena/providers/req_llm.ex). Built on top of [`req_llm`](https://hex.pm/packages/req_llm); ExAthena treats it as a normaliser that handles wire-format differences.

Configuration:

```elixir
# config/config.exs
config :ex_athena, default_provider: :ollama

config :ex_athena, :ollama,
  base_url: "http://localhost:11434",
  model: "llama3.1"

config :ex_athena, :openai_compatible,
  base_url: "https://api.openai.com/v1",
  api_key: System.get_env("OPENAI_API_KEY"),
  model: "gpt-4o-mini"

config :ex_athena, :claude,
  api_key: System.get_env("ANTHROPIC_API_KEY"),
  model: "claude-opus-4-8"

config :ex_athena, :gemini,
  api_key: System.get_env("GEMINI_API_KEY"),
  model: "gemini-2.5-flash"
```

Per-call override always wins:

```elixir
ExAthena.run(prompt, provider: :claude, model: "claude-sonnet-4-6")
```

Gemini calls go through one extra layer,
[`ExAthena.Providers.ReqLLM.Gemini`](../lib/ex_athena/providers/req_llm/gemini.ex).
It builds req_llm's Google request, then moves the key from the URL to the
`x-goog-api-key` header, adds a JSON Schema to the body for
`ExAthena.StructuredOutput`, and reports Google's safety blocks as
`:content_filter`. A call with no key stops there with `:unauthorized`. The
workarounds and the req_llm behaviour behind each are in the module's comment.

Every req_llm-backed provider takes `log_bodies: false`, which keeps message
text, replies and provider error bodies out of the adapter's log.

---

## Reasoning effort

Reasoning models decide for themselves how long to think, and several of them
decide badly. Qwen3.8 ships pinned at `xhigh` and will spend a whole completion
budget circling one problem — the behaviour behind
[#198](https://github.com/udin-io/ex_athena/issues/198) — which in an agent loop
costs a turn rather than an answer, because the reasoning channel eats the cap
before the tool call is emitted — the condition the adapter reports as
`:error_thinking_starved`.

`:reasoning_effort` buys the cap back:

```elixir
# One run
ExAthena.run(prompt, provider: :llamacpp, reasoning_effort: :medium)

# Every run
config :ex_athena, :model, reasoning_effort: :medium
```

The ladder is `:none`, `:minimal`, `:low`, `:medium`, `:high`, `:xhigh` — req_llm's
canonical one, so the level means the same thing whichever backend answers. The
request wins over the config rail; omitting both sends nothing at all, which is
not the same as sending a level: it leaves the model on its own default. The
settings modal edits the same rail, so a value set there governs library, TUI and
browser runs alike.

Three things are worth knowing before pinning a level:

- **The model, not this list, decides what it accepts.** Qwen3.8's chat template
  understands `low`, `medium` and `xhigh` and raises on the others; llama.cpp
  passes whatever you send straight into that template. A level a model does not
  know is a failed request from that server, not a warning from here.
- **Ollama drops the setting.** It substitutes its own chat template, and the
  reasoning-effort logic lives in the one it discards, so a level set against an
  Ollama backend reaches the server and changes nothing. Use `llama-server
  --jinja` (or vLLM) when the level has to bite.
- **Providers that have no such concept ignore it.** The Claude Code adapter
  forwards an explicit allowlist and this is not on it, so setting a level
  globally never breaks a run against a provider that cannot use it.

---

## The prompt cache on a local server

Ollama and llama.cpp reuse their cache only for the part of a prompt that
matches the previous request from the start. Qwen3.5-family models (Ollama
reports `qwen3.8:27b` as family `qwen35`) are hybrid: their recurrent layers
cannot roll back to any position, so the server restores a checkpoint it saved
shortly before the end of an earlier prompt. On Ollama 0.40 that checkpoint
sat 512 tokens before the end. A checkpoint survives only while everything
before it is unchanged.

So the adapter sends each assistant reply in one form on every call that
carries it ([#330](https://github.com/udin-io/ex_athena/issues/330)). A
reply's reasoning never goes back verbatim; a reply whose text is blank, as a
thinking model's tool turn often is, carries an `[earlier turn]` line with
what it concluded. `test/ex_athena/providers/stable_history_test.exs` holds the
rule: each request repeats the previous request's history byte for byte.

The notes the loop adds after the last tool result (the progress ledger, the
phase, budget and research notes) change every call by design. They stay cheap
only while they are short. Once they pass the checkpoint's distance from the
end, the checkpoint falls inside text the next call drops: in a probe with
1,570 bytes of notes, four calls in a row cached nothing. So the ledger takes
only the room the other notes leave in 1,200 bytes (about 400 tokens of text
full of paths and numbers), dropping its oldest conclusions first and always
keeping the newest. With 1,157 bytes of notes the same probe's cached count
grew every call. Near a budget's end the wrap-up note alone takes 972 bytes,
so the notes can still pass the cap there. A host's chat-params hook that
injects a message on every call adds to the same notes, outside the cap.

---

## Mock provider (tests)

[`Providers.Mock`](../lib/ex_athena/providers/mock.ex) is a scripted test double:

```elixir
ExAthena.run(prompt,
  provider: :mock,
  provider_opts: [
    responses: [
      %{tool_calls: [%{id: "1", name: "read", arguments: %{"file_path" => "mix.exs"}}]},
      %{text: "Found ex_athena pinned at v0.11."}
    ]
  ]
)
```

Each `Mock.query/2` shifts the next scripted response off the queue. Tests use this to assert exact iteration counts, finish reasons, and tool dispatch.

---

## Writing a custom provider

Minimum:

```elixir
defmodule MyApp.OpenRouter do
  @behaviour ExAthena.Provider

  alias ExAthena.{Request, Response, Error}

  @impl true
  def query(%Request{} = req, opts) do
    body = build_payload(req)
    case Req.post(url(opts), json: body, headers: headers(opts)) do
      {:ok, %{status: 200, body: %{"choices" => [%{"message" => msg} | _], "usage" => usage}}} ->
        {:ok, %Response{text: msg["content"], tool_calls: parse_tcs(msg["tool_calls"]), usage: usage}}
      {:ok, %{status: s}} when s in [401, 403] ->
        {:error, Error.new(:provider_auth, "openrouter rejected credentials", provider: :openrouter)}
      {:error, reason} ->
        {:error, Error.new(:network, inspect(reason), provider: :openrouter)}
    end
  end

  @impl true
  def capabilities, do: %{native_tool_calls: true, streaming: false, max_tokens: 128_000}
end

ExAthena.run(prompt, provider: MyApp.OpenRouter)
```

The Loop will use `query/2` only (no `stream/3` declared). If you implement `stream/3`, advertise `streaming: true` and the Loop will use it when `:on_event` is set.

For streaming, your provider should call `callback.(%ExAthena.Streaming.Event{kind: :delta, text: chunk})` for each token, then return `{:ok, %Response{}}` at the end.

---

## Error mapping

Providers should surface errors as `{:error, %ExAthena.Error{kind: …, message: …, provider: …}}` so the kernel can classify uniformly:

| Provider HTTP / SDK status | Suggested `Error.kind` | Loop finish_reason |
|---|---|---|
| 401, 403 | `:unauthorized` | `:error_provider_auth` (`:fatal`) |
| 429 with retry-after | `:rate_limited`, with `retry_after_ms` set from the header | `:error_during_execution` (`:retryable`); the loop's one transient retry honors `retry_after_ms` (capped at 30s), else waits 2s |
| 400 with "context length exceeded" pattern | `:context_length_exceeded` (Mode returns `{:error, :error_prompt_too_long}`) | Reactive compact, then `:error_prompt_too_long` if still too big |
| Timeouts (408, transport receive timeout) | `:timeout` | `:error_during_execution` (`:retryable`) |
| Connection refused/closed/DNS/TLS | `:transport` | `:error_during_execution` (`:retryable`) |
| 5xx | `:server_error` | `:error_during_execution` |

See [`lib/ex_athena/error.ex`](../lib/ex_athena/error.ex) for the canonical kinds. Custom providers
should populate `retry_after_ms` (milliseconds) from a 429/503 `Retry-After` header when the server
sends one — `ExAthena.Error.retry_after_from_headers/1` parses both the delta-seconds and HTTP-date
forms.

---

## Contributor notes

- **One Provider = one wire format**: don't multiplex inside a single Provider module. Instead, make multiple modules or use ReqLLM's backend opt.
- **Capabilities are static**: declared at compile time. If you need dynamic capability detection (newer model, new feature flag), put the probe behind `:provider_opts` and let the consumer override capabilities.
- **Stream events must accumulate**: a provider's `stream/3` MUST emit deltas AND return a complete `Response` at the end — never just deltas. The Loop relies on the final `Response` to compute usage + cost.
- **Cost calculation**: providers put the cost in `Response.usage` (`total_cost`, or `input_cost` and `output_cost`) when known. Where it's not (Ollama, llama.cpp), `Budget` skips cost accounting — only the iteration cap and explicit token usage will gate the loop. In a run where some calls have a cost and others do not, `Result.cost_usd` is the sum of the known costs.
- **`:mock` is privileged in tests only**: don't ship code that requires `:mock` in production paths. The Mock module is a behaviour-conformant test double; using it elsewhere is a smell.
- **Don't reach into `Loop.State` from a Provider**: the Loop calls `Provider.query/2` with a `Request` struct that's already assembled. Providers should treat `Request` as the boundary.

---

## Where to go next

- [`guides/providers.md`](../guides/providers.md) — provider-specific setup and gotchas.
- [`guides/gemini.md`](../guides/gemini.md) — Google Gemini specifics.
- [06 · Messages & tool calls](06-messages-and-tool-calls.md) — how `Response.tool_calls` is parsed.
- [12 · Compaction](12-compaction.md) — how `capabilities.max_tokens` drives compaction triggers.
