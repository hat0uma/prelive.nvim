local util = require("prelive.util")

local HEADER_CASE_CACHE = {
  ["host"] = "Host",
  ["connection"] = "Connection",
  ["content-type"] = "Content-Type",
  ["content-length"] = "Content-Length",
  ["transfer-encoding"] = "Transfer-Encoding",
  ["cache-control"] = "Cache-Control",
  ["etag"] = "ETag",
  ["if-none-match"] = "If-None-Match",
  ["if-modified-since"] = "If-Modified-Since",
  ["last-modified"] = "Last-Modified",
  ["last-event-id"] = "Last-Event-Id",
  ["allow"] = "Allow",
  ["location"] = "Location",
  ["x-content-type-options"] = "X-Content-Type-Options",
  ["referrer-policy"] = "Referrer-Policy",
  ["x-frame-options"] = "X-Frame-Options",
  ["cross-origin-resource-policy"] = "Cross-Origin-Resource-Policy",
  ["content-security-policy"] = "Content-Security-Policy",
  ["x-accel-buffering"] = "X-Accel-Buffering",
  ["x-prelive-fragment"] = "X-Prelive-Fragment",
}

--- Convert header case for case-insensitive comparison.
--- Only caches known canonical header names so arbitrary client headers cannot grow the cache unboundedly.
--- @param header string
--- @return string
local function convert_header_case(header)
  local cached = HEADER_CASE_CACHE[header]
  if cached then
    return cached
  end
  local lower = header:lower()
  cached = HEADER_CASE_CACHE[lower]
  if cached then
    return cached
  end
  return (lower:gsub("^%l", string.upper):gsub("-%l", string.upper))
end

--- Validate header name and value to prevent CRLF / NUL injection.
--- @param key string
--- @param value string
local function validate_header_kv(key, value)
  if type(key) ~= "string" or key == "" or not key:match("^[!#$%%&'*+%-%.^_`|~%w]+$") then
    error("Invalid HTTP header name: " .. tostring(key))
  end
  if type(value) ~= "string" or value:find("[\r\n%z]") then
    error("Invalid HTTP header value: contains CR, LF, or NUL")
  end
end

--- @class prelive.http.Headers
--- @field _headers table<string,string>
local HTTPHeaders = {}
HTTPHeaders.__index = HTTPHeaders

--- Create a new HTTPHeaders object.
--- @param headers table<string,string> The headers.
--- @return prelive.http.Headers
function HTTPHeaders:new(headers)
  util.validate("headers", headers, "table", false, "table<string,string>")

  local h = {} --- @type table<string,string>
  for key, value in pairs(headers) do
    validate_header_kv(key, value)
    h[convert_header_case(key)] = value
  end

  return setmetatable({ _headers = h }, self)
end

--- Get a header value.
--- @param key string The header key.
--- @return string? value The header value.
function HTTPHeaders:get(key)
  util.validate("key", key, "string", false)
  return self._headers[convert_header_case(key)]
end

--- Set a header value.
--- @param key string The header key.
--- @param value string The header value.
function HTTPHeaders:set(key, value)
  validate_header_kv(key, value)
  self._headers[convert_header_case(key)] = value
end

--- Iterate over headers.
function HTTPHeaders:iter()
  return pairs(self._headers)
end

--- Get raw headers.
--- @return table<string,string> headers The raw headers.
function HTTPHeaders:raw()
  return self._headers
end

return HTTPHeaders

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
