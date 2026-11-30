defmodule ExAthena.Web.SettingsTest do
  @moduledoc """
  The tuning rails are config keys, but config lives in source — changing one
  meant editing `config.exs` and restarting. Settings puts the same keys behind
  the web UI: edit, save, applied immediately and reloaded on next boot.
  """
  use ExUnit.Case, async: false

  alias ExAthena.{Tuning, Web.Settings}

  setup do
    dir = Path.join(System.tmp_dir!(), "settings_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "settings.json")
    Application.put_env(:ex_athena, :settings_path, path)

    # Start clean: app boot applies any persisted settings, and a sibling test
    # may have left values behind. A test asserting "nothing is saved" has to
    # guarantee that itself.
    for ns <- Settings.namespaces(), do: Application.delete_env(:ex_athena, ns)

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.delete_env(:ex_athena, :settings_path)

      for ns <- Settings.namespaces(), do: Application.delete_env(:ex_athena, ns)
    end)

    {:ok, path: path}
  end

  describe "values/0" do
    test "reports the built-in default for every field when nothing is saved" do
      values = Settings.values()

      assert values[{:chat, :audit_request_chars}] == 1_500
      assert values[{:agents, :result_chars}] == 64_000
      assert values[{:web, :max_retained_events}] == 2_000
    end

    # The schema defaults are what the form pre-fills, so a default that has
    # drifted from the module attribute it mirrors shows the user a number the
    # run is not actually using.
    test "every schema default matches the value the code falls back to" do
      pairs = [
        {{:loop, :max_iterations}, 55},
        {{:loop, :max_unproductive_iterations}, 3},
        {{:loop, :max_consecutive_mistakes}, 3},
        {{:loop, :max_concurrency}, 4},
        {{:loop, :tool_timeout_ms}, 120_000},
        {{:loop, :handback_at_percent}, 83},
        {{:agents, :max_iterations}, 50},
        {{:agents, :max_requested_iterations}, 200},
        {{:agents, :prompt_chars}, 160},
        {{:agents, :timeout_ms}, 1_800_000},
        {{:agents, :max_input_tokens}, 0},
        {{:bash, :max_output_chars}, 16_000}
      ]

      values = Settings.values()

      for {id, expected} <- pairs do
        assert values[id] == expected, "#{inspect(id)} should default to #{expected}"
      end
    end

    test "covers every field the schema declares" do
      values = Settings.values()

      for group <- Settings.schema(), field <- group.fields do
        assert Map.has_key?(values, {group.ns, field.key}),
               "#{group.ns}.#{field.key} missing from values/0"
      end
    end
  end

  describe "save/1" do
    # #366: the encoder's error quotes the value it could not write.
    test "a save that cannot be written logs the error type, not the values" do
      Application.put_env(:ex_athena, :chat, audit_request_chars: {"hunter2-ZEBRA-4711"})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Settings.save(%{"agents.result_chars" => "32000"})
        end)

      assert log =~ "could not persist settings"
      refute log =~ "ZEBRA"
    end

    test "applies immediately — Tuning sees the new value without a restart" do
      assert {:ok, _} = Settings.save(%{"chat.audit_request_chars" => "2000"})
      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 2000
    end

    test "persists so the value survives a restart", %{path: path} do
      assert {:ok, _} = Settings.save(%{"agents.result_chars" => "32000"})
      Application.delete_env(:ex_athena, :agents)
      assert Tuning.get(:agents, :result_chars, 64_000) == 64_000

      assert File.exists?(path)
      Settings.load()
      assert Tuning.get(:agents, :result_chars, 64_000) == 32_000
    end

    # #230: the gh tool's three Tuning keys had no schema field, so a value a
    # user set for them was silently dropped rather than reaching Tuning.
    test "a value set for each gh field survives a restart", %{path: path} do
      pairs = [
        {"tools.gh_default_timeout_ms", :gh_default_timeout_ms, 30_000},
        {"tools.gh_max_timeout_ms", :gh_max_timeout_ms, 90_000},
        {"tools.gh_output_chars", :gh_output_chars, 24_000}
      ]

      form = for {form_key, _, value} <- pairs, into: %{}, do: {form_key, to_string(value)}
      assert {:ok, _} = Settings.save(form)

      Application.delete_env(:ex_athena, :tools)
      assert File.exists?(path)
      Settings.load()

      for {_form_key, tuning_key, value} <- pairs do
        assert Tuning.get(:tools, tuning_key, :not_set) == value
      end
    end

    test "rejects a non-numeric value for a numeric field and names the field" do
      assert {:error, errors} = Settings.save(%{"chat.audit_request_chars" => "twelve"})
      assert errors[{:chat, :audit_request_chars}] =~ "number"
      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 1_500
    end

    test "rejects a value below the field's minimum" do
      assert {:error, errors} = Settings.save(%{"agents.result_chars" => "0"})
      assert errors[{:agents, :result_chars}] =~ "at least"
    end

    test "a rejected field does not stop the valid ones from being written" do
      assert {:error, _} =
               Settings.save(%{
                 "chat.audit_request_chars" => "2000",
                 "agents.result_chars" => "nope"
               })

      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 2000
      assert Tuning.get(:agents, :result_chars, 64_000) == 64_000
    end

    # A form posts whatever the page contained; app env is global process
    # state, so anything not in the schema must never reach it.
    test "ignores keys the schema does not declare" do
      assert {:ok, _} = Settings.save(%{"chat.evil_key" => "1", "nope.other" => "2"})

      refute Keyword.has_key?(Application.get_env(:ex_athena, :chat, []), :evil_key)
      assert Application.get_env(:ex_athena, :nope) == nil
    end

    test "accepts a select field's allowed value and refuses anything else" do
      assert {:ok, _} = Settings.save(%{"model.reasoning_effort" => "high"})
      assert Tuning.get(:model, :reasoning_effort, :default) == :high

      assert {:error, errors} = Settings.save(%{"model.reasoning_effort" => "banana"})
      assert errors[{:model, :reasoning_effort}] =~ "one of"
    end
  end

  describe "reset/0" do
    test "clears saved overrides and returns every field to its default", %{path: path} do
      {:ok, _} = Settings.save(%{"chat.audit_request_chars" => "2000"})
      assert :ok = Settings.reset()

      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 1_500
      refute File.exists?(path)
    end
  end

  describe "load/0" do
    test "is a no-op when no settings file exists" do
      assert :ok = Settings.load()
      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 1_500
    end

    test "survives a corrupt settings file rather than crashing boot", %{path: path} do
      File.write!(path, "{not json")
      assert :ok = Settings.load()
      assert Tuning.get(:chat, :audit_request_chars, 1_500) == 1_500
    end
  end

  # The gap a user found by hand: a rail was wired to Tuning but never given a
  # schema entry, so it was configurable in principle and invisible in the UI.
  # This scans the source for literal Tuning.get(:ns, :key, …) calls and holds
  # the schema to them. (Modules resolving through a local helper — the
  # `budget_opt/3` in loop — are covered by their
  # own tests instead.)
  describe "schema coverage" do
    test "every key wired to Tuning has a field in the modal" do
      wired =
        Path.wildcard("lib/**/*.ex")
        |> Enum.flat_map(fn file ->
          Regex.scan(~r/Tuning\.get\(:([a-z_]+),\s*:([a-z_]+)/, File.read!(file))
        end)
        |> Enum.map(fn [_, ns, key] -> {ns, key} end)
        |> Enum.uniq()

      declared =
        for group <- Settings.schema(), field <- group.fields, into: MapSet.new() do
          {to_string(group.ns), to_string(field.key)}
        end

      missing = Enum.reject(wired, &MapSet.member?(declared, &1))

      assert missing == [],
             "wired to Tuning but absent from the settings schema: #{inspect(missing)}"
    end

    test "no field is declared twice" do
      ids = for g <- Settings.schema(), f <- g.fields, do: {g.ns, f.key}
      assert length(ids) == length(Enum.uniq(ids))
    end

    test "every field carries what the form needs to render and validate it" do
      for group <- Settings.schema(), field <- group.fields do
        assert is_binary(field.label) and field.label != ""
        assert is_binary(field.help) and field.help != ""
        assert field.type in [:integer, :select]
        if field.type == :select, do: assert(field.default in field.options)
        if field.type == :integer, do: assert(field.default >= Map.get(field, :min, 0))
      end
    end
  end
end
