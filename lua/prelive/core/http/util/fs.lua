local util = require("prelive.util")

local CHUNK_SIZE = 64 * 1024
local OPEN_READ_FLAGS = "r"
do
  local ok_bit, bit = pcall(require, "bit")
  local consts = vim.uv.constants
  if ok_bit and not util._is_windows and consts and consts.O_RDONLY and consts.O_NONBLOCK then
    OPEN_READ_FLAGS = bit.bor(consts.O_RDONLY, consts.O_NONBLOCK)
  end
end

--- Shared async filesystem, root-resolution, and conditional ETag helpers for HTTP middlewares.
--- @class prelive.http.util.Fs
local M = {}

--- @async
--- @param filepath string
--- @return uv.fs_stat.result? stat
--- @return string? err
function M.stat_async(filepath)
  local thread = coroutine.running()
  vim.uv.fs_stat(filepath, function(err, stat)
    coroutine.resume(thread, stat, err)
  end)
  return coroutine.yield()
end

--- @async
--- @param fd integer
--- @return uv.fs_stat.result? stat
--- @return string? err
function M.fstat_async(fd)
  local thread = coroutine.running()
  vim.uv.fs_fstat(fd, function(err, stat)
    coroutine.resume(thread, stat, err)
  end)
  return coroutine.yield()
end

--- @async
--- @param filepath string
--- @return string? realpath
--- @return string? err
function M.realpath_async(filepath)
  local thread = coroutine.running()
  vim.uv.fs_realpath(filepath, function(err, realpath)
    coroutine.resume(thread, realpath, err)
  end)
  return coroutine.yield()
end

--- @async
--- @param filepath string
--- @return integer? fd
--- @return string? err
function M.open_read_async(filepath)
  local thread = coroutine.running()
  vim.uv.fs_open(filepath, OPEN_READ_FLAGS, 438, function(err, fd)
    coroutine.resume(thread, fd, err)
  end)
  return coroutine.yield()
end

--- @async Read `size` bytes from an open file descriptor in 64 KiB chunks.
--- @param fd integer
--- @param size integer
--- @return string? data
--- @return string? err
function M.read_fd_async(fd, size)
  if size == 0 then
    return ""
  end
  local thread = coroutine.running()
  local chunks = {}
  local offset = 0
  while offset < size do
    local to_read = math.min(CHUNK_SIZE, size - offset)
    vim.uv.fs_read(fd, to_read, offset, function(err, data)
      coroutine.resume(thread, data, err)
    end)
    local data, err = coroutine.yield()
    if err or not data then
      return nil, err
    end
    if #data == 0 then
      break
    end
    chunks[#chunks + 1] = data
    offset = offset + #data
  end
  return #chunks == 1 and chunks[1] or table.concat(chunks)
end

--- @async Verify an already-opened handle remains inside `real_root` when `follow_symlinks` is false.
--- Requires a successful post-open stat so a failed identity lookup cannot pass verification.
--- @param filepath string
--- @param fstat uv.fs_stat.result
--- @param real_root string
--- @return boolean ok
function M.verify_opened_containment_async(filepath, fstat, real_root)
  local post_real = M.realpath_async(filepath)
  if not post_real or not util.relative_path(util.normalize_dir(post_real), real_root, true) then
    return false
  end
  local post_stat = M.stat_async(post_real)
  if not post_stat or post_stat.type ~= "file" then
    return false
  end
  if fstat.ino and post_stat.ino and (post_stat.ino ~= fstat.ino or post_stat.dev ~= fstat.dev) then
    return false
  end
  return true
end

--- @async Open, stat, optionally verify containment, and read a regular file asynchronously.
--- Pre-checks `stat.type == "file"` before opening so FIFOs/named pipes cannot block libuv workers.
--- @param filepath string
--- @param opts? { root_dir?: string, follow_symlinks?: boolean }
--- @return string? data
--- @return uv.fs_stat.result? stat
--- @return string? err_code ("NOT_FOUND" | "FORBIDDEN" | "IO_ERROR")
function M.open_and_read_async(filepath, opts)
  local pre_stat = M.stat_async(filepath)
  if not pre_stat then
    return nil, nil, "NOT_FOUND"
  end
  if pre_stat.type ~= "file" then
    return nil, nil, "FORBIDDEN"
  end

  local fd = M.open_read_async(filepath)
  if type(fd) ~= "number" then
    return nil, nil, "NOT_FOUND"
  end

  local fstat = M.fstat_async(fd)
  if not fstat or fstat.type ~= "file" then
    vim.uv.fs_close(fd, function() end)
    return nil, nil, "FORBIDDEN"
  end

  if opts and opts.root_dir and not opts.follow_symlinks then
    if not M.verify_opened_containment_async(filepath, fstat, opts.root_dir) then
      vim.uv.fs_close(fd, function() end)
      return nil, nil, "FORBIDDEN"
    end
  end

  local data = M.read_fd_async(fd, fstat.size)
  vim.uv.fs_close(fd, function() end)
  if type(data) ~= "string" then
    return nil, nil, "IO_ERROR"
  end
  return data, fstat, nil
end

--- Compare an `If-None-Match` header value against an `ETag` (RFC 9110 weak comparison).
--- @param if_none_match? string
--- @param etag? string
--- @return boolean
function M.etag_matches(if_none_match, etag)
  if not if_none_match or not etag then
    return false
  end
  if if_none_match == "*" then
    return true
  end
  local target = etag:gsub("^W/", "")
  for token in if_none_match:gmatch("[^,]+") do
    local cleaned = token:match("^%s*(.-)%s*$"):gsub("^W/", "")
    if cleaned == target then
      return true
    end
  end
  return false
end

--- Create a cached canonical root-directory resolver supporting static string or dynamic getter.
--- @param rootdir string | fun(): string
--- @return fun(): string?
function M.make_root_resolver(rootdir)
  local static_real_root = type(rootdir) == "string"
      and util.normalize_dir(vim.uv.fs_realpath(vim.fs.normalize(rootdir)) or rootdir)
    or nil
  local cached_raw_root, cached_real_root

  return function()
    if static_real_root then
      return static_real_root
    end
    local raw = rootdir()
    if type(raw) ~= "string" or raw == "" then
      return nil
    end
    if raw ~= cached_raw_root then
      cached_raw_root = raw
      cached_real_root = util.normalize_dir(vim.uv.fs_realpath(vim.fs.normalize(raw)) or raw)
    end
    return cached_real_root
  end
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
