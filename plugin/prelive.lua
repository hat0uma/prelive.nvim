vim.api.nvim_create_user_command("PreLiveGo", function(opts)
  local params = opts.fargs
  if #params > 2 then
    vim.notify("PreLiveGo: too many arguments (expected [dir] [file])", vim.log.levels.ERROR, { title = "prelive" })
    return
  end

  local prelive = require("prelive")

  if #params == 0 then
    local buf_name = vim.api.nvim_buf_get_name(0)
    if buf_name ~= "" then
      prelive.preview_buffer(0)
    else
      prelive.go(vim.uv.cwd() or ".", nil)
    end
    return
  end

  if #params == 1 then
    local target = vim.fs.normalize(params[1])
    local stat = vim.uv.fs_stat(target)
    if stat and stat.type == "file" then
      prelive.go(vim.fs.dirname(target), target)
      return
    end
    local buf_name = vim.api.nvim_buf_get_name(0)
    prelive.go(params[1], buf_name ~= "" and buf_name or nil)
    return
  end

  prelive.go(params[1], params[2])
end, {
  nargs = "*",
  complete = "file",
  desc = "Start prelive server and open a directory or file in the browser",
})

vim.api.nvim_create_user_command("PreLiveMarkdown", function()
  require("prelive").preview_buffer(0)
end, {
  desc = "Preview the current Markdown buffer with live sync",
})

vim.api.nvim_create_user_command("PreLiveReload", function(opts)
  require("prelive").reload(opts.fargs[1])
end, {
  nargs = "?",
  complete = "dir",
  desc = "Force reload a served directory (defaults to cwd)",
})

vim.api.nvim_create_user_command("PreLiveStatus", function()
  require("prelive").status()
end, { desc = "Show served directories and open one in the browser" })

vim.api.nvim_create_user_command("PreLiveClose", function()
  require("prelive").select_close()
end, { desc = "Select a served directory to close" })

vim.api.nvim_create_user_command("PreLiveCloseAll", function()
  require("prelive").close()
end, { desc = "Stop serving all directories" })

vim.api.nvim_create_user_command("PreLiveLog", function()
  require("prelive").open_log()
end, { desc = "Open prelive log file" })

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
