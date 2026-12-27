defmodule ExAthena.ToolContext do
  @moduledoc """
  Context handed to every tool execution.

  Carries the working directory the loop should treat as root, the current
  permission mode, the session id (if any), and a free-form `assigns` map for
  custom tools to stash arbitrary data the consumer needs (project id,
  conversation id, ticket id — whatever the host cares about).

  Tools that don't care about context can ignore it, but `cwd` and `phase`
  are load-bearing for any tool that touches the filesystem or checks
  permissions.
  """

  @enforce_keys [:cwd]
  defstruct cwd: nil,
            phase: :default,
            session_id: nil,
            tool_call_id: nil,
            allowed_roots: nil,
            confine_mode: :enforced,
            assigns: %{}

  @type phase :: :plan | :default | :accept_edits | :trusted | :bypass_permissions

  @type confine_mode :: :enforced | :best_effort

  @type t :: %__MODULE__{
          cwd: Path.t(),
          phase: phase(),
          session_id: String.t() | nil,
          tool_call_id: String.t() | nil,
          # nil = unconfined (paths/bash/web are not boundary-checked). A list of
          # absolute directories = confined: filesystem tools may only touch
          # paths inside one of them, web tools refuse private/loopback hosts,
          # and bash runs under an OS sandbox restricted to these roots.
          allowed_roots: [Path.t()] | nil,
          # What bash does when the run is confined but no OS sandbox helper
          # (sandbox-exec/bwrap) exists on the host. `:enforced` (default)
          # refuses to run the command — fail-closed, the confinement contract
          # is kept. `:best_effort` (explicit opt-in via `confine: :best_effort`
          # on the run) runs the command unconfined with a logged warning and a
          # telemetry event. Irrelevant when `allowed_roots` is nil.
          confine_mode: confine_mode(),
          assigns: map()
        }

  @doc "Build a context. `:cwd` is required; everything else defaults."
  @spec new(keyword()) :: t()
  def new(opts) do
    struct!(__MODULE__, opts)
  end

  @doc "Whether this context confines tools to `allowed_roots`."
  @spec confined?(t()) :: boolean()
  def confined?(%__MODULE__{allowed_roots: roots}), do: is_list(roots)

  # Mirrors the kernel's nested-symlink limit (Linux SYMLOOP_MAX/ELOOP ≈ 40).
  # Exceeding it means a symlink loop (or absurd nesting) — treated as outside.
  @max_symlink_hops 40

  @doc """
  Whether an absolute `path` lies within one of `roots`. Compares on path
  segments (not string prefixes) so `/foo` never matches `/foobar`. A path equal
  to a root counts as inside it.

  Both `path` and `roots` are canonicalized first — every existing symlink
  component is resolved to its real target — so a symlink placed inside a root
  but pointing outside does not pass, while symlinks that stay inside the roots
  (and roots that are themselves symlinks, e.g. macOS `/tmp` →
  `/private/tmp`) keep working. Symlink loops, and a link
  whose target is not valid UTF-8, count as outside.

  A `..` in `path` is followed the way the system follows it: after a symlink it
  means the folder above the link's target. So the answer holds for the file that
  opening `path` as written would reach, such as a raw `Path.wildcard/1` result.
  """
  @spec within_roots?(Path.t(), [Path.t()]) :: boolean()
  def within_roots?(path, roots) when is_list(roots) do
    case path |> Path.absname() |> canonicalize() do
      {:ok, canonical} ->
        path_parts = Path.split(canonical)

        Enum.any?(roots, fn root ->
          case root |> Path.expand() |> canonicalize() do
            {:ok, canonical_root} -> List.starts_with?(path_parts, Path.split(canonical_root))
            {:error, _} -> false
          end
        end)

      {:error, _} ->
        false
    end
  end

  @doc """
  The folder the system opens for `path`, with every symlink and `..` followed.
  Falls back to `Path.expand/1` when a symlink cannot be followed.
  """
  @spec real_path(Path.t()) :: Path.t()
  def real_path(path) do
    case path |> Path.absname() |> canonicalize() do
      {:ok, canonical} -> canonical
      {:error, _} -> Path.expand(path)
    end
  end

  # Resolve every symlink component of an absolute path, walking left to right
  # the way the OS does. `resolved` never holds a symlink, so `..` drops its last
  # component; collapsing `..` earlier, in the path or in a link's target, would
  # check another file than the one the OS opens. Components that don't exist yet
  # are kept lexically (files about to be created canonicalize through their
  # deepest existing ancestor). Relative link targets resolve against the
  # link's directory; a target may itself contain symlinks, so its components
  # are walked too. O(path components), bounded by the hop cap.
  defp canonicalize(abs_path) do
    case Path.split(abs_path) do
      [fs_root | components] -> do_canonicalize([fs_root], components, @max_symlink_hops)
      [] -> {:ok, abs_path}
    end
  end

  defp do_canonicalize(resolved, [], _hops), do: {:ok, Path.join(resolved)}

  defp do_canonicalize(resolved, ["." | rest], hops), do: do_canonicalize(resolved, rest, hops)

  defp do_canonicalize([fs_root], [".." | rest], hops),
    do: do_canonicalize([fs_root], rest, hops)

  defp do_canonicalize(resolved, [".." | rest], hops),
    do: do_canonicalize(Enum.drop(resolved, -1), rest, hops)

  defp do_canonicalize(resolved, [component | rest], hops) do
    candidate = Path.join(resolved ++ [component])

    # `File.read_link/1` answers a link whose target is not valid UTF-8 as if it
    # were a plain file. `read_link_all` returns such a target as a raw binary.
    case :file.read_link_all(candidate) do
      {:ok, _target} when hops <= 0 ->
        {:error, :symlink_loop}

      {:ok, target} when is_binary(target) ->
        {:error, :unreadable_symlink}

      {:ok, target} ->
        # On a VM with latin1 file names the list holds one number per byte.
        target = :unicode.characters_to_binary(target, :unicode, :file.native_name_encoding())

        case {Path.type(target), Path.split(target)} do
          {:absolute, [fs_root | components]} ->
            do_canonicalize([fs_root], components ++ rest, hops - 1)

          {_relative, components} ->
            do_canonicalize(resolved, components ++ rest, hops - 1)
        end

      {:error, _not_a_symlink_or_missing} ->
        do_canonicalize(resolved ++ [component], rest, hops)
    end
  end

  @doc """
  Resolve a user-supplied `path` against `ctx.cwd`.

  Unconfined (`allowed_roots: nil`, the default) keeps the historical behaviour:
  relative paths are expanded against `cwd`, `..` traversal is rejected, and
  absolute paths pass through untouched.

  Confined (`allowed_roots` is a list) expands the path to an absolute one
  (handling `..`/`~` lexically), resolves symlinks (see `within_roots?/2`), and
  requires the canonical result to fall inside one of the roots, returning
  `{:error, {:path_outside_roots, abs}}` otherwise — so neither `/etc/passwd`,
  `../../secret`, nor an in-root symlink pointing outside can escape.
  """
  @spec resolve_path(t(), String.t()) :: {:ok, Path.t()} | {:error, term()}
  def resolve_path(%__MODULE__{} = ctx, path) when is_binary(path) do
    cond do
      String.contains?(path, "\0") -> {:error, :null_byte_in_path}
      is_list(ctx.allowed_roots) -> resolve_confined(ctx.cwd, ctx.allowed_roots, path)
      true -> resolve_unconfined(ctx.cwd, path)
    end
  end

  def resolve_path(_, _), do: {:error, :invalid_path}

  defp resolve_unconfined(cwd, path) do
    cond do
      Path.type(path) == :absolute -> {:ok, path}
      String.contains?(path, "..") -> {:error, :path_traversal_rejected}
      true -> {:ok, Path.expand(path, cwd)}
    end
  end

  defp resolve_confined(cwd, roots, path) do
    abs = if Path.type(path) == :absolute, do: Path.expand(path), else: Path.expand(path, cwd)

    if within_roots?(abs, roots),
      do: {:ok, abs},
      else: {:error, {:path_outside_roots, abs}}
  end
end
