local PreLiveServer = require("prelive.server")
local config = require("prelive.config")
local log = require("prelive.core.log")
local mime = require("prelive.core.http.util.mime")
local util = require("prelive.util")
local webbrowser = require("prelive.core.webbrowser")

--- @class prelive.DirSecurityOpts
--- @field allow_same_origin_frame? boolean
--- @field allow_svg_object? boolean

--- @class prelive.GoOpts
--- @field watch? boolean
--- @field open? boolean
--- @field bufnr? integer
--- @field reload_mode? "full" | "morph" `"morph"` patches DOM in place without detecting content edits to external CSS/JS with unchanged URLs; use `"full"` when editing external CSS/JS.
--- @field morph_selector? string
--- @field security? prelive.DirSecurityOpts

--- @class prelive
--- @field _server? prelive.PreLiveServer
local M = {}

local function open_browser(url, opts)
  local allowed_hosts = {
    [opts.server.host:lower()] = true,
    ["127.0.0.1"] = true,
    ["localhost"] = true,
    ["::1"] = true,
  }
  webbrowser.open_system(url, function(obj)
    if obj.code ~= 0 then
      log.error("Failed to open the browser: %s", obj.stderr)
    end
  end, { allowed_hosts = allowed_hosts })
end

local function is_direct_preview_file(file, opts)
  local ext = util.get_extension(file)
  if mime.from_extension(ext) == "text/html" then
    return true
  end
  if opts.markdown.enabled and util.is_markdown_file(file, opts.markdown.extensions) then
    return true
  end
  return false
end

local function build_preview_url(top_page, relpath, opts)
  if not relpath or relpath == "" then
    return top_page
  end
  if not is_direct_preview_file(relpath, opts) then
    return top_page
  end
  local base = top_page:gsub("/+$", "")
  return base .. "/" .. util.encode_url_path(relpath)
end

--- Setup `prelive`.
--- @param opts? prelive.Config
function M.setup(opts)
  util.validate("opts", opts, "table", true, "prelive.Config")
  config.setup(opts or {})
end

--- Start live server and open preview URL in browser.
--- Backward-compatible with `M.go(dir, file, { watch = boolean })`.
--- @param dir string
--- @param file? string
--- @param go_opts? prelive.GoOpts
--- @return string? url
function M.go(dir, file, go_opts)
  util.validate("dir", dir, "string", false)
  util.validate("file", file, "string", true)
  util.validate("go_opts", go_opts, "table", true, "prelive.GoOpts")

  local opts = config.get()
  local resolved_opts = vim.tbl_extend("force", {
    watch = true,
    open = true,
  }, go_opts or {})

  local real_dir, dir_err = util.resolve_dir(dir)
  if not real_dir then
    log.error("%s", dir_err)
    return nil
  end

  local relpath --- @type string?
  if file and file ~= "" then
    local real_file, file_err = util.resolve_file(file, real_dir)
    if not real_file then
      log.error("%s", file_err)
      return nil
    end

    relpath = util.relative_path(real_file, real_dir, false)
    if not relpath then
      log.warn("The file is not in the directory. Open the top page.")
    end
  end

  if not M._server then
    M._server = PreLiveServer:new(opts.server.host, opts.server.port, opts)
    if not M._server:start_serve() then
      M._server:close()
      M._server = nil
      return nil
    end
  end

  local dir_opts = {
    reload_mode = resolved_opts.reload_mode,
    morph_selector = resolved_opts.morph_selector,
    security = resolved_opts.security,
  }
  local top_page = M._server:add_directory(real_dir, resolved_opts.watch, dir_opts)
  if not top_page then
    return nil
  end

  if resolved_opts.bufnr and M._server.attach_buffer then
    M._server:attach_buffer(real_dir, resolved_opts.bufnr)
  end

  local url = build_preview_url(top_page, relpath, opts)
  if resolved_opts.open then
    open_browser(url, opts)
  end
  return url
end

--- Preview a Neovim buffer directly (ideal for Markdown & HTML files).
--- @param bufnr? integer
--- @param go_opts? prelive.GoOpts
--- @return string? url
function M.preview_buffer(bufnr, go_opts)
  util.validate("bufnr", bufnr, "number", true, "integer")
  util.validate("go_opts", go_opts, "table", true, "prelive.GoOpts")

  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then
    log.error("Invalid buffer: %d", bufnr)
    return nil
  end

  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  if buf_name == "" then
    log.warn("Buffer has no file path. Save the buffer first to preview.")
    return nil
  end

  local real_file, err = util.resolve_file(buf_name)
  if not real_file then
    log.error("%s", err)
    return nil
  end

  local cwd = util.resolve_dir(vim.uv.cwd() or ".")
  local serve_dir = (cwd and util.relative_path(real_file, cwd, false)) and cwd or vim.fs.dirname(real_file)

  local merged_opts = vim.tbl_extend("force", { bufnr = bufnr }, go_opts or {})
  return M.go(serve_dir, real_file, merged_opts)
end

local function select_served_directories(prompt, on_select)
  if not M._server then
    log.warn("The server is not running.")
    return
  end

  local directories = M._server:get_served_directories()
  if #directories == 0 then
    log.info("No directories are being served.")
    return
  end

  local url_width = 0
  for _, item in ipairs(directories) do
    url_width = math.max(url_width, vim.fn.strdisplaywidth(item.url))
  end
  local fmt = "%-" .. url_width .. "s    %s"

  vim.ui.select(directories, {
    prompt = prompt,
    format_item = function(item)
      return string.format(fmt, item.url, item.dir)
    end,
  }, function(selected)
    if selected then
      on_select(selected)
    end
  end)
end

function M.status()
  local opts = config.get()
  select_served_directories("Select a directory to open.", function(selected)
    open_browser(selected.url, opts)
  end)
end

function M.select_close()
  select_served_directories("Select a directory to close serving.", function(selected)
    M.close(selected.dir)
  end)
end

--- Stop serving the directory. If `dir` is nil, stop all.
--- @param dir? string
function M.close(dir)
  util.validate("dir", dir, "string", true)
  if not M._server then
    log.warn("The server is not running.")
    return
  end

  if not dir then
    M._server:close()
    M._server = nil
    return
  end

  local real_dir = util.resolve_dir(dir) or vim.fs.normalize(dir)
  M._server:remove_directory(real_dir)
  if #M._server:get_served_directories() == 0 then
    M._server:close()
    M._server = nil
  end
end

function M.open_log()
  vim.cmd.tabedit(vim.fn.fnameescape(config.LOG_FILE_PATH))
end

--- Force reload a served directory.
--- @param dir? string
function M.reload(dir)
  util.validate("dir", dir, "string", true)
  if not M._server then
    log.warn("The server is not running.")
    return
  end

  local real_dir, err = util.resolve_dir(dir or vim.uv.cwd() or ".")
  if not real_dir then
    log.error("%s", err)
    return
  end

  M._server:notify_update(real_dir)
end

--- Broadcast a custom SSE event to all connected clients of a served directory.
--- @param dir? string
--- @param event string
--- @param data? string | table
--- @return boolean ok
function M.broadcast(dir, event, data)
  util.validate("dir", dir, "string", true)
  util.validate("event", event, "string", false)
  if not M._server then
    log.warn("The server is not running.")
    return false
  end

  local target_dir = dir or vim.uv.cwd() or "."
  local real_dir = util.resolve_dir(target_dir) or vim.fs.normalize(target_dir)
  return M._server:broadcast(real_dir, event, data)
end

--- Atomically replace the serving root directory for a served key directory.
--- @param key_dir string
--- @param new_serve_dir string
--- @param opts? { reload?: boolean }
--- @return boolean ok
function M.set_root(key_dir, new_serve_dir, opts)
  util.validate("key_dir", key_dir, "string", false)
  util.validate("new_serve_dir", new_serve_dir, "string", false)
  util.validate("opts", opts, "table", true)
  if not M._server then
    log.warn("The server is not running.")
    return false
  end

  local real_key_dir = util.resolve_dir(key_dir) or vim.fs.normalize(key_dir)
  local real_new_dir, err = util.resolve_dir(new_serve_dir)
  if not real_new_dir then
    log.error("%s", err)
    return false
  end

  return M._server:set_root(real_key_dir, real_new_dir, opts)
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
