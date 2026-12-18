defmodule ExAthena.Web.MarkdownTest do
  use ExUnit.Case, async: true

  alias ExAthena.Web.Markdown

  defp render(markdown) do
    markdown
    |> Markdown.render()
    |> Phoenix.HTML.safe_to_string()
  end

  describe "safe rendering" do
    test "displays raw HTML as text instead of creating executable elements" do
      payloads = [
        ~s|<img src=x onerror="alert(1)">|,
        ~s|<svg onload="alert(1)"><script>alert(2)</script></svg>|,
        ~s|<iframe srcdoc="<script>alert(1)</script>"></iframe>|,
        ~s|</span><details open ontoggle="alert(1)">x</details>|
      ]

      for payload <- payloads do
        html = render(payload)

        refute html =~ ~r/<(?:img|svg|script|iframe|details)\b/i
        assert html =~ "&lt;"
      end
    end

    test "escapes raw HTML in every supported Markdown context" do
      payload = ~s|<img src=x onerror="alert(1)">|

      for markdown <- [
            "# #{payload}",
            "- #{payload}",
            "1. #{payload}",
            "**#{payload}**",
            "*#{payload}*",
            "[#{payload}](https://example.com)"
          ] do
        html = render(markdown)

        refute html =~ "<img"
        assert html =~ "&lt;img"
      end
    end

    test "escapes HTML inside inline and fenced code" do
      inline = render("`<img src=x onerror=alert(1)>`")

      fenced =
        render("""
        ```html
        <script>alert("xss")</script>
        ```
        """)

      assert inline =~ "<code class=\"md-code\">&lt;img"
      refute inline =~ "<img"
      assert fenced =~ "<div class=\"md-fence\">"
      assert fenced =~ ~s|&lt;script&gt;alert("xss")&lt;/script&gt;|
      refute fenced =~ "<script"
    end

    test "rejects executable and non-web link schemes" do
      dangerous_urls = [
        "javascript:alert%281%29",
        "JAVASCRIPT:alert%281%29",
        "data:text/html;base64,PHNjcmlwdD4=",
        "vbscript:msgbox%281%29",
        "file:///etc/passwd",
        "blob:https://example.com/id",
        "//example.com/path",
        "\\\\example.com/path",
        "javascript&#58;alert%281%29",
        "java&#x73;cript&#58;alert",
        "javascript&colon;alert",
        "java&Tab;script&colon;alert",
        "&#106;&#97;&#118;&#97;&#115;&#99;&#114;&#105;&#112;&#116;&#58;alert"
      ]

      for url <- dangerous_urls do
        html = render("[open](#{url})")

        refute html =~ "<a", "expected #{inspect(url)} to render without a link"
        assert html =~ "open"
      end
    end

    test "rejects control characters that can obscure a URL scheme" do
      for url <- [
            "java\tscript:alert",
            "java\rscript:alert",
            "java\nscript:alert",
            "java\0script:alert",
            "java\x7Fscript:alert"
          ] do
        html = render("[open](#{url})")

        refute html =~ "<a"
        assert html =~ "open"
      end
    end

    test "rejects entity-looking destinations before HTML parsing" do
      html = render("[open](https://example.com/&quot;onmouseover=&quot;alert)")

      refute html =~ "<a"
      assert html =~ "open"
    end

    test "allows web, mail, and same-origin relative links with fixed security attributes" do
      html =
        render(
          "[HTTPS](https://example.com/docs?q=one&lang=en) " <>
            "[HTTP](http://example.com) [mail](mailto:security@example.com) " <>
            "[root](/guides/start) [file](../README.md) [fragment](#security) [query](?page=2)"
        )

      assert html =~
               ~s|<a class="md-link" href="https://example.com/docs?q=one&amp;lang=en" target="_blank" rel="noopener noreferrer">HTTPS</a>|

      assert html =~
               ~s|<a class="md-link" href="http://example.com" target="_blank" rel="noopener noreferrer">HTTP</a>|

      assert html =~
               ~s|<a class="md-link" href="mailto:security@example.com" target="_blank" rel="noopener noreferrer">mail</a>|

      for {label, href} <- [
            {"root", "/guides/start"},
            {"file", "../README.md"},
            {"fragment", "#security"},
            {"query", "?page=2"}
          ] do
        assert html =~
                 ~s|<a class="md-link" href="#{href}" target="_blank" rel="noopener noreferrer">#{label}</a>|
      end

      {:ok, document} = Floki.parse_fragment(html)

      refute Enum.any?(Floki.find(document, "a"), fn {"a", attributes, _children} ->
               Enum.any?(attributes, fn {name, _value} -> String.starts_with?(name, "on") end)
             end)
    end

    test "rejects quote-breaking destinations and escapes malicious labels" do
      for quote <- [?", ?'] do
        html =
          render(
            "[<img src=x onerror=alert(1)>](https://example.com/#{<<quote>>}onmouseover=alert)"
          )

        refute html =~ "<a"
        refute html =~ "<img"
        assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
      end
    end

    test "does not decode HTML entities into active markup" do
      html = render("&lt;img src=x onerror=alert(1)&gt;")

      # CommonMark reads `&lt;` as the character `<`, which is then escaped
      # again: the reader sees `<img ...>` as text and no element is made.
      assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
      refute html =~ "<img"
    end
  end

  describe "GitHub-flavoured Markdown" do
    test "renders a table with its header and cells" do
      {:ok, document} =
        """
        | Step | Result |
        |------|--------|
        | build | **passed** |
        | test | failed |
        """
        |> render()
        |> Floki.parse_fragment()

      assert document |> Floki.find("table thead th") |> Enum.map(&Floki.text/1) == [
               "Step",
               "Result"
             ]

      assert document |> Floki.find("table tbody tr") |> length() == 2
      assert document |> Floki.find("table tbody td strong") |> Floki.text() == "passed"
      refute Floki.text(document) =~ "|"
    end

    test "nests a list inside a list item" do
      {:ok, document} =
        "- outer\n  - inner one\n  - inner two\n- second"
        |> render()
        |> Floki.parse_fragment()

      assert document |> Floki.find("ul > li > ul > li") |> Enum.map(&Floki.text/1) == [
               "inner one",
               "inner two"
             ]

      assert document |> Floki.find("ul > li") |> length() == 4
    end

    test "shows a task list's done and open items without the brackets" do
      html = render("- [x] write the test\n- [ ] ship it")
      {:ok, document} = Floki.parse_fragment(html)

      assert document |> Floki.find(".md-task--done") |> length() == 1
      assert document |> Floki.find(".md-task--open") |> length() == 1
      refute html =~ "[x]"
      refute html =~ "[ ]"
    end

    test "renders strikethrough, quotes and deeper headings" do
      html = render("#### Four\n\n> quoted\n\n~~gone~~")

      assert html =~ "<h4>Four</h4>"
      assert html =~ "<blockquote>"
      assert html =~ "<del>gone</del>"
    end

    test "joins lines of one paragraph and splits paragraphs at blank lines" do
      {:ok, document} =
        "first line\nsame paragraph\n\nsecond" |> render() |> Floki.parse_fragment()

      assert document |> Floki.find("p") |> Enum.map(&Floki.text/1) == [
               "first line\nsame paragraph",
               "second"
             ]

      assert Floki.find(document, "br") == []
    end

    test "closes a code fence a reply stopped in the middle of" do
      html = render("Here it is:\n\n```elixir\ndef run(<input>)")
      {:ok, document} = Floki.parse_fragment(html)

      assert document |> Floki.find(".md-fence code") |> Floki.text() == "def run(<input>)"
      assert document |> Floki.find(".md-fence-lang") |> Floki.text() == "elixir"
      assert html =~ "&lt;input&gt;"
    end

    test "drops a javascript link inside a table cell to its label" do
      html =
        render("""
        | Link |
        |------|
        | [open](javascript:alert(1)) |
        """)

      {:ok, document} = Floki.parse_fragment(html)

      assert document |> Floki.find("td") |> Floki.text() == "open"
      assert Floki.find(document, "a") == []
      refute html =~ "javascript"
    end

    test "shows a link inside an image's alt text as plain text inside the image's link" do
      for markdown <- [
            "![see [docs](https://example.com/docs)](https://example.com/i.png)",
            "[![see [docs](https://example.com/docs)](https://example.com/i.png)](https://example.com/home)"
          ] do
        {:ok, document} = markdown |> render() |> Floki.parse_fragment()
        anchors = Floki.find(document, "a")

        assert Enum.any?(anchors, fn anchor ->
                 Floki.text(anchor) == "see docs" and
                   Floki.attribute(anchor, "href") == ["https://example.com/i.png"]
               end)

        refute "https://example.com/docs" in Floki.attribute(anchors, "href")
      end
    end

    test "keeps a linked image's link, with the image's alt text as its label" do
      html = render("[![logo](https://example.com/logo.png)](https://example.com/home)")

      assert html =~
               ~s|<a class="md-link" href="https://example.com/home" target="_blank" rel="noopener noreferrer">logo</a>|

      refute html =~ "logo.png"
    end

    test "shows an image as a link, so the page fetches nothing on its own" do
      html = render("![chart](https://example.com/chart.png) ![x](javascript:alert(1))")

      refute html =~ "<img"

      assert html =~
               ~s|<a class="md-link" href="https://example.com/chart.png" target="_blank" rel="noopener noreferrer">chart</a>|

      refute html =~ "javascript"
    end
  end

  describe "supported Markdown" do
    test "renders headings, emphasis, lists, rules, and code" do
      html =
        render("""
        # Heading
        Text with **bold**, *italic*, ***both***, and `code`.
        - first
        - second
        ---
        """)

      assert html =~ "<h1>Heading</h1>"
      assert html =~ "<strong>bold</strong>"
      assert html =~ "<em>italic</em>"
      assert html =~ "<em><strong>both</strong></em>"
      assert html =~ ~s|<code class="md-code">code</code>|
      assert html =~ "<ul>\n<li>first</li>\n<li>second</li>\n</ul>"
      assert html =~ "<hr>"
    end

    test "renders nil and malformed Markdown without raising" do
      assert Phoenix.HTML.safe_to_string(Markdown.render(nil)) == ""
      assert render("**unclosed <tag>") =~ "**unclosed &lt;tag&gt;"
      assert render("```html\n<em>unfinished") =~ "&lt;em&gt;unfinished"

      mixed_fence = render("```html\nsafe\n```<img src=x onerror=alert(1)>")
      refute mixed_fence =~ "<img"
      assert mixed_fence =~ "&lt;img"
    end

    test "renders deeply nested quotes and lists without quadratic slowdown" do
      for markdown <- [
            String.duplicate(">", 50_000) <> " deep",
            Enum.map_join(0..2_000, "\n", &(String.duplicate("  ", &1) <> "- item")),
            String.duplicate("> - ", 10_000) <> "deep"
          ] do
        {elapsed_microseconds, html} = :timer.tc(fn -> render(markdown) end)

        assert html =~ "deep" or html =~ "item"

        assert elapsed_microseconds < 3_000_000,
               "nested input took #{elapsed_microseconds / 1_000_000}s to render"
      end
    end

    test "counts table cells across the whole reply, not table by table" do
      header = "|" <> Enum.map_join(1..100, "|", &"c#{&1}") <> "|"
      separator = "|" <> String.duplicate("-|", 100)
      table = Enum.join([header, separator | List.duplicate("|x|", 48)], "\n")
      markdown = table |> List.duplicate(100) |> Enum.join("\n\n")

      html = render(markdown)

      assert html =~ "<table"
      assert byte_size(html) < 10 * byte_size(markdown)
    end

    test "shows a table too large to draw as plain text instead of padding every cell" do
      header = "|" <> Enum.map_join(1..100, "|", &"c#{&1}") <> "|"
      separator = "|" <> String.duplicate("-|", 100)
      markdown = Enum.join([header, separator | List.duplicate("|x|", 10_000)], "\n")

      {elapsed_microseconds, html} = :timer.tc(fn -> render(markdown) end)

      refute html =~ "<table"
      assert html =~ "c100"
      assert byte_size(html) < 10 * byte_size(markdown)
      assert elapsed_microseconds < 3_000_000
    end

    test "handles long malformed link streams without quadratic slowdown" do
      malformed = String.duplicate("[x](", 50_000)

      {elapsed_microseconds, html} = :timer.tc(fn -> render(malformed) end)

      assert byte_size(html) > byte_size(malformed)

      assert elapsed_microseconds < 3_000_000,
             "malformed links took #{elapsed_microseconds / 1_000_000}s to render"
    end
  end
end
