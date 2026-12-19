local server = require("prelive.server"):new("127.0.0.1", 0, vim.deepcopy(require("prelive.config").defaults))
assert(server:start_serve())
local dir = assert(vim.env.PRELIVE_TEST_DIR)
local url = assert(server:add_directory(vim.fs.joinpath(dir, "site"), true))
vim.fn.writefile({ url }, vim.fs.joinpath(dir, "url"))
vim.wait(90000, function()
  return vim.fn.filereadable(vim.fs.joinpath(dir, "stop")) == 1
end, 50)
server:close()
