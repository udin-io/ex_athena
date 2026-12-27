defmodule ExAthena.Chats.PointTest do
  # Not async: the chat folder comes from app config.
  use ExUnit.Case, async: false

  alias ExAthena.Chats
  alias ExAthena.Chats.Point
  alias ExAthena.Messages

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.get_env(:ex_athena, :chats_dir)
    Application.put_env(:ex_athena, :chats_dir, Path.join(tmp, "chats"))
    on_exit(fn -> Application.put_env(:ex_athena, :chats_dir, previous) end)

    {:ok, chat} = Chats.create(%{cwd: tmp, provider: :ollama, model: "qwen", permission: :ask})

    :ok =
      Chats.sync(chat.id, [
        Messages.user("plan the login"),
        Messages.assistant("Sessions live in ETS."),
        Messages.user("and the limits?"),
        Messages.assistant("Ten a minute.")
      ])

    {:ok, %{steps: [_, first, _, second]}} = Chats.load(chat.id)
    {:ok, chat: chat.id, first: first.uuid, second: second.uuid}
  end

  defp keep(chat, step, quote) do
    {:ok, point} = Point.add(chat, %{message: step, step: step, quote: quote})
    point
  end

  defp side_chat(chat) do
    {:ok, %{id: id}} =
      Chats.create(%{
        cwd: File.cwd!(),
        provider: :ollama,
        model: "qwen",
        permission: :read_only,
        parent: %{chat: chat, step: nil}
      })

    id
  end

  test "keeping the same words of the same reply twice gives one point", ctx do
    first = keep(ctx.chat, ctx.first, "live in ETS")
    assert keep(ctx.chat, ctx.first, " live  in ETS ") == first

    {:ok, repeat} =
      Point.add(ctx.chat, %{message: ctx.first, quote: "live in ETS", occurrence: 1})

    assert Enum.map(Point.list(ctx.chat), & &1.id) == [first.id, repeat.id]
  end

  test "a fork takes the points of the replies it keeps, open again", ctx do
    kept = keep(ctx.chat, ctx.first, "live in ETS")
    {:ok, _} = Point.discuss(ctx.chat, kept.id, side_chat(ctx.chat))
    keep(ctx.chat, ctx.second, "Ten a minute")

    {:ok, fork} = Chats.fork(ctx.chat, step: ctx.first)

    assert [%{quote: "live in ETS", status: :open, side_chat: nil}] = Point.list(fork.id)
    assert [%{status: :discussing}, %{status: :open}] = Point.list(ctx.chat)
  end

  test "a rewind and a compaction leave every point in place", ctx do
    keep(ctx.chat, ctx.first, "live in ETS")
    keep(ctx.chat, ctx.second, "Ten a minute")
    before = Point.list(ctx.chat)

    {:ok, _} = Chats.rewind(ctx.chat, ctx.first)
    assert Point.list(ctx.chat) == before

    {:ok, %{messages: messages}} = Chats.load(ctx.chat)
    :ok = Chats.sync(ctx.chat, [Messages.user("summary") | Enum.take(messages, -1)])
    assert Point.list(ctx.chat) == before
  end

  test "deleting a chat deletes its side chats and no other chat", ctx do
    point = keep(ctx.chat, ctx.first, "live in ETS")
    mine = side_chat(ctx.chat)
    {:ok, _} = Point.discuss(ctx.chat, point.id, mine)

    # A point's line that names a chat which is not a side chat of this one.
    {:ok, other} = Chats.create(%{cwd: File.cwd!(), provider: :ollama, permission: :ask})
    stray = keep(ctx.chat, ctx.second, "Ten a minute")
    {:ok, _} = Point.discuss(ctx.chat, stray.id, other.id)

    assert :ok = Chats.delete(ctx.chat)

    assert {:error, _} = Chats.load(mine)
    assert {:ok, _} = Chats.load(other.id)
  end
end
