# Browser chat (mix athena.web)

`mix athena.web` starts a Phoenix LiveView chat UI backed by the same agent
loop as `mix athena.chat`. By default the server binds to localhost only;
pass `--lan` to reach it from a phone or a second machine on the same
network — access is then gated by a shared-secret token printed at startup.

## Prerequisites

The web UI requires four optional dependencies:

```elixir
# mix.exs
{:phoenix, "~> 1.7"},
{:phoenix_live_view, "~> 1.0"},
{:bandit, "~> 1.5"},
{:mdex, "~> 0.15"}
```

ExAthena declares them `optional: true` so the core library stays lean.
Without all four, ExAthena compiles without its web UI, and `mix athena.web`
stops and lists the packages to add. If you add them later, build ExAthena
again:

```bash
mix deps.get
mix deps.clean ex_athena --build
mix deps.compile
```

The JS bundle is served directly from the installed Hex packages — there is no
npm or esbuild step.

## Launching

```bash
mix athena.web                  # http://localhost:4000 (this machine only)
mix athena.web --port 8080      # custom port
mix athena.web --lan            # expose on the network (token-gated)
```

### Flags

| Flag | Description |
|---|---|
| `--port PORT` | HTTP port. Default: `4000`. |
| `--lan` | Bind `0.0.0.0` instead of loopback so other devices can connect. Access requires a shared-secret token (auto-generated unless supplied). |
| `--host HOST` | Bind an explicit IP address. Non-loopback hosts are token-gated like `--lan`. |
| `--token TOKEN` | The shared secret gating access. Defaults: none on loopback, auto-generated on `--lan`/`--host`. The `ATHENA_WEB_TOKEN` env var works too. |
| `--log` | Also write log output to `log/phoenix_output.log`. The log shows that an event arrived, never what you typed: terminal keystrokes, chat text and settings values appear as `[FILTERED]`. |

By default the server binds `127.0.0.1` — only this machine can reach it. The
UI runs an agent with shell and file-write tools in a directory chosen from
the browser, so treat access to it as shell access. With `--lan` the startup
banner prints a tokened URL (`http://…/?token=…`); open it once per browser —
the session cookie then carries a digest of the token, and every page load and
websocket mount without it is rejected.

Other websites open in the same browser cannot reach the UI, token or not. The
server answers only the addresses it was started on: `localhost`, `127.0.0.1`,
`[::1]` and the `--host` address, or each address the machine holds under
`--lan`. Any other name gets a 403, because a page can point its own name at
your machine. Under `--lan`, open the UI by the machine's IP address, not a
name such as `mymac.local`. The websocket opens only from a page on one of
those addresses and on the server's port. Another site's page can link to the
UI, but it cannot load it in a frame, a script tag or a fetch.

The file routes behind the Files tab (`/files/download`, `/files/preview`) sit
in the same pipeline, so the same token gates them. They serve only the folder
opened in the session: the root travels as a signed token minted by the
LiveView, and each path is resolved through the guard that canonicalizes
symlinks, so `..`, an absolute path elsewhere and a symlink pointing out of
the folder are all refused. A previewed page is served under
`Content-Security-Policy: sandbox allow-scripts` and framed with
`sandbox="allow-scripts"` and no `allow-same-origin` — the HTML was written by
a model, so it renders in an opaque origin with no access to your session.

## Layout

```
┌──────────────┬────────────────────────────────────┬───────────────────────┐
│ ◈ ExAthena   │                                    │ ⚡ Reading · foo.ex   │
│              │  You: refactor the auth module      │                       │
│ Provider     │                                    │ call  read            │
│ [Ollama    ▼]│  Assistant: I'll start by …        │  └ {"path":"lib/…"}   │
│              │                                    │ result                │
│ Model        │  ● read(lib/auth.ex)               │  └ defmodule Auth…    │
│ [qwen2.5…  ▼]│    └ defmodule Auth do             │                       │
│              │      …4 more lines                  │ call  edit            │
│ May do       │                                    │  └ {"path":"lib/…"}   │
│ [Ask befor…▼]│  ● edit(lib/auth.ex)               │ result                │
│              │    └ patch applied (14 lines)       │  └ patch applied …    │
│ + New session│                                    │                       │
│ ▼ Sessions   │  ┌─────────────────────────────┐   │                       │
│              │  │ /                           │   │                       │
│ Recent       │  └─────────────────────────────┘   │                       │
│ my_app       │                                    │                       │
└──────────────┴────────────────────────────────────┴───────────────────────┘
```

- **Sidebar** (left) — provider and model selectors, and what the chat may do
  without asking (Read only (plan), Ask before edits, Edit freely, Trusted); session list and
  recent projects; live token/cost status block while the model is running.
- **Messages** (center) — streaming assistant text with inline tool-call blocks
  showing collapsible output previews. A message you send while the chat runs
  shows as waiting until the chat takes it at its next turn; one it never
  takes goes back into the message box.
- **Details** (right) — tabs: Overview, Points (below), Log (every tool call and result,
  thinking blocks and iteration markers), Trace (the session drawn over time,
  below), Git, Terminal and Files.
- **Right panels** (optional, toggled via ⊟ / ± buttons) — color-coded diff
  viewer for file edits, raw stdout for Bash calls, and a live `git diff HEAD`
  panel.

## Trace tab

The Trace tab draws the open session as one picture, so you can see what
happened and why without reading the session file. Time runs left to right.

- **you** — a ▲ for each message you sent.
- **chat** and **helper N** — one lane each. Every turn (one model call) is a
  mark coloured by what it did: read or search, library lookup, edit, command,
  test passed, test failed, helper sent, question, error, or a plain answer. A
  helper's lane runs from the moment it was sent to its report, and its turns
  come from its journal under `.exathena/sessions/` in the project folder.
- **notes** — a letter for each note ExAthena sent the model and each finish
  check that sent the chat back to work: R research, L repeat, W wrap-up,
  H handback, O open steps, and V, T, C, A for the verification, test,
  coverage and audit checks, and Z where the history was compacted. A check
  sits on the turn whose request carried it. Hover a letter to read the note.
- **tokens in** and **cached** — each call's input tokens and how many of them
  the provider served from its cache, so a cache that stops holding shows as
  the green strip falling away under the blue one.

Click a mark to open that turn: the notes it was sent, its thinking, each tool
call with its arguments and the first 2,000 characters of its output, and
whether a test passed. A helper's turn shows its tool calls and what it said,
since its journal keeps no tool output. Many narrow turns of one kind fold into one mark, and
its click lists them all. The tab redraws as the run goes. A session saved
before times were recorded draws its turns evenly spaced and says so.

**Save** writes the same picture as one HTML file that opens in any browser
with no server, so you can send a run to someone. Clicking a mark works in the
file too. From a terminal, `mix athena.trace <session id>` writes the same file
(`--out FILE` names it; the id is the one in the chat's `/c/<id>` address).
The file leaves out file contents (what a read, a search or an MCP tool
returned, what a write or an edit sent) and any output past its first 2,000
characters. It
replaces every configured key and token with `[redacted]`, and the value of
any line, header, flag or address that says it holds one (`FOO_TOKEN=…`,
`api_key: …`, `Bearer …`, `--api-key …`, `user:password@`). It says so at its top, because a session can hold code and
secrets, and it loads nothing from the network.

## Sidebar: provider and model selector

The sidebar dropdown lists every provider the registry knows about at startup —
the five built-in providers **plus** any JSON-defined providers loaded from
`~/.config/ex_athena/providers/`:

```
┌──────────────┐
│ Provider     │
│ ┌──────────┐ │
│ │ Ollama ▼ │ │
│ └──────────┘ │
│  llama.cpp   │
│  Ollama      │
│  Claude      │
│  OpenAI-compat│
│  Gemini      │
│  groq        │  ← JSON-defined provider
│  deepseek    │  ← JSON-defined provider
└──────────────┘
```

This is the same registry the TUI (`mix athena.chat`) reads. A provider
defined in `~/.config/ex_athena/providers/groq.json` appears in both front-ends
automatically. See [providers.md](providers.md) for the JSON schema and
example files.

Switching provider triggers an async model fetch — the model selector shows
"fetching models…" for local providers (Ollama, llama.cpp) that expose a
`/api/tags` or `/v1/models` endpoint. Cloud providers (Claude, Gemini,
OpenAI-compatible) fall back to a free-text input so you can type the model
name directly.

### Inline API key prompt

A JSON provider definition can include `"api_key_prompt": true` to tell the
web sidebar to show an inline password field for that provider whenever it is
selected:

```json
{
  "name": "my-openrouter",
  "adapter": "req_llm",
  "req_llm_provider_tag": "openai",
  "base_url": "https://openrouter.ai/api/v1",
  "api_key_prompt": true,
  "default_model": "anthropic/claude-opus-4-8"
}
```

When a user selects `my-openrouter` from the dropdown, the sidebar renders:

```
┌──────────────┐
│ Provider     │
│ [my-openrouter]
│              │
│ API key      │
│ [••••••••••] │
└──────────────┘
```

The key is held in LiveView socket state for the duration of the browser
session. It is sent to the server only over the WebSocket connection and is
never written to disk — each page load starts with an empty key field.

For providers where the key is set via `api_key_env` or `config.exs`, the
prompt field is not shown. `api_key_prompt: true` is intended for shared
deployments where different users supply their own keys.

## Session persistence

Every completed turn is auto-saved. The persistence layout under
`~/.ex_athena/web/`:

```
~/.ex_athena/web/
├── secret.key          # stable secret_key_base — generated once
├── token               # resolved session token — written on every startup
├── recent.json         # recently opened project directories (max 20)
└── sessions/
    ├── <id>.session    # full session binary
    ├── <id>.session
    └── …
```

**Session files** are Erlang binary terms written with
`:erlang.term_to_binary/1`. Each file contains:

| Field | Description |
|---|---|
| `id` | UUID — stable across saves |
| `title` | First user message, truncated |
| `cwd` | Working directory for this session |
| `provider` | Provider name at save time |
| `model` | Model name at save time |
| `permission` | What the chat may do, at save time (a chat saved before it opens at Ask before edits) |
| `created_at` / `updated_at` | `DateTime.t()` |
| `display_messages` | Rendered message list for fast reload |
| `ex_messages` | Raw `ExAthena.Messages` for resuming the loop |
| `tool_uis` | Diff / file / process payloads keyed by tool call ID |
| `details_stream` | Full right-pane event log |

Sessions survive server restarts because `secret.key` persists the
`secret_key_base` — the same key is used every run, so existing browser
cookies remain valid. A fresh random key would cause the old session cookie to
fail CSRF validation, triggering a LiveView reload with a multi-second delay.

**`recent.json`** tracks the working directories you have opened, newest
first, capped at 20 entries. The sidebar "Recent" section and the empty-state
screen both read from this file.

### Loading and managing sessions

Click **▼ Sessions** in the sidebar to expand the session list. Sessions are
filtered to the active working directory; click a session title to load it, or
× to delete the file.

**Fork**: every assistant message has a `⑂ fork` button. It duplicates the
conversation history up to that point and opens a new session — the original
session is untouched.

## Features at a glance

| Feature | Description |
|---|---|
| **Streaming** | Tokens stream in real time over the LiveView WebSocket. |
| **Thinking** | Models that emit `<think>` blocks show reasoning in the details pane while the answer builds in the main area. |
| **Action indicator** | While the model runs, a `⚡ Reading · foo.ex` pill tracks the current tool call in real time. |
| **Diff viewer** | File edits show a **▼ view** button. Click it for a color-coded line diff (`+` green / `−` red) computed server-side. |
| **Bash output** | Bash tool calls show exit code, runtime, and stdout in a collapsible block. |
| **Markdown** | Completed responses render CommonMark with GitHub's extensions: tables, task lists, nested lists, quotes, strikethrough, fenced code blocks (with language label) and links. Raw HTML shows as text, and an image shows as a link to it. |
| **Git panel** | The ± button opens a live `git diff HEAD` panel, refreshed after each tool result. |
| **Files panel** | The **Files** tab in the right pane browses the open folder (artifact dirs like `deps/` and `node_modules/` hidden). Click a file to view it inline — binary files are flagged, and files over 2 MB are truncated with a notice. Every open file has a **↓** download link, and `.html` files add a **preview** toggle that renders the page in a sandboxed iframe. |
| **File links** | A path a response names becomes a link when that file really exists inside the open folder — one click opens it in the Files tab, the **↓** beside it downloads it. Anything that only looks like a path (`Fudu.Accounts.TenantClaim`, a file that was never written, a path outside the folder) stays plain text. |
| **Fork** | Snapshot any assistant message and branch the conversation from that point. |
| **Points** | Select text in a reply, then **Discuss** it in a side chat or **Save point** for later. **Find the points** on a long reply fills the list for you. |
| **Session recall** | Reload any past session; the full conversation and tool-call details restore instantly. |

## Tips

- **Working directory**: click the **+** button at the top of the sidebar (or
  select a recent project from the empty state) to open a folder. The agent's
  filesystem tools are scoped to that directory.
- **Multiple providers**: drop several JSON files into
  `~/.config/ex_athena/providers/` before starting — they all appear in the
  sidebar dropdown immediately.
- **Shared server**: start with `--lan` so team members on the same network
  can reach the UI at `http://<host-ip>:4000`, and share the tokened URL from
  the startup banner — anyone holding it can run commands on your machine.
  Use `api_key_prompt: true` in provider JSON files to let each user supply
  their own key without sharing credentials.
- **Session cleanup**: chats live in `~/.ex_athena/chats/`, shared with
  `mix athena.chat`; the web UI keeps a cached view of each in
  `~/.ex_athena/web/sessions/`. Delete a chat from the sidebar × button.
  Chats nobody touched for 30 days are removed at start.
