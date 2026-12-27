defmodule ExAthena.Tools.GrepConfineTest do
  # Not async: hiding ripgrep means changing PATH, which every test shares.
  use ExUnit.Case, async: false

  alias ExAthena.ToolContext
  alias ExAthena.Tools.Grep

  @moduletag :tmp_dir
  @moduletag :sensitive

  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(root)
    File.mkdir_p!(outside)
    File.write!(Path.join(root, "a.ex"), "needle inside\n")
    File.write!(Path.join(outside, "secret.ex"), "needle outside\n")

    # This covers the search that runs without ripgrep, which follows a `..`
    # glob. It says nothing about the ripgrep search.
    path = System.get_env("PATH")
    System.put_env("PATH", tmp_dir)
    on_exit(fn -> System.put_env("PATH", path) end)

    {:ok, root: root}
  end

  test "a confined search without ripgrep drops matches outside its folders", %{root: root} do
    args = %{"pattern" => "needle", "path_glob" => "../*/*.ex", "include_artifacts" => true}

    assert {:ok, open, _ui} = Grep.execute(args, ToolContext.new(cwd: root))
    assert open =~ "needle outside"

    confined = ToolContext.new(cwd: root, allowed_roots: [root])
    assert {:ok, found, _ui} = Grep.execute(args, confined)
    assert found =~ "needle inside"
    refute found =~ "needle outside"
  end
end
