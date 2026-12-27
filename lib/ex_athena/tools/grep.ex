defmodule ExAthena.Tools.Grep do
  @moduledoc """
  Search file contents with a regex under `ctx.cwd`.

  Shells out to `rg` (ripgrep) when available for speed + sanity; falls back
  to a pure-Elixir scan using `Path.wildcard` + `File.read` when not.

  Arguments:

    * `pattern` (required) — regex.
    * `path_glob` (optional) — restrict the scan to files matching this glob.
    * `max_results` (optional, default 200) — cap on matching lines returned.
    * `include_artifacts` (optional, default false) — when true, also scans paths
      under `_build/`, `deps/`, `node_modules/`, `.git/`, `priv/static/`, `tmp/`.
  """

  @behaviour ExAthena.Tool

  alias ExAthena.ToolContext
  alias ExAthena.Tuning

  @default_max 200
  @hard_cap 2_000

  @artifact_dirs ExAthena.Permissions.artifact_dirs()

  @impl true
  def name, do: "grep"

  @impl true
  def description,
    do:
      "Search file contents with a regex under the working directory. Optionally narrow by glob. For Elixir symbol/definition/reference lookups prefer the `lsp` tool (workspace_symbol/definition/references) — it is AST-aware; use grep for plain-text or cross-language search."

  @impl true
  def schema do
    %{
      type: "object",
      properties: %{
        pattern: %{type: "string"},
        path_glob: %{type: "string"},
        max_results: %{type: "integer"},
        include_artifacts: %{
          type: "boolean",
          description:
            "Include `_build/`, `deps/`, `node_modules/`, `.git/`, `priv/static/`, `tmp/` paths (default false)"
        }
      },
      required: ["pattern"]
    }
  end

  @impl true
  def parallel_safe?, do: true

  @impl true
  def read_only?, do: true

  @impl true
  def execute(%{"pattern" => pattern} = args, ctx) when is_binary(pattern) do
    cwd = ctx.cwd
    max = clamp(Map.get(args, "max_results", Tuning.get(:tools, :grep_default_max, @default_max)))
    glob = Map.get(args, "path_glob")
    include_artifacts = Map.get(args, "include_artifacts", false) == true

    rg = System.find_executable("rg")

    if rg && cwd_allowed?(ctx) do
      rg_grep(rg, pattern, glob, cwd, max, include_artifacts, ToolContext.confined?(ctx))
    else
      elixir_grep(pattern, glob, cwd, max, include_artifacts, ctx.allowed_roots)
    end
  end

  def execute(_, _), do: {:error, :missing_pattern}

  # ripgrep searches `.` from the cwd, and follows no symlink in a confined run.
  # So every file it searches is inside the roots when the cwd is. The Elixir
  # scan checks each file instead.
  defp cwd_allowed?(%{allowed_roots: nil}), do: true
  defp cwd_allowed?(ctx), do: ToolContext.within_roots?(ctx.cwd, ctx.allowed_roots)

  defp clamp(n) when is_integer(n) and n > 0,
    do: min(n, Tuning.get(:tools, :grep_hard_cap, @hard_cap))

  defp clamp(_), do: Tuning.get(:tools, :grep_default_max, @default_max)

  defp rg_grep(rg, pattern, glob, cwd, max, include_artifacts, confined?) do
    # Pass `.` explicitly — rg hangs on stdin when it can't detect a path arg
    # and runs under Port. `-e` and `--` keep the model's pattern from being read
    # as an option, which could name files the search must not reach.
    base_args =
      ["--no-heading", "--line-number", "--max-count", to_string(max), "-e", pattern, "--", "."]

    args =
      base_args
      |> maybe_prepend_glob(glob)
      |> prepend_artifact_excludes(include_artifacts)
      |> prepend_confinement(confined?)

    case System.cmd(rg, args, cd: cwd, stderr_to_stdout: true) do
      {output, 0} -> build_payload(pattern, take_lines(output, max))
      # ripgrep exit 1 = no matches
      {"", 1} -> build_payload(pattern, [])
      {output, 1} -> build_payload(pattern, take_lines(output, max))
      # ripgrep exits 2 when it hit an error ANYWHERE in the walk — a directory
      # it could not read, a file that vanished — even though it searched
      # everything else and found matches. Treating that as a failure threw a
      # completed search away: live, a worker grepping a project holding a
      # root-owned `data_psql/` got `{:rg_failed, 2, "./data_psql: Permission
      # denied (os error 13)"}` back three times and had to reason its way past
      # its own tool ("the grep actually succeeded").
      {output, 2} -> partial_payload(pattern, output, max)
      {output, code} -> {:error, {:rg_failed, code, output}}
    end
  end

  @doc """
  Interpret a ripgrep run that exited 2 — "an error occurred".

  That exit says an error happened *somewhere in the walk*, not that the search
  failed: ripgrep still searched everything it could reach and still reports
  what it found. Matches and diagnostics arrive on one stream
  (`stderr_to_stdout: true`) and are told apart by shape — `--line-number`
  makes a match `path:line:text`, while a diagnostic is `path: message`.

  Returns the matches with a note naming what could not be read, or an error
  when the output holds neither (a bad regex, an unknown flag) so a genuine
  failure is never reported as an empty search.

  Public because it is the tool's contract for ripgrep's partial-failure mode,
  and because only a privileged-enough process can be *stopped* from reading a
  directory — a test that chmods one proves nothing when it runs as root.
  """
  @spec partial_payload(String.t(), String.t(), pos_integer()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def partial_payload(pattern, output, max) do
    {matches, notices} =
      output
      |> String.split("\n", trim: true)
      |> Enum.split_with(&Regex.match?(~r/^.+?:\d+:/, &1))

    case {matches, notices} do
      # Nothing usable and nothing explained — a real failure (bad regex, no
      # such flag), so keep it an error rather than reporting an empty search.
      {[], []} ->
        {:error, {:rg_failed, 2, output}}

      {matches, notices} ->
        {:ok, llm, ui} = build_payload(pattern, Enum.take(matches, max))
        {:ok, llm <> unreadable_note(notices), ui}
    end
  end

  # Naming what was skipped is the point: a silently partial search is how a
  # worker concludes something is absent when it simply could not look — and
  # the worker contract tells it to stop searching once it believes that.
  defp unreadable_note([]), do: ""

  defp unreadable_note(notices) do
    "\n\n[incomplete search — #{length(notices)} path(s) could not be read, " <>
      "so a \"no match\" here does not prove absence:\n" <>
      Enum.map_join(notices, "\n", &("  " <> &1)) <> "]"
  end

  defp build_payload(pattern, items) when is_list(items) do
    llm = if items == [], do: "(no matches)", else: Enum.join(items, "\n")

    ui = %{
      kind: :matches,
      payload: %{pattern: pattern, count: length(items), items: items}
    }

    {:ok, llm, ui}
  end

  # ripgrep follows no symlink by default, but the host's ripgrep config can turn
  # that on. It reads ignore files through links and from the folders above the
  # cwd in any case, and its messages quote their lines.
  defp prepend_confinement(args, true), do: ["--no-follow", "--no-ignore-messages" | args]
  defp prepend_confinement(args, false), do: args

  defp maybe_prepend_glob(args, nil), do: args
  defp maybe_prepend_glob(args, glob), do: ["--glob=" <> glob | args]

  defp prepend_artifact_excludes(args, true), do: args

  defp prepend_artifact_excludes(args, false) do
    # ripgrep glob semantics: `!dir/**` only matches at the search root, so
    # use `!**/dir/**` to also catch nested cases like `web/_build/...` in
    # Phoenix-in-subdir layouts.
    @artifact_dirs
    |> Enum.flat_map(fn dir ->
      bare = String.trim_trailing(dir, "/")
      ["--glob", "!**/#{bare}/**", "--glob", "!#{bare}/**"]
    end)
    |> Enum.concat(args)
  end

  defp elixir_grep(pattern, glob, cwd, max, include_artifacts, roots) do
    with {:ok, regex} <- Regex.compile(pattern) do
      files =
        cwd
        |> Path.join(glob || "**/*")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> confine(roots)
        |> Enum.reject(&artifact_path?(&1, cwd, include_artifacts))

      matches =
        files
        |> Stream.flat_map(fn path ->
          case File.read(path) do
            {:ok, body} -> scan_file(path, body, regex, cwd)
            _ -> []
          end
        end)
        |> Enum.take(max)

      build_payload(pattern, matches)
    else
      {:error, {msg, _offset}} -> {:error, {:invalid_regex, to_string(msg)}}
    end
  end

  # When confined, drop files a `..` or a symlink in the glob led to outside the
  # roots.
  defp confine(paths, nil), do: paths

  defp confine(paths, roots) when is_list(roots),
    do: Enum.filter(paths, &ToolContext.within_roots?(&1, roots))

  defp artifact_path?(_path, _cwd, true), do: false

  defp artifact_path?(path, cwd, false) do
    rel = Path.relative_to(path, cwd)

    Enum.any?(@artifact_dirs, fn dir ->
      # Matches at root and nested (`web/_build/...`); see Glob for the rationale.
      String.starts_with?(rel, dir) or String.contains?(rel, "/" <> dir)
    end)
  end

  defp scan_file(path, body, regex, cwd) do
    rel = Path.relative_to(path, cwd)

    body
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, idx} ->
      if Regex.match?(regex, line), do: ["#{rel}:#{idx}:#{line}"], else: []
    end)
  end

  defp take_lines(output, max) do
    output
    |> String.split("\n", trim: true)
    |> Enum.take(max)
    # A line count is not a size cap — one minified-JS match line can be
    # hundreds of KB. Hard-cap each line too.
    |> Enum.map(fn line ->
      if byte_size(line) > 500, do: binary_part(line, 0, 500) <> "…[line truncated]", else: line
    end)
  end
end
