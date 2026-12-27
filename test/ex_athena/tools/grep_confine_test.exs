defmodule ExAthena.Tools.GrepConfineTest do
  # Not async: hiding or configuring ripgrep changes the environment, which
  # every test shares.
  use ExUnit.Case, async: false

  alias ExAthena.ToolContext
  alias ExAthena.Tools.Grep

  @moduletag :tmp_dir
  @moduletag :sensitive

  # `root/out/..` is the outside folder, and `root/in/..` is root/lib.
  setup %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir_p!(Path.join(root, "lib/deep"))
    File.mkdir_p!(Path.join(outside, "deep"))
    File.write!(Path.join(root, "a.ex"), "needle inside\n")
    File.write!(Path.join(root, "lib/b.ex"), "needle inside lib\n")
    File.write!(Path.join(outside, "secret.ex"), "needle outside\n")
    File.write!(Path.join(outside, "deep/secret.ex"), "needle outside\n")
    File.ln_s!(Path.join(outside, "deep"), Path.join(root, "out"))
    File.ln_s!(Path.join(root, "lib/deep"), Path.join(root, "in"))

    {:ok, root: root, outside: outside}
  end

  describe "without ripgrep" do
    setup %{tmp_dir: tmp_dir}, do: put_env("PATH", tmp_dir)

    test "a confined search drops matches outside its folders", %{root: root} do
      assert search(root, nil, "../*/*.ex") =~ "needle outside"

      found = search(root, [root], "../*/*.ex")
      assert found =~ "needle inside"
      refute found =~ "needle outside"
    end

    test "a confined search drops matches that a link leads to outside its folders",
         %{root: root} do
      assert search(root, nil, "{in,out}/../*.ex") =~ "needle outside"

      found = search(root, [root], "{in,out}/../*.ex")
      assert found =~ "needle inside lib"
      refute found =~ "needle outside"
    end
  end

  # These also pass on a machine without ripgrep, where they prove nothing new.
  describe "with ripgrep" do
    # Whoever runs the host can turn link following on in ripgrep's settings.
    test "a confined search follows no link, whatever ripgrep's settings say",
         %{root: root, tmp_dir: tmp_dir} do
      config = Path.join(tmp_dir, "ripgreprc")
      File.write!(config, "--follow\n")
      put_env("RIPGREP_CONFIG_PATH", config)

      found = search(root, [root], nil)
      assert found =~ "needle inside"
      refute found =~ "needle outside"
    end

    # ripgrep quotes a line of an ignore file that it cannot read as a pattern.
    test "a confined search shows no line of an ignore file that links outside",
         %{root: root, outside: outside} do
      File.write!(Path.join(outside, "ignored"), "outside{line\n")
      File.ln_s!(Path.join(outside, "ignored"), Path.join(root, ".ignore"))

      found = search(root, [root], nil)
      assert found =~ "needle inside"
      refute found =~ "outside{line"
    end

    test "a confined search from a folder outside its folders finds nothing there",
         %{root: root, outside: outside} do
      assert search(outside, [root, outside], nil) =~ "needle outside"
      assert search(outside, [root], nil) == "(no matches)"
    end
  end

  defp search(cwd, roots, glob) do
    args = %{"pattern" => "needle", "path_glob" => glob, "include_artifacts" => true}
    {:ok, found, _ui} = Grep.execute(args, ToolContext.new(cwd: cwd, allowed_roots: roots))
    found
  end

  defp put_env(name, value) do
    before = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if before, do: System.put_env(name, before), else: System.delete_env(name)
    end)
  end
end
