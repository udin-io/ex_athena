if ExAthena.Web.Packages.installed?() do
  defmodule ExAthena.Web.Markdown do
    @moduledoc """
    Renders a chat reply's Markdown to HTML: CommonMark plus GitHub's tables,
    task lists, strikethrough and bare-URL links, parsed by MDEx (comrak).

    The model's text is untrusted, so four layers keep it inert:

      * Raw HTML in the text is escaped and shows as text (`render: [escape: true]`).
      * Every link and image destination passes `safe_href/1`: only HTTP(S),
        `mailto:` and same-origin relative paths become links. Images become
        links too, so a reply cannot make the page fetch a URL on its own.
      * Text, inline code, links and code blocks are written by this module as
        escaped `MDEx.Raw` nodes, with the classes the chat's stylesheet uses.
        Text and inline code also go through `ExAthena.Web.PathLinks`.
      * ammonia sanitizes the final HTML with an allow-list of tags, classes,
        attributes and URL schemes (`@sanitize`), behind the three above.

    A reply cut off inside a code fence still renders: CommonMark closes an
    open fence at the end of the text. MDEx's `auto_close` is left off on
    purpose, since it would also turn a stray `**` into bold.
    """

    alias ExAthena.Web.PathLinks
    alias Phoenix.HTML.Safe

    @control_characters ~r/[\x00-\x1F\x7F]/
    @attribute_breakers ~r/["']/
    @character_reference ~r/&(?:#\d+|#x[0-9a-f]+|[a-z][a-z0-9]+);/i
    @web_schemes ~w(http https)

    # The sanitizer's HTML parser slows down with the square of the nesting
    # depth: 50,000 `>` took about 9 s. From this depth down a subtree shows as
    # plain text; a reply rarely nests past four or five levels.
    @max_depth 24

    # comrak pads every row to the header's width, so a 100-column header over
    # 10,000 one-cell rows (30 KB) became 5 MB of HTML. The budget counts cells
    # across the whole reply, since 100 tables just under a per-table cap did the
    # same; a table past it shows as plain text, one row per line.
    @max_table_cells 5_000

    @parse_options [
      extension: [table: true, strikethrough: true, tasklist: true, autolink: true],
      render: [escape: true]
    ]

    @sanitize [
      rm_tags: ["img"],
      url_schemes: ["http", "https", "mailto"],
      add_tag_attributes: %{"a" => ["phx-value-path"]},
      tag_attribute_values: %{"a" => %{"target" => ["_blank"], "phx-click" => ["files_open"]}},
      allowed_classes: %{
        "a" => ["md-link", "path-link", "path-dl"],
        "code" => ["md-code"],
        "div" => ["md-fence"],
        "span" => ["md-fence-lang", "md-task", "md-task--done", "md-task--open"]
      }
    ]

    @doc """
    Converts Markdown text to HTML-safe iodata.

    `links: %{root: root, token: token}` turns file paths inside the open folder
    into links (see `ExAthena.Web.PathLinks`); without it no path is linked.
    """
    @spec render(String.t() | nil, keyword()) :: Phoenix.HTML.safe()
    def render(markdown, opts \\ [])

    def render(nil, _opts), do: {:safe, []}

    def render(markdown, opts) when is_binary(markdown) do
      links = opts[:links]
      document = MDEx.parse_document!(markdown, @parse_options)
      {nodes, _cells} = Enum.map_reduce(document.nodes, 0, &limit_size(&1, 1, &2))
      nodes = transform_all(nodes, links)

      {:safe, MDEx.to_html!(%{document | nodes: nodes}, sanitize: @sanitize)}
    end

    @doc "The words of a Markdown text as the page shows them, with no markup."
    @spec to_text(String.t()) :: String.t()
    def to_text(markdown) do
      markdown
      |> render()
      |> Phoenix.HTML.safe_to_string()
      |> Floki.parse_fragment!()
      |> Floki.text()
    end

    # Replaces what the sanitizer cannot draw in time with plain text, before
    # any other step reads the tree.
    # `cells` is the running count of table cells drawn so far in this reply.
    defp limit_size(%{nodes: [_ | _]} = node, depth, cells) when depth >= @max_depth,
      do: {raw(escape(plain_text(node))), cells}

    defp limit_size(%MDEx.Table{num_columns: columns, num_rows: rows} = table, _depth, cells) do
      if cells + columns * rows > @max_table_cells,
        do: {raw(render_fence("", table_text(table))), cells},
        else: {table, cells + columns * rows}
    end

    defp limit_size(%{nodes: nodes} = node, depth, cells) do
      {nodes, cells} = Enum.map_reduce(nodes, cells, &limit_size(&1, depth + 1, &2))
      {%{node | nodes: nodes}, cells}
    end

    defp limit_size(node, _depth, cells), do: {node, cells}

    # Each clause returns a list, so a node can turn into several siblings.
    defp transform(%MDEx.Text{literal: text}, links), do: [raw(PathLinks.linkify(text, links))]

    defp transform(%MDEx.Code{literal: code}, links) do
      [raw([~s(<code class="md-code">), PathLinks.linkify(code, links), "</code>"])]
    end

    defp transform(%MDEx.CodeBlock{info: info, literal: code}, _links) do
      [raw(render_fence(info, code))]
    end

    # A link's label never carries path links: an anchor inside an anchor is
    # invalid HTML, and the label is already a link.
    defp transform(%MDEx.Link{url: url, nodes: label}, _links), do: link(url, label)
    defp transform(%MDEx.Image{url: url, nodes: alt}, _links), do: link(url, alt)

    defp transform(%MDEx.TaskItem{checked: checked, nodes: nodes} = item, links) do
      marker =
        if checked,
          do: ~s(<span class="md-task md-task--done" title="Done">&#9745;</span> ),
          else: ~s(<span class="md-task md-task--open" title="Open">&#9744;</span> )

      [%{item | nodes: prepend_inline(transform_all(nodes, links), raw(marker))}]
    end

    defp transform(%{nodes: nodes} = node, links),
      do: [%{node | nodes: transform_all(nodes, links)}]

    defp transform(node, _links), do: [node]

    defp transform_all(nodes, links), do: Enum.flat_map(nodes, &transform(&1, links))

    # A task item holds a paragraph; the marker belongs inside it, before the
    # text, so it sits on the item's first line.
    defp prepend_inline([%MDEx.Paragraph{nodes: inline} = paragraph | rest], marker),
      do: [%{paragraph | nodes: [marker | inline]} | rest]

    defp prepend_inline(nodes, marker), do: [marker | nodes]

    # A link or image inside a label shows as its own label or alt text: a
    # second anchor inside the first would split the link in two.
    defp link(url, label) do
      label = label |> Enum.flat_map(&unwrap_anchors/1) |> transform_all(nil)

      case safe_href(url) do
        {:ok, href} ->
          open = [~s(<a class="md-link" href="), escape(href), ~s(" target="_blank">)]
          [raw(open) | label] ++ [raw("</a>")]

        :error ->
          label
      end
    end

    defp unwrap_anchors(%anchor{nodes: label}) when anchor in [MDEx.Image, MDEx.Link],
      do: Enum.flat_map(label, &unwrap_anchors/1)

    defp unwrap_anchors(%{nodes: nodes} = node),
      do: [%{node | nodes: Enum.flat_map(nodes, &unwrap_anchors/1)}]

    defp unwrap_anchors(node), do: [node]

    defp plain_text(%{literal: literal}) when is_binary(literal), do: literal
    defp plain_text(%MDEx.SoftBreak{}), do: "\n"
    defp plain_text(%MDEx.LineBreak{}), do: "\n"
    defp plain_text(%{nodes: nodes}), do: Enum.map_join(nodes, &plain_text/1)
    defp plain_text(_node), do: ""

    # Trailing empty cells are the padding comrak added; leaving them out keeps
    # the text as small as the reply was.
    defp table_text(%MDEx.Table{nodes: rows}) do
      Enum.map_join(rows, "\n", fn %{nodes: cells} ->
        cells
        |> Enum.map(&plain_text/1)
        |> Enum.reverse()
        |> Enum.drop_while(&(&1 == ""))
        |> Enum.reverse()
        |> Enum.join(" | ")
      end)
    end

    defp safe_href(href) do
      href = String.trim(href)

      with false <- href == "",
           false <- Regex.match?(@control_characters, href),
           false <- Regex.match?(@attribute_breakers, href),
           false <- Regex.match?(@character_reference, href),
           {:ok, uri} <- URI.new(href),
           true <- valid_destination?(uri, href) do
        {:ok, URI.to_string(uri)}
      else
        _ -> :error
      end
    end

    defp valid_destination?(%URI{scheme: scheme, host: host}, _href)
         when is_binary(scheme) and is_binary(host) do
      String.downcase(scheme) in @web_schemes and host != ""
    end

    defp valid_destination?(%URI{scheme: scheme, path: path, host: nil}, _href)
         when is_binary(scheme) and is_binary(path) do
      String.downcase(scheme) == "mailto" and path != ""
    end

    defp valid_destination?(%URI{scheme: nil, host: nil}, href) do
      not String.starts_with?(href, ["//", "\\"]) and not String.contains?(href, "\\")
    end

    defp valid_destination?(_uri, _href), do: false

    defp render_fence(info, code) do
      language = info |> String.split(~r/\s+/, parts: 2) |> hd()

      label =
        if language == "" do
          []
        else
          [~s(<span class="md-fence-lang">), escape(language), "</span>"]
        end

      [
        ~s(<div class="md-fence">),
        label,
        "<pre><code>",
        escape(String.trim(code)),
        "</code></pre></div>"
      ]
    end

    defp raw(iodata), do: %MDEx.Raw{literal: IO.iodata_to_binary(iodata)}

    defp escape(value), do: Safe.to_iodata(value)
  end
end
