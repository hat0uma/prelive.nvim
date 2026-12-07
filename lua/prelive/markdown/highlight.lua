local parser = require("prelive.markdown.parser")
local util = require("prelive.util")

--- Offline Tree-sitter syntax highlighter for Markdown fenced code blocks.
--- Gracefully returns `nil` whenever a Tree-sitter parser or highlight query is unavailable.
--- @class prelive.markdown.Highlight
local M = {}

local MAX_HIGHLIGHT_BYTES = 64 * 1024
local MAX_CACHE_ENTRIES = 256

--- Common fenced-code language aliases to Tree-sitter parser names.
local LANG_ALIASES = {
  js = "javascript",
  jsx = "javascript",
  mjs = "javascript",
  cjs = "javascript",
  ts = "typescript",
  mts = "typescript",
  cts = "typescript",
  py = "python",
  rb = "ruby",
  rs = "rust",
  sh = "bash",
  shell = "bash",
  zsh = "bash",
  yml = "yaml",
  md = "markdown",
  ["c++"] = "cpp",
  cc = "cpp",
  cxx = "cpp",
  hpp = "cpp",
  cs = "c_sharp",
  csharp = "c_sharp",
  kt = "kotlin",
  ex = "elixir",
  exs = "elixir",
  hs = "haskell",
  viml = "vim",
  vimscript = "vim",
  tex = "latex",
  dockerfile = "dockerfile",
  makefile = "make",
  ps1 = "powershell",
}

--- Map Tree-sitter capture prefix to compact GitHub-style CSS class.
local CAPTURE_CLASS_MAP = {
  ["comment"] = "hl-comment",
  ["keyword"] = "hl-keyword",
  ["conditional"] = "hl-keyword",
  ["repeat"] = "hl-keyword",
  ["include"] = "hl-keyword",
  ["exception"] = "hl-keyword",
  ["storageclass"] = "hl-keyword",
  ["string"] = "hl-string",
  ["character"] = "hl-string",
  ["number"] = "hl-number",
  ["float"] = "hl-number",
  ["boolean"] = "hl-constant",
  ["constant"] = "hl-constant",
  ["function"] = "hl-function",
  ["method"] = "hl-function",
  ["constructor"] = "hl-type",
  ["type"] = "hl-type",
  ["module"] = "hl-type",
  ["namespace"] = "hl-type",
  ["property"] = "hl-property",
  ["field"] = "hl-property",
  ["variable.member"] = "hl-property",
  ["variable.builtin"] = "hl-constant",
  ["operator"] = "hl-operator",
  ["tag"] = "hl-tag",
  ["attribute"] = "hl-attr",
  ["tag.attribute"] = "hl-attr",
  ["diff.plus"] = "hl-added",
  ["diff.minus"] = "hl-deleted",
  ["macro"] = "hl-macro",
  ["preproc"] = "hl-macro",
}

local cache = {}
local cache_count = 0

--- Resolve a fenced code block language identifier to a Tree-sitter language name.
--- @param lang? string
--- @return string?
function M.resolve_lang(lang)
  if type(lang) ~= "string" or lang == "" then
    return nil
  end
  local lower = lang:lower()
  if vim.treesitter and vim.treesitter.language and vim.treesitter.language.get_lang then
    local ok, resolved = pcall(vim.treesitter.language.get_lang, lower)
    -- Neovim can return the unchanged filetype for an unknown alias.
    if ok and type(resolved) == "string" and resolved ~= "" and resolved ~= lower then
      return resolved
    end
  end
  return LANG_ALIASES[lower] or lower
end

--- Map a Tree-sitter capture name (e.g. `keyword.function`) to a semantic CSS class.
--- @param capture_name string
--- @return string?
function M.capture_to_class(capture_name)
  if type(capture_name) ~= "string" or capture_name == "" then
    return nil
  end
  -- Exact match first (e.g. `variable.builtin`, `tag.attribute`, `diff.plus`)
  local exact = CAPTURE_CLASS_MAP[capture_name]
  if exact then
    return exact
  end
  -- Fallback to top-level capture segment (e.g. `keyword.return` -> `keyword`)
  local head = capture_name:match("^([^%.]+)")
  return head and CAPTURE_CLASS_MAP[head] or nil
end

--- Render non-overlapping HTML spans from raw code and sorted `(s_byte, e_byte, class)` tokens.
--- Every slice of `code` is strictly HTML-escaped to prevent XSS.
--- @param code string
--- @param spans { [1]: integer, [2]: integer, [3]: string }[] 0-indexed [start, end) byte ranges
--- @return string
function M.apply_spans(code, spans)
  local len = #code
  if len == 0 then
    return ""
  end
  if #spans == 0 then
    return util.escape_html(code)
  end

  -- Sort by start byte ascending; for ties, prefer shorter (more specific) span first
  table.sort(spans, function(a, b)
    if a[1] ~= b[1] then
      return a[1] < b[1]
    end
    return a[2] < b[2]
  end)

  local out = {}
  local n = 0
  local cursor = 0 -- 0-indexed byte offset

  for i = 1, #spans do
    local sp = spans[i]
    local s_byte = sp[1]
    local e_byte = sp[2]
    local cls = sp[3]

    if e_byte > cursor and s_byte < len then
      if s_byte < cursor then
        s_byte = cursor
      end
      if e_byte > len then
        e_byte = len
      end
      if s_byte > cursor then
        n = n + 1
        out[n] = util.escape_html(code:sub(cursor + 1, s_byte))
      end
      if e_byte > s_byte then
        n = n + 1
        out[n] = '<span class="' .. cls .. '">' .. util.escape_html(code:sub(s_byte + 1, e_byte)) .. "</span>"
        cursor = e_byte
      end
    end
  end

  if cursor < len then
    n = n + 1
    out[n] = util.escape_html(code:sub(cursor + 1))
  end

  return table.concat(out)
end

local function cache_put(key, val)
  if cache_count >= MAX_CACHE_ENTRIES then
    cache = {}
    cache_count = 0
  end
  cache[key] = val
  cache_count = cache_count + 1
end

--- Highlight `code` using Neovim's built-in Tree-sitter (must run on main loop, not fast event).
--- Returns highlighted HTML string, or `nil` if parser/query is unavailable.
--- @param code string
--- @param lang string
--- @return string?
function M.highlight(code, lang)
  if type(code) ~= "string" or code == "" or #code > MAX_HIGHLIGHT_BYTES then
    return nil
  end
  if not vim.treesitter or not vim.treesitter.get_string_parser or not vim.treesitter.query then
    return nil
  end

  local ts_lang = M.resolve_lang(lang)
  if not ts_lang then
    return nil
  end

  local cache_key = ts_lang .. "\0" .. parser.hash(code)
  local cached = cache[cache_key]
  if cached ~= nil then
    return cached ~= false and cached or nil
  end

  local ok_parser, ts_parser = pcall(vim.treesitter.get_string_parser, code, ts_lang)
  if not ok_parser or not ts_parser then
    cache_put(cache_key, false)
    return nil
  end

  local query_get = vim.treesitter.query.get or vim.treesitter.get_query
  if not query_get then
    cache_put(cache_key, false)
    return nil
  end
  local ok_query, query = pcall(query_get, ts_lang, "highlights")
  if not ok_query or not query then
    cache_put(cache_key, false)
    return nil
  end

  local ok_parse, trees = pcall(function()
    return ts_parser:parse()
  end)
  if not ok_parse or not trees or not trees[1] then
    cache_put(cache_key, false)
    return nil
  end

  local root = trees[1]:root()
  local spans = {}
  local ok_iter = pcall(function()
    for id, node in query:iter_captures(root, code, 0, -1) do
      local cap_name = query.captures[id]
      local cls = M.capture_to_class(cap_name)
      if cls then
        local _, _, s_byte, _, _, e_byte = node:range(true)
        if s_byte and e_byte and e_byte > s_byte then
          spans[#spans + 1] = { s_byte, e_byte, cls }
        end
      end
    end
  end)

  if not ok_iter or #spans == 0 then
    cache_put(cache_key, false)
    return nil
  end

  local result = M.apply_spans(code, spans)
  cache_put(cache_key, result)
  return result
end

--- Fast-event-safe async wrapper for `M.highlight`.
--- If called from a libuv callback (HTTP coroutine), hops to Neovim's main loop via `vim.schedule`.
--- @async
--- @param code string
--- @param lang string
--- @return string?
function M.highlight_async(code, lang)
  if not vim.in_fast_event or not vim.in_fast_event() then
    return M.highlight(code, lang)
  end

  local thread = coroutine.running()
  if not thread then
    return nil
  end

  vim.schedule(function()
    local ok, res = pcall(M.highlight, code, lang)
    coroutine.resume(thread, ok and res or nil)
  end)
  return coroutine.yield() --- @type string?
end

--- Clear internal highlight cache (useful for tests).
function M.clear_cache()
  cache = {}
  cache_count = 0
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
