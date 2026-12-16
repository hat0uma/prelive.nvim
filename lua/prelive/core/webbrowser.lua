--- @class prelive.WebBrowser
local M = {}

local MAX_URL_LENGTH = 2048

--- Validate that a URL is safe to pass to an OS browser launcher.
--- Prevents scheme abuse (file://, javascript:), argument injection (leading '-'),
--- and shell/launcher metacharacter injection.
--- @param url string
--- @param opts? { allowed_hosts?: table<string, boolean> }
--- @return boolean ok
--- @return string? err
function M.validate_url(url, opts)
  if type(url) ~= "string" or url == "" then
    return false, "URL must be a non-empty string"
  end
  if #url > MAX_URL_LENGTH then
    return false, "URL exceeds maximum length"
  end

  if url:find("[%c%s\"'`\\<>|&;$^]") then
    return false, "URL contains forbidden characters"
  end

  local scheme, rest = url:match("^([Hh][Tt][Tt][Pp][Ss]?)://(.+)$")
  if not scheme or not rest then
    return false, "Only http:// and https:// URLs are allowed"
  end

  local authority = rest:match("^([^/%?#]+)")
  if not authority or authority:find("@", 1, true) then
    return false, "Invalid URL authority"
  end

  local host = authority:match("^%[(.-)%]") or authority:match("^([^:]+)")
  if not host or host == "" or not host:match("^[%w%.%-:]+$") then
    return false, "Invalid URL host"
  end

  if opts and opts.allowed_hosts and not opts.allowed_hosts[host:lower()] then
    return false, string.format("Host '%s' is not allowed", host)
  end

  return true, nil
end

--- Open a validated preview URL through Neovim's configured handler.
--- @param url string
--- @param opts? { allowed_hosts?: table<string, boolean> }
--- @return vim.SystemObj? command
--- @return string? error
function M.open(url, opts)
  local valid, reason = M.validate_url(url, opts)
  if not valid then
    return nil, "Refusing to open unsafe URL: " .. reason
  end

  local ok, cmd, err = pcall(vim.ui.open, url)
  if not ok then
    return nil, tostring(cmd)
  end
  return cmd, err
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
