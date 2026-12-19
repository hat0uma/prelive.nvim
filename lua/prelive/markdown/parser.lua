local util = require("prelive.util")

--- Pure-Lua GFM Markdown parser & HTML renderer for prelive.nvim.
--- Zero external dependencies, XSS-safe defaults, linear-time memoized inline scanning,
--- `data-source-line` attributes for scroll sync, and optional LRU caching.
--- @class prelive.markdown.ParserModule
local M = {}

local escape_html = util.escape_html
local s_byte = string.byte
local s_find = string.find
local s_gsub = string.gsub
local s_lower = string.lower
local s_match = string.match
local s_sub = string.sub
local t_concat = table.concat

local has_bit, bit = pcall(require, "bit")

--- @class prelive.markdown.Options
--- @field allow_html? boolean | "safe" Filter by default, escape with false or pass through with true.
--- @field source_line? boolean Emit `data-source-line` attributes on block elements (default: true).
--- @field heading_ids? boolean Emit unique slug `id` attributes on headings (default: true).
--- @field allow_data_images? boolean Allow `data:image/(png|jpeg|jpg|gif|webp|avif);base64,...` in `<img>` (default: false).
--- @field max_nesting_depth? integer Maximum recursion depth (default: 32).
--- @field highlight_code? fun(code: string, lang: string): string? Optional syntax highlighter returning safe HTML.
--- @field mermaid? boolean Render ```mermaid blocks as Mermaid containers (default: true).

M.DEFAULT_OPTIONS = {
  allow_html = "safe",
  source_line = true,
  heading_ids = true,
  allow_data_images = false,
  max_nesting_depth = 32,
  mermaid = true,
}

local SAFE_LINK_SCHEMES = {
  http = true,
  https = true,
  mailto = true,
  tel = true,
}

local SAFE_DATA_IMAGE_PREFIXES = {
  "data:image/png;base64,",
  "data:image/jpeg;base64,",
  "data:image/jpg;base64,",
  "data:image/gif;base64,",
  "data:image/webp;base64,",
  "data:image/avif;base64,",
}

local ESCAPABLE_PUNCT = {
  [33] = true,
  [34] = true,
  [35] = true,
  [36] = true,
  [37] = true,
  [38] = true,
  [39] = true,
  [40] = true,
  [41] = true,
  [42] = true,
  [43] = true,
  [44] = true,
  [45] = true,
  [46] = true,
  [47] = true,
  [58] = true,
  [59] = true,
  [60] = true,
  [61] = true,
  [62] = true,
  [63] = true,
  [64] = true,
  [91] = true,
  [92] = true,
  [93] = true,
  [94] = true,
  [95] = true,
  [96] = true,
  [123] = true,
  [124] = true,
  [125] = true,
  [126] = true,
}

local function normalize_options(opts)
  local d = M.DEFAULT_OPTIONS
  if not opts then
    return d
  end
  return {
    allow_html = opts.allow_html == nil and d.allow_html or opts.allow_html,
    source_line = opts.source_line ~= false,
    heading_ids = opts.heading_ids ~= false,
    allow_data_images = opts.allow_data_images == true,
    max_nesting_depth = opts.max_nesting_depth or d.max_nesting_depth,
    highlight_code = opts.highlight_code,
    mermaid = opts.mermaid ~= false,
  }
end

local function decode_entities_for_scheme_check(str)
  local decoded = s_gsub(str, "&#[xX](%x+);?", function(hex)
    local n = tonumber(hex, 16)
    if n and n >= 0 and n <= 127 then
      return string.char(n)
    end
    return ""
  end)
  decoded = s_gsub(decoded, "&#(%d+);?", function(dec)
    local n = tonumber(dec, 10)
    if n and n >= 0 and n <= 127 then
      return string.char(n)
    end
    return ""
  end)
  decoded = s_gsub(decoded, "&[cC][oO][lL][oO][nN];", ":")
  decoded = s_gsub(decoded, "&[tT][aA][bB];", "\t")
  decoded = s_gsub(decoded, "&[nN][eE][wW][lL][iI][nN][eE];", "\n")
  return decoded
end

--- Validate and sanitize a link or image URL (allowlist).
--- @param raw_url string
--- @param is_image boolean
--- @param opts prelive.markdown.Options
--- @return string?
function M.sanitize_url(raw_url, is_image, opts)
  opts = opts or M.DEFAULT_OPTIONS
  local url = s_match(raw_url, "^%s*(.-)%s*$") or ""
  if url == "" then
    return ""
  end

  if s_byte(url, 1) == 60 and s_byte(url, #url) == 62 then
    url = s_sub(url, 2, #url - 1)
  end

  url = s_gsub(url, "\\([%p])", "%1")

  local normalized = decode_entities_for_scheme_check(url)
  normalized = s_gsub(normalized, "[%c%s]+", "")
  local lower_norm = s_lower(normalized)

  -- Reject protocol-relative URLs (//evil.example)
  if s_sub(lower_norm, 1, 2) == "//" then
    return nil
  end

  local colon_pos = s_find(lower_norm, ":", 1, true)
  if colon_pos then
    local prefix = s_sub(lower_norm, 1, colon_pos - 1)
    if not s_find(prefix, "[/?#]") then
      if SAFE_LINK_SCHEMES[prefix] then
        return escape_html(url)
      end
      if is_image and opts.allow_data_images and prefix == "data" then
        for i = 1, #SAFE_DATA_IMAGE_PREFIXES do
          local p = SAFE_DATA_IMAGE_PREFIXES[i]
          if s_sub(lower_norm, 1, #p) == p then
            return escape_html(url)
          end
        end
      end
      return nil
    end
  end

  if s_find(url, "[%c]") then
    return nil
  end
  return escape_html(url)
end

local function sanitize_code_lang(lang)
  if type(lang) ~= "string" or lang == "" then
    return nil
  end
  local cleaned = s_match(lang, "^%s*([^%s]+)")
  if not cleaned then
    return nil
  end
  cleaned = s_lower(cleaned)
  if s_match(cleaned, "^[%w_%-+%.]+$") and #cleaned <= 32 then
    return cleaned
  end
  return nil
end

local function make_unique_slug(text, slug_counts)
  local s = s_gsub(text, "`+", "")
  s = s_gsub(s, "!%[([^%]]*)%]%([^%)]*%)", "%1")
  s = s_gsub(s, "%[([^%]]*)%]%([^%)]*%)", "%1")
  s = s_gsub(s, "[%*_~]", "")
  s = s_lower(s)

  local out = {}
  local n = 0
  local len = #s
  local i = 1
  local prev_dash = true

  while i <= len do
    local b = s_byte(s, i)
    if (b >= 97 and b <= 122) or (b >= 48 and b <= 57) then
      n = n + 1
      out[n] = s_sub(s, i, i)
      prev_dash = false
      i = i + 1
    elseif b >= 128 then
      local seq_len = 1
      if b >= 240 then
        seq_len = 4
      elseif b >= 224 then
        seq_len = 3
      elseif b >= 192 then
        seq_len = 2
      end
      n = n + 1
      out[n] = s_sub(s, i, i + seq_len - 1)
      prev_dash = false
      i = i + seq_len
    elseif b == 32 or b == 9 or b == 45 or b == 95 then
      if not prev_dash then
        n = n + 1
        out[n] = "-"
        prev_dash = true
      end
      i = i + 1
    else
      i = i + 1
    end
  end

  if n > 0 and out[n] == "-" then
    out[n] = nil
    n = n - 1
  end

  local base = n > 0 and t_concat(out) or "section"
  local count = slug_counts[base]
  if not count then
    slug_counts[base] = 1
    return base
  end

  local candidate = base .. "-" .. count
  while slug_counts[candidate] do
    count = count + 1
    candidate = base .. "-" .. count
  end
  slug_counts[base] = count + 1
  slug_counts[candidate] = 1
  return candidate
end

local function is_ascii_word(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
end

local function split_lines(text)
  local lines = {}
  local n = 0
  local len = #text
  if len == 0 then
    return lines
  end

  local pos = 1
  while pos <= len do
    local nl = s_find(text, "\n", pos, true)
    if nl then
      local line_end = nl - 1
      if line_end >= pos and s_byte(text, line_end) == 13 then
        line_end = line_end - 1
      end
      n = n + 1
      lines[n] = s_sub(text, pos, line_end)
      pos = nl + 1
    else
      local line_end = len
      if s_byte(text, line_end) == 13 then
        line_end = line_end - 1
      end
      n = n + 1
      lines[n] = s_sub(text, pos, line_end)
      break
    end
  end

  return lines
end

local function line_attr(line_num, opts)
  if not opts.source_line then
    return ""
  end
  return ' data-source-line="' .. line_num .. '"'
end

--------------------------------------------------------------------------------
-- Inline Parser (Linear-Time Scanner with Unmatched-Delimiter Memoization)
--------------------------------------------------------------------------------

local function find_closing_backticks(str, start_pos, tick_len, memo)
  if memo.no_tick[tick_len] then
    return nil
  end
  local len = #str
  local i = start_pos
  while i <= len do
    local p = s_find(str, "`", i, true)
    if not p then
      memo.no_tick[tick_len] = true
      return nil
    end
    local run_end = p
    while run_end < len and s_byte(str, run_end + 1) == 96 do
      run_end = run_end + 1
    end
    if run_end - p + 1 == tick_len then
      return p
    end
    i = run_end + 1
  end
  memo.no_tick[tick_len] = true
  return nil
end

local function parse_link_destination(str, paren_pos)
  local len = #str
  local i = paren_pos + 1

  while i <= len and (s_byte(str, i) == 32 or s_byte(str, i) == 9) do
    i = i + 1
  end
  if i > len then
    return nil, nil, nil
  end

  local url_start = i
  local url_end = i - 1

  if s_byte(str, i) == 60 then
    i = i + 1
    url_start = i
    while i <= len do
      local b = s_byte(str, i)
      if b == 92 and i < len then
        i = i + 2
      elseif b == 62 then
        url_end = i - 1
        i = i + 1
        break
      elseif b == 10 or b == 60 then
        return nil, nil, nil
      else
        i = i + 1
      end
    end
  else
    local depth = 0
    while i <= len do
      local b = s_byte(str, i)
      if b == 92 and i < len then
        i = i + 2
      elseif b == 40 then
        depth = depth + 1
        i = i + 1
      elseif b == 41 then
        if depth == 0 then
          url_end = i - 1
          break
        end
        depth = depth - 1
        i = i + 1
      elseif b == 32 or b == 9 or b == 10 then
        url_end = i - 1
        break
      else
        i = i + 1
      end
    end
  end

  local url = s_sub(str, url_start, url_end)

  while i <= len and (s_byte(str, i) == 32 or s_byte(str, i) == 9) do
    i = i + 1
  end

  local title = nil
  if i <= len and (s_byte(str, i) == 34 or s_byte(str, i) == 39) then
    local quote = s_byte(str, i)
    i = i + 1
    local t_start = i
    local found_close = false
    while i <= len do
      local b = s_byte(str, i)
      if b == 92 and i < len then
        i = i + 2
      elseif b == quote then
        title = s_sub(str, t_start, i - 1)
        i = i + 1
        found_close = true
        break
      else
        i = i + 1
      end
    end
    if not found_close then
      return nil, nil, nil
    end
    while i <= len and (s_byte(str, i) == 32 or s_byte(str, i) == 9) do
      i = i + 1
    end
  end

  if i <= len and s_byte(str, i) == 41 then
    return url, title, i
  end
  return nil, nil, nil
end

local function find_closing_bracket(str, start_pos, memo)
  if memo.no_bracket then
    return nil
  end
  local len = #str
  local i = start_pos
  local depth = 1
  while i <= len do
    local b = s_byte(str, i)
    if b == 92 and i < len then
      i = i + 2
    elseif b == 96 then
      local run_end = i
      while run_end < len and s_byte(str, run_end + 1) == 96 do
        run_end = run_end + 1
      end
      local close_tick = find_closing_backticks(str, run_end + 1, run_end - i + 1, memo)
      if close_tick then
        i = close_tick + (run_end - i + 1)
      else
        i = run_end + 1
      end
    elseif b == 91 then
      depth = depth + 1
      i = i + 1
    elseif b == 93 then
      depth = depth - 1
      if depth == 0 then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  memo.no_bracket = true
  return nil
end

local function find_closing_delim(str, start_pos, delim, check_word_boundary, memo)
  if memo.no_delim[delim] then
    return nil
  end
  local len = #str
  local dlen = #delim
  local dbyte = s_byte(delim, 1)
  local i = start_pos

  while i <= len do
    local b = s_byte(str, i)
    if b == 92 and i < len then
      i = i + 2
    elseif b == 96 then
      local run_end = i
      while run_end < len and s_byte(str, run_end + 1) == 96 do
        run_end = run_end + 1
      end
      local close_tick = find_closing_backticks(str, run_end + 1, run_end - i + 1, memo)
      if close_tick then
        i = close_tick + (run_end - i + 1)
      else
        i = run_end + 1
      end
    elseif b == dbyte then
      if dlen == 1 or s_sub(str, i, i + dlen - 1) == delim then
        local prev_b = i > 1 and s_byte(str, i - 1) or nil
        local next_b = i + dlen <= len and s_byte(str, i + dlen) or nil
        local valid = prev_b ~= 32 and prev_b ~= 9 and prev_b ~= 10
        if valid and dlen == 1 and next_b == dbyte then
          i = i + 2
          valid = false
        end
        if valid and check_word_boundary and is_ascii_word(next_b) then
          valid = false
        end
        if valid then
          return i
        end
      end
      i = i + 1
    else
      i = i + 1
    end
  end

  memo.no_delim[delim] = true
  return nil
end

local BLOCK_TAGS = {}
local HTML_TAGS = {}
for name in ("details summary div p hr table thead tbody tfoot tr th td caption h1 h2 h3 h4 h5 h6"):gmatch("%w+") do
  BLOCK_TAGS[name] = true
  HTML_TAGS[name] = true
end
for name in ("a img br kbd sub sup mark b strong i em u s del ins code span small samp var"):gmatch("%w+") do
  HTML_TAGS[name] = true
end

local function html_attribute(tag, key, value, opts)
  if key == "open" and tag == "details" then
    return " open"
  end
  if not value then
    return ""
  end
  local safe
  if (tag == "a" and key == "href") or (tag == "img" and key == "src") then
    safe = M.sanitize_url((s_gsub(value, "&amp;", "&")), tag == "img", opts)
  elseif key == "title" or (tag == "img" and key == "alt") then
    safe = escape_html(value)
  elseif key == "align" and (value == "left" or value == "center" or value == "right") then
    safe = value
  elseif
    (tag == "img" and (key == "width" or key == "height"))
    or ((tag == "td" or tag == "th") and (key == "colspan" or key == "rowspan"))
  then
    safe = s_match(value, "^%d+%%?$")
  end
  return safe and (" " .. key .. '="' .. safe .. '"') or ""
end

-- Rebuild allowed tags from tokens so quoted '>' and attribute values stay inside their attributes.
local function read_html(text, start, opts, source)
  if s_sub(text, start, start + 3) == "<!--" then
    local close = s_find(text, "-->", start + 4, true)
    if close then
      return opts.allow_html == true and s_sub(text, start, close + 2) or "", close + 3
    end
    return
  end
  local closing, name, pos = s_match(text, "^<(/?)(%a[%w%-]*)()", start)
  if not name then
    return
  end
  name = s_lower(name)
  local raw = opts.allow_html == true
  if not raw and not HTML_TAGS[name] then
    return
  end
  local parts = { "<", closing, name }
  if source and closing == "" and BLOCK_TAGS[name] then
    parts[#parts + 1] = line_attr(source, opts)
  end
  while pos <= #text do
    local next_pos = s_match(text, "^%s*()", pos)
    local finish = s_match(text, "^/?>()", next_pos)
    if finish then
      if raw then
        return s_sub(text, start, finish - 1), finish
      end
      if closing == "/" and (name == "br" or name == "img" or name == "hr") then
        return
      end
      return t_concat(parts) .. ">", finish
    end
    if closing ~= "" or next_pos == pos then
      return
    end
    local key, after = s_match(text, "^([%a_:][%w_.:%-]*)()", next_pos)
    if not key then
      return
    end
    key = s_lower(key)
    if not raw and s_sub(key, 1, 2) == "on" then
      return
    end
    pos = after
    local value_start = s_match(text, "^%s*=%s*()", pos)
    local value
    if value_start then
      local quote = s_sub(text, value_start, value_start)
      if quote == '"' or quote == "'" then
        local stop = s_find(text, quote, value_start + 1, true)
        if not stop then
          return
        end
        value = s_sub(text, value_start + 1, stop - 1)
        pos = stop + 1
      else
        value, pos = s_match(text, "^([^%s\"'=<>`]+)()", value_start)
        if not value then
          return
        end
      end
    end
    if not raw then
      parts[#parts + 1] = html_attribute(name, key, value, opts)
    end
  end
end

local function html_block(line, opts)
  if not opts.allow_html then
    return false
  end
  local name = s_match(line, "^ ? ? ?</?(%w+)%f[^%w%-]")
  return (name and BLOCK_TAGS[s_lower(name)]) or s_match(line, "^ ? ? ?<!%-%-")
end

local function render_inline(text, opts, depth, source)
  depth = depth or 0
  if text == "" then
    return ""
  end
  if depth > opts.max_nesting_depth then
    return escape_html(text)
  end

  local out = {}
  local n = 0
  local len = #text
  local i = 1
  local memo = { no_tick = {}, no_delim = {}, no_bracket = false }

  local function emit(s)
    n = n + 1
    out[n] = s
  end

  while i <= len do
    local b = s_byte(text, i)

    if b == 92 and i < len then
      local nb = s_byte(text, i + 1)
      if nb == 10 then
        emit("<br />\n")
        i = i + 2
      elseif ESCAPABLE_PUNCT[nb] then
        emit(escape_html(s_sub(text, i + 1, i + 1)))
        i = i + 2
      else
        emit("\\")
        i = i + 1
      end
    elseif b == 32 then
      local sp_end = i
      while sp_end < len and s_byte(text, sp_end + 1) == 32 do
        sp_end = sp_end + 1
      end
      if sp_end - i + 1 >= 2 and sp_end < len and s_byte(text, sp_end + 1) == 10 then
        emit("<br />\n")
        i = sp_end + 2
      else
        emit(s_sub(text, i, sp_end))
        i = sp_end + 1
      end
    elseif b == 96 then
      local run_end = i
      while run_end < len and s_byte(text, run_end + 1) == 96 do
        run_end = run_end + 1
      end
      local tick_len = run_end - i + 1
      local close_pos = find_closing_backticks(text, run_end + 1, tick_len, memo)
      if close_pos then
        local content = s_sub(text, run_end + 1, close_pos - 1)
        if #content >= 2 and s_byte(content, 1) == 32 and s_byte(content, #content) == 32 then
          if s_find(content, "[^ ]") then
            content = s_sub(content, 2, #content - 1)
          end
        end
        emit("<code>")
        emit(escape_html(content))
        emit("</code>")
        i = close_pos + tick_len
      else
        emit(s_sub(text, i, run_end))
        i = run_end + 1
      end
    elseif b == 33 and i < len and s_byte(text, i + 1) == 91 then
      local close_br = find_closing_bracket(text, i + 2, memo)
      if close_br and close_br < len and s_byte(text, close_br + 1) == 40 then
        local raw_url, title, end_pos = parse_link_destination(text, close_br + 1)
        if raw_url and end_pos then
          local safe_src = M.sanitize_url(raw_url, true, opts)
          local alt = escape_html(s_sub(text, i + 2, close_br - 1))
          if safe_src then
            emit('<img src="')
            emit(safe_src)
            emit('" alt="')
            emit(alt)
            emit('"')
            if title and title ~= "" then
              emit(' title="')
              emit(escape_html(title))
              emit('"')
            end
            emit(" />")
          else
            emit('<img src="" alt="')
            emit(alt)
            emit('" />')
          end
          i = end_pos + 1
        else
          emit("!")
          i = i + 1
        end
      else
        emit("!")
        i = i + 1
      end
    elseif b == 91 then
      local close_br = find_closing_bracket(text, i + 1, memo)
      if close_br and close_br < len and s_byte(text, close_br + 1) == 40 then
        local raw_url, title, end_pos = parse_link_destination(text, close_br + 1)
        if raw_url and end_pos then
          local safe_href = M.sanitize_url(raw_url, false, opts)
          local label_html = render_inline(s_sub(text, i + 1, close_br - 1), opts, depth + 1)
          if safe_href then
            emit('<a href="')
            emit(safe_href)
            emit('"')
            if title and title ~= "" then
              emit(' title="')
              emit(escape_html(title))
              emit('"')
            end
            emit(">")
            emit(label_html)
            emit("</a>")
          else
            emit("<span>")
            emit(label_html)
            emit("</span>")
          end
          i = end_pos + 1
        else
          emit("[")
          i = i + 1
        end
      else
        emit("[")
        i = i + 1
      end
    elseif b == 126 and i < len and s_byte(text, i + 1) == 126 then
      local next_b = i + 2 <= len and s_byte(text, i + 2) or nil
      if next_b and next_b ~= 32 and next_b ~= 9 and next_b ~= 10 and next_b ~= 126 then
        local close_pos = find_closing_delim(text, i + 2, "~~", false, memo)
        if close_pos then
          emit("<del>")
          emit(render_inline(s_sub(text, i + 2, close_pos - 1), opts, depth + 1))
          emit("</del>")
          i = close_pos + 2
        else
          emit("~~")
          i = i + 2
        end
      else
        emit("~~")
        i = i + 2
      end
    elseif b == 42 or b == 95 then
      local is_underscore = (b == 95)
      local prev_b = i > 1 and s_byte(text, i - 1) or nil
      local can_open = not (is_underscore and is_ascii_word(prev_b))

      local run_end = i
      while run_end < len and s_byte(text, run_end + 1) == b do
        run_end = run_end + 1
      end
      local run_len = run_end - i + 1
      local after_b = run_end < len and s_byte(text, run_end + 1) or nil

      if can_open and after_b and after_b ~= 32 and after_b ~= 9 and after_b ~= 10 then
        local ch = is_underscore and "_" or "*"
        local matched = false

        if run_len >= 3 then
          local close_pos = find_closing_delim(text, i + 3, ch .. ch .. ch, is_underscore, memo)
          if close_pos then
            emit("<strong><em>")
            emit(render_inline(s_sub(text, i + 3, close_pos - 1), opts, depth + 1))
            emit("</em></strong>")
            i = close_pos + 3
            matched = true
          end
        end
        if not matched and run_len >= 2 then
          local close_pos = find_closing_delim(text, i + 2, ch .. ch, is_underscore, memo)
          if close_pos then
            emit("<strong>")
            emit(render_inline(s_sub(text, i + 2, close_pos - 1), opts, depth + 1))
            emit("</strong>")
            i = close_pos + 2
            matched = true
          end
        end
        if not matched and run_len == 1 then
          local close_pos = find_closing_delim(text, i + 1, ch, is_underscore, memo)
          if close_pos then
            emit("<em>")
            emit(render_inline(s_sub(text, i + 1, close_pos - 1), opts, depth + 1))
            emit("</em>")
            i = close_pos + 1
            matched = true
          end
        end
        if not matched then
          emit(s_sub(text, i, run_end))
          i = run_end + 1
        end
      else
        emit(s_sub(text, i, run_end))
        i = run_end + 1
      end
    elseif b == 60 then
      local url = s_match(text, "^<([%a][%w+%.%-]*:[^%s<>]+)>", i)
      local href = url and M.sanitize_url(url, false, opts)
      if href then
        emit('<a href="' .. href .. '">' .. escape_html(url) .. "</a>")
        i = i + #url + 2
      else
        local tag, after
        if opts.allow_html then
          tag, after = read_html(text, i, opts, source)
        end
        emit(tag or "&lt;")
        i = after or i + 1
      end
    elseif b == 62 then
      emit("&gt;")
      i = i + 1
    elseif b == 38 then
      emit("&amp;")
      i = i + 1
    elseif b == 34 then
      emit("&quot;")
      i = i + 1
    elseif b == 39 then
      emit("&#39;")
      i = i + 1
    else
      local next_special = s_find(text, "[\\ `!*_%[~<>\"'&]", i + 1)
      if next_special then
        emit(s_sub(text, i, next_special - 1))
        i = next_special
      else
        emit(s_sub(text, i, len))
        break
      end
    end
  end

  return t_concat(out)
end

--------------------------------------------------------------------------------
-- Block-Level Parser
--------------------------------------------------------------------------------

local function is_blank(line)
  return s_find(line, "[^ \t]") == nil
end

local function is_hr(line)
  local stripped = s_match(line, "^ ? ? ?(.*)$")
  if not stripped then
    return false
  end
  local ch = s_match(stripped, "^([%*%-%_])")
  if not ch then
    return false
  end
  local count = 0
  for idx = 1, #stripped do
    local c = s_sub(stripped, idx, idx)
    if c == ch then
      count = count + 1
    elseif c ~= " " and c ~= "\t" then
      return false
    end
  end
  return count >= 3
end

local function match_fence_open(line)
  local indent, ticks, info = s_match(line, "^( ? ? ?)(`%`%`+)(.*)$")
  if ticks and not s_find(info, "`", 1, true) then
    return "`", #ticks, info, #indent
  end
  local tildes
  indent, tildes, info = s_match(line, "^( ? ? ?)(~~~+)(.*)$")
  if tildes then
    return "~", #tildes, info, #indent
  end
  return nil
end

local function is_fence_close(line, fence_char, fence_len)
  local stripped = s_match(line, "^ ? ? ?(.*)$")
  if not stripped then
    return false
  end
  local run = s_match(stripped, "^(" .. fence_char .. "+)%s*$")
  return run ~= nil and #run >= fence_len
end

local function match_heading(line)
  local hashes, rest = s_match(line, "^ ? ? ?(#+)([ \t].*)$")
  if not hashes then
    hashes = s_match(line, "^ ? ? ?(#+)[ \t]*$")
    rest = ""
  end
  if not hashes or #hashes > 6 then
    return nil
  end
  local text = s_match(rest, "^[ \t]*(.-)[ \t]*$") or ""
  text = s_gsub(text, "[ \t]+#+[ \t]*$", "")
  return #hashes, text
end

local function split_table_row(line)
  local s = s_match(line, "^%s*(.-)%s*$") or ""
  if s_byte(s, 1) == 124 then
    s = s_sub(s, 2)
  end
  if #s > 0 and s_byte(s, #s) == 124 and (#s == 1 or s_byte(s, #s - 1) ~= 92) then
    s = s_sub(s, 1, #s - 1)
  end

  local cells = {}
  local cur = {}
  local cn = 0
  local len = #s
  local i = 1
  local in_code = false
  local tick_len = 0

  while i <= len do
    local b = s_byte(s, i)
    if b == 92 and i < len and s_byte(s, i + 1) == 124 and not in_code then
      cn = cn + 1
      cur[cn] = "|"
      i = i + 2
    elseif b == 96 then
      local run_end = i
      while run_end < len and s_byte(s, run_end + 1) == 96 do
        run_end = run_end + 1
      end
      local rlen = run_end - i + 1
      if not in_code then
        in_code = true
        tick_len = rlen
      elseif rlen == tick_len then
        in_code = false
      end
      cn = cn + 1
      cur[cn] = s_sub(s, i, run_end)
      i = run_end + 1
    elseif b == 124 and not in_code then
      cells[#cells + 1] = s_match(t_concat(cur), "^%s*(.-)%s*$") or ""
      cur = {}
      cn = 0
      i = i + 1
    else
      cn = cn + 1
      cur[cn] = s_sub(s, i, i)
      i = i + 1
    end
  end
  cells[#cells + 1] = s_match(t_concat(cur), "^%s*(.-)%s*$") or ""
  return cells
end

local function parse_table_separator(line)
  if not s_find(line, "|", 1, true) and not s_find(line, "-", 1, true) then
    return nil
  end
  local cells = split_table_row(line)
  if #cells == 0 then
    return nil
  end
  local aligns = {}
  for idx = 1, #cells do
    local cell = cells[idx]
    local left_colon, dashes, right_colon = s_match(cell, "^(:?)(%-+)(:?)$")
    if not dashes or #dashes < 1 then
      return nil
    end
    if left_colon == ":" and right_colon == ":" then
      aligns[idx] = "center"
    elseif right_colon == ":" then
      aligns[idx] = "right"
    elseif left_colon == ":" then
      aligns[idx] = "left"
    else
      aligns[idx] = ""
    end
  end
  return aligns
end

local function match_list_item(line)
  local indent, marker, rest = s_match(line, "^( *)([%*%-%+])[ \t]+(.*)$")
  if marker then
    return #indent, "ul", marker, nil, rest, #indent + 2
  end
  indent, marker = s_match(line, "^( *)([%*%-%+])[ \t]*$")
  if marker then
    return #indent, "ul", marker, nil, "", #indent + 2
  end

  local num, delim
  indent, num, delim, rest = s_match(line, "^( *)(%d+)([%.%)])[ \t]+(.*)$")
  if num and #num <= 9 then
    return #indent, "ol", delim, tonumber(num), rest, #indent + #num + 2
  end
  indent, num, delim = s_match(line, "^( *)(%d+)([%.%)])[ \t]*$")
  if num and #num <= 9 then
    return #indent, "ol", delim, tonumber(num), "", #indent + #num + 2
  end

  return nil
end

local ALERTS = { note = "Note", tip = "Tip", important = "Important", warning = "Warning", caution = "Caution" }

local function is_block_start(lines, idx, opts)
  local line = lines[idx]
  if is_blank(line) then
    return true
  end
  if html_block(line, opts) or match_fence_open(line) then
    return true
  end
  if match_heading(line) then
    return true
  end
  if is_hr(line) then
    return true
  end
  if s_match(line, "^ ? ? ?>") then
    return true
  end
  if match_list_item(line) then
    return true
  end
  if idx < #lines and s_find(line, "|", 1, true) and parse_table_separator(lines[idx + 1]) then
    return true
  end
  return false
end

local function register_heading(level, text, src_line, opts, state)
  local slug = opts.heading_ids and make_unique_slug(text, state.slug_counts) or ""
  state.headings[#state.headings + 1] = { level = level, text = text, id = slug, line = src_line }
  return opts.heading_ids and (' id="' .. escape_html(slug) .. '"') or ""
end

local function parse_blocks(lines, line_offset, opts, state, depth)
  depth = depth or 0
  local out = {}
  local out_n = 0
  local total = #lines
  local i = 1

  local function emit(s)
    out_n = out_n + 1
    out[out_n] = s
  end

  while i <= total do
    local line = lines[i]
    local src_line = line_offset + i

    -- 1. Blank lines
    if is_blank(line) then
      i = i + 1
    else
      local fence_char, fence_len, info, indent = match_fence_open(line)
      local heading_level, heading_text = nil, nil
      if not fence_char then
        heading_level, heading_text = match_heading(line)
      end

      -- 2. Fenced code block
      if fence_char then
        local lang = sanitize_code_lang(info)
        local code_lines = {}
        local cn = 0
        i = i + 1
        while i <= total do
          if is_fence_close(lines[i], fence_char, fence_len) then
            i = i + 1
            break
          end
          local cl = lines[i]
          if indent > 0 then
            local sp = s_match(cl, "^( *)")
            local strip = math.min(indent, #sp)
            if strip > 0 then
              cl = s_sub(cl, strip + 1)
            end
          end
          cn = cn + 1
          code_lines[cn] = cl
          i = i + 1
        end
        if lang == "mermaid" and opts.mermaid then
          local raw_code = cn > 0 and t_concat(code_lines, "\n") or ""
          emit('<div class="prelive-mermaid"' .. line_attr(src_line, opts) .. '><pre class="mermaid">')
          -- HTML parsers discard one newline immediately following a pre start tag.
          if s_sub(raw_code, 1, 1) == "\n" then
            emit("\n")
          end
          emit(escape_html(raw_code))
          emit("</pre></div>\n")
        else
          emit("<pre" .. line_attr(src_line, opts) .. ">")
          if lang then
            emit('<code class="language-' .. lang .. '">')
          else
            emit("<code>")
          end
          if cn > 0 then
            local raw_code = t_concat(code_lines, "\n")
            local highlighted = nil
            if lang and opts.highlight_code then
              local ok_hl, hl_res = pcall(opts.highlight_code, raw_code, lang)
              if ok_hl and type(hl_res) == "string" then
                highlighted = hl_res
              end
            end
            emit((highlighted or escape_html(raw_code)) .. "\n")
          end
          emit("</code></pre>\n")
        end

      -- 3. ATX Heading
      elseif heading_level then
        local id_attr = register_heading(heading_level, heading_text, src_line, opts, state)
        emit("<h" .. heading_level .. id_attr .. line_attr(src_line, opts) .. ">")
        emit(render_inline(heading_text, opts, 0))
        emit("</h" .. heading_level .. ">\n")
        i = i + 1

      -- 4. Horizontal rule
      elseif is_hr(line) then
        emit("<hr" .. line_attr(src_line, opts) .. " />\n")
        i = i + 1

      -- 5. Blockquote (nested)
      elseif s_match(line, "^ ? ? ?>") then
        local bq_lines = {}
        local bn = 0
        while i <= total do
          local stripped = s_match(lines[i], "^ ? ? ?> ?(.*)$")
          if stripped then
            bn = bn + 1
            bq_lines[bn] = stripped
            i = i + 1
          else
            break
          end
        end
        local marker = depth == 0 and s_match(bq_lines[1], "^%s*%[!(%a+)%]%s*$")
        local kind = marker and s_lower(marker)
        local title = ALERTS[kind]
        if title then
          bq_lines[1] = "" -- Preserve source lines inside alerts.
          emit('<div class="markdown-alert markdown-alert-' .. kind .. '"' .. line_attr(src_line, opts) .. ">\n")
          emit('<p class="markdown-alert-title">' .. title .. "</p>\n")
        else
          emit("<blockquote" .. line_attr(src_line, opts) .. ">\n")
        end
        if depth < opts.max_nesting_depth then
          emit(parse_blocks(bq_lines, src_line - 1, opts, state, depth + 1))
        else
          emit("<p>" .. escape_html(t_concat(bq_lines, "\n")) .. "</p>\n")
        end
        emit(title and "</div>\n" or "</blockquote>\n")
      else
        local aligns = (i < total and s_find(line, "|", 1, true)) and parse_table_separator(lines[i + 1]) or nil
        local base_indent, list_tag, _, start_num = nil, nil, nil, nil
        if not aligns then
          base_indent, list_tag, _, start_num = match_list_item(line)
        end

        -- 6. GFM Table
        if aligns then
          local header_cells = split_table_row(line)
          if #header_cells == #aligns then
            emit("<table" .. line_attr(src_line, opts) .. ">\n<thead>\n<tr>\n")
            for c = 1, #header_cells do
              local al = aligns[c]
              local attr = (al and al ~= "") and (' align="' .. al .. '"') or ""
              emit("<th" .. attr .. ">" .. render_inline(header_cells[c], opts, 0) .. "</th>\n")
            end
            emit("</tr>\n</thead>\n<tbody>\n")
            i = i + 2
            while i <= total and not is_blank(lines[i]) and s_find(lines[i], "|", 1, true) do
              local row_cells = split_table_row(lines[i])
              emit("<tr" .. line_attr(line_offset + i, opts) .. ">\n")
              for c = 1, #aligns do
                local al = aligns[c]
                local attr = (al and al ~= "") and (' align="' .. al .. '"') or ""
                emit("<td" .. attr .. ">" .. render_inline(row_cells[c] or "", opts, 0) .. "</td>\n")
              end
              emit("</tr>\n")
              i = i + 1
            end
            emit("</tbody>\n</table>\n")
          else
            -- Fall through to paragraph
            emit("<p" .. line_attr(src_line, opts) .. ">" .. render_inline(line, opts, 0) .. "</p>\n")
            i = i + 1
          end

        -- 7. Ordered / Unordered / Task List (nested)
        elseif base_indent then
          local open_tag
          if list_tag == "ol" and start_num and start_num ~= 1 then
            open_tag = '<ol start="' .. start_num .. '"' .. line_attr(src_line, opts) .. ">\n"
          else
            open_tag = "<" .. list_tag .. line_attr(src_line, opts) .. ">\n"
          end
          emit(open_tag)

          while i <= total do
            local ind, tag, _, _, rest, content_col = match_list_item(lines[i])
            if not ind or tag ~= list_tag or ind > base_indent + 1 or ind < base_indent then
              break
            end

            local item_line = line_offset + i
            local item_lines = { rest }
            local in_n = 1
            i = i + 1

            while i <= total do
              local nl = lines[i]
              if is_blank(nl) then
                -- Scan the entire blank-line run once to avoid O(n^2) re-scanning
                local look = i + 1
                while look <= total and is_blank(lines[look]) do
                  look = look + 1
                end
                if look <= total then
                  local next_sp = #(s_match(lines[look], "^( *)") or "")
                  if next_sp >= content_col then
                    for _ = i, look - 1 do
                      in_n = in_n + 1
                      item_lines[in_n] = ""
                    end
                    i = look
                  else
                    break
                  end
                else
                  break
                end
              else
                local sp = #(s_match(nl, "^( *)") or "")
                if sp >= content_col or (sp > base_indent and match_list_item(nl)) then
                  local strip = math.min(sp, content_col)
                  in_n = in_n + 1
                  item_lines[in_n] = s_sub(nl, strip + 1)
                  i = i + 1
                elseif match_list_item(nl) or is_block_start(lines, i, opts) then
                  break
                else
                  in_n = in_n + 1
                  item_lines[in_n] = s_match(nl, "^%s*(.*)$") or nl
                  i = i + 1
                end
              end
            end

            -- GFM task list item check: [ ] or [x]/[X]
            local task_mark, task_rest = s_match(item_lines[1], "^%[([ xX])%][ \t]+(.*)$")
            if task_mark then
              item_lines[1] = task_rest
              local checked = (task_mark == "x" or task_mark == "X") and ' checked=""' or ""
              local checkbox = '<input type="checkbox" class="task-list-item-checkbox" disabled=""' .. checked .. " /> "
              emit('<li class="task-list-item"' .. line_attr(item_line, opts) .. ">")
              if in_n == 1 then
                emit(checkbox .. render_inline(item_lines[1], opts, 0))
              else
                local head = item_lines[1]
                local sub_lines = {}
                for k = 2, in_n do
                  sub_lines[k - 1] = item_lines[k]
                end
                emit(checkbox .. render_inline(head, opts, 0) .. "\n")
                if depth < opts.max_nesting_depth then
                  emit(parse_blocks(sub_lines, item_line, opts, state, depth + 1))
                end
              end
              emit("</li>\n")
            else
              emit("<li" .. line_attr(item_line, opts) .. ">")
              if in_n == 1 then
                emit(render_inline(item_lines[1], opts, 0))
              elseif depth < opts.max_nesting_depth then
                -- If second line starts a sub-list or block, render first line inline then recurse
                if is_block_start(item_lines, 2, opts) then
                  emit(render_inline(item_lines[1], opts, 0) .. "\n")
                  local sub_lines = {}
                  for k = 2, in_n do
                    sub_lines[k - 1] = item_lines[k]
                  end
                  emit(parse_blocks(sub_lines, item_line, opts, state, depth + 1))
                else
                  emit(render_inline(t_concat(item_lines, "\n"), opts, 0))
                end
              else
                emit(escape_html(t_concat(item_lines, "\n")))
              end
              emit("</li>\n")
            end
          end

          emit("</" .. list_tag .. ">\n")

        -- Keep block tags outside paragraphs, parsing Markdown between them normally.
        elseif html_block(line, opts) then
          local opening = s_lower(s_match(line, "^ ? ? ?<(%w+)") or "")
          local level = tonumber(s_match(opening, "^h([1-6])$"))
          if level or opening == "p" or opening == "summary" or opening == "td" or opening == "th" then
            -- Keep multiline inline content (e.g. centered badges) in its HTML container.
            local first = i
            local close = "</" .. opening .. "%s*>"
            while i < total and not s_find(s_lower(lines[i]), close) and not is_block_start(lines, i + 1, opts) do
              i = i + 1
            end
            if
              level
              and not s_find(s_lower(lines[i]), close)
              and i < total
              and s_match(s_lower(lines[i + 1]), "^%s*" .. close)
            then
              i = i + 1
            end
            line = t_concat(lines, "\n", first, i)
          elseif s_match(line, "^ ? ? ?<!%-%-") then
            local first = i
            while i < total and not s_find(lines[i], "-->", 1, true) do
              i = i + 1
            end
            line = t_concat(lines, "\n", first, i)
            if not s_find(lines[i], "-->", 1, true) then
              line = line .. "-->"
            end
          end
          local rendered = render_inline(line, opts, 0, src_line)
          if level and opts.allow_html ~= true then
            local content = s_match(rendered, "^%s*<" .. opening .. "[^>]*>(.-)</" .. opening .. ">%s*$")
            if content then
              local text = s_match(s_gsub(content, "<[^>]*>", ""), "^%s*(.-)%s*$")
              local id = register_heading(level, text, src_line, opts, state)
              rendered = s_gsub(rendered, "^%s*<" .. opening, "<" .. opening .. id, 1)
            end
          end
          emit(rendered .. "\n")
          i = i + 1

        -- 8. Paragraph
        else
          local para_lines = { line }
          local pn = 1
          i = i + 1
          while i <= total and not is_block_start(lines, i, opts) do
            pn = pn + 1
            para_lines[pn] = lines[i]
            i = i + 1
          end
          emit("<p" .. line_attr(src_line, opts) .. ">")
          emit(render_inline(t_concat(para_lines, "\n"), opts, 0))
          emit("</p>\n")
        end
      end
    end
  end

  return t_concat(out)
end

--- Parse Markdown text and return HTML + extracted headings.
--- @param text string
--- @param opts? prelive.markdown.Options
--- @return { html: string, headings: { level: integer, text: string, id: string, line: integer }[] }
function M.parse(text, opts)
  if type(text) ~= "string" then
    return { html = "", headings = {} }
  end
  local norm_opts = normalize_options(opts)
  local lines = split_lines(text)
  local state = {
    slug_counts = {},
    headings = {},
  }
  local html = parse_blocks(lines, 0, norm_opts, state, 0)
  return {
    html = html,
    headings = state.headings,
  }
end

--- Convenience function returning rendered HTML string directly.
--- @param text string
--- @param opts? prelive.markdown.Options
--- @return string
function M.render(text, opts)
  return M.parse(text, opts).html
end

local function mul32(a, b)
  local a_lo = a % 65536
  local a_hi = (a - a_lo) / 65536
  local b_lo = b % 65536
  local b_hi = (b - b_lo) / 65536
  return ((a_lo * b_lo) + ((a_lo * b_hi + a_hi * b_lo) % 65536) * 65536) % 0x100000000
end

--- Fast 64-bit split hash for cache keys (pure Lua / LuaJIT bit, 32-bit exact multiply).
--- @param str string
--- @return string
function M.hash(str)
  local h1, h2 = 0x811c9dc5, 0x01000193
  if has_bit then
    for i = 1, #str do
      local b = s_byte(str, i)
      h1 = bit.bxor(h1, b) % 0x100000000
      h1 = mul32(h1, 0x01000193)
      h2 = bit.bxor(h2, b + i) % 0x100000000
      h2 = mul32(h2, 0x85ebca6b)
    end
  else
    for i = 1, #str do
      local b = s_byte(str, i)
      h1 = (h1 * 31 + b) % 0x100000000
      h2 = (h2 * 131 + b + i) % 0x100000000
    end
  end
  return string.format("%08x%08x", h1, h2)
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
