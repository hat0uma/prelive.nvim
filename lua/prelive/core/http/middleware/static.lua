local date = require("prelive.core.http.util.date")
local mime = require("prelive.core.http.util.mime")
local status = require("prelive.core.http.status")
local util = require("prelive.util")

local CHUNK_SIZE = 64 * 1024
local INDEX_FILES = { "index.html", "index.htm" }

--- Render directory listing with HTML and URL escaping (prevents XSS).
--- @param directory string
--- @param path string
--- @return string
local function render_directory(directory, path)
  local safe_path = util.escape_html(path)
  local body = {
    "<!DOCTYPE html>",
    '<html lang="en">',
    "<head>",
    '<meta charset="utf-8">',
    "<title>Index of " .. safe_path .. "</title>",
    "</head>",
    "<body>",
    "<h1>Index of " .. safe_path .. "</h1>",
    "<hr>",
    "<ul>",
  }
  if path ~= "/" then
    body[#body + 1] = '<li><a href="../">../</a></li>'
  end

  local entries = {}
  for name, entry_type in vim.fs.dir(directory) do
    entries[#entries + 1] = { name = name, type = entry_type }
  end
  table.sort(entries, function(a, b)
    if a.type ~= b.type then
      return a.type == "directory"
    end
    return a.name < b.name
  end)

  for i = 1, #entries do
    local entry = entries[i]
    local display = entry.type == "directory" and (entry.name .. "/") or entry.name
    local href = util.encode_url_path(entry.name) .. (entry.type == "directory" and "/" or "")
    body[#body + 1] = ('<li><a href="%s">%s</a></li>'):format(util.escape_html(href), util.escape_html(display))
  end

  body[#body + 1] = "</ul>"
  body[#body + 1] = "</body>"
  body[#body + 1] = "</html>"
  return table.concat(body, "\r\n")
end

--- @alias prelive.http.middleware.static_prewrite fun(res:prelive.http.Response,filename:string,body:string):string

local function make_etag(stat, salt)
  local sec = stat.mtime and stat.mtime.sec or 0
  local nsec = stat.mtime and stat.mtime.nsec or 0
  if salt and salt ~= "" then
    return string.format('W/"%x-%x-%x-%s"', stat.size, sec, nsec, salt)
  end
  return string.format('W/"%x-%x-%x"', stat.size, sec, nsec)
end

local function etag_matches(if_none_match, etag)
  if if_none_match == "*" then
    return true
  end
  local target = etag:gsub("^W/", "")
  for tag in if_none_match:gmatch("[^,]+") do
    local cleaned = tag:match("^%s*(.-)%s*$"):gsub("^W/", "")
    if cleaned == target then
      return true
    end
  end
  return false
end

--- Check whether file is not modified via ETag or RFC 9110 If-Modified-Since.
--- When `allow_ims` is false (e.g. dynamic HTML injection or post-`set_root` swap),
--- only `If-None-Match` can satisfy conditional validation.
--- @param req prelive.http.Request
--- @param stat uv.fs_stat.result
--- @param etag string
--- @param allow_ims boolean
--- @return boolean
local function is_file_not_modified(req, stat, etag, allow_ims)
  local if_none_match = req.headers:get("If-None-Match")
  if if_none_match then
    return etag_matches(if_none_match, etag)
  end

  if not allow_ims then
    return false
  end

  local if_modified_since = req.headers:get("If-Modified-Since")
  if if_modified_since then
    local ok, timestamp = pcall(date.from_rfc1123_GMT, if_modified_since)
    local sec = stat.mtime and stat.mtime.sec or 0
    if ok and type(timestamp) == "number" and sec <= timestamp then
      return true
    end
  end
  return false
end

--- @async
local function fs_stat_async(thread, filepath)
  vim.uv.fs_stat(filepath, function(err, stat)
    coroutine.resume(thread, stat, err)
  end)
  return coroutine.yield() --- @type uv.fs_stat.result?
end

--- @async
local function fs_fstat_async(thread, fd)
  vim.uv.fs_fstat(fd, function(err, stat)
    coroutine.resume(thread, stat, err)
  end)
  return coroutine.yield() --- @type uv.fs_stat.result?
end

--- @async
local function fs_realpath_async(thread, filepath)
  vim.uv.fs_realpath(filepath, function(err, realpath)
    coroutine.resume(thread, realpath, err)
  end)
  return coroutine.yield() --- @type string?
end

--- @async
local function read_file_async(thread, fd, size)
  if size == 0 then
    return ""
  end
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

--- @async
local function serve_static(path, real_root, prewrite, opts, req, res)
  local follow_symlinks = opts.follow_symlinks == true
  if not vim.startswith(req.path, path) then
    res:write_header(status.FORBIDDEN)
    return
  end

  -- Safe prefix slice (avoids Lua pattern special-char issues in path)
  local requested_path = "/" .. req.path:sub(#path + 1)
  local candidate = util.normalize_dir(vim.fs.joinpath(real_root, requested_path))

  -- Lexical boundary check (prevents sibling prefix bypass like /site -> /site_secret)
  if not util.relative_path(candidate, real_root, true) then
    res:write_header(status.FORBIDDEN)
    return
  end

  local thread = coroutine.running()

  -- Resolve realpath to block symlink escapes outside rootdir
  local file = candidate
  if not follow_symlinks then
    local real_file = fs_realpath_async(thread, candidate)
    if not real_file then
      res:write_header(status.NOT_FOUND)
      return
    end
    real_file = util.normalize_dir(real_file)
    if not util.relative_path(real_file, real_root, true) then
      res:write_header(status.FORBIDDEN)
      return
    end
    file = real_file
  end

  local stat = fs_stat_async(thread, file)
  if not stat then
    res:write_header(status.NOT_FOUND)
    return
  end

  if stat.type == "directory" then
    if not vim.endswith(req.path, "/") then
      local loc = util.encode_url_path(req.path) .. "/" .. (req.query ~= "" and ("?" .. req.query) or "")
      res.headers:set("Location", loc)
      res:write_header(status.FOUND)
      return
    end

    local index_file
    for i = 1, #INDEX_FILES do
      local idx_path = vim.fs.joinpath(file, INDEX_FILES[i])
      local idx_stat = fs_stat_async(thread, idx_path)
      if idx_stat and idx_stat.type == "file" then
        if not follow_symlinks then
          local real_idx = fs_realpath_async(thread, idx_path)
          if real_idx and util.relative_path(real_idx, real_root, true) then
            index_file = util.normalize_dir(real_idx)
            stat = idx_stat
            break
          end
        else
          index_file = idx_path
          stat = idx_stat
          break
        end
      end
    end

    if index_file then
      file = index_file
      req._resolved_file = file
    else
      local body = render_directory(file, requested_path)
      res.headers:set("Content-Type", "text/html; charset=utf-8")
      res.headers:set("Cache-Control", "no-cache")
      if req.method == "HEAD" then
        res.headers:set("Content-Length", tostring(#body))
        res:write_header(status.OK)
      else
        res:write(body)
      end
      return
    end
  end

  if stat.type ~= "file" then
    res:write_header(status.FORBIDDEN)
    return
  end

  -- Open handle first, derive metadata via fstat(fd), and verify post-open containment
  vim.uv.fs_open(file, "r", 438, function(err, fd)
    coroutine.resume(thread, fd, err)
  end)
  local fd = coroutine.yield() --- @type integer?
  if type(fd) ~= "number" then
    res:write_header(status.NOT_FOUND)
    return
  end

  local fstat = fs_fstat_async(thread, fd)
  if not fstat or fstat.type ~= "file" then
    vim.uv.fs_close(fd, function() end)
    res:write_header(status.FORBIDDEN)
    return
  end

  if not follow_symlinks then
    local post_real = fs_realpath_async(thread, file)
    local post_stat = post_real and fs_stat_async(thread, post_real) or nil
    if
      not post_real
      or not util.relative_path(util.normalize_dir(post_real), real_root, true)
      or (post_stat and fstat.ino and post_stat.ino and (post_stat.ino ~= fstat.ino or post_stat.dev ~= fstat.dev))
    then
      vim.uv.fs_close(fd, function() end)
      res:write_header(status.FORBIDDEN)
      return
    end
  end

  req._resolved_file = file

  local ext = util.get_extension(file)
  local mime_type = mime.from_extension(ext, "text/plain")
  local etag_salt = opts.get_etag_salt and opts.get_etag_salt(req, file, mime_type) or nil
  local etag = make_etag(fstat, etag_salt)
  local last_modified = date.to_rfc1123_GMT(fstat.mtime and fstat.mtime.sec or 0)
  res.headers:set("ETag", etag)
  res.headers:set("Last-Modified", last_modified)
  res.headers:set("Cache-Control", "no-cache")

  local allow_ims = etag_salt == nil or etag_salt == ""
  if is_file_not_modified(req, fstat, etag, allow_ims) then
    vim.uv.fs_close(fd, function() end)
    res:write_header(status.NOT_MODIFIED)
    return
  end

  res.headers:set("Content-Type", mime_type)

  -- Skip disk read for HEAD requests when prewrite will not modify this content type
  local skip_prewrite_head = not prewrite or (opts.prewrite_html_only and not vim.startswith(mime_type, "text/html"))
  if req.method == "HEAD" and skip_prewrite_head then
    vim.uv.fs_close(fd, function() end)
    res.headers:set("Content-Length", tostring(fstat.size))
    res:write_header(status.OK)
    return
  end

  local data = read_file_async(thread, fd, fstat.size)
  vim.uv.fs_close(fd, function() end)
  if type(data) ~= "string" then
    res:write_header(status.INTERNAL_SERVER_ERROR)
    return
  end

  if prewrite then
    data = prewrite(res, file, data)
  end
  res.headers:set("Content-Length", tostring(#data))

  if req.method == "HEAD" then
    res:write_header(status.OK)
  else
    res:write(data)
  end
end

--- A middleware that serves static files safely and efficiently.
--- @param path string
--- @param rootdir string | fun(): string
--- @param prewrite? prelive.http.middleware.static_prewrite
--- @param opts? { follow_symlinks?: boolean, get_etag_salt?: fun(req: prelive.http.Request, file: string, mime_type: string): string?, prewrite_html_only?: boolean }
--- @return prelive.http.MiddlewareHandler
return function(path, rootdir, prewrite, opts)
  util.validate("path", path, "string", false)
  util.validate("rootdir", rootdir, function(v)
    return type(v) == "string" or type(v) == "function"
  end, false, "string or function")
  util.validate("prewrite", prewrite, "function", true, "prelive.http.middleware.static_prewrite")

  local resolved_opts = opts or {}
  local static_real_root = type(rootdir) == "string"
      and util.normalize_dir(vim.uv.fs_realpath(vim.fs.normalize(rootdir)) or rootdir)
    or nil
  local cached_raw_root, cached_real_root

  local function get_real_root()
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

  --- @async
  return function(req, res, donext)
    if req.method ~= "GET" and req.method ~= "HEAD" then
      res.headers:set("Allow", "GET, HEAD")
      res:write_header(status.METHOD_NOT_ALLOWED)
    else
      local real_root = req._root_snapshot or get_real_root()
      if not real_root then
        res:write_header(status.NOT_FOUND)
      else
        serve_static(path, real_root, prewrite, resolved_opts, req, res)
      end
    end

    if not res:header_written() then
      donext(req, res)
    end
  end
end

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
