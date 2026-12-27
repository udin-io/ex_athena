defmodule ExAthena.Web.ChatLiveTracePageTest do
  # Not async: the endpoint is one named process.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest, only: [element: 2, render_click: 1]
  import PhoenixTest

  alias ExAthena.Web.Sessions

  setup do
    start_supervised!(ExAthena.Web.Endpoint)
    id = "trace-page-#{System.unique_integer([:positive])}"
    on_exit(fn -> Sessions.delete(id) end)

    d = fn n, type, payload, at ->
      %{id: n, type: type, message_id: "m1", payload: payload, at: at}
    end

    # Newest first, as the chat keeps them.
    stream =
      Enum.reverse([
        d.("u", :user_text, %{text: "fix the upload"}, 0),
        d.("i1", :iteration, %{n: 1}, 100),
        d.(
          "c1",
          :tool_call,
          %{tool_call_id: "b1", name: "bash", arguments: %{"command" => "mix test"}},
          200
        ),
        d.(
          "r1",
          :tool_result,
          %{tool_call_id: "b1", content: "3 tests, 1 failure", is_error: false},
          900
        ),
        d.("ui1", :tool_ui, %{tool_call_id: "b1", ui: %{kind: :process}, test: :failed}, 900),
        d.("i2", :iteration, %{n: 2}, 1_000),
        d.("s1", :steer, %{kind: :wrap_up, text: "[runtime] You are 2 turns in"}, 1_000),
        d.(
          "c2",
          :tool_call,
          %{tool_call_id: "e1", name: "edit", arguments: %{"path" => "lib/a.ex"}},
          1_100
        )
      ])

    Sessions.save(%{
      id: id,
      title: "trace",
      cwd: System.tmp_dir!(),
      provider: "anthropic",
      model: "claude",
      mode: "react",
      created_at: ~U[2026-11-28 10:00:00.000Z],
      updated_at: DateTime.utc_now(),
      display_messages: [],
      ex_messages: [],
      provider_session_id: nil,
      tool_uis: %{},
      details_stream: stream,
      orchestrator: nil
    })

    {:ok, id: id}
  end

  defp click_mark(session, mark) do
    unwrap(session, &(&1 |> element("#trace-mark-#{mark}") |> render_click()))
  end

  test "a person opens a turn in the Trace tab", %{id: id} do
    build_conn()
    |> visit("/?session_id=#{id}")
    |> click_button("#details-tab-trace", "Trace")
    # One mark per turn, coloured by what it did.
    |> assert_has("#trace-lane-chat [data-kind='test_failed']", count: 1)
    |> assert_has("#trace-lane-chat [data-kind='edit']", count: 1)
    |> assert_has("#trace-notes [data-note='W']", count: 1)
    |> refute_has(".trace-details")
    # A mark shows its turn's tool calls, results and note.
    |> click_mark("t1")
    |> assert_has("#trace-detail-t1 [data-tool='bash']", count: 1)
    |> assert_has("#trace-detail-t1", text: "3 tests, 1 failure")
    |> assert_has("#trace-detail-t1", text: "test failed")
    |> click_mark("t2")
    |> refute_has("#trace-detail-t1")
    |> assert_has("#trace-detail-t2", text: "wrap up")
    # The open mark closes on a second click.
    |> click_mark("t2")
    |> refute_has("#trace-detail-t2")
  end
end
