local util = require("prelive.util")

local M = {}

--- Decode URL.
--- @param url string The url to decode.
--- @return string decoded The decoded url.
function M.decode(url)
  util.validate("url", url, "string", false)

  -- replace + with %20(space) then decode
  url = url:gsub("%+", "%%20")
  return vim.uri_decode(url)
end

--- Decode URL request path and reject dangerous characters (NUL, backslash).
--- Note: `+` is a literal character in URL paths (only query strings treat `+` as space).
--- @param raw_path string
--- @return string? decoded
--- @return string? err
function M.decode_path(raw_path)
  local ok, decoded = pcall(vim.uri_decode, raw_path)
  if not ok or type(decoded) ~= "string" then
    return nil, "Invalid URL encoding in request path."
  end
  if decoded:find("[%z\\]") then
    return nil, "Invalid character in request path."
  end
  return decoded, nil
end

--- Parse query string into a key-value table.
--- @param query? string
--- @return table<string, string>
function M.parse_query(query)
  local params = {}
  if not query or query == "" then
    return params
  end
  for pair in query:gmatch("[^&]+") do
    local k, v = pair:match("^([^=]+)=?(.*)$")
    if k and k ~= "" then
      local ok_k, dk = pcall(M.decode, k)
      local ok_v, dv = pcall(M.decode, v or "")
      if ok_k and ok_v then
        params[dk] = dv
      end
    end
  end
  return params
end

--- Parse URL elements into base, fragment, and query.
--- @param url string The url to parse.
--- @return {base:string, fragment: string, query:string} elements The parsed elements.
function M.parse(url)
  util.validate("url", url, "string", false)

  local rest = url

  local fragment = ""
  local fragment_start = rest:find("#", 1, true)
  if fragment_start ~= nil then
    fragment = rest:sub(fragment_start + 1)
    rest = rest:sub(1, fragment_start - 1)
  end

  local query = ""
  local query_start = rest:find("?", 1, true)
  if query_start ~= nil then
    query = rest:sub(query_start + 1)
    rest = rest:sub(1, query_start - 1)
  end
  return {
    base = rest,
    fragment = fragment,
    query = query,
  }
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
