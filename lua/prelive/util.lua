--- @class prelive.Util
local M = {}

M._is_windows = vim.uv.os_uname().sysname:find("Windows") ~= nil
local IS_NVIM_0_11 = vim.fn.has("nvim-0.11") == 1
M.DEFAULT_MARKDOWN_EXTENSIONS = { "md", "markdown", "mkd" }
M.DEFAULT_PLANTUML_EXTENSIONS = { "pu", "puml", "plantuml", "iuml" }

local HTML_ESCAPE_MAP = {
  ["&"] = "&amp;",
  ["<"] = "&lt;",
  [">"] = "&gt;",
  ['"'] = "&quot;",
  ["'"] = "&#39;",
}

--- Compatibility wrapper for `vim.validate` across Neovim 0.10 and 0.11+.
--- @param name string
--- @param value any
--- @param validator any
--- @param optional? boolean
--- @param message? string
function M.validate(name, value, validator, optional, message)
  if IS_NVIM_0_11 then
    vim.validate(name, value, validator, optional, message)
    return
  end

  if optional and value == nil then
    return
  end

  if type(validator) == "function" then
    vim.validate({ [name] = { value, validator, message } })
  else
    vim.validate({ [name] = { value, validator, optional } })
  end
end

--- Check the path is absolute.
--- @param path string
--- @return boolean
function M.is_absolute_path(path)
  M.validate("path", path, "string", false)

  if M._is_windows then
    return path:match("^%a:[/\\]") ~= nil or path:match("^[/\\][/\\]") ~= nil
  end

  return path:match("^/") ~= nil
end

--- Normalize a directory path for safe comparison (strip trailing slash except root).
--- @param path string
--- @return string
function M.normalize_dir(path)
  local normalized = vim.fs.normalize(path)
  if normalized ~= "/" and not normalized:match("^%a:/$") then
    normalized = normalized:gsub("/+$", "")
  end
  return normalized
end

--- Resolve and validate an existing directory path.
--- @param dir string
--- @return string? realpath
--- @return string? err
function M.resolve_dir(dir)
  M.validate("dir", dir, "string", false)

  local realpath, err = vim.uv.fs_realpath(vim.fs.normalize(dir))
  if not realpath then
    return nil, err or (dir .. " is not found.")
  end

  local stat = vim.uv.fs_stat(realpath)
  if not stat or stat.type ~= "directory" then
    return nil, "Not a Directory " .. realpath
  end
  return realpath, nil
end

--- Resolve and validate an existing file path.
--- @param file string
--- @param base_dir? string
--- @return string? realpath
--- @return string? err
function M.resolve_file(file, base_dir)
  M.validate("file", file, "string", false)
  M.validate("base_dir", base_dir, "string", true)

  local target = file
  if base_dir and not M.is_absolute_path(target) then
    target = vim.fs.joinpath(base_dir, target)
  end

  local realpath, err = vim.uv.fs_realpath(vim.fs.normalize(target))
  if not realpath then
    return nil, err or (target .. " is not found.")
  end

  local stat = vim.uv.fs_stat(realpath)
  if not stat or stat.type ~= "file" then
    return nil, "Not a file: " .. realpath
  end
  return realpath, nil
end

--- Return relative POSIX path if `target_path` is strictly inside `base_dir` (or equal when `allow_same` is true).
--- Prevents sibling-directory prefix collisions like `/tmp/app` matching `/tmp/app2/file`.
--- @param target_path string
--- @param base_dir string
--- @param allow_same? boolean
--- @return string? relpath
function M.relative_path(target_path, base_dir, allow_same)
  local norm_target = M.normalize_dir(target_path)
  local norm_base = M.normalize_dir(base_dir)

  local cmp_target = M._is_windows and norm_target:lower() or norm_target
  local cmp_base = M._is_windows and norm_base:lower() or norm_base

  if cmp_target == cmp_base then
    return allow_same and "" or nil
  end

  local prefix = vim.endswith(cmp_base, "/") and cmp_base or (cmp_base .. "/")
  if vim.startswith(cmp_target, prefix) then
    return norm_target:sub(#prefix + 1)
  end
  return nil
end

--- Escape HTML special characters for text nodes and quoted attributes.
--- @param str string
--- @return string
function M.escape_html(str)
  if type(str) ~= "string" or not str:find("[&<>\"']") then
    return type(str) == "string" and str or ""
  end
  return (str:gsub("[&<>\"']", HTML_ESCAPE_MAP))
end

--- Percent-encode each segment of a relative URL path (preserving `/`).
--- @param relpath string
--- @return string
function M.encode_url_path(relpath)
  local segments = vim.split(relpath:gsub("\\", "/"), "/", { plain = true })
  for i, seg in ipairs(segments) do
    segments[i] = seg:gsub("([^%w%-_%.~])", function(c)
      return string.format("%%%02X", string.byte(c))
    end)
  end
  return table.concat(segments, "/")
end

--- Return lowercased file extension without leading dot (pure Lua, fast-event safe).
--- @param path string
--- @return string
function M.get_extension(path)
  local ext = path:match("%.([^./\\]+)$")
  return ext and ext:lower() or ""
end

--- Safely stop and close one or more libuv handles (timers, fs_event, TCP, etc.).
--- @vararg uv.uv_handle_t?
function M.safe_close(...)
  for i = 1, select("#", ...) do
    local handle = select(i, ...)
    if handle and not handle:is_closing() then
      pcall(function()
        if handle.stop then
          handle:stop()
        end
      end)
      handle:close()
    end
  end
end

local function has_matching_extension(path, extensions, default_extensions)
  local ext = M.get_extension(path)
  if ext == "" then
    return false
  end
  local exts = extensions or default_extensions
  for i = 1, #exts do
    if ext == exts[i]:lower():gsub("^%.", "") then
      return true
    end
  end
  return false
end

--- Check whether `path` matches any configured Markdown extensions.
--- @param path string
--- @param extensions? string[]
--- @return boolean
function M.is_markdown_file(path, extensions)
  return has_matching_extension(path, extensions, M.DEFAULT_MARKDOWN_EXTENSIONS)
end

--- Check whether `path` matches any configured PlantUML extensions.
--- @param path string
--- @param extensions? string[]
--- @return boolean
function M.is_plantuml_file(path, extensions)
  return has_matching_extension(path, extensions, M.DEFAULT_PLANTUML_EXTENSIONS)
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
