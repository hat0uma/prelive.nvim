-- Standalone headless Neovim test runner (plenary-busted compatible, zero external plugins).
-- Usage: nvim --headless --clean -u NONE -l tests/runner.lua [spec_files...]

-- This runner's job is to install busted-style globals (describe/it/assert/...).
--# selene: allow(global_usage)
vim.opt.rtp:prepend(".")

-- Minimal Neovim 0.10+ compatibility shims when running under older Neovim (e.g. 0.7.x in CI/sandbox)
if not vim.uv then
  vim.uv = vim.loop
end
if not vim.fs then
  vim.fs = {}
end
if not vim.fs.normalize then
  function vim.fs.normalize(path)
    if type(path) ~= "string" then
      return path
    end
    if path:sub(1, 1) == "~" then
      local home = os.getenv("HOME") or ""
      path = home .. path:sub(2)
    end
    path = path:gsub("\\", "/")
    local is_abs = path:sub(1, 1) == "/"
    local drive = path:match("^(%a:)/")
    local parts = {}
    for seg in path:gmatch("[^/]+") do
      if seg == ".." then
        if #parts > 0 and parts[#parts] ~= ".." then
          table.remove(parts)
        elseif not is_abs then
          parts[#parts + 1] = ".."
        end
      elseif seg ~= "." and seg ~= "" then
        parts[#parts + 1] = seg
      end
    end
    local joined = table.concat(parts, "/")
    if is_abs then
      return "/" .. joined
    elseif drive then
      return joined
    end
    return joined == "" and "." or joined
  end
end
if not vim.fs.joinpath then
  function vim.fs.joinpath(...)
    local args = { ... }
    local out = {}
    for i = 1, #args do
      local p = args[i]
      if type(p) == "string" and p ~= "" then
        if i > 1 then
          p = p:gsub("^/+", "")
        end
        p = p:gsub("/+$", "")
        if p ~= "" or i == 1 then
          out[#out + 1] = p
        end
      end
    end
    return table.concat(out, "/")
  end
end
if not vim.fs.dirname then
  function vim.fs.dirname(path)
    local norm = path:gsub("/+$", "")
    local dir = norm:match("^(.*)/[^/]+$")
    if not dir then
      return "."
    end
    return dir == "" and "/" or dir
  end
end
if not vim.fs.basename then
  function vim.fs.basename(path)
    local norm = path:gsub("/+$", "")
    return norm:match("([^/]+)$") or norm
  end
end
if not vim.fs.dir then
  function vim.fs.dir(path)
    local fs = vim.uv.fs_scandir(path)
    return function()
      if not fs then
        return nil
      end
      return vim.uv.fs_scandir_next(fs)
    end
  end
end
if not vim.uri_decode then
  function vim.uri_decode(str)
    return (str:gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end))
  end
end
if not vim.stricmp then
  function vim.stricmp(a, b)
    a, b = a:lower(), b:lower()
    if a == b then
      return 0
    end
    return a < b and -1 or 1
  end
end

local passed, failed = 0, 0
local suite_stack = {}

local function make_assert()
  local a = {}
  setmetatable(a, {
    __call = function(_, cond, msg)
      if not cond then
        error(msg or "assertion failed", 2)
      end
      return cond
    end,
  })
  local function eq(exp, act, msg)
    if not vim.deep_equal(exp, act) then
      error(string.format("%s\nexpected: %s\nactual:   %s", msg or "not equal", vim.inspect(exp), vim.inspect(act)), 2)
    end
  end
  a.are_equal = eq
  a.are_same = eq
  a.equals = eq
  a.equal = eq
  a.are_true = function(v, m)
    if v ~= true then
      error(m or ("expected true, got " .. tostring(v)), 2)
    end
  end
  a.is_true = a.are_true
  a.are_false = function(v, m)
    if v ~= false then
      error(m or ("expected false, got " .. tostring(v)), 2)
    end
  end
  a.is_false = a.are_false
  a.are_nil = function(v, m)
    if v ~= nil then
      error(m or ("expected nil, got " .. tostring(v)), 2)
    end
  end
  a.is_nil = a.are_nil
  a.is_not_nil = function(v, m)
    if v == nil then
      error(m or "expected non-nil", 2)
    end
  end
  a.has_error = function(fn, pattern)
    local ok, err = pcall(fn)
    if ok then
      error("expected error, but succeeded", 2)
    end
    if pattern and not tostring(err):find(pattern) then
      error(("error %q did not match %q"):format(tostring(err), pattern), 2)
    end
  end
  a.are = { same = eq, equal = eq }
  a.is_truthy = function(v, m)
    if not v then
      error(m or "expected truthy", 2)
    end
  end
  a.is_falsy = function(v, m)
    if v then
      error(m or "expected falsy", 2)
    end
  end
  return a
end

_G.assert = make_assert()

local function run_in_coro(fn, timeout_ms)
  local done, co_ok, co_err = false, true, nil
  local co = coroutine.create(function()
    co_ok, co_err = xpcall(fn, debug.traceback)
    done = true
  end)
  local ok, err = coroutine.resume(co)
  if not ok then
    return false, err
  end
  local finished = vim.wait(timeout_ms or 5000, function()
    return done
  end, 5)
  if not finished then
    return false, "test timed out"
  end
  return co_ok, co_err
end

local function current_suite()
  return suite_stack[#suite_stack]
end

_G.describe = function(name, fn)
  local parent = current_suite()
  local suite = {
    name = parent and (parent.name .. " > " .. name) or name,
    before_each = parent and vim.list_extend({}, parent.before_each) or {},
    after_each = parent and vim.list_extend({}, parent.after_each) or {},
    tests = {},
  }
  table.insert(suite_stack, suite)
  fn()
  table.remove(suite_stack)

  for _, t in ipairs(suite.tests) do
    local ok, err = xpcall(function()
      for _, hook in ipairs(suite.before_each) do
        hook()
      end
      local test_ok, test_err = xpcall(t.fn, debug.traceback)
      for i = #suite.after_each, 1, -1 do
        pcall(suite.after_each[i])
      end
      if not test_ok then
        error(test_err, 0)
      end
    end, debug.traceback)
    if ok then
      passed = passed + 1
      io.write(("PASS: %s > %s\n"):format(suite.name, t.name))
    else
      failed = failed + 1
      io.write(("FAIL: %s > %s\n%s\n"):format(suite.name, t.name, tostring(err)))
    end
  end
end

_G.before_each = function(fn)
  table.insert(current_suite().before_each, fn)
end
_G.after_each = function(fn)
  table.insert(current_suite().after_each, fn)
end
_G.it = function(name, fn)
  table.insert(current_suite().tests, { name = name, fn = fn })
end

local files = {}
if arg and #arg > 0 then
  files = arg
else
  files = vim.fn.globpath("tests", "**/*_spec.lua", false, true)
  table.sort(files)
end

for _, file in ipairs(files) do
  suite_stack = {}
  local ok, err = run_in_coro(function()
    assert(loadfile(file))()
  end, 30000)
  if not ok then
    failed = failed + 1
    io.write(("ERROR loading %s:\n%s\n"):format(file, tostring(err)))
  end
end

io.write(("\nTotal: %d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
