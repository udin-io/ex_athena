defmodule ExAthena.Web.RecentProjectsTest do
  # Not async: it moves the web directory, which every test shares.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import PhoenixTest

  alias ExAthena.Web.Sessions

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    # Its own list, so another run on this machine cannot rewrite it mid-test.
    web_dir = Application.fetch_env!(:ex_athena, :web_dir)
    Application.put_env(:ex_athena, :web_dir, Path.join(tmp_dir, "web"))
    on_exit(fn -> Application.put_env(:ex_athena, :web_dir, web_dir) end)

    start_supervised!(ExAthena.Web.Endpoint)

    for name <- ~w(kept dropped) do
      dir = Path.join(tmp_dir, name)
      File.mkdir_p!(dir)
      Sessions.touch_recent(dir)
    end

    {:ok, kept: Path.join(tmp_dir, "kept"), dropped: Path.join(tmp_dir, "dropped")}
  end

  test "a person removes a recent project and it stays off the list", %{
    kept: kept,
    dropped: dropped
  } do
    build_conn()
    |> visit("/")
    |> click_button(~s(button.recent-remove[phx-value-cwd="#{dropped}"]), "×")
    |> refute_has(".recent-projects", text: dropped)
    |> assert_has(".recent-projects", text: kept)

    build_conn()
    |> visit("/")
    |> refute_has(".recent-projects", text: dropped)
    |> assert_has(".recent-projects", text: kept)
  end
end
