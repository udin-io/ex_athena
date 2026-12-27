defmodule ExAthena.Web.RunOptions do
  @moduledoc """
  The run options the web UI builds from what a person picked: the provider and
  model, where a local server answers, and the open folder with its limits. The
  main chat, a side chat and the points list's model calls all start here, so
  they reach the same model the same way.
  """

  @doc """
  Options for one run. `picked` holds `:provider` and `:model` as the page
  keeps them (strings), and `:cwd`.
  """
  @spec build(map(), keyword()) :: keyword()
  def build(%{provider: provider} = picked, extra \\ []) do
    [
      provider: provider_atom(provider, :llamacpp),
      # Conclusion summarizer is OFF for local thinking models: exo/Qwen3.5
      # ignore `/no_think` and req_llm's OpenAI path can't forward
      # `enable_thinking: false`, so the micro-call spends its whole budget
      # inside <think> and returns a fragment the quality gate discards. The
      # quality-gated raw thinking blob is already a good conclusion.
      #
      # Newer stacks can turn thinking off properly: Ollama 0.32 forwards
      # `reasoning_effort` on its OpenAI endpoint (verified with qwen3.8 —
      # `none` returns no reasoning at all). Set it in the settings modal;
      # once that is the norm this summarizer can be reconsidered.
      conclusion_summarizer: false,
      timeout_ms: 24 * 60 * 60 * 1000
    ]
    |> put_text(:model, picked[:model])
    |> put_text(:cwd, picked[:cwd])
    |> put_base_url(provider)
    # Confine filesystem/bash/web access to the opened project by default
    # (override with EX_ATHENA_CONFINE=0).
    |> Keyword.put(:confine, ExAthena.confine_default?())
    |> Keyword.merge(extra)
  end

  @doc """
  The `resume:` option for a provider that keeps the conversation itself (a
  Claude Code CLI session), from the previous result's id. Providers without
  server-side session state never give one.
  """
  @spec resume(String.t() | nil) :: keyword()
  def resume(id), do: put_text([], :resume, id)

  @doc "The provider atom a page's string names, or `default`. Never creates an atom."
  @spec provider_atom(String.t(), atom()) :: atom()
  def provider_atom(name, default) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> default
  end

  defp put_base_url(opts, "llamacpp"), do: put_local(opts, :llamacpp, "http://localhost:8080")
  defp put_base_url(opts, "ollama"), do: put_local(opts, :ollama, "http://localhost:11434")
  defp put_base_url(opts, "exo"), do: put_local(opts, :exo, "http://localhost:52415")
  defp put_base_url(opts, _provider), do: opts

  defp put_local(opts, provider, address) do
    configured = Application.get_env(:ex_athena, provider, [])[:base_url]
    Keyword.put(opts, :base_url, configured || address)
  end

  defp put_text(opts, key, value) when is_binary(value) and value != "",
    do: Keyword.put(opts, key, value)

  defp put_text(opts, _key, _value), do: opts
end
