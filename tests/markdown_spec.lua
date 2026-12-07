local parser = require("prelive.markdown.parser")

describe("markdown parser", function()
  it("should render headings with unique slugs and data-source-line", function()
    local res = parser.parse("# Title\n\n## Title\n\n### 日本語 見出し")
    assert.is_truthy(res.html:find('<h1 id="title" data%-source%-line="1">Title</h1>'))
    assert.is_truthy(res.html:find('<h2 id="title%-1" data%-source%-line="3">Title</h2>'))
    assert.is_truthy(res.html:find('<h3 id="日本語%-見出し" data%-source%-line="5">日本語 見出し</h3>'))
    assert.are_equal(3, #res.headings)
  end)

  it("should render GFM tables with alignments and inline code", function()
    local md = table.concat({
      "| Left | Center | Right |",
      "|:-----|:------:|------:|",
      "| `a`  | **b**  | c\\|d |",
    }, "\n")
    local html = parser.render(md)
    assert.is_truthy(html:find("<table", 1, true))
    assert.is_truthy(html:find('align="left"', 1, true))
    assert.is_truthy(html:find('align="center"', 1, true))
    assert.is_truthy(html:find('align="right"', 1, true))
    assert.is_truthy(html:find("<code>a</code>", 1, true))
    assert.is_truthy(html:find("<strong>b</strong>", 1, true))
    assert.is_truthy(html:find("c|d", 1, true))
  end)

  it("should render task lists and nested lists", function()
    local md = table.concat({
      "- [ ] todo",
      "- [x] done",
      "  - [X] nested done",
    }, "\n")
    local html = parser.render(md)
    assert.is_truthy(html:find('type="checkbox"', 1, true))
    assert.is_truthy(html:find('checked=""', 1, true))
    assert.is_truthy(html:find("nested done", 1, true))
  end)

  it("should nest blockquotes accurately", function()
    local html = parser.render("> L1\n> > L2\n> > > L3")
    local _, opens = html:gsub("<blockquote", "")
    local _, closes = html:gsub("</blockquote>", "")
    assert.are_equal(3, opens)
    assert.are_equal(3, closes)
  end)

  it("should escape HTML inside fenced code blocks and preserve language class", function()
    local md = "```lua\nlocal s = '<script>**bold**</script>'\n```"
    local html = parser.render(md)
    assert.is_truthy(html:find('<code class="language-lua">', 1, true))
    assert.is_truthy(html:find("&lt;script&gt;", 1, true))
    assert.is_nil(html:find("<strong>bold</strong>", 1, true))
  end)

  it("should escape raw HTML and neutralize dangerous URI schemes by default (XSS protection)", function()
    local payloads = {
      "<script>alert(1)</script>",
      '<img src="x" onerror="alert(1)">',
      "[click](javascript:alert(1))",
      "[click](JaVa&#x09;ScRiPt:alert(1))",
      "[click](vbscript:msgbox(1))",
      "[click](data:text/html,<script>alert(1)</script>)",
      "![img](javascript:alert(1))",
    }
    for _, p in ipairs(payloads) do
      local html = parser.render(p):lower()
      assert.is_nil(html:find("<script", 1, true), "raw script leaked for: " .. p)
      assert.is_nil(html:find("<img src=\"x\"", 1, true), "raw img leaked for: " .. p)
      assert.is_nil(html:find("javascript:", 1, true), "javascript: leaked for: " .. p)
      assert.is_nil(html:find("vbscript:", 1, true), "vbscript: leaked for: " .. p)
      assert.is_nil(html:find("data:text/html", 1, true), "data:text/html leaked for: " .. p)
    end
  end)

  it("should not freeze on pathological unmatched delimiters (linear-time memoization)", function()
    local pathological = string.rep("* ` [ ~~ ", 4000)
    local t0 = vim.uv.hrtime()
    local html = parser.render(pathological)
    local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
    assert.is_truthy(#html > 0)
    assert.is_true(elapsed_ms < 500, "took too long: " .. tostring(elapsed_ms) .. "ms")
  end)
end)
