defmodule ExAthena.MixProject do
  use Mix.Project

  @version "0.22.3"
  @source_url "https://github.com/udin-io/ex_athena"

  def project do
    [
      app: :ex_athena,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: description(),
      package: package(),
      docs: docs(),
      name: "ExAthena",
      source_url: @source_url,
      # PLTs live outside _build so CI can cache them on their own key: a PLT is
      # valid only for a given OTP + Elixir + mix.lock, and is far more
      # expensive to rebuild than the rest of _build. Gitignored.
      dialyzer: [
        plt_local_path: "plts",
        plt_core_path: "plts"
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {ExAthena.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix_test, "~> 0.14", only: [:test]},
      {:floki, "~> 0.38"},
      {:mox, "~> 1.0", only: :test},
      {:erlexec, "~> 2.0"},
      {:req, "~> 0.5"},
      # 1.29 is the floor: 1.15 to 1.28 carry EEF-CVE-2026-107685 (WebSocket
      # sessions skip TLS certificate checks), and the adapter's
      # `max_retries: 0` assumes 1.29's retry. Igniter cannot write a range, so
      # `igniter.upgrade` pins `== 1.29.0`; restore `~> 1.29` by hand after it.
      {:req_llm, "~> 1.29"},
      {:jason, "~> 1.4"},
      {:nimble_options, "~> 1.1"},
      {:telemetry, "~> 1.3"},
      # Hex release of the upstream SDK. Non-optional so consumers (atum) get the
      # :claude_code provider without depending on it directly. Kept on hex (not a
      # git dep) so `mix hex.build` works and ex_athena can publish to hex.pm.
      {:claude_code, "~> 0.36.5"},
      {:igniter, "~> 0.6", optional: true},
      # Optional — only needed for the interactive TUI (`mix athena.chat`) and the
      # web UI (`mix athena.web`). The core agent loop never starts them, so library
      # consumers aren't forced to pull in Phoenix/Bandit/ex_ratatui.
      {:ex_ratatui, "~> 0.10", optional: true},
      {:phoenix, "~> 1.7", optional: true},
      {:phoenix_live_view, "~> 1.0", optional: true},
      {:bandit, "~> 1.5", optional: true},
      # Renders chat replies' Markdown in the web UI (`ExAthena.Web.Markdown`).
      {:mdex, "~> 0.15", optional: true},
      {:bypass, "~> 2.1", only: :test},
      # phoenix_live_view 1.1's test DOM (`live/2` in tests) hard-requires
      # lazy_html, which it only declares as an optional dep — so we must pull
      # it in ourselves for the web LiveView UI tests. Test-only, so it never
      # lands in library consumers' runtime deps.
      {:lazy_html, ">= 0.1.0", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      # Static security analysis + advisory scanning, run by .github/workflows/ci.yml.
      {:sobelow, "~> 0.15", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.0", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    """
    Provider-agnostic agent loop for Elixir. Drop-in replacement for the Claude
    Code SDK that runs on Ollama, OpenAI-compatible endpoints, llama.cpp, or
    Anthropic itself — same tools, hooks, permissions, and streaming across all
    providers. Includes a full Igniter installer.
    """
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv guides .formatter.exs mix.exs README.md LICENSE CHANGELOG.md),
      maintainers: ["Peter Shoukry"]
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guides/getting_started.md",
        "guides/providers.md",
        "guides/tui.md",
        "guides/web.md",
        "guides/gemini.md",
        "guides/multimodal.md",
        "guides/embeddings.md",
        "guides/tool_calls.md",
        "guides/tools.md",
        "guides/agent_loop.md",
        "guides/memory_and_skills.md",
        "guides/compaction_pipeline.md",
        "guides/hooks_reference.md",
        "guides/permissions.md",
        "guides/agents_subagents.md",
        "guides/sessions_and_checkpoints.md",
        "guides/upgrading.md",
        "LICENSE"
      ],
      groups_for_extras: [
        Guides: ~r{guides/.+\.md}
      ],
      source_ref: "v#{@version}",
      groups_for_modules: [
        "Core API": [
          ExAthena,
          ExAthena.Config,
          ExAthena.Request,
          ExAthena.Response,
          ExAthena.Embedding,
          ExAthena.Model,
          ExAthena.ModelListing,
          ExAthena.Result
        ],
        "Agent loop": [
          ExAthena.Loop,
          ExAthena.Loop.Mode,
          ExAthena.Loop.Events,
          ExAthena.Loop.Parallel,
          ExAthena.Loop.State,
          ExAthena.Loop.Terminations,
          ExAthena.Session,
          ExAthena.Structured,
          ExAthena.Budget
        ],
        Modes: [
          ExAthena.Modes.ReAct,
          ExAthena.Modes.PlanAndSolve,
          ExAthena.Modes.Reflexion
        ],
        Messages: [
          ExAthena.Messages,
          ExAthena.Messages.Message,
          ExAthena.Messages.ToolCall,
          ExAthena.Messages.ToolResult
        ],
        "Provider contract": [ExAthena.Provider, ExAthena.Capabilities],
        Providers: [
          ExAthena.Providers.ReqLLM,
          ExAthena.Providers.Mock
        ],
        "Provider configuration": [
          ExAthena.ProviderRegistry,
          ExAthena.ProviderSpec,
          ExAthena.ModelDiscovery
        ],
        "Request queue": [
          ExAthena.RequestQueue,
          ExAthena.RequestQueue.Supervisor
        ],
        "Tool calls": [
          ExAthena.ToolCalls,
          ExAthena.ToolCalls.Native,
          ExAthena.ToolCalls.TextTagged
        ],
        "Tool contract": [ExAthena.Tool, ExAthena.ToolContext, ExAthena.Tools],
        "Builtin tools": [
          ExAthena.Tools.Read,
          ExAthena.Tools.Glob,
          ExAthena.Tools.Grep,
          ExAthena.Tools.Write,
          ExAthena.Tools.Edit,
          ExAthena.Tools.Bash,
          ExAthena.Tools.WebFetch,
          ExAthena.Tools.TodoWrite,
          ExAthena.Tools.PlanMode,
          ExAthena.Tools.SpawnAgent,
          ExAthena.Tools.Finish
        ],
        "Memory + Skills": [
          ExAthena.Memory,
          ExAthena.Skills,
          ExAthena.Skills.Skill
        ],
        "Compaction pipeline": [
          ExAthena.Compactor,
          ExAthena.Compactor.Pipeline,
          ExAthena.Compactor.Stage,
          ExAthena.Compactors.Summary,
          ExAthena.Compactors.BudgetReduction,
          ExAthena.Compactors.Snip,
          ExAthena.Compactors.Microcompact,
          ExAthena.Compactors.ContextCollapse
        ],
        "Permissions + hooks": [ExAthena.Permissions, ExAthena.Permissions.Denial, ExAthena.Hooks],
        Confinement: [ExAthena.Sandbox, ExAthena.Net],
        Agents: [
          ExAthena.Agents,
          ExAthena.Agents.Definition,
          ExAthena.Agents.Worktree,
          ExAthena.Agents.WorktreeSweeper,
          ExAthena.Agents.Sidechain
        ],
        Sessions: [
          ExAthena.Sessions.Store,
          ExAthena.Sessions.Stores.InMemory,
          ExAthena.Sessions.Stores.Jsonl
        ],
        Checkpointing: [ExAthena.Checkpoint],
        Storage: [ExAthena.Storage.Sweeper],
        Streaming: [ExAthena.Streaming, ExAthena.Streaming.Event],
        Telemetry: [ExAthena.Telemetry],
        Errors: [ExAthena.Error],
        MCP: [
          ExAthena.Mcp,
          ExAthena.Mcp.Client,
          ExAthena.Mcp.Protocol,
          ExAthena.Mcp.Transport,
          ExAthena.Mcp.Transport.Stdio,
          ExAthena.Mcp.Transport.Http
        ]
      ]
    ]
  end
end
