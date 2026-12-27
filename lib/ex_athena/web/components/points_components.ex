if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.PointsComponents do
    @moduledoc """
    What the points list draws: the bar beside a selection, the list and an open
    side chat in the right-hand panel, and the conclusions in the main chat.

    Quotes, titles and conclusions are text from a model or a person, so each is
    written with `{...}`, which escapes it.
    """
    use Phoenix.Component

    alias ExAthena.Chats.Point
    alias ExAthena.Web.Live.SideChatLive

    @doc """
    The bar the `SelectionBar` hook (`priv/web/static/points.js`) shows beside a
    selection. The hook owns it, so a streamed token never closes it.
    """
    def selection_bar(assigns) do
      ~H"""
      <div
        id="selection-bar"
        class="selection-bar"
        phx-hook="SelectionBar"
        phx-update="ignore"
        role="toolbar"
        aria-label="Selected text"
        hidden
      >
        <button type="button" data-event="point_discuss">Discuss</button>
        <button type="button" data-event="point_save">Save point</button>
        <span class="selection-bar-note" role="status"></span>
      </div>
      """
    end

    attr :points, :list, required: true

    @doc "The tab's words, with how many points are done."
    def tab_label(assigns) do
      ~H"""
      Points <span :if={@points != []} class="points-tab-count">{done(@points)}/{length(@points)}</span>
      """
    end

    attr :socket, :any, required: true
    attr :points, :map, required: true
    attr :visible, :boolean, required: true

    @doc """
    The panel: the list, or the side chat of the open point. It stays on the page
    behind the other tabs, so a half-typed message is still there on return.
    """
    def panel(assigns) do
      assigns =
        assign(assigns, :open, Enum.find(assigns.points.list, &(&1.id == assigns.points.open)))

      ~H"""
      <section id="points-panel" class={["points-panel", not @visible && "is-hidden"]}>
        <%= if @open do %>
          <header class="points-head">
            <button type="button" class="point-btn" phx-click="point_back">← All points</button>
            <span class="points-count">{count_text(@points.list)}</span>
          </header>
          <button
            type="button"
            class="side-quote"
            phx-click="point_show"
            phx-value-id={@open.id}
            title="Show this in the chat"
          >{@open.quote}</button>
          <p :if={@points.lost and @points.selected == @open.id} class="point-lost">
            These words were not found in this chat.
          </p>
          {live_render(@socket, SideChatLive,
            id: "side-chat-#{@open.side_chat}",
            container: {:div, class: "side-chat"},
            session: %{
              "chat" => @points.chat,
              "point" => @open.id,
              "side_chat" => @open.side_chat
            }
          )}
        <% else %>
          <.point_list points={@points} />
        <% end %>
      </section>
      """
    end

    defp point_list(assigns) do
      ~H"""
      <header :if={@points.list != []} class="points-head">
        <span class="points-title">Points</span>
        <span class="points-count" id="points-count">{count_text(@points.list)}</span>
      </header>
      <div :if={@points.finding} class="points-status" role="status">
        <span class="field-loading-dot"></span> Finding the points in this reply…
        <button type="button" class="point-btn" phx-click="points_find_cancel">Cancel</button>
      </div>
      <div :if={@points.error} class="points-status points-status--error" role="alert">
        {@points.error}
      </div>
      <div
        :if={@points.list == [] and is_nil(@points.finding) and is_nil(@points.error)}
        class="details-empty"
      >
        <div class="details-empty-title">No points yet</div>
        <div class="details-empty-sub">
          Select text in a reply, then press Discuss to talk about it here, or Save point to keep
          it for later. On a long reply, Find the points fills this list.
        </div>
      </div>
      <ul :if={@points.list != []} class="points-list" id="points-list">
        <li
          :for={point <- @points.list}
          :key={point.id}
          id={"point-#{point.id}"}
          class={["point", "point--#{point.status}"]}
        >
          <button
            type="button"
            class="point-text"
            phx-click="point_show"
            phx-value-id={point.id}
            aria-expanded={to_string(@points.selected == point.id)}
            title="Show this in the chat"
          >
            <span class="point-mark" aria-hidden="true">{mark(point.status)}</span>
            <span class="point-words">
              <span class={["point-label", is_nil(point.title) && "point-label--quote"]}>{Point.label(point)}</span>
              <span :if={point.status != :open} class="point-state">{state(point)}</span>
            </span>
          </button>
          <div :if={@points.selected == point.id} class="point-more">
            <blockquote class="point-quote">{point.quote}</blockquote>
            <p :if={@points.lost} class="point-lost">These words were not found in this chat.</p>
          </div>
          <div class="point-buttons">
            <button
              :if={point.status in [:open, :discussing]}
              type="button"
              class="point-btn point-btn--main"
              phx-click="point_open"
              phx-value-id={point.id}
            >{if point.status == :open, do: "Discuss", else: "Continue"}</button>
            <button
              :if={point.status in [:open, :discussing]}
              type="button"
              class="point-btn"
              phx-click="point_skip"
              phx-value-id={point.id}
            >Skip</button>
            <button
              :if={point.status in [:done, :skipped]}
              type="button"
              class="point-btn"
              phx-click="point_reopen"
              phx-value-id={point.id}
            >Reopen</button>
            <button
              type="button"
              class="point-btn"
              phx-click="point_remove"
              phx-value-id={point.id}
              data-confirm={point.side_chat && "Remove this point and delete its side chat?"}
            >Remove</button>
          </div>
        </li>
      </ul>
      """
    end

    attr :points, :list, required: true
    attr :message, :map, required: true

    @doc "The conclusions that came from one reply, under that reply."
    def conclusions(assigns) do
      ~H"""
      <div
        :for={point <- @points}
        :if={point.status == :done and @message.id in [point.message, point.step]}
        class="decision-note"
        id={"decision-#{point.id}"}
      >
        <span class="point-mark" aria-hidden="true">✓</span>
        <span class="decision-text">
          <span class="decision-about">{Point.label(point)}</span>
          <span class="decision-line">{point.conclusion}</span>
        </span>
      </div>
      """
    end

    attr :message, :map, required: true

    @doc "The conclusions a message of the person carried to the agent."
    def carried(assigns) do
      ~H"""
      <div :if={Map.get(@message, :decisions, []) != []} class="decisions-sent">
        <div class="decisions-sent-title">Sent with this message, from your side chats</div>
        <div :for={decision <- @message.decisions} class="decision-text">
          <span class="decision-about">{decision.label}</span>
          <span class="decision-line">{decision.conclusion}</span>
        </div>
      </div>
      """
    end

    attr :points, :list, required: true
    attr :history, :list, required: true
    attr :messages, :list, required: true

    @doc "Above the message box: what the agent gets with the next message."
    def waiting(assigns) do
      assigns =
        assign(assigns, :due, Point.untold(assigns.points, assigns.history, assigns.messages))

      ~H"""
      <div :if={@due != []} class="decisions-due" id="decisions-due">
        <%= case @due do %>
          <% [point] -> %>
            The agent gets your conclusion with your next message:
            <strong>{point.conclusion}</strong>
          <% due -> %>
            The agent gets your {length(due)} conclusions with your next message.
        <% end %>
      </div>
      """
    end

    defp done(points), do: Enum.count(points, &(&1.status == :done))

    defp count_text(points) do
      skipped = Enum.count(points, &(&1.status == :skipped))
      text = "#{done(points)} of #{length(points)} done"
      if skipped > 0, do: text <> ", #{skipped} skipped", else: text
    end

    defp mark(:done), do: "✓"
    defp mark(:discussing), do: "●"
    defp mark(:skipped), do: "–"
    defp mark(:open), do: "○"

    defp state(%{status: :done, conclusion: line}), do: "→ #{line}"
    defp state(%{status: :discussing}), do: "Being discussed"
    defp state(%{status: :skipped}), do: "Skipped"
  end
end
