local parser = require("prelive.markdown.parser")

describe("Markdown buffer cache", function()
  local service, buf
  after_each(function()
    service:close()
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("keeps cached renders on re-entry and invalidates on edits, reloads and saves", function()
    local notifications = 0
    service = require("prelive.markdown"):new({
      on_buffer_change = function()
        notifications = notifications + 1
      end,
    })
    buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. ".md")
    service:attach_autocmds()
    local key = "/static/1/\0" .. require("prelive.util").normalize_dir(vim.api.nvim_buf_get_name(buf))
    local function fire(event)
      vim.api.nvim_exec_autocmds(event, { buffer = buf, group = service._augroup })
    end
    service._cache[key] = {}
    fire("BufEnter")
    assert.is_not_nil(service._cache[key])
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "draft" })
    fire("BufEnter")
    assert.is_nil(service._cache[key])
    service._cache[key] = {}
    fire("BufEnter")
    assert.is_not_nil(service._cache[key])
    vim.bo[buf].modified = false
    fire("BufReadPost")
    fire("BufEnter")
    assert.is_nil(service._cache[key])
    assert.is_nil(service._buf_paths[buf])
    assert.are_equal(1, notifications)
    service._cache[key] = {}
    fire("BufWritePost")
    assert.is_nil(service._cache[key])
    assert.are_equal(2, notifications)
  end)
end)

describe("markdown parser", function()
  it("renders HTML headings at all six levels with shared Markdown anchors", function()
    for level = 1, 6 do
      local tag = "h" .. level
      local result = parser.parse("# Intro\n<" .. tag .. ' align="center">\n  <em>Intro</em>\n</' .. tag .. ">")
      assert.are_same({ level = level, line = 2, id = "intro-1", text = "Intro" }, result.headings[2])
      assert.is_truthy(result.html:find("<" .. tag .. ' id="intro-1" data-source-line="2" align="center">', 1, true))
    end
    assert.are_equal("<h2>Title</h2>\n", parser.render("<H2>Title</H2>", { heading_ids = false, source_line = false }))
    assert.is_nil(parser.render("<h7>Other</h7>"):find("<h7>", 1, true))
  end)

  it("renders GitHub alerts and preserves source lines inside them", function()
    for _, title in ipairs({ "Note", "Tip", "Important", "Warning", "Caution" }) do
      local html = parser.render("> [!" .. title:upper() .. "]\n> **本文**\n>\n> - item")
      assert.is_truthy(html:find("markdown-alert-" .. title:lower() .. '" data-source-line="1"', 1, true))
      assert.is_truthy(html:find('class="markdown-alert-title">' .. title .. "</p>", 1, true))
      assert.is_truthy(html:find('<p data-source-line="2"><strong>本文</strong>', 1, true))
      assert.is_truthy(html:find('<ul data-source-line="4">', 1, true))
    end
  end)

  it("keeps unknown, inline, nested and fenced alert markers literal", function()
    for _, md in ipairs({ "> [!OTHER]", "> [!NOTE] text", "> > [!TIP]", "```\n> [!NOTE]\n```" }) do
      assert.is_nil(parser.render(md):find("markdown-alert", 1, true))
    end
  end)

  it("mixes collapsible HTML blocks with Markdown and inline HTML", function()
    local html = parser.render("<details open>\n<summary>**Keys**</summary>\nPress <kbd>K</kbd><br/>now\n</details>")
    assert.is_truthy(html:find('<details data-source-line="1" open>', 1, true))
    assert.is_truthy(html:find('<summary data-source-line="2"><strong>Keys</strong></summary>', 1, true))
    assert.is_truthy(html:find('<p data-source-line="3">Press <kbd>K</kbd><br>now</p>\n</details>', 1, true))
    assert.are_equal(
      '<p align="center"><img src="a.png" width="80" alt="a &gt; b"></p>\n',
      parser.render([[<p align=center><img src="a.png" width=80 alt="a > b"></p>]], { source_line = false })
    )
  end)

  it("hides multiline comments without shifting the following heading", function()
    local result = parser.parse("<!--\n# hidden\n\n-->\n# visible")
    assert.is_nil(result.html:find("hidden", 1, true))
    assert.are_equal(5, result.headings[1].line)
  end)

  it("keeps badges inside the aligned paragraph across line breaks", function()
    local md = '<p align="center">\n<img src="badge.svg">\n</p>'
    assert.are_equal(md .. "\n", parser.render(md, { source_line = false }))
  end)

  it("filters HTML attributes and URLs, respecting explicit escape and passthrough modes", function()
    local md = [[<a href="javascript:bad" style="color:red">x</a><img src="data:text/html,bad" alt="y">]]
    assert.are_equal('<p><a>x</a><img alt="y"></p>\n', parser.render(md, { source_line = false }))
    assert.is_truthy(parser.render("<kbd>x</kbd>", { allow_html = false }):find("&lt;kbd&gt;", 1, true))
    assert.is_truthy(parser.render(md, { allow_html = true }):find(md, 1, true))
    assert.is_truthy(parser.render("`<kbd>`"):find("<code>&lt;kbd&gt;</code>", 1, true))
  end)

  it("renders angle autolinks independently of HTML settings", function()
    local url = "https://example.org/a?b=1&amp;c=2"
    for _, mode in ipairs({ false, "safe", true }) do
      local html = parser.render("<https://example.org/a?b=1&c=2>", { allow_html = mode })
      assert.is_truthy(html:find('<a href="' .. url .. '">' .. url .. "</a>", 1, true))
    end
  end)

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
      assert.is_nil(html:find('<img src="x"', 1, true), "raw img leaked for: " .. p)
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

  it("should scan blank lines inside lists in linear time", function()
    local md = "- item\n" .. string.rep("\n", 3000) .. "  continued\n"
    local t0 = vim.uv.hrtime()
    local html = parser.render(md)
    local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
    assert.is_truthy(html:find("continued", 1, true))
    assert.is_true(elapsed_ms < 250, "list blank-line scan took too long: " .. tostring(elapsed_ms) .. "ms")
  end)

  it("should produce well-distributed 64-bit hashes without low-bit loss", function()
    local tails = {}
    local unique_tails = 0
    for i = 1, 200 do
      local h = parser.hash("sample-input-" .. tostring(i))
      assert.are_equal(16, #h)
      local tail = h:sub(14, 16)
      if not tails[tail] then
        tails[tail] = true
        unique_tails = unique_tails + 1
      end
    end
    assert.is_true(unique_tails > 150, "expected well-distributed low bits, got " .. tostring(unique_tails))
  end)
end)
