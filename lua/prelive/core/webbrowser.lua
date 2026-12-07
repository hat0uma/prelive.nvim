local util = require("prelive.util")

--- @class prelive.WebBrowser
local M = {}

local MAX_URL_LENGTH = 2048

--- @type table<string, string[][]>
local browser_candidates = {
  ["windows"] = {
    { "rundll32", "url.dll,FileProtocolHandler", "{url}" },
  },
  ["unix"] = {
    { "xdg-open", "{url}" },
    { "x-www-browser", "{url}" },
    { "www-browser", "{url}" },
  },
  ["mac"] = {
    { "open", "--", "{url}" },
  },
  ["wsl"] = {
    { "wslview", "{url}" },
    { "rundll32.exe", "url.dll,FileProtocolHandler", "{url}" },
    { "/mnt/c/WINDOWS/System32/rundll32.exe", "url.dll,FileProtocolHandler", "{url}" },
    { "/mnt/c/Windows/System32/rundll32.exe", "url.dll,FileProtocolHandler", "{url}" },
  },
}

--- Get the system name.
--- @return "windows" | "unix" | "mac" | "wsl" | nil
local function get_sysname()
  local uname = vim.uv.os_uname()
  if uname.sysname:find("Windows") then
    return "windows"
  end

  if uname.sysname == "Darwin" then
    return "mac"
  end

  if uname.sysname == "Linux" then
    if uname.release:lower():find("microsoft") then
      return "wsl"
    else
      return "unix"
    end
  end

  if uname.sysname == "FreeBSD" then
    return "unix"
  end

  return nil
end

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

--- Inject the URL into the command safely without Lua gsub `%` capture expansion.
--- @param cmd string[]
--- @param url string
--- @return string[]
local function inject_url(cmd, url)
  util.validate("cmd", cmd, "table", false, "string[]")
  util.validate("url", url, "string", false)

  return vim.tbl_map(function(arg)
    if arg == "{url}" then
      return url
    end
    return (arg:gsub("{url}", function()
      return url
    end))
  end, cmd)
end

--- Open the URL in the system browser.
--- @param url string
--- @param on_exit? fun(out: vim.SystemCompleted)
--- @param opts? { allowed_hosts?: table<string, boolean> }
--- @return vim.SystemObj object
--- @see vim.system
function M.open_system(url, on_exit, opts)
  local ok, err = M.validate_url(url, opts)
  if not ok then
    error("Refusing to open unsafe URL: " .. (err or "invalid URL"))
  end

  local sysname = get_sysname()
  if not sysname then
    error("Unsupported system")
  end

  local candidates = browser_candidates[sysname]
  for _, candidate in ipairs(candidates) do
    local cmd = candidate[1]
    if vim.fn.executable(cmd) ~= 0 then
      return vim.system(inject_url(candidate, url), { text = true }, on_exit)
    end
  end

  local executables = vim.tbl_map(function(c)
    return c[1]
  end, candidates)

  error(string.format("No browser found: %s", table.concat(executables, ",")))
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
