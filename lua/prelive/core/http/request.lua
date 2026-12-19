local HTTPHeaders = require("prelive.core.http.headers")
local status = require("prelive.core.http.status")
local url = require("prelive.core.http.util.url")
local util = require("prelive.util")

local VALID_HTTP_METHODS = {
  GET = true,
  HEAD = true,
  POST = true,
  PUT = true,
  DELETE = true,
  OPTIONS = true,
}

local SINGLETON_HEADERS = {
  ["Host"] = true,
  ["Content-Length"] = true,
  ["Transfer-Encoding"] = true,
}

local MAX_CHUNK_SIZE_HEXDIGIT = ("FFFFFFFF"):len() -- 32bit

--- @class prelive.http.Request.Param
--- @field version string
--- @field method string
--- @field path string
--- @field headers prelive.http.Headers
--- @field body string
--- @field fragment string
--- @field client_ip string
--- @field query string

--- @class prelive.http.Request
--- @field version string
--- @field method string
--- @field path string
--- @field protocol string
--- @field headers prelive.http.Headers
--- @field body string
--- @field fragment string
--- @field client_ip string
--- @field query string
--- @field _resolved_file? string
local HTTPRequest = {}
HTTPRequest.__index = HTTPRequest

--- Create a new HTTPRequest object.
--- @param param prelive.http.Request.Param
--- @return prelive.http.Request
function HTTPRequest:new(param)
  return setmetatable({
    version = param.version,
    method = param.method,
    path = param.path,
    headers = param.headers,
    body = param.body,
    fragment = param.fragment,
    client_ip = param.client_ip,
    protocol = "http",
    query = param.query,
  }, self)
end

--- Get request URL.
--- @return string url
function HTTPRequest:get_url()
  return ("%s://%s%s"):format(self.protocol, self.headers:get("Host") or "", self.path)
end

--- @async
local function read_request_line_async(reader, opts)
  local line, err_msg = reader:readline_skip_empty_async(opts.max_request_line_size)
  if not line then
    return nil, nil, err_msg
  end

  if #line > opts.max_request_line_size then
    return nil, status.URI_TOO_LONG, "Request-URI Too Long."
  end

  local method, path, version, extra = line:match("^([^ ]+) ([^ ]+) ([^ ]+)(.*)$")
  if not method or extra ~= "" then
    return nil, status.BAD_REQUEST, "Bad request syntax."
  end

  if not vim.startswith(version, "HTTP/") then
    return nil, status.BAD_REQUEST, "Invalid protocol."
  end

  if version ~= "HTTP/1.0" and version ~= "HTTP/1.1" then
    return nil, status.HTTP_VERSION_NOT_SUPPORTED, "Invalid HTTP version."
  end

  if not VALID_HTTP_METHODS[method] then
    return nil, status.BAD_REQUEST, "Invalid HTTP method."
  end

  local path_elems = url.parse(path)
  local decoded_path, decode_err = url.decode_path(path_elems.base)
  if not decoded_path then
    return nil, status.BAD_REQUEST, decode_err
  end

  return {
    version = version,
    method = method,
    path = decoded_path,
    query = path_elems.query,
    fragment = path_elems.fragment,
  }
end

--- @async
local function read_headers_async(reader, opts)
  local thread = coroutine.running()
  if not thread then
    return nil, nil, "`read_request_async` must call in a coroutine"
  end

  local header_count = 0
  local headers = HTTPHeaders:new({})
  while header_count <= opts.max_header_num do
    local line, err_msg = reader:readline_async(opts.max_header_field_size)
    if not line then
      return nil, nil, err_msg
    end

    if #line > opts.max_header_field_size then
      return nil, status.REQUEST_HEADER_FIELDS_TOO_LARGE, "Request Header Fields Too Large."
    end

    if line == "" then
      return headers
    end

    -- RFC 9112 §5.1: no whitespace allowed between field-name and colon
    local key, value = line:match("^([^:%s]+):[ \t]*(.-)[ \t]*$")
    if not key or not key:match("^[!#$%%&'*+%-%.^_`|~%w]+$") or value:find("[\r\n%z]") then
      return nil, status.BAD_REQUEST, "Bad header syntax."
    end

    local norm_key = key:lower():gsub("^%l", string.upper):gsub("-%l", string.upper)
    if SINGLETON_HEADERS[norm_key] and headers:get(norm_key) then
      return nil, status.BAD_REQUEST, "Duplicate singleton header: " .. norm_key
    end

    header_count = header_count + 1
    headers:set(norm_key, value)
  end

  return nil, status.REQUEST_HEADER_FIELDS_TOO_LARGE, "Request Header Fields Too Large."
end

--- @async
local function read_chunked_body(reader, opts)
  local total_size = 0
  local body = {}

  while true do
    local max = opts.max_chunk_ext_size + MAX_CHUNK_SIZE_HEXDIGIT + 2
    local line, err_msg = reader:readline_async(max)
    if not line then
      return nil, nil, err_msg
    end

    if #line > max then
      return nil, status.BAD_REQUEST, "Chunk size or chunk-ext is too long."
    end

    local semi = line:find(";", 1, true)
    local size_hex = semi and line:sub(1, semi - 1) or line
    size_hex = size_hex:match("^[ \t]*(.-)[ \t]*$")
    if not size_hex:match("^[0-9a-fA-F]+$") then
      return nil, status.BAD_REQUEST, "invalid chunk size format"
    end

    local chunk_size = tonumber(size_hex, 16)
    if not chunk_size or chunk_size < 0 then
      return nil, status.BAD_REQUEST, "invalid chunk size format"
    end

    total_size = total_size + chunk_size --- @type integer
    if total_size > opts.max_body_size then
      return nil, status.PAYLOAD_TOO_LARGE, string.format("Request must be less than %d bytes.", opts.max_body_size)
    end

    if chunk_size == 0 then
      break
    end

    local chunk_body
    chunk_body, err_msg = reader:read_async(chunk_size)
    if not chunk_body then
      return nil, nil, err_msg
    end

    -- Enforce exact CRLF delimiter after chunk body (prevents LF-only framing ambiguity)
    local crlf, crlf_err = reader:read_async(2)
    if not crlf then
      return nil, nil, crlf_err
    end
    if crlf ~= "\r\n" then
      return nil, status.BAD_REQUEST, "Chunk size is wrong."
    end
    body[#body + 1] = chunk_body
  end

  -- Bound trailer lines count and length
  local trailer_count = 0
  while true do
    local line, err_msg = reader:readline_async(opts.max_header_field_size)
    if not line then
      return nil, nil, err_msg
    end
    if #line > opts.max_header_field_size then
      return nil, status.REQUEST_HEADER_FIELDS_TOO_LARGE, "Trailer field too large."
    end
    if line == "" then
      break
    end
    trailer_count = trailer_count + 1
    if trailer_count > opts.max_header_num then
      return nil, status.REQUEST_HEADER_FIELDS_TOO_LARGE, "Too many trailer fields."
    end
  end

  return table.concat(body)
end

--- @async
local function read_sized_body(reader, content_length, opts)
  if content_length:match("^%d+$") == nil then
    return nil, status.BAD_REQUEST, "Invalid Content-Length."
  end

  local size = tonumber(content_length, 10)
  if not size or size < 0 then
    return nil, status.BAD_REQUEST, "Invalid Content-Length."
  end

  if size > opts.max_body_size then
    return nil, status.PAYLOAD_TOO_LARGE, string.format("Request must be less than %d bytes.", opts.max_body_size)
  end

  if size == 0 then
    return ""
  end

  local data, err_msg = reader:read_async(size)
  if not data then
    return nil, nil, err_msg
  end

  return data
end

--- @async
local function read_body(reader, headers, method, opts)
  local content_length = headers:get("Content-Length")
  local transfer_encoding = headers:get("Transfer-Encoding")

  if content_length ~= nil and transfer_encoding then
    return nil, status.BAD_REQUEST, "Both 'Content-Length' and 'Transfer-Encoding' are specified."
  end

  if content_length == "" then
    if method ~= "GET" and method ~= "HEAD" then
      return nil, status.LENGTH_REQUIRED, "Content-Length or Transfer-Encoding required."
    end
    return nil, status.BAD_REQUEST, "Invalid Content-Length."
  end

  if (not content_length and not transfer_encoding) and (method ~= "GET" and method ~= "HEAD") then
    return nil, status.LENGTH_REQUIRED, "Content-Length or Transfer-Encoding required."
  end

  local err_msg = nil
  local err_status = nil

  local body --- @type string
  if content_length then
    local data
    data, err_status, err_msg = read_sized_body(reader, content_length, opts)
    if not data then
      return nil, err_status, err_msg
    end
    body = data
  elseif transfer_encoding then
    if vim.stricmp(transfer_encoding, "chunked") ~= 0 then
      return nil, status.NOT_IMPLEMENTED, "Unsupported Transfer-Encoding."
    end
    local data
    data, err_status, err_msg = read_chunked_body(reader, opts)
    if not data then
      return nil, err_status, err_msg
    end
    body = data
  else
    body = ""
  end

  return body
end

--- @async
local function read_request_async(reader, client_ip, opts, default_host)
  util.validate("reader", reader, "table", false, "prelive.StreamReader")
  util.validate("client_ip", client_ip, "string", false)
  util.validate("opts", opts, "table", false, "prelive.Config.Http")
  util.validate("default_host", default_host, "string", true)

  local thread = coroutine.running()
  if not thread then
    return nil, nil, "`read_request_async` must call in a coroutine"
  end

  local request_line, err_status, err_msg = read_request_line_async(reader, opts)
  if not request_line then
    return nil, err_status, err_msg
  end

  local headers
  headers, err_status, err_msg = read_headers_async(reader, opts)
  if not headers then
    return nil, err_status, err_msg
  end

  local host = headers:get("Host")
  if request_line.version == "HTTP/1.1" and (not host or host == "") then
    return nil, status.BAD_REQUEST, "'Host' header required."
  end

  if request_line.version == "HTTP/1.0" and not host and default_host then
    headers:set("Host", default_host)
    host = default_host
  end

  -- Optional Host header allowlist check (DNS rebinding protection)
  if opts.allowed_hosts then
    local allowed = false
    local h = (host or ""):lower()
    for i = 1, #opts.allowed_hosts do
      if h == opts.allowed_hosts[i]:lower() then
        allowed = true
        break
      end
    end
    if not allowed then
      return nil, status.FORBIDDEN, "Forbidden: Invalid Host header."
    end
  end

  local body
  body, err_status, err_msg = read_body(reader, headers, request_line.method, opts)
  if not body then
    return nil, err_status, err_msg
  end

  return HTTPRequest:new({
    headers = headers,
    body = body,
    method = request_line.method,
    path = request_line.path,
    version = request_line.version,
    client_ip = client_ip,
    fragment = request_line.fragment,
    query = request_line.query,
  })
end

--- @class prelive.http.RequestMod
local M = {}
M.read_request_async = read_request_async
M.HTTPRequest = HTTPRequest

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
