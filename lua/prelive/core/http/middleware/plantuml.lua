local fs_util = require("prelive.core.http.util.fs")
local status = require("prelive.core.http.status")
local url = require("prelive.core.http.util.url")
local util = require("prelive.util")

--- @class prelive.http.middleware.PlantumlOpts
--- @field provider fun(abs_path: string, mode: "full"|"raw"|"svg", ctx: table): (string?, string?, string?, string?)
--- @field directory_id integer
--- @field extensions? string[]
--- @field follow_symlinks? boolean
--- @field csp? string

local ERROR_STATUS_MAP = {
  FORBIDDEN = status.FORBIDDEN,
  NOT_FOUND = status.NOT_FOUND,
  BAD_REQUEST = status.BAD_REQUEST,
  NOT_IMPLEMENTED = status.NOT_IMPLEMENTED,
}

--- PlantUML preview middleware placed upstream of `static`.
--- Serves `.pu`/`.puml`/`.plantuml`/`.iuml` files with `?raw=1`, `?render=svg`,
--- `ETag`/304, `HEAD`, symlink containment, and strict CSP.
--- @param path string
--- @param rootdir string | fun(): string
--- @param opts prelive.http.middleware.PlantumlOpts
--- @return prelive.http.MiddlewareHandler
return function(path, rootdir, opts)
  local get_real_root = fs_util.make_root_resolver(rootdir)
  local follow_symlinks = opts.follow_symlinks == true
  local extensions = opts.extensions or util.DEFAULT_PLANTUML_EXTENSIONS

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

    if not util.is_plantuml_file(abs_path, extensions) then
      donext(req, res)
      return
    end

    local target_file
    if not follow_symlinks then
      local real_target = fs_util.realpath_async(abs_path)
      if real_target then
        real_target = util.normalize_dir(real_target)
        if not util.relative_path(real_target, real_root, true) then
          res:write_header(status.FORBIDDEN)
          return
        end
        target_file = real_target
      else
        -- Might exist only in Neovim in-memory buffer store (unsaved buffer)
        target_file = abs_path
      end
    else
      target_file = abs_path
    end

    local query = url.parse_query(req.query)
    local mode = "full"
    local content_type = "text/html; charset=utf-8"
    if query.raw == "1" then
      mode = "raw"
      content_type = "text/plain; charset=utf-8"
    elseif query.render == "svg" then
      mode = "svg"
      content_type = "image/svg+xml; charset=utf-8"
    end

    local body, etag, err_code, err_msg = opts.provider(target_file, mode, {
      path_prefix = path,
      directory_id = opts.directory_id,
      request_path = util.encode_url_path(req.path),
      root_dir = real_root,
      follow_symlinks = follow_symlinks,
      generation = req._generation,
      dark = query.dark == "1",
    })

    if not body then
      local code = ERROR_STATUS_MAP[err_code] or status.INTERNAL_SERVER_ERROR
      if err_msg and req.method ~= "HEAD" then
        res.headers:set("Content-Type", "text/plain; charset=utf-8")
        res.headers:set("Cache-Control", "no-store")
        res:write(err_msg, nil, code)
      else
        res:write_header(code)
      end
      return
    end

    req._resolved_file = target_file

    res.headers:set("Cache-Control", "no-store")
    if mode == "raw" then
      res.headers:set("X-Prelive-Plantuml-Raw", "1")
    elseif mode == "svg" then
      res.headers:set("X-Prelive-Plantuml-Svg", "1")
    end
    if mode == "full" and opts.csp and opts.csp ~= "" then
      res.headers:set("Content-Security-Policy", opts.csp)
    end

    if etag then
      res.headers:set("ETag", etag)
      if fs_util.etag_matches(req.headers:get("If-None-Match"), etag) then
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
