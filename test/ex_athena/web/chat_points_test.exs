defmodule ExAthena.Web.ChatPointsTest do
  @moduledoc "The points list and side chats, used the way a person uses them."
  # Not async: the endpoint, the run registry, the chat folders and the mock
  # model are shared by the whole VM.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest, except: [open_browser: 1, open_browser: 2]
  import PhoenixTest

  alias ExAthena.{Chats, Messages, Response}
  alias ExAthena.Chats.Point
  alias ExAthena.Web.{RunServer, Sessions}

  @moduletag :tmp_dir

  @reply """
  Here is the plan. Sessions live in **ETS**, so a restart signs everyone out.
  Tokens expire after 24 hours. There is no audit log yet.

  #{String.duplicate("The rest of this reply explains each step at length. ", 12)}
  """

  setup %{tmp_dir: tmp} do
    changed = [chats_dir: Path.join(tmp, "chats"), web_dir: Path.join(tmp, "web")]
    test = self()

    # Every model call comes here with the text that names its job, and waits
    # for the test to answer.
    responder = fn request ->
      send(test, {:model, job(request), request, self()})

      receive do
        {:answer, :fail} -> raise "the model is down"
        {:answer, text} -> %Response{text: text, finish_reason: :stop, provider: :mock}
      after
        5_000 -> raise "the test never answered"
      end
    end

    for {key, value} <- [{:mock, [mock: [responder: responder]]} | changed] do
      previous = Application.get_env(:ex_athena, key)
      Application.put_env(:ex_athena, key, value)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ex_athena, key, previous),
          else: Application.delete_env(:ex_athena, key)
      end)
    end

    start_supervised!(ExAthena.Web.Endpoint)
    start_supervised!({Registry, keys: :unique, name: ExAthena.Web.RunRegistry})

    start_supervised!(
      {DynamicSupervisor, name: ExAthena.Web.RunSupervisor, strategy: :one_for_one}
    )

    {:ok, chat: save_chat(tmp), cwd: tmp}
  end

  defp job(%{system_prompt: prompt}) do
    cond do
      prompt =~ "side chat about one point" -> :side
      prompt =~ "separate points of one reply" -> :find
      prompt =~ "Write the conclusion" -> :draft
      true -> :main
    end
  end

  defp save_chat(cwd, reply \\ @reply) do
    {:ok, %{id: id}} = Chats.create(%{cwd: cwd, provider: :mock, permission: :ask})
    history = [Messages.user("plan the login"), Messages.assistant(reply)]

    :ok =
      Sessions.save(%{
        id: id,
        title: "login",
        cwd: cwd,
        provider: "mock",
        model: "m",
        permission: "ask",
        created_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now(),
        display_messages: [
          %{id: "u1", role: :user, text: "plan the login", images: [], tool_events: []}
          |> Map.put(:status, nil),
          %{id: "a1", role: :assistant, text: reply, tool_events: [], status: nil}
          |> Map.put(:ex_snapshot, history)
        ],
        ex_messages: history,
        provider_session_id: nil,
        tool_uis: %{},
        details_stream: [],
        orchestrator: nil
      })

    id
  end

  defp cached_page(id) do
    Path.join([Application.get_env(:ex_athena, :web_dir), "sessions", id <> ".session"])
  end

  defp open_chat(id), do: visit(build_conn(), "/c/#{id}")

  # What the selection bar's button sends; PhoenixTest runs no JavaScript.
  defp press_on_selection(session, event, quote, message \\ "a1") do
    unwrap(session, fn view ->
      view
      |> element("#selection-bar")
      |> render_hook(event, %{"msg_id" => message, "quote" => quote, "occurrence" => 0})
    end)
  end

  defp side_view(session) do
    test = self()

    unwrap(session, fn view ->
      [side] = live_children(view)
      send(test, {:side_view, side})
      render(view)
    end)

    assert_receive {:side_view, side}
    side
  end

  defp say(side, text), do: side |> form("#side-form", %{text: text}) |> render_submit()

  defp answer(job, text) do
    assert_receive {:model, ^job, request, pid}, 2_000
    send(pid, {:answer, text})
    request
  end

  defp wait_for(view, text) do
    assert eventually(fn -> render(view) =~ text end), "never showed: #{text}"
  end

  # The button waits for the reply to end.
  defp close_point(side) do
    button = element(side, "button:not([disabled])", "Close this point")
    assert eventually(fn -> has_element?(button) end)
    render_click(button)
  end

  # Waits on the page's own messages: each render is a call the view answers
  # after what it already holds.
  defp eventually(check, tries \\ 200) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> receive(do: (:never -> :ok), after: (10 -> eventually(check, tries - 1)))
    end
  end

  defp text_of(request) do
    Enum.map_join(request.messages, "\n", fn
      %{content: text} when is_binary(text) -> text
      message -> inspect(message)
    end)
  end

  test "a saved point stays with the chat, and its words are found again", %{chat: chat} do
    open_chat(chat)
    |> press_on_selection("point_save", "a restart signs everyone out")
    |> press_on_selection("point_save", "no audit log")

    [first, _second] = Point.list(chat)

    open_chat(chat)
    |> assert_has("#details-tab-points", text: "0/2")
    |> click_button("Points")
    |> assert_has("#points-count", text: "0 of 2 done")
    |> unwrap(fn view ->
      html = view |> element("#point-#{first.id} .point-text") |> render_click()

      assert_push_event(view, "point-show", %{
        replies: ["a1" | _],
        quote: "a restart signs everyone out"
      })

      html
    end)
    |> within("#point-#{first.id}", &click_button(&1, "Skip"))
    |> assert_has("#points-count", text: "0 of 2 done, 1 skipped")
    |> within("#point-#{first.id}", &click_button(&1, "Remove"))
    |> refute_has("#point-#{first.id}")
    |> assert_has("#points-count", text: "0 of 1 done")
  end

  test "a side chat settles a point, and the main agent hears only the conclusion",
       %{chat: chat} do
    session =
      open_chat(chat) |> press_on_selection("point_discuss", "a restart signs everyone out")

    [point] = Point.list(chat)
    side = side_view(session)

    say(side, "is that a problem?")
    request = answer(:side, "Only if you deploy during the day.")

    # It knows the chat up to the reply, and the words it is about.
    assert text_of(request) =~ "plan the login"
    assert text_of(request) =~ "Tokens expire after 24 hours"
    assert request.system_prompt =~ "a restart signs everyone out"
    wait_for(side, "Only if you deploy during the day.")

    close_point(side)
    answer(:draft, "Deploys happen at night.")
    wait_for(side, "Deploys happen at night.")

    side
    |> form("#conclusion-form", %{conclusion: "Keep ETS, deploy at night"})
    |> render_submit()

    session
    |> assert_has("#points-count", text: "1 of 1 done")
    |> assert_has("#decision-#{point.id}", text: "Keep ETS, deploy at night")
    |> assert_has("#decisions-due", text: "Keep ETS, deploy at night")
    |> refute_has("#messages", text: "Only if you deploy during the day.")

    # Closing the point starts no run in the main chat.
    refute RunServer.running?(chat)

    session = session |> unwrap(&render_submit(&1, "send", %{"text" => "go on"}))
    request = answer(:main, "Going on.")
    sent = List.last(request.messages).content
    assert sent =~ ~s(On "a restart signs everyone out": Keep ETS, deploy at night)
    assert sent =~ ~r/go on\z/
    refute text_of(request) =~ "Only if you deploy during the day."

    session
    |> assert_has(".decisions-sent", text: "Keep ETS, deploy at night")
    |> refute_has("#decisions-due")
    |> assert_has("#messages", text: "Going on.", timeout: 2_000)
    |> unwrap(&render_submit(&1, "send", %{"text" => "next"}))

    # Told once, not with every message.
    assert List.last(answer(:main, "ok").messages).content == "next"

    # The page's own copy of the chat is gone; the saved record is enough.
    chat |> cached_page() |> File.rm!()

    open_chat(chat)
    |> assert_has(".decisions-sent", text: "Keep ETS, deploy at night")
    |> refute_has("#messages", text: "<decisions>")
  end

  test "a side chat opens while the main chat replies, and its conclusion goes with a waiting message",
       %{chat: chat} do
    session = open_chat(chat) |> unwrap(&render_submit(&1, "send", %{"text" => "start"}))
    assert_receive {:model, :main, _request, main_run}, 2_000

    session = press_on_selection(session, "point_discuss", "no audit log")
    side = side_view(session)
    say(side, "do we need one?")
    answer(:side, "Not for now.")
    wait_for(side, "Not for now.")

    close_point(side)
    answer(:draft, :fail)
    wait_for(side, "Type it yourself")
    side |> form("#conclusion-form", %{conclusion: "No audit log"}) |> render_submit()

    session = unwrap(session, &render_submit(&1, "send", %{"text" => "also this"}))
    session |> assert_has("#messages", text: "also this")
    send(main_run, {:answer, "Started."})

    # The run takes the waiting message in its next step.
    request = answer(:main, "Done.")
    assert text_of(request) =~ ~s(On "no audit log": No audit log)

    session
    |> assert_has("#messages", text: "Done.", timeout: 2_000)
    |> refute_has("#messages", text: "waiting for the chat")
    |> refute_has("#messages", text: "<decisions>")
  end

  test "a fork takes the points along, and a rewind makes a conclusion due again", %{chat: chat} do
    {:ok, point} = Point.add(chat, %{message: "a1", quote: "no audit log"})
    {:ok, _} = Point.conclude(chat, point.id, "Add it later")

    session = open_chat(chat) |> unwrap(&render_submit(&1, "send", %{"text" => "go on"}))
    answer(:main, "Going on.")

    session
    |> assert_has("#messages", text: "Going on.", timeout: 2_000)
    |> refute_has("#decisions-due")
    |> unwrap(&render_click(&1, "rewind_to", %{"msg_id" => "a1"}))

    session
    |> assert_has("#decisions-due", text: "Add it later")
    |> within("[data-reply-id=a1]", &click_button(&1, "fork"))
    |> assert_has("#details-tab-points", text: "1/1")
    |> assert_has("#decisions-due", text: "Add it later")
  end

  test "a side reply that fails says so and repeats no earlier reply", %{chat: chat} do
    side = open_chat(chat) |> press_on_selection("point_discuss", "no audit log") |> side_view()
    say(side, "do we need one?")
    answer(:side, :fail)
    wait_for(side, "could not finish its reply")

    refute render(side) =~ "Tokens expire after 24 hours"
    assert has_element?(side, "#side-form")
  end

  test "a side chat can change nothing", %{chat: chat, cwd: cwd} do
    session = open_chat(chat) |> press_on_selection("point_discuss", "no audit log")
    say(side_view(session), "write one")

    assert_receive {:model, :side, request, _pid}, 2_000
    names = Enum.map(request.tools, &(&1[:name] || get_in(&1, [:function, :name])))
    assert "read" in names
    for tool <- ~w(write edit bash spawn_agent plan_mode), do: refute(tool in names)

    [%{side_chat: side}] = Point.list(chat)
    assert {:ok, %{permission: :read_only}} = Chats.load(side)
    refute side in Enum.map(Chats.list(cwd: cwd), & &1.id)
  end

  test "Find the points fills the list from a long reply", %{chat: chat} do
    session = open_chat(chat) |> click_button("Find the points")
    assert_has(session, "#points-panel", text: "Finding the points")

    answer(:find, """
    Restart signs users out :: Sessions live in ETS, so a restart signs everyone out
    1. Token life :: "Tokens expire after 24 hours"
    Made up :: words the reply never held
    """)

    session
    |> assert_has("#points-count", text: "0 of 3 done", timeout: 2_000)
    |> assert_has("#points-list", text: "Restart signs users out")

    assert [
             %{quote: "Sessions live in ETS, so a restart signs everyone out"},
             %{quote: "Tokens expire after 24 hours"},
             # Words the model made up are never shown as a quote.
             %{quote: "Made up"}
           ] = Point.list(chat)
  end

  test "a failed search says so, and a point can still be saved by hand", %{chat: chat} do
    session = open_chat(chat) |> click_button("Find the points")
    answer(:find, :fail)

    session
    |> assert_has("#points-panel [role=alert]", text: "could not be found", timeout: 2_000)
    |> press_on_selection("point_save", "no audit log")
    |> assert_has("#points-count", text: "0 of 1 done")
  end

  test "ids from another chat, and text that is not a finished reply, change nothing",
       %{chat: chat, cwd: cwd} do
    other = save_chat(cwd)
    {:ok, theirs} = Point.add(other, %{message: "a1", quote: "no audit log"})
    session = open_chat(chat)

    for message <- ["u1", "nope", nil, %{"a" => 1}],
        do: press_on_selection(session, "point_save", "plan the login", message)

    press_on_selection(session, "point_save", String.duplicate("a", 4_001))

    for event <- ~w(point_open point_skip point_remove point_show) do
      unwrap(session, &render_click(&1, event, %{"id" => theirs.id}))
    end

    assert Point.list(chat) == []
    assert Point.list(other) == [theirs]
  end

  test "a quote and a conclusion are shown as text, never as markup", %{chat: chat} do
    markup = "<img src=x onerror=alert(1)>"
    {:ok, point} = Point.add(chat, %{message: "a1", quote: markup})
    {:ok, _} = Point.conclude(chat, point.id, markup)

    open_chat(chat)
    |> click_button("Points")
    |> assert_has("#point-#{point.id}", text: markup)
    |> assert_has("#decision-#{point.id}", text: markup)
    |> refute_has("img[src=x]")
  end

  test "deleting a chat stops and deletes a side chat that is replying", %{chat: chat} do
    session = open_chat(chat) |> press_on_selection("point_discuss", "no audit log")
    [%{side_chat: side}] = Point.list(chat)
    say(side_view(session), "why?")
    assert_receive {:model, :side, _request, _pid}, 2_000
    assert RunServer.running?(side)

    unwrap(session, &render_click(&1, "delete_session", %{"id" => chat}))

    refute RunServer.running?(side)
    assert {:error, _} = Chats.load(side)
    assert {:error, _} = Sessions.load(side)
  end
end
