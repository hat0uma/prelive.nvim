local status = require("prelive.core.http.status")

local LOOPBACK_ADDRS = {
  ["127.0.0.1"] = true,
  ["::1"] = true,
  ["localhost"] = true,
}

--- Build allowed Host header lookup table for DNS rebinding protection.
--- @param bind_host string
--- @param port integer
--- @return table<string, boolean>
local function build_allowed_hosts(bind_host, port)
  local lower_host = bind_host:lower()
  local allowed = {}
  if LOOPBACK_ADDRS[lower_host] then
    allowed[string.format("127.0.0.1:%d", port)] = true
    allowed[string.format("localhost:%d", port)] = true
    allowed[string.format("[::1]:%d", port)] = true
    if port == 80 then
      allowed["127.0.0.1"] = true
      allowed["localhost"] = true
      allowed["[::1]"] = true
    end
  else
    allowed[string.format("%s:%d", lower_host, port)] = true
    if port == 80 then
      allowed[lower_host] = true
    end
  end
  return allowed
end

--- Security middleware: Host header validation (DNS rebinding) + default security headers.
--- @param opts { bind_host: string, get_port: fun(): integer?, validate_host?: boolean, default_csp?: string }
--- @return prelive.http.MiddlewareHandler
return function(opts)
  local validate_host = opts.validate_host ~= false

  --- @async
  return function(req, res, donext)
    if validate_host then
      local port = opts.get_port()
      if port then
        local allowed = build_allowed_hosts(opts.bind_host, port)
        local req_host = (req.headers:get("Host") or ""):lower()
        if not allowed[req_host] then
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
