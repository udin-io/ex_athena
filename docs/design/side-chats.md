# Side chats and the points list

An agent's reply often raises five things at once. This feature lets a person
take them one at a time and lose none. It is in the web UI only. The terminal
chat does not show points yet.

## What it does

- Select text inside one reply. A bar offers **Discuss** and **Save point**.
- **Discuss** opens a side chat in the Points tab. The main chat does not move.
- The person closes a point with one line. The agent drafts it, the person edits
  it, and only that line reaches the main agent.
- The list shows each point as open, being discussed, done or skipped, with a
  count. A click goes back to the words in the chat.
- **Find the points**, on a reply of 600 characters or more, fills the list.

## Where the code is

- `ExAthena.Chats` saves points as `point` lines in the chat's own record.
- `ExAthena.Chats.Point` holds what can happen to a point, and the text the main
  agent gets.
- `ExAthena.Chats.PointAssistant` makes the two small model calls.
- `ExAthena.Web.SideChat` starts, runs and deletes a side chat.
- `ExAthena.Web.Live.SideChatLive` draws it, `ExAthena.Web.Live.ChatPoints`
  handles the list's events, and `priv/web/static/points.js` finds the selection.

## Decisions

**A point is found by its words.** It keeps the reply's id, the quote, and which
repeat of the quote it is. The page's structure changes when a reply is drawn
again, so a position in the page would point at the wrong place. When the words
are not in the chat, the list still shows the quote.

**A side chat is not a fork.** `Chats.fork/2` refuses while a reply runs. A side
chat copies the page's own history up to the reply, so it opens at any time. Its
record names the main chat as its parent, which keeps it out of the chat list.

**A side chat only reads.** It runs at the Read only level and has no tool that
writes, runs a command or starts a helper. Reading from the web asks first.
With the Claude Code provider, Claude Code runs its own tools in its plan mode.

**The conclusion waits for the next message.** It goes in front of the person's
text, also when that message waits for a running reply. No run starts because a
point was closed. The page shows the line under its reply, above the message
box while it waits, and on the message that carried it.

**Whether the agent was told is worked out, not saved.** A conclusion counts as
told while a message that holds it is in the chat. After a rewind past that
message, it goes along again.

**What other actions do to points:**

- Rewind and compaction keep every point.
- A fork takes the points of the replies it keeps. A side chat stays with the
  first chat, so a point being discussed there is open in the copy.
- Deleting a chat stops and deletes its side chats. Removing a point deletes its
  side chat, after a question.

**A made-up quote is never shown as one.** When "Find the points" returns words
that are not in the reply, the point keeps its title in place of the quote.

## Limits

- A local server that takes one request at a time makes a side chat wait for the
  main reply. The side chat says so.
- The two small model calls cost tokens. Each runs only when the person presses
  its button.
- No automatic test covers the selection bar, because the project has no browser
  tests.
