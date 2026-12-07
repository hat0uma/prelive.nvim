local util = require("prelive.util")

local CR = 13 -- ("\r"):byte()
local COMPACT_THRESHOLD = 4096

--- @class prelive.StreamReader
--- @field _stream uv.uv_stream_t
--- @field _buffer string
--- @field _pos integer
--- @field _chunks string[]
--- @field _chunk_count integer
--- @field _pending_bytes integer
--- @field _reading boolean
--- @field _thread thread
--- @field on_receive fun()?
local StreamReader = {}
StreamReader.__index = StreamReader

--- Create a new StreamReader object.
--- @param stream uv.uv_stream_t The stream to read from.
--- @param thread thread The coroutine to run the reader.
--- @return prelive.StreamReader
function StreamReader:new(stream, thread)
  util.validate("stream", stream, "userdata", false, "uv.uv_stream_t")
  util.validate("thread", thread, "thread", false)

  return setmetatable({
    _stream = stream,
    _thread = thread,
    _reading = false,
    _buffer = "",
    _last_buffer = "",
    _pos = 1,
    _chunks = {},
    _chunk_count = 0,
    _pending_bytes = 0,
    on_receive = nil,
  }, self)
end

--- Flush pending chunks into `_buffer` in O(N) via `table.concat`.
function StreamReader:_sync_external_buffer()
  if self._buffer ~= self._last_buffer then
    self._pos = 1
    self._chunks = {}
    self._chunk_count = 0
    self._pending_bytes = 0
    self._last_buffer = self._buffer
  end
end

function StreamReader:_flush_chunks()
  self:_sync_external_buffer()
  if self._chunk_count == 0 then
    return
  end
  local remaining = self._pos <= #self._buffer and self._buffer:sub(self._pos) or ""
  if remaining ~= "" then
    table.insert(self._chunks, 1, remaining)
  end
  self._buffer = table.concat(self._chunks)
  self._last_buffer = self._buffer
  self._pos = 1
  self._chunks = {}
  self._chunk_count = 0
  self._pending_bytes = 0
end

--- Compact consumed prefix of `_buffer` lazily to avoid per-line copying.
function StreamReader:_maybe_compact()
  local len = #self._buffer
  if self._pos > len then
    self._buffer = ""
    self._last_buffer = ""
    self._pos = 1
  elseif self._pos > COMPACT_THRESHOLD and self._pos * 2 > len then
    self._buffer = self._buffer:sub(self._pos)
    self._last_buffer = self._buffer
    self._pos = 1
  end
end

--- Total unread bytes across `_buffer` and pending `_chunks`.
--- @return integer
function StreamReader:_available_bytes()
  self:_sync_external_buffer()
  local rem = #self._buffer - self._pos + 1
  if rem < 0 then
    rem = 0
  end
  return rem + self._pending_bytes
end

--- @async
--- Read a line from the stream asynchronously.
--- @param max_size? integer
--- @return string? line
--- @return string? err_msg
function StreamReader:readline_async(max_size)
  return self:_read_and_pop_async(true, max_size)
end

--- @async
--- Read data asynchronously.
--- @param size integer
--- @return string? data
--- @return string? err_msg
function StreamReader:read_async(size)
  return self:_read_and_pop_async(false, size)
end

--- Pop a line ending with LF or CRLF from the buffer.
--- @param max_size? integer
--- @return string? line
function StreamReader:_pop_line_from_buffer(max_size)
  self:_flush_chunks()
  local buf = self._buffer
  local pos = self._pos
  local len = #buf
  if pos > len then
    return nil
  end

  local newline = buf:find("\n", pos, true)
  if not newline then
    if max_size and (len - pos + 1) > max_size then
      local data = pos == 1 and buf or buf:sub(pos)
      self._buffer = ""
      self._last_buffer = ""
      self._pos = 1
      return data
    end
    return nil
  end

  local line_end = newline - 1
  if line_end >= pos and buf:byte(line_end) == CR then
    line_end = line_end - 1
  end

  local line = buf:sub(pos, line_end)
  self._pos = newline + 1
  self:_maybe_compact()
  return line
end

--- @async
--- Read a line, skipping leading empty lines up to `max_empty_lines` (DoS protection).
--- @param max_size? integer
--- @param max_empty_lines? integer
--- @return string? line
--- @return string? err_msg
function StreamReader:readline_skip_empty_async(max_size, max_empty_lines)
  local skipped = 0
  local limit = max_empty_lines or 8
  while true do
    local line, err_msg = self:readline_async(max_size)
    if not line then
      return nil, err_msg
    end
    if line ~= "" then
      return line
    end
    skipped = skipped + 1
    if skipped > limit then
      return nil, "Too many leading empty lines."
    end
  end
end

--- Pop specified byte count from the buffer.
--- @param size integer
--- @return string? data
function StreamReader:_pop_data_from_buffer(size)
  if size == 0 then
    return ""
  end
  if self:_available_bytes() < size then
    return nil
  end
  self:_flush_chunks()
  local pos = self._pos
  local data = self._buffer:sub(pos, pos + size - 1)
  self._pos = pos + size
  self:_maybe_compact()
  return data
end

--- @async
--- @param is_line boolean
--- @param arg? integer
--- @return string? data
--- @return string? err_msg
function StreamReader:_read_and_pop_async(is_line, arg)
  local buffered
  if is_line then
    buffered = self:_pop_line_from_buffer(arg)
  else
    buffered = self:_pop_data_from_buffer(arg)
  end
  if buffered then
    return buffered
  end

  if self._reading then
    return nil, "stream is already reading."
  end

  local read_start_ok, read_start_err = self._stream:read_start(function(err, data)
    if err or not data then
      local msg = err or "stream closed."
      vim.schedule(function()
        if self._reading and coroutine.status(self._thread) == "suspended" then
          coroutine.resume(self._thread, nil, msg)
        end
      end)
      return
    end

    if self.on_receive then
      self.on_receive()
    end

    self._chunk_count = self._chunk_count + 1
    self._chunks[self._chunk_count] = data
    self._pending_bytes = self._pending_bytes + #data

    if not is_line and self:_available_bytes() < arg then
      return
    end

    local result
    if is_line then
      result = self:_pop_line_from_buffer(arg)
    else
      result = self:_pop_data_from_buffer(arg)
    end
    if result then
      if not self._stream:is_closing() then
        self._stream:read_stop()
      end
      vim.schedule(function()
        if self._reading and coroutine.status(self._thread) == "suspended" then
          coroutine.resume(self._thread, result, nil)
        end
      end)
    end
  end)

  if not read_start_ok then
    return nil, read_start_err
  end

  self._reading = true
  local data, err = coroutine.yield() --- @type string?, string?
  self._reading = false
  if not self._stream:is_closing() then
    self._stream:read_stop()
  end

  if coroutine.status(self._thread) == "dead" then
    return nil, "coroutine dead"
  end

  return data, err
end

--- Close the stream reader and the stream.
function StreamReader:close()
  if not self._stream:is_closing() then
    self._stream:close()
  end

  if self._reading then
    local thread = self._thread
    vim.schedule(function()
      if self._reading and coroutine.status(thread) == "suspended" then
        coroutine.resume(thread, nil, "stream closed.")
      end
    end)
  end
end

return StreamReader

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
