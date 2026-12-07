local status = require("prelive.core.http.status")

local LOOPBACK_ADDRS = {
  ["127.0.0.1"] = true,
  ["::1"] = true,
  ["[::1]"] = true,
  ["localhost"] = true,
}

local WILDCARD_ADDRS = {
  ["0.0.0.0"] = true,
  ["::"] = true,
  ["[::]"] = true,
}

local function add_host_entries(allowed, host, port)
  local lower = host:lower()
  local authority = lower:find(":", 1, true) and not lower:match("^%[.*%]$") and ("[" .. lower .. "]") or lower
  allowed[string.format("%s:%d", authority, port)] = true
  if port == 80 then
    allowed[authority] = true
  end
end

--- Build allowed Host header lookup table for DNS rebinding protection.
--- @param bind_host string
--- @param port integer
--- @return table<string, boolean>
local function build_allowed_hosts(bind_host, port)
  local lower_host = bind_host:lower()
  local allowed = {}
  if LOOPBACK_ADDRS[lower_host] then
    add_host_entries(allowed, "127.0.0.1", port)
    add_host_entries(allowed, "localhost", port)
    add_host_entries(allowed, "::1", port)
  elseif WILDCARD_ADDRS[lower_host] then
    add_host_entries(allowed, "127.0.0.1", port)
    add_host_entries(allowed, "localhost", port)
    add_host_entries(allowed, "::1", port)
    add_host_entries(allowed, lower_host, port)
    local ok, ifaces = pcall(vim.uv.interface_addresses)
    if ok and type(ifaces) == "table" then
      for _, addrs in pairs(ifaces) do
        for i = 1, #addrs do
          local ip = addrs[i] and addrs[i].ip
          if type(ip) == "string" and ip ~= "" then
            add_host_entries(allowed, ip, port)
          end
        end
      end
    end
  else
    add_host_entries(allowed, lower_host, port)
  end
  return allowed
end

--- Security middleware: Host header validation (DNS rebinding) + default security headers.
--- @param opts { bind_host: string, get_port: fun(): integer?, validate_host?: boolean, default_csp?: string }
--- @return prelive.http.MiddlewareHandler
return function(opts)
  local validate_host = opts.validate_host ~= false
  local is_wildcard = WILDCARD_ADDRS[opts.bind_host:lower()] == true
  local cached_port = nil
  local cached_allowed = nil
  local last_refresh_ns = 0
  local REFRESH_INTERVAL_NS = 5 * 1e9

  --- @async
  return function(req, res, donext)
    if validate_host then
      local port = opts.get_port()
      if port then
        if port ~= cached_port or not cached_allowed then
          cached_port = port
          cached_allowed = build_allowed_hosts(opts.bind_host, port)
          last_refresh_ns = vim.uv.hrtime()
        end
        local req_host = (req.headers:get("Host") or ""):lower()
        if not cached_allowed[req_host] and is_wildcard then
          local now = vim.uv.hrtime()
          if now - last_refresh_ns >= REFRESH_INTERVAL_NS then
            cached_allowed = build_allowed_hosts(opts.bind_host, port)
            last_refresh_ns = now
          end
        end
        if not cached_allowed[req_host] then
          res.headers:set("Connection", "close")
          res:write("Forbidden: Invalid Host header.", nil, status.FORBIDDEN)
          return
        end
      end
    end

    res.headers:set("X-Content-Type-Options", "nosniff")
    res.headers:set("Referrer-Policy", "no-referrer")
    res.headers:set("X-Frame-Options", "DENY")
    res.headers:set("Cross-Origin-Resource-Policy", "same-origin")
    if opts.default_csp and opts.default_csp ~= "" then
      res.headers:set("Content-Security-Policy", opts.default_csp)
    end

    donext(req, res)
  end
end

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
