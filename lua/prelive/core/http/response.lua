local HTTPHeaders = require("prelive.core.http.headers")
local log = require("prelive.core.log")
local status = require("prelive.core.http.status")
local util = require("prelive.util")

local MAX_WRITE_QUEUE_SIZE = 64 * 1024
local NO_BODY_STATUS = {
  [status.NO_CONTENT] = true,
  [status.NOT_MODIFIED] = true,
}

--- @class prelive.http.Response
--- @field headers prelive.http.Headers
--- @field _status integer
--- @field _connection uv.uv_tcp_t
--- @field _header_written boolean
--- @field _streaming boolean
--- @field _chunked boolean
--- @field _stream_closed boolean
--- @field _on_stream_close? fun()
local HTTPResponse = {}
HTTPResponse.__index = HTTPResponse

--- Create a new HTTPResponse object.
--- @param connection uv.uv_tcp_t
--- @param on_stream_close? fun()
--- @return prelive.http.Response
function HTTPResponse:new(connection, on_stream_close)
  return setmetatable({
    _header_written = false,
    _status = -1,
    _connection = connection,
    _streaming = false,
    _chunked = false,
    _stream_closed = false,
    _on_stream_close = on_stream_close,
    headers = HTTPHeaders:new({}),
  }, self)
end

--- Get status code.
--- @return integer
function HTTPResponse:get_status()
  return self._status
end

--- Return true when this response switched to streaming (SSE) mode.
--- @return boolean
function HTTPResponse:is_streaming()
  return self._streaming
end

--- Return underlying TCP socket.
--- @return uv.uv_tcp_t
function HTTPResponse:get_socket()
  return self._connection
end

--- Serialize HTTP response header block.
--- @param status_code integer
--- @return string
function HTTPResponse:_serialize_header(status_code)
  self._header_written = true
  self._status = status_code

  if
    not self._streaming
    and not NO_BODY_STATUS[status_code]
    and not self.headers:get("Content-Length")
    and not self.headers:get("Transfer-Encoding")
  then
    self.headers:set("Content-Length", "0")
  end

  local lines = { "HTTP/1.1 " .. self._status }
  local n = 1
  for key, value in self.headers:iter() do
    n = n + 1
    lines[n] = key .. ": " .. value
  end
  lines[n + 1] = "\r\n"
  return table.concat(lines, "\r\n")
end

--- @async
--- Write the response body (combines header + body into a single uv_write syscall when possible).
--- @param body string
--- @param size? integer
--- @param status_code? integer
--- @return string? err_msg
function HTTPResponse:write(body, size, status_code)
  util.validate("body", body, "string", false)
  util.validate("size", size, "number", true, "integer")
  util.validate("status_code", status_code, "number", true, "integer")

  local thread = coroutine.running()
  if not thread then
    error("write must be called within a coroutine")
  end

  local payload
  if not self._header_written then
    self:_ensure_content_length(body, size)
    local header_str = self:_serialize_header(status_code or status.OK)
    if body ~= "" then
      -- Use writev array for real libuv userdata sockets, concatenated string for mock tables
      payload = type(self._connection) == "userdata" and { header_str, body } or (header_str .. body)
    else
      payload = header_str
    end
  else
    if status_code ~= nil then
      log.warn("Status code is ignored because the header is already written")
    end
    payload = body
  end

  if self._connection:is_closing() then
    log.warn("Connection is already closing")
    return "connection closing"
  end

  local is_uv = type(self._connection) == "userdata"
  local write_req, write_err = self._connection:write(payload, function(err)
    coroutine.resume(thread, err)
  end)
  if is_uv and not write_req then
    return tostring(write_err or "write failed")
  end
  return coroutine.yield() --- @type string?
end

--- @async
--- Write response header explicitly.
--- @param status_code integer
--- @return string? err_msg
function HTTPResponse:write_header(status_code)
  util.validate("status_code", status_code, "number", false, "integer")

  local thread = coroutine.running()
  if not thread then
    error("write_header must be called within a coroutine")
  end

  if self._header_written then
    log.info("Header is already written with %d. incoming %d is ignored.", self._status, status_code)
    return
  end

  local header_str = self:_serialize_header(status_code)

  if self._connection:is_closing() then
    log.info("Connection is already closing")
    return "connection closing"
  end

  local is_uv = type(self._connection) == "userdata"
  local write_req, write_err = self._connection:write(header_str, function(err)
    coroutine.resume(thread, err)
  end)
  if is_uv and not write_req then
    return tostring(write_err or "write failed")
  end
  return coroutine.yield() --- @type string?
end

--- @async
--- Switch response to SSE (`text/event-stream`) chunked streaming mode and send headers.
--- @return string? err_msg
function HTTPResponse:start_sse()
  self._streaming = true
  self._chunked = true
  self.headers:set("Content-Type", "text/event-stream; charset=utf-8")
  self.headers:set("Cache-Control", "no-cache, no-transform")
  self.headers:set("Connection", "keep-alive")
  self.headers:set("Transfer-Encoding", "chunked")
  self.headers:set("X-Accel-Buffering", "no")
  return self:write_header(status.OK)
end

--- Non-blocking write safe to call from libuv timers / event broadcasts (outside coroutines).
--- @param data string
--- @param on_done? fun(err?: string)
--- @return boolean accepted
function HTTPResponse:write_chunk_nonblocking(data, on_done)
  if self._stream_closed or self._connection:is_closing() then
    if on_done then
      on_done("connection closed")
    end
    return false
  end

  if self._connection.is_writable and not self._connection:is_writable() then
    if on_done then
      on_done("connection not writable")
    end
    return false
  end

  if self._connection.get_write_queue_size then
    local qsize = self._connection:get_write_queue_size()
    if qsize and qsize > MAX_WRITE_QUEUE_SIZE then
      if on_done then
        on_done("write queue overflow")
      end
      return false
    end
  end

  if #data == 0 then
    if on_done then
      on_done(nil)
    end
    return true
  end

  local payload = self._chunked and string.format("%x\r\n%s\r\n", #data, data) or data
  local is_uv = type(self._connection) == "userdata"
  local ok, write_req, write_err = pcall(function()
    return self._connection:write(payload, function(err)
      if on_done then
        on_done(err)
      end
    end)
  end)

  if not ok then
    if on_done then
      on_done(tostring(write_req))
    end
    return false
  end
  if is_uv and not write_req then
    if on_done then
      on_done(tostring(write_err or "write failed"))
    end
    return false
  end
  return true
end

--- Format an SSE frame into wire text once (reusable across multiple subscribers).
--- @param frame { event?: string, data?: string, id?: string|integer, retry?: integer, comment?: string }
--- @return string
function HTTPResponse.format_sse_frame(frame)
  local lines = {}
  if frame.comment then
    lines[#lines + 1] = ": " .. frame.comment
  end
  if frame.retry then
    lines[#lines + 1] = "retry: " .. tostring(frame.retry)
  end
  if frame.id ~= nil then
    lines[#lines + 1] = "id: " .. tostring(frame.id)
  end
  if frame.event then
    lines[#lines + 1] = "event: " .. frame.event
  end
  if frame.data ~= nil then
    for line in (tostring(frame.data) .. "\n"):gmatch("([^\n]*)\n") do
      lines[#lines + 1] = "data: " .. line
    end
  end
  lines[#lines + 1] = "\n"
  return table.concat(lines, "\n")
end

--- Format and send an SSE frame non-blockingly.
--- @param frame { event?: string, data?: string, id?: string|integer, retry?: integer, comment?: string }
--- @param on_done? fun(err?: string)
--- @return boolean accepted
function HTTPResponse:write_sse(frame, on_done)
  return self:write_chunk_nonblocking(HTTPResponse.format_sse_frame(frame), on_done)
end

--- Close an active stream idempotently and release socket/connection entry.
function HTTPResponse:end_stream()
  if self._stream_closed then
    return
  end
  self._stream_closed = true

  local socket = self._connection
  local finished = false
  local drain_timer = nil

  local function finish()
    if finished then
      return
    end
    finished = true
    util.safe_close(drain_timer)
    drain_timer = nil
    if self._on_stream_close then
      local cb = self._on_stream_close
      self._on_stream_close = nil
      pcall(cb)
    end
    util.safe_close(socket)
  end

  if self._chunked and not socket:is_closing() and (not socket.is_writable or socket:is_writable()) then
    local is_uv = type(socket) == "userdata"
    local ok, write_req = pcall(function()
      return socket:write("0\r\n\r\n", function()
        finish()
      end)
    end)
    if not ok or (is_uv and not write_req) then
      finish()
    elseif is_uv and not finished then
      drain_timer = vim.uv.new_timer()
      if drain_timer then
        drain_timer:start(2000, 0, finish)
      end
    end
  else
    finish()
  end
end

--- Check if the header is written.
--- @return boolean
function HTTPResponse:header_written()
  return self._header_written
end

--- Ensure Content-Length header is set.
--- @param body string
--- @param size? integer
function HTTPResponse:_ensure_content_length(body, size)
  if self.headers:get("Content-Length") or self.headers:get("Transfer-Encoding") then
    return
  end
  self.headers:set("Content-Length", tostring(size or #body))
end

return HTTPResponse

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
