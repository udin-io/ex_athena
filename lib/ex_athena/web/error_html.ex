if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.ErrorHTML do
    use Phoenix.Component

    def render(template, _assigns) do
      Phoenix.Controller.status_message_from_template(template)
    end
  end
end
