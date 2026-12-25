defmodule ExAthena.Web.Packages do
  @moduledoc """
  The packages the web UI needs. All are optional in `mix.exs`, so a project
  that only calls the library does not install them.

  Every module that needs one of them is inside
  `if ExAthena.Web.Packages.installed?()`, and is left out of the build when
  any package is missing. It is all or none, because the chat page needs them
  all: an app with Phoenix and no `mdex` compiles, and has no web UI.

  Mix does not build ExAthena again when a package it can use arrives later, so
  every text that says to add one also gives the commands that do.
  """

  @packages [
    phoenix: {Phoenix, "~> 1.7"},
    phoenix_live_view: {Phoenix.LiveView, "~> 1.0"},
    bandit: {Bandit, "~> 1.5"},
    mdex: {MDEx, "~> 0.15"}
  ]

  @doc "True when every package the web UI needs is there."
  @spec installed?() :: boolean()
  def installed?,
    do: Enum.all?(@packages, fn {_name, {module, _version}} -> Code.ensure_loaded?(module) end)

  @doc "Stops `task` with the packages to add to `mix.exs`."
  @spec raise_missing!(String.t()) :: no_return()
  def raise_missing!(task) do
    deps =
      Enum.map_join(@packages, ",\n", fn {name, {_module, version}} ->
        "    {#{inspect(name)}, #{inspect(version)}}"
      end)

    Mix.raise("""
    #{task} needs these packages. Add the ones you do not have to your mix.exs:

    #{deps}

    Then build ExAthena again, so it includes the web UI:

        mix deps.get
        mix deps.clean ex_athena --build
        mix deps.compile
    """)
  end
end
