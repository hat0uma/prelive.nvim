local highlight = require("prelive.markdown.highlight")
local parser = require("prelive.markdown.parser")
local template = require("prelive.markdown.template")

describe("markdown.highlight (Tree-sitter offline syntax highlighting)", function()
  before_each(function()
    highlight.clear_cache()
  end)

  it("should resolve common language aliases to Tree-sitter parser names", function()
    assert.are_equal("javascript", highlight.resolve_lang("js"))
    assert.are_equal("typescript", highlight.resolve_lang("TS"))
    assert.are_equal("python", highlight.resolve_lang("py"))
    assert.are_equal("rust", highlight.resolve_lang("rs"))
    assert.are_equal("bash", highlight.resolve_lang("sh"))
    assert.are_equal("yaml", highlight.resolve_lang("yml"))
    assert.are_equal("cpp", highlight.resolve_lang("c++"))
    assert.are_nil(highlight.resolve_lang(""))
    assert.are_nil(highlight.resolve_lang(nil))
  end)

  it("should map Tree-sitter capture names to semantic CSS classes", function()
    assert.are_equal("hl-keyword", highlight.capture_to_class("keyword"))
    assert.are_equal("hl-keyword", highlight.capture_to_class("keyword.function"))
    assert.are_equal("hl-comment", highlight.capture_to_class("comment.documentation"))
    assert.are_equal("hl-string", highlight.capture_to_class("string.escape"))
    assert.are_equal("hl-constant", highlight.capture_to_class("variable.builtin"))
    assert.are_equal("hl-property", highlight.capture_to_class("variable.member"))
    assert.are_equal("hl-added", highlight.capture_to_class("diff.plus"))
    assert.are_equal("hl-deleted", highlight.capture_to_class("diff.minus"))
    assert.are_nil(highlight.capture_to_class("punctuation.delimiter"))
  end)

  it("should apply overlapping spans cleanly and strictly escape HTML (XSS-safe)", function()
    local code = 'local s = "<script>alert(1)</script>"'
    -- Overlapping spans: [0,5) keyword "local", [10,37) string, [11,19) inner overlap
    local html = highlight.apply_spans(code, {
      { 0, 5, "hl-keyword" },
      { 10, 37, "hl-string" },
      { 11, 19, "hl-tag" },
    })
    assert.is_truthy(html:find('<span class="hl-keyword">local</span>', 1, true))
    assert.is_truthy(html:find("&lt;script&gt;", 1, true))
    assert.is_nil(html:find("<script>", 1, true))
  end)

  it("should gracefully return nil for unknown parsers or oversized code blocks", function()
    assert.are_nil(highlight.highlight("hello", "nonexistent_lang_xyz_123"))
    assert.are_nil(highlight.highlight(string.rep("a", 70000), "lua"))
  end)

  it("should integrate with parser.render and fall back safely when highlighter returns nil", function()
    local md = "```lua\nlocal x = 1\n```\n\n```unknownlang\n<raw>\n```"
    local html = parser.render(md, {
      highlight_code = function(code, lang)
        if lang == "lua" then
          return highlight.apply_spans(code, { { 0, 5, "hl-keyword" }, { 10, 11, "hl-number" } })
        end
        return nil
      end,
    })

    assert.is_truthy(html:find('<code class="language-lua"><span class="hl-keyword">local</span>', 1, true))
    assert.is_truthy(html:find('<span class="hl-number">1</span>', 1, true))
    assert.is_truthy(html:find('<code class="language-unknownlang">&lt;raw&gt;\n</code>', 1, true))
  end)

  it("should include offline light/dark highlight token CSS in template", function()
    local css = template.get_css()
    assert.is_truthy(css:find(".markdown-body .hl-keyword", 1, true))
    assert.is_truthy(css:find("--hl-comment:", 1, true))
    assert.is_truthy(css:find("--hl-function:", 1, true))
  end)

  it("should render CSP-safe browser theme toggle button and persistence script", function()
    local page = template.render_page({
      title = "Demo",
      body_html = "<p>hi</p>",
      events_url = "/events/1",
      fragment_url = "/static/1/README.md?fragment=1",
    })
    assert.is_truthy(page:find('id="prelive-theme-toggle"', 1, true))
    assert.is_nil(page:find("onclick=", 1, true))

    local css = template.get_css()
    assert.is_truthy(css:find(".prelive-controls", 1, true))
    assert.is_truthy(css:find(".prelive-theme-btn", 1, true))

    local js = template.get_js()
    assert.is_truthy(js:find("prelive-md-theme", 1, true))
    assert.is_truthy(js:find('addEventListener("click"', 1, true))
  end)

  it("should load extracted assets and include CSP-safe code copy button", function()
    local css = template.get_css()
    assert.is_truthy(css:find(".prelive-copy-btn", 1, true))

    local js = template.get_js()
    assert.is_truthy(js:find("enhanceCodeBlocks", 1, true))
    assert.is_truthy(js:find("navigator.clipboard", 1, true))
    assert.is_truthy(js:find("prelive-copy-btn", 1, true))
  end)
end)
