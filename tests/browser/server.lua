local server = require("prelive.server"):new("127.0.0.1", 0, vim.deepcopy(require("prelive.config").defaults))
assert(server:start_serve())
local dir = assert(vim.env.PRELIVE_TEST_DIR)
local url = assert(server:add_directory(vim.fs.joinpath(dir, "site"), true))
vim.fn.writefile({ url }, vim.fs.joinpath(dir, "url"))
local function requested(name)
  local path = vim.fs.joinpath(dir, name)
  return vim.fn.filereadable(path) == 1 and vim.fn.delete(path) == 0
end
local duration = tonumber(vim.env.PRELIVE_STRESS_SECONDS) or 0
vim.wait(90000 + 1000 * duration, function()
  if requested("sample") then
    collectgarbage("collect")
    vim.fn.writefile({ tostring(math.floor(collectgarbage("count"))) }, vim.fs.joinpath(dir, "heap"))
  end
  if requested("edit") then
    vim.cmd("edit " .. vim.fn.fnameescape(vim.fs.joinpath(dir, "site", "preview.md")))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# Unsaved" })
    vim.cmd("doautocmd TextChanged")
  elseif requested("rename") then
    vim.api.nvim_buf_set_name(0, vim.fs.joinpath(dir, "site", "renamed.md"))
  elseif requested("revert") then
    vim.cmd("edit!")
  elseif requested("discard") then
    vim.cmd("bwipeout!")
  end
  return vim.fn.filereadable(vim.fs.joinpath(dir, "stop")) == 1
end, 50)
server:close()
