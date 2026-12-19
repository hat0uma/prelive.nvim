local parser = require("prelive.markdown.parser")
local template = require("prelive.markdown.template")

describe("markdown Mermaid preview", function()
  it("reports the specific invalid configuration field", function()
    local config = require("prelive.config")
    for _, case in ipairs({
      { false, "markdown.mermaid" },
      { { enabled = "false" }, "markdown.mermaid.enabled" },
      { { src = 42 }, "markdown.mermaid.src" },
      { { theme = "unknown" }, "markdown.mermaid.theme" },
    }) do
      local ok, err = pcall(config.setup, { markdown = { mermaid = case[1] } })
      assert.is_false(ok)
      assert.is_truthy(tostring(err):find(case[2], 1, true), tostring(err))
    end
  end)

  it("rejects network paths and non-HTTPS schemes before local path resolution", function()
    for _, src in ipairs({
      "//cdn.invalid/lib.js",
      [[\\server\share\lib.js]],
      [[/\server\lib.js]],
      "javascript:void(0)",
      "data:text/plain,abc",
      "file:/tmp/lib.js",
      "http://example.org/lib.js",
    }) do
      local result = template.resolve_mermaid_source({ src = src })
      assert.are_equal("bundled", result.kind, src)
      assert.are_equal(src, result.invalid_url)
      assert.is_nil(result.path)
    end
    for _, src in ipairs({ "vendor/lib.js", "/tmp/lib.js", "C:/vendor/lib.js", [[C:\vendor\lib.js]] }) do
      assert.are_equal("local", template.resolve_mermaid_source({ src = src }).kind, src)
    end
    assert.are_equal("https", template.resolve_mermaid_source({ src = "https://example.org/lib.js" }).kind)
  end)

  it("keeps diagram source literal inside alerts following HTML headings", function()
    local md = '<h2 align="center">Flow</h2>\n> [!TIP]\n> ~~~mermaid\n> graph LR\n> A[<b>one</b>] --> B\n> ~~~'
    local result = parser.parse(md)
    assert.are_equal("flow", result.headings[1].id)
    assert.is_truthy(result.html:find("markdown-alert-tip", 1, true))
    assert.is_truthy(result.html:find('class="prelive-mermaid" data-source-line="3"', 1, true))
    assert.is_truthy(result.html:find("A[&lt;b&gt;one&lt;/b&gt;] --&gt; B", 1, true))
  end)

  it("should render ```mermaid fenced blocks as escaped .prelive-mermaid containers", function()
    local md = table.concat({
      "```mermaid",
      "graph TD",
      "  A[Start] --> B[<script>alert(1)</script>]",
      "```",
    }, "\n")
    local html = parser.render(md)

    assert.is_truthy(html:find('<div class="prelive-mermaid" data-source-line="1"><pre class="mermaid">', 1, true))
    assert.is_truthy(html:find("graph TD", 1, true))
    assert.is_truthy(html:find("&lt;script&gt;alert(1)&lt;/script&gt;", 1, true))
    assert.is_nil(html:find("<script>alert(1)</script>", 1, true))
  end)

  it("should fall back to normal code block when mermaid option is false", function()
    local md = "```mermaid\ngraph LR\n  A --> B\n```"
    local html = parser.render(md, { mermaid = false })
    assert.is_truthy(html:find('<code class="language-mermaid">', 1, true))
    assert.is_nil(html:find("prelive-mermaid", 1, true))
  end)

  it("should build CSP allowlisting only Mermaid origin without unsafe script directives", function()
    local cdn_csp = template.build_csp_header({
      mermaid_enabled = true,
      mermaid_src = "https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js",
    })
    assert.is_truthy(cdn_csp:find("script-src 'self' https://cdn.jsdelivr.net;", 1, true))
    assert.is_nil(cdn_csp:find("script-src[^;]*unsafe%-inline"))
    assert.is_nil(cdn_csp:find("unsafe-eval", 1, true))

    -- Local offline mermaid.min.js keeps script-src strictly 'self'
    local local_csp = template.build_csp_header({
      mermaid_enabled = true,
      mermaid_src = "/path/to/mermaid.min.js",
    })
    assert.is_truthy(local_csp:find("script-src 'self';", 1, true))

    -- Malformed HTTPS URL with CSP directives must be rejected
    local injected_csp = template.build_csp_header({
      mermaid_enabled = true,
      mermaid_src = "https://cdn.example.com; script-src 'unsafe-inline'/mermaid.js",
    })
    assert.is_truthy(injected_csp:find("script-src 'self';", 1, true))
    assert.is_nil(injected_csp:find("cdn.example.com", 1, true))
  end)

  it("should include Mermaid script tag and strict client rendering logic", function()
    local page = template.render_page({
      title = "Mermaid",
      mermaid_theme = "forest",
      body_html = '<div class="prelive-mermaid"><pre class="mermaid">graph TD; A-->B</pre></div>',
      events_url = "/events/1",
      fragment_url = "/static/1/README.md?fragment=1",
      mermaid_src = "https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js",
    })
    assert.is_truthy(page:find('data-mermaid-theme="forest"', 1, true))
    assert.is_truthy(page:find('data-mermaid-integrity=""', 1, true))
    assert.is_nil(page:find('<script src="https://cdn.jsdelivr.net', 1, true))
    assert.is_truthy(
      page:find('data-mermaid-src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"', 1, true)
    )

    local js = template.get_js()
    assert.is_truthy(js:find('securityLevel: "strict"', 1, true))
    assert.is_truthy(js:find("renderMermaidBlocks", 1, true))

    local css = template.get_css()
    assert.is_truthy(css:find(".prelive-mermaid-svg", 1, true))
  end)

  it("should bundle offline mermaid.min.js and use strict script-src 'self' by default", function()
    local cfg = require("prelive.config").defaults.markdown.mermaid
    assert.is_true(cfg.enabled)
    assert.are_nil(cfg.src)

    local bundled = template.get_mermaid_js()
    assert.is_not_nil(bundled)
    assert.is_true(#bundled > 100000)

    local default_csp = template.build_csp_header({
      mermaid_enabled = cfg.enabled,
      mermaid_src = cfg.src,
    })
    assert.is_truthy(default_csp:find("script-src 'self';", 1, true))
  end)
end)
