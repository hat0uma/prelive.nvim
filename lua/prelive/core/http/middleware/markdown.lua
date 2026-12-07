local status = require("prelive.core.http.status")
local url = require("prelive.core.http.util.url")
local util = require("prelive.util")

local INDEX_FILES = { "index.html", "index.htm" }
local README_CANDIDATES = { "README.md", "readme.md", "Readme.md", "README.markdown" }

--- @class prelive.http.middleware.MarkdownOpts
--- @field provider fun(abs_path: string, mode: "full"|"fragment"|"raw", ctx: { path_prefix: string, directory_id: integer, request_path: string }): (string?, string?, string?)
--- @field directory_id integer
--- @field extensions? string[]
--- @field follow_symlinks? boolean
--- @field csp? string

--- @async
local function fs_stat_async(thread, filepath)
  vim.uv.fs_stat(filepath, function(_, stat)
    coroutine.resume(thread, stat)
  end)
  return coroutine.yield() --- @type uv.fs_stat.result?
end

--- @async
local function fs_realpath_async(thread, filepath)
  vim.uv.fs_realpath(filepath, function(_, realpath)
    coroutine.resume(thread, realpath)
  end)
  return coroutine.yield() --- @type string?
end

local function etag_matches(if_none_match, etag)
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

--- Markdown preview middleware placed upstream of `static`.
--- Serves `.md`/`.markdown` files (and directory `README.md` when `index.html` is absent)
--- with `?fragment=1` (DOM patch), `?raw=1` (raw source), `ETag`/304, `HEAD`, and strict CSP.
--- @param path string
--- @param rootdir string | fun(): string
--- @param opts prelive.http.middleware.MarkdownOpts
--- @return prelive.http.MiddlewareHandler
return function(path, rootdir, opts)
  local static_real_root = type(rootdir) == "string"
      and util.normalize_dir(vim.uv.fs_realpath(vim.fs.normalize(rootdir)) or rootdir)
    or nil
  local cached_raw_root, cached_real_root
  local follow_symlinks = opts.follow_symlinks == true
  local extensions = opts.extensions or { "md", "markdown", "mkd" }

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
      donext(req, res)
      return
    end

    if not vim.startswith(req.path, path) then
      donext(req, res)
      return
    end

    local real_root = req._root_snapshot or get_real_root()
    if not real_root then
      donext(req, res)
      return
    end

    local requested_path = "/" .. req.path:sub(#path + 1)
    local abs_path = util.normalize_dir(vim.fs.joinpath(real_root, requested_path))

    if not util.relative_path(abs_path, real_root, true) then
      res:write_header(status.FORBIDDEN)
      return
    end

    local thread = coroutine.running()
    local target_file = nil

    if util.is_markdown_file(abs_path, extensions) then
      if not follow_symlinks then
        local real_target = fs_realpath_async(thread, abs_path)
        if real_target then
          real_target = util.normalize_dir(real_target)
          if not util.relative_path(real_target, real_root, true) then
            res:write_header(status.FORBIDDEN)
            return
          end
          target_file = real_target
        else
          -- Might exist only in Neovim in-memory BufferStore (unsaved buffer)
          target_file = abs_path
        end
      else
        target_file = abs_path
      end
    else
      -- Check if directory has README.md (and no index.html)
      local stat = fs_stat_async(thread, abs_path)
      if stat and stat.type == "directory" then
        if not vim.endswith(req.path, "/") then
          local loc = util.encode_url_path(req.path) .. "/" .. (req.query ~= "" and ("?" .. req.query) or "")
          res.headers:set("Location", loc)
          res:write_header(status.FOUND)
          return
        end

        for i = 1, #INDEX_FILES do
          local st = fs_stat_async(thread, vim.fs.joinpath(abs_path, INDEX_FILES[i]))
          if st and st.type == "file" then
            donext(req, res)
            return
          end
        end

        for i = 1, #README_CANDIDATES do
          local candidate = vim.fs.joinpath(abs_path, README_CANDIDATES[i])
          local st = fs_stat_async(thread, candidate)
          if st and st.type == "file" then
            if not follow_symlinks then
              local real_readme = fs_realpath_async(thread, candidate)
              if real_readme and util.relative_path(real_readme, real_root, true) then
                target_file = util.normalize_dir(real_readme)
                break
              end
            else
              target_file = candidate
              break
            end
          end
        end
      end
    end

    if not target_file then
      donext(req, res)
      return
    end

    req._resolved_file = target_file
    local query = url.parse_query(req.query)
    local mode = "full"
    local content_type = "text/html; charset=utf-8"
    if query.raw == "1" then
      mode = "raw"
      content_type = "text/markdown; charset=utf-8"
    elseif query.fragment == "1" then
      mode = "fragment"
      content_type = "text/html; charset=utf-8"
    end

    local body, etag, err = opts.provider(target_file, mode, {
      path_prefix = path,
      directory_id = opts.directory_id,
      request_path = util.encode_url_path(req.path),
      root_dir = real_root,
      follow_symlinks = follow_symlinks,
    })

    if not body then
      res:write_header(
        err == "FORBIDDEN" and status.FORBIDDEN
          or (err == "NOT_FOUND" and status.NOT_FOUND or status.INTERNAL_SERVER_ERROR)
      )
      return
    end

    res.headers:set("Cache-Control", "no-cache")
    if mode == "fragment" then
      res.headers:set("X-Prelive-Fragment", "1")
    end
    if (mode == "full" or mode == "fragment") and opts.csp and opts.csp ~= "" then
      res.headers:set("Content-Security-Policy", opts.csp)
    end

    if etag then
      res.headers:set("ETag", etag)
      if etag_matches(req.headers:get("If-None-Match"), etag) then
        res:write_header(status.NOT_MODIFIED)
        return
      end
    end

    res.headers:set("Content-Type", content_type)
    res.headers:set("Content-Length", tostring(#body))
    if req.method == "HEAD" then
      res:write_header(status.OK)
    else
      res:write(body)
    end
  end
end

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
