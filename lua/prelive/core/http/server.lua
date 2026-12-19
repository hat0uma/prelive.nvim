local StreamReader = require("prelive.core.http.stream_reader")
local log = require("prelive.core.log")
local middleware = require("prelive.core.http.middleware")
local request = require("prelive.core.http.request")
local response = require("prelive.core.http.response")
local status = require("prelive.core.http.status")
local util = require("prelive.util")

--- @alias prelive.http.RequestHandler async fun(req:prelive.http.Request,res:prelive.http.Response)
--- @alias prelive.http.MiddlewareHandler async fun(req:prelive.http.Request,res:prelive.http.Response,donext:prelive.http.RequestHandler)

local safe_close = util.safe_close

--- @class prelive.http.Server
--- @field _addr string
--- @field _port integer
--- @field _routes prelive.http.Server.Route[]
--- @field _middlewares prelive.http.Server.Middleware[]
--- @field _server uv.uv_tcp_t?
--- @field _default_host string
--- @field _options prelive.Config.Http
--- @field _connections { socket: uv.uv_tcp_t, reader: prelive.StreamReader, timer?: uv.uv_timer_t, on_close?: fun() }[]
local HTTPServer = {}
HTTPServer.__index = HTTPServer

--- @alias prelive.http.Server.Middleware { name?: string, pattern: string, is_prefix: boolean, method?: string, handler: prelive.http.MiddlewareHandler }
--- @alias prelive.http.Server.Route { pattern: string, is_prefix: boolean, method?: string, handler: prelive.http.RequestHandler }

local function format_host_port(addr, port)
  local host = addr:find(":", 1, true) and not addr:match("^%[.*%]$") and ("[" .. addr .. "]") or addr
  return string.format("%s:%s", host, port)
end

local function resolve_bind_addr(addr)
  if addr:lower() == "localhost" then
    return "127.0.0.1"
  end
  local unbracketed = addr:match("^%[(.-)%]$")
  if unbracketed then
    return unbracketed
  end
  return addr
end

--- Create a new HTTPServer.
--- @param addr string
--- @param port integer
--- @param options prelive.Config.Http
--- @return prelive.http.Server
function HTTPServer:new(addr, port, options)
  util.validate("addr", addr, "string", false)
  util.validate("port", port, "number", false, "integer")
  util.validate("options", options, "table", false, "prelive.Config.Http")

  return setmetatable({
    _addr = addr,
    _port = port,
    _routes = {},
    _middlewares = {},
    _server = vim.uv.new_tcp(),
    _default_host = format_host_port(addr, port),
    _connections = {},
    _options = options,
  }, self)
end

--- Start listening and serving.
--- @return boolean success, string? err
function HTTPServer:start_serve()
  local bind_addr = resolve_bind_addr(self._addr)
  local call_ok, ok, _, err_msg = pcall(self._server.bind, self._server, bind_addr, self._port)
  if not call_ok then
    local err = string.format("bind on `%s:%d` failed: %s", self._addr, self._port, tostring(ok))
    return false, err
  end
  if not ok then
    local err = string.format("bind on `%s:%d` failed: %s", self._addr, self._port, tostring(err_msg))
    return false, err
  end

  local bound_port = self:get_bound_port() or self._port
  self._default_host = format_host_port(self._addr, bound_port)

  ok, _, err_msg = self._server:listen(self._options.tcp_max_backlog or 128, function(err)
    if err then
      log.error("Error occured in tcp listen: %s", err)
      return
    end

    local thread = coroutine.create(function()
      xpcall(function() --- @async
        self:_handle_connection_async()
      end, function(coerr)
        log.error("Error occured in connection coroutine: %s", coerr)
      end)
    end)

    local co_ok, resume_err = coroutine.resume(thread)
    if not co_ok then
      log.error("failed to start connection coroutine: %s", resume_err or "")
    end
  end)

  if not ok then
    local err = string.format("listen on `%s:%d` failed: %s", self._addr, self._port, err_msg)
    return false, err
  end

  log.info("Listening on %s:%d", self._addr, bound_port)
  return true
end

--- Register a cleanup hook for a detached streaming connection (SSE).
--- @param socket uv.uv_tcp_t
--- @param on_close fun()
function HTTPServer:set_connection_close_hook(socket, on_close)
  for i = 1, #self._connections do
    if self._connections[i].socket == socket then
      self._connections[i].on_close = on_close
      return
    end
  end
end

--- @async
--- Handle client connection asynchronously.
function HTTPServer:_handle_connection_async()
  local client = vim.uv.new_tcp()
  if not client then
    log.error("TCP client is nil")
    return
  end

  local accept_ok = self._server and self._server:accept(client)
  local max_conns = self._options.max_connections or 64
  if not accept_ok or #self._connections >= max_conns then
    safe_close(client)
    return
  end

  -- Disable Nagle's algorithm for low-latency SSE & small responses
  pcall(function()
    client:nodelay(true)
  end)

  local peer = client:getpeername()
  if not peer or not peer.ip then
    safe_close(client)
    return
  end
  local client_ip = peer.ip

  local connection_timer = vim.uv.new_timer()
  if not connection_timer then
    log.error("Connection timer is nil")
    safe_close(client)
    return
  end

  if self._options.tcp_recv_buffer_size then
    pcall(function()
      client:recv_buffer_size(self._options.tcp_recv_buffer_size)
    end)
  end

  local reader = StreamReader:new(client, coroutine.running())
  local entry = { socket = client, reader = reader, timer = connection_timer, on_close = nil }
  table.insert(self._connections, entry)

  local keep_alive_timeout = self._options.keep_alive_timeout or 60000
  local on_connection_timeout = function()
    log.trace("%p close connection with timeout", client)
    self:_remove_connection_entry(client)
    safe_close(client, connection_timer)
  end
  connection_timer:start(keep_alive_timeout, 0, on_connection_timeout)

  reader.on_receive = function()
    if not connection_timer:is_closing() then
      connection_timer:stop()
      connection_timer:start(keep_alive_timeout, 0, on_connection_timeout)
    end
  end

  while true do
    local res = response:new(client, function()
      self:_remove_connection_entry(client)
    end)
    local req, err_status, err_msg = request.read_request_async(reader, client_ip, self._options, self._default_host)
    if not req then
      if not client:is_closing() and err_status then
        res.headers:set("Connection", "close")
        res:write(err_msg or "", nil, err_status)
      end
      break
    end

    -- Safe Connection header (never reflect untrusted raw client header)
    local req_conn = (req.headers:get("Connection") or ""):lower()
    local want_keep_alive = (req.version == "HTTP/1.1" and req_conn ~= "close")
      or (req.version == "HTTP/1.0" and req_conn == "keep-alive")
    res.headers:set("Connection", want_keep_alive and "keep-alive" or "close")

    self:_handle_request(req, res)

    -- Detach socket ownership when switched to SSE streaming mode
    if res:is_streaming() then
      entry.timer = nil
      safe_close(connection_timer)
      return
    end

    if vim.stricmp(res.headers:get("Connection") or "", "keep-alive") ~= 0 then
      log.trace("close connection %p.", client)
      break
    end
  end

  self:_remove_connection_entry(client)
  safe_close(client, connection_timer)
end

--- Release connection entry and reader.
--- @param conn uv.uv_tcp_t
function HTTPServer:_remove_connection_entry(conn)
  for i = #self._connections, 1, -1 do
    if self._connections[i].socket == conn then
      local entry = table.remove(self._connections, i)
      safe_close(entry.timer)
      entry.reader:close()
      break
    end
  end
end

--- Match request with entry using precomputed `is_prefix`.
--- @param req prelive.http.Request
--- @param entry prelive.http.Server.Middleware | prelive.http.Server.Route
--- @return boolean
function HTTPServer:_match(req, entry)
  if entry.method and req.method ~= entry.method then
    return false
  end
  if entry.is_prefix then
    return vim.startswith(req.path, entry.pattern)
  end
  return req.path == entry.pattern
end

--- @async
--- Dispatch request through middleware chain and routes (fixes duplicate route execution).
--- @param req prelive.http.Request
--- @param res prelive.http.Response
function HTTPServer:_handle_request(req, res)
  local middlewares = self._middlewares
  local middleware_count = #middlewares
  local current = 1

  local function donext(_req, _res)
    while current <= middleware_count do
      local entry = middlewares[current]
      current = current + 1
      if self:_match(_req, entry) then
        local ok, err = pcall(entry.handler, _req, _res, donext)
        if not ok then
          log.error("Error occured in middleware of '%s': %s", entry.pattern, err or "")
          if not _res:header_written() then
            _res:write_header(status.INTERNAL_SERVER_ERROR)
          end
        end
        return
      end
    end

    for i = 1, #self._routes do
      local entry = self._routes[i]
      if self:_match(_req, entry) then
        local ok, err = pcall(entry.handler, _req, _res)
        if not ok then
          log.error("Error occured in handler of '%s': %s", entry.pattern, err or "")
          if not _res:header_written() then
            _res:write_header(status.INTERNAL_SERVER_ERROR)
          end
        end
        return
      end
    end

    if not _res:header_written() then
      _res:write_header(status.NOT_FOUND)
    end
  end

  donext(req, res)
end

local function is_valid_path(value)
  return type(value) == "string" and vim.startswith(value, "/")
end

--- Add API route.
--- @param path string
--- @param method string
--- @param handler prelive.http.RequestHandler
function HTTPServer:_add_route(path, method, handler)
  util.validate("path", path, is_valid_path, false, "string start with /")
  util.validate("method", method, "string", false)
  util.validate("handler", handler, "function", false, "prelive.http.RequestHandler")

  table.insert(self._routes, {
    pattern = path,
    is_prefix = vim.endswith(path, "/"),
    method = method,
    handler = handler,
  })
end

function HTTPServer:get(path, handler)
  self:_add_route(path, "GET", handler)
end

function HTTPServer:head(path, handler)
  self:_add_route(path, "HEAD", handler)
end

function HTTPServer:put(path, handler)
  self:_add_route(path, "PUT", handler)
end

function HTTPServer:post(path, handler)
  self:_add_route(path, "POST", handler)
end

function HTTPServer:delete(path, handler)
  self:_add_route(path, "DELETE", handler)
end

--- Add a middleware (copy-on-write so in-flight requests retain a stable snapshot).
--- @param path string
--- @param handler prelive.http.MiddlewareHandler
--- @param name? string
function HTTPServer:use(path, handler, name)
  util.validate("path", path, is_valid_path, false, "string start with /")
  util.validate("handler", handler, "function", false, "prelive.http.MiddlewareHandler")
  util.validate("name", name, "string", true)

  local next_middlewares = {}
  for i = 1, #self._middlewares do
    next_middlewares[i] = self._middlewares[i]
  end
  next_middlewares[#next_middlewares + 1] = {
    name = name,
    pattern = path,
    is_prefix = vim.endswith(path, "/"),
    handler = handler,
  }
  self._middlewares = next_middlewares
end

--- Remove all middlewares matching `name` (copy-on-write for in-flight dispatch safety).
--- @param name string
function HTTPServer:remove_middleware(name)
  local next_middlewares = {}
  local removed = false
  for i = 1, #self._middlewares do
    if self._middlewares[i].name == name then
      removed = true
    else
      next_middlewares[#next_middlewares + 1] = self._middlewares[i]
    end
  end
  if removed then
    self._middlewares = next_middlewares
  else
    log.warn("middleware '%s' not found", name)
  end
end

--- Add a static file middleware.
--- @param path string
--- @param rootdir string | fun(): string
--- @param prewrite? prelive.http.middleware.static_prewrite
--- @param name? string
--- @param opts? { follow_symlinks?: boolean }
function HTTPServer:use_static(path, rootdir, prewrite, name, opts)
  path = not vim.endswith(path, "/") and (path .. "/") or path
  self:use(path, middleware.static(path, rootdir, prewrite, opts), name)
end

--- Add a markdown preview middleware.
--- @param path string
--- @param rootdir string | fun(): string
--- @param opts prelive.http.middleware.MarkdownOpts
--- @param name? string
function HTTPServer:use_markdown(path, rootdir, opts, name)
  path = not vim.endswith(path, "/") and (path .. "/") or path
  self:use(path, middleware.markdown(path, rootdir, opts), name)
end

--- Add a PlantUML preview middleware.
--- @param path string
--- @param rootdir string | fun(): string
--- @param opts prelive.http.middleware.PlantumlOpts
--- @param name? string
function HTTPServer:use_plantuml(path, rootdir, opts, name)
  path = not vim.endswith(path, "/") and (path .. "/") or path
  self:use(path, middleware.plantuml(path, rootdir, opts), name)
end

--- Add security middleware (Host validation + default security headers).
--- @param opts table
--- @param name? string
function HTTPServer:use_security(opts, name)
  self:use("/", middleware.security(opts), name or "__security")
end

--- Add a logger middleware.
--- @param path? string
--- @param name? string
function HTTPServer:use_logger(path, name)
  path = path or "/"
  self:use(path, middleware.logger(), name)
end

--- Close server and all active connections/timers/streams.
function HTTPServer:close()
  for i = #self._connections, 1, -1 do
    local entry = table.remove(self._connections, i)
    if entry.on_close then
      local hook = entry.on_close
      entry.on_close = nil
      pcall(hook)
    end
    safe_close(entry.timer)
    entry.reader:close()
    safe_close(entry.socket)
  end
  safe_close(self._server)
  self._server = nil
end

--- Get bound port (useful when port is 0).
--- @return integer? port
function HTTPServer:get_bound_port()
  if not self._server then
    return nil
  end
  local addr = self._server:getsockname()
  if not addr then
    return nil
  end
  return addr.port
end

return HTTPServer

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
