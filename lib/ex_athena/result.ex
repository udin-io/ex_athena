defmodule ExAthena.Result do
  @moduledoc """
  Canonical run outcome returned by `ExAthena.run/2` and
  `ExAthena.Loop.run/2`.

  Carries the terminal state plus full accounting so consumers can drive
  retries, billing, and observability off a single uniform shape. Every
  termination — success OR error — produces a `Result`, including the
  caps (`:error_max_turns`, `:error_max_budget_usd`, …).

  ## Fields

    * `:text` — the assistant's final text (may be empty for error
      terminations).
    * `:messages` — the full conversation thread.
    * `:finish_reason` — a `ExAthena.Loop.Terminations.subtype/0`. See that
      module for the enumeration and category helpers.
    * `:halted_reason` — the `:halt` payload when `finish_reason` is
      `:error_halted`; `nil` otherwise.
    * `:iterations` — number of completed loop iterations.
    * `:tool_calls_made` — total tool calls executed across all iterations.
    * `:usage` — token usage of the run and all its sub-agents,
      `%{input_tokens:, output_tokens:, total_tokens:}`, or nil if the provider didn't report. Providers that
      report hidden-reasoning spend add `reasoning_tokens:` (a subset of
      `output_tokens` on OpenAI-style accounting), which supports
      diagnosing `:error_thinking_starved` terminations.
    * `:cost_usd` — cost in USD of the run and all its sub-agents. It holds the
      known costs only, and is nil when no cost is known.
    * `:duration_ms` — wall-clock time from `ExAthena.run/2` entry to
      termination.
    * `:model` — the model identifier as reported by the provider.
    * `:provider` — the provider atom / module that served the run.
    * `:error_diagnostic` — structured failure payload; `nil` unless set.
      For `:error_schema_validation` the shape is `%{schema: term(),
      received: String.t() | nil, violations: [%{reason: String.t()}]}`;
      for `:error_thinking_starved` it carries the token counts
      (`completion_cap`, `output_tokens`, `reasoning_tokens`, and
      `escalated_cap` when a retry was attempted).
    * `:deliverable` — the payload passed to the `finish` tool when
      `finish_reason` is `:submitted`; `nil` for all other terminations.
      Carries the model's declared output (summary, plan text, or any
      value the `finish` tool received).
    * `:deliverable_source` — which `finish` argument the deliverable came
      from: `:deliverable` (the task's primary output), `:summary` (a brief
      account of what was done) or `:none` (neither was supplied). `nil` for
      every termination other than `:submitted`. `ExAthena.Tools.SpawnAgent`
      reads it to decide whether a worker's payload is its report or just its
      sign-off (issue 263).
    * `:session_id` — the provider-side conversation identifier when the
      provider maintains its own session state (e.g. the Claude Code CLI).
      Hosts pass it back as `resume:` on the next `run/2` to continue that
      conversation; `nil` for stateless providers.
    * `:telemetry` — span metadata summarising OTel attrs for the run
      (see `ExAthena.Telemetry`).
    * `:no_progress_snapshot` — the last few message pairs (assistant +
      tool results) captured when `finish_reason` is `:error_no_progress`.
      `nil` for all other terminations.
  """

  alias ExAthena.Loop.Terminations
  alias ExAthena.Messages.Message

  @type usage :: %{
          optional(:input_tokens) => non_neg_integer(),
          optional(:output_tokens) => non_neg_integer(),
          optional(:total_tokens) => non_neg_integer(),
          optional(:reasoning_tokens) => non_neg_integer()
        }

  @type error_diagnostic :: %{
          schema: term(),
          received: String.t() | nil,
          violations: [%{reason: String.t()}]
        }

  defstruct text: nil,
            messages: [],
            finish_reason: :stop,
            halted_reason: nil,
            error_diagnostic: nil,
            deliverable: nil,
            deliverable_source: nil,
            iterations: 0,
            tool_calls_made: 0,
            usage: nil,
            cost_usd: nil,
            duration_ms: nil,
            model: nil,
            provider: nil,
            session_id: nil,
            # Per-iteration conclusions ledger (see ExAthena.Conclusions) —
            # lets callers (e.g. SpawnAgent) salvage what a run learned even
            # when it terminated with an error.
            conclusions: [],
            # The run's final todo list (latest successful todo_write) —
            # failed workers hand back Completed/Remaining through this.
            todos: [],
            telemetry: %{},
            no_progress_snapshot: nil

  @type t :: %__MODULE__{
          text: String.t() | nil,
          messages: [Message.t()],
          finish_reason: Terminations.subtype(),
          halted_reason: term() | nil,
          error_diagnostic: error_diagnostic() | nil,
          deliverable: term() | nil,
          deliverable_source: :deliverable | :summary | :none | nil,
          iterations: non_neg_integer(),
          tool_calls_made: non_neg_integer(),
          usage: usage() | nil,
          cost_usd: float() | nil,
          duration_ms: non_neg_integer() | nil,
          model: String.t() | nil,
          provider: atom() | module() | nil,
          session_id: String.t() | nil,
          conclusions: [map()],
          todos: [map()],
          telemetry: map(),
          no_progress_snapshot: [Message.t()] | nil
        }

  @doc "Whether the run finished normally (no error termination)."
  @spec success?(t()) :: boolean()
  def success?(%__MODULE__{finish_reason: r}), do: Terminations.success?(r)

  @doc "Whether the run ended with an error termination."
  @spec error?(t()) :: boolean()
  def error?(%__MODULE__{finish_reason: r}), do: Terminations.error?(r)

  @doc "Shortcut for `ExAthena.Loop.Terminations.category/1` on this Result."
  @spec category(t()) :: :success | :retryable | :capacity | :fatal
  def category(%__MODULE__{finish_reason: r}), do: Terminations.category(r)
end
