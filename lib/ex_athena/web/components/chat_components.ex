if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.ChatComponents do
    @moduledoc "Pieces the main chat and a side chat both draw."
    use Phoenix.Component

    @doc """
    The question a paused run asks, with its answers. A pressed answer sends
    `answer_option`.
    """
    attr :question, :map, required: true

    def ask_card(assigns) do
      ~H"""
      <div class="ask-user">
        <div class="ask-user-head">
          <span class="ask-user-icon">?</span>
          <span class="ask-user-label">ExAthena is asking</span>
        </div>
        <div class="ask-user-question">{@question.question}</div>
        <%= if @question.options not in [nil, []] do %>
          <div class="ask-user-options">
            <button
              :for={opt <- @question.options}
              type="button"
              class="ask-user-option"
              phx-click="answer_option"
              phx-value-option={opt}
            >{opt}</button>
          </div>
        <% end %>
      </div>
      """
    end
  end
end
