local util = require("prelive.util")

local M = {}

local ok_log_dir, log_dir = pcall(vim.fn.stdpath, "log")
M.LOG_FILE_PATH = vim.fs.joinpath(ok_log_dir and log_dir or vim.fn.stdpath("cache"), "prelive.log")

local LOOPBACK_HOSTS = {
  ["127.0.0.1"] = true,
  ["::1"] = true,
  ["[::1]"] = true,
  ["localhost"] = true,
}

function M.is_loopback(host)
  return LOOPBACK_HOSTS[host:lower()] == true
end

--- Host used when a non-loopback host is configured without `security.allow_remote`.
local FALLBACK_HOST = "127.0.0.1"

--- @class prelive.Config
M.defaults = {
  --- @class prelive.Config.Server
  server = {
    --- The host to bind the server to.
    --- It is strongly recommended not to expose it to the external network.
    host = "127.0.0.1",

    --- The port to bind the server to.
    --- If the value is 0, the server will bind to a random port.
    port = 2255,
  },

  --- @class prelive.Config.Http
  http = {
    --- Maximum number of pending connections.
    --- @type integer
    tcp_max_backlog = 128,

    --- TCP recv buffer size in bytes.
    --- @type integer
    tcp_recv_buffer_size = 64 * 1024,

    --- Maximum concurrent client connections.
    --- @type integer
    max_connections = 64,

    --- Http `keep-alive` timeout in milliseconds.
    --- @type integer
    keep_alive_timeout = 60 * 1000,

    --- Request body size limit.
    --- @type integer
    max_body_size = 1024 * 1024 * 1,

    --- Request line size limit.
    --- @type integer
    max_request_line_size = 1024 * 4,

    --- Header field size limit (`key + value`).
    --- @type integer
    max_header_field_size = 1024 * 4,

    --- Max header count.
    --- @type integer
    max_header_num = 100,

    --- Max chunk-ext size limit for chunked body.
    --- @type integer
    max_chunk_ext_size = 1024 * 1,
  },

  --- @class prelive.Config.Markdown
  markdown = {
    --- Enable built-in Markdown preview rendering.
    --- @type boolean
    enabled = true,

    --- File extensions treated as Markdown (case-insensitive).
    --- @type string[]
    extensions = { "md", "markdown", "mkd" },

    --- Sync unsaved Neovim buffer edits to the preview in real time.
    --- @type boolean
    live_buffer_sync = true,

    --- Debounce interval (ms) for live buffer sync updates.
    --- @type integer
    live_sync_debounce = 80,

    --- Preview color theme: "auto" (prefers-color-scheme), "light", or "dark".
    --- @type "auto" | "light" | "dark"
    theme = "auto",

    --- "safe" renders common tags and filters attributes. false escapes all HTML.
    --- Use true only for trusted Markdown to pass raw HTML through.
    --- @type boolean | "safe"
    allow_raw_html = "safe",

    --- Allow remote https: images in Markdown preview CSP.
    --- @type boolean
    allow_remote_images = true,

    --- Synchronize browser scroll position with Neovim cursor line.
    --- @type boolean
    sync_scroll = true,

    --- Enable offline Tree-sitter syntax highlighting for fenced code blocks.
    --- @type boolean
    highlight = true,

    --- Mermaid diagram preview settings for ```mermaid fenced code blocks.
    mermaid = {
      --- Enable Mermaid diagram rendering.
      --- @type boolean
      enabled = true,

      --- Follow the preview theme or choose a fixed Mermaid theme.
      --- @type "auto" | "default" | "dark" | "forest" | "neutral" | "base"
      theme = "auto",

      --- Optional HTTPS URL or local file path to `mermaid.min.js`. UNC paths are unsupported.
      --- When nil (default), serves the bundled offline Mermaid v11.17.2 from `/__prelive/mermaid.min.js`.
      --- @type string?
      src = nil,
    },
  },

  --- @class prelive.Config.PlantumlJs
  --- @field src? string
  --- @field stdlib_base? string
  --- @field allow_local_include boolean

  --- @class prelive.Config.PlantumlCli
  --- @field cmd string[]
  --- @field dark_args string[]
  --- @field timeout_ms integer

  --- @class prelive.Config.PlantumlServer
  --- @field url? string
  --- @field timeout_ms integer

  --- @class prelive.Config.Plantuml
  plantuml = {
    --- Enable built-in PlantUML preview rendering.
    --- @type boolean
    enabled = true,

    --- File extensions treated as PlantUML (case-insensitive).
    --- @type string[]
    extensions = { "pu", "puml", "plantuml", "iuml" },

    --- Sync unsaved Neovim buffer edits to the preview in real time.
    --- @type boolean
    live_buffer_sync = true,

    --- Debounce interval (ms) for live buffer sync updates.
    --- @type integer
    live_sync_debounce = 150,

    --- Preview color theme: "auto" (prefers-color-scheme), "light", or "dark".
    --- @type "auto" | "light" | "dark"
    theme = "auto",

    --- Maximum SVG dimension in pixels for browser rendering (0 disables the check).
    --- @type integer
    max_svg_size = 8192,

    --- Rendering backend: "js" (browser @plantuml/core), "cli", or "server".
    --- @type "js" | "cli" | "server"
    backend = "js",

    --- Settings for `backend = "js"`.
    js = {
      --- Optional HTTPS base URL or local directory path containing `@plantuml/core` assets.
      --- UNC paths are unsupported. When nil (default), serves bundled offline `@plantuml/core`.
      --- @type string?
      src = nil,

      --- Optional HTTPS base URL or local directory path for PlantUML standard library bundles.
      --- When nil (default), external stdlib fetches are disabled for offline safety.
      --- @type string?
      stdlib_base = nil,

      --- Allow resolving local `!include` directives within the served directory.
      --- @type boolean
      allow_local_include = true,
    },

    --- Settings for `backend = "cli"`.
    cli = {
      --- Command and arguments to render SVG from stdin (executed without a shell).
      --- @type string[]
      cmd = { "plantuml", "-tsvg", "-pipe", "-charset", "UTF-8" },

      --- Extra arguments appended when dark theme is active.
      --- @type string[]
      dark_args = { "-darkmode" },

      --- Command execution timeout in milliseconds.
      --- @type integer
      timeout_ms = 10000,
    },

    --- Settings for `backend = "server"`.
    server = {
      --- Base URL of a PlantUML server (explicit opt-in required; nil by default).
      --- @type string?
      url = nil,

      --- HTTP request timeout in milliseconds.
      --- @type integer
      timeout_ms = 10000,
    },
  },

  --- @class prelive.Config.Security
  security = {
    --- Allow binding to non-loopback hosts (e.g. "0.0.0.0").
    --- @type boolean
    allow_remote = false,

    --- Also share unsaved Markdown edits and cursor events on non-loopback servers.
    --- Enable only when every client is trusted. This server has no authentication.
    --- @type boolean
    allow_remote_buffers = false,

    --- Enforce Host header allowlist (DNS rebinding protection).
    --- @type boolean
    validate_host = true,

    --- Allow serving symlinks that resolve outside the served root directory.
    --- @type boolean
    follow_symlinks = false,
  },

  --- @class prelive.Config.Watcher
  watcher = {
    --- Watch mode: "hybrid" (parent-dir fs_event + adaptive poll fallback) or "poll".
    --- @type "hybrid" | "poll"
    mode = "hybrid",

    --- Base/minimum polling interval in milliseconds.
    --- @type integer
    polling_interval = 150,

    --- Maximum adaptive polling interval in milliseconds.
    --- @type integer
    max_polling_interval = 1000,

    --- Debounce window in milliseconds for coalescing file updates.
    --- @type integer
    debounce_ms = 50,
  },

  --- @class prelive.Config.Log
  log = {
    --- The log levels to print. see `vim.log.levels`.
    print_level = vim.log.levels.WARN,

    --- The log levels to write to the log file. see `vim.log.levels`.
    file_level = vim.log.levels.DEBUG,

    --- The maximum size of the log file in bytes.
    --- If 0, it does not output.
    max_file_size = 1 * 1024 * 1024,

    --- The maximum number of log files to keep.
    max_backups = 3,
  },
}

--- @type prelive.Config?
local options

--- Validate merged configuration values.
--- @param cfg prelive.Config
local function validate_config(cfg)
  util.validate("server.host", cfg.server.host, "string", false)
  util.validate("server.port", cfg.server.port, function(v)
    return type(v) == "number" and v >= 0 and v <= 65535 and math.floor(v) == v
  end, false, "integer between 0 and 65535")

  util.validate("markdown", cfg.markdown, "table", false)
  util.validate("markdown.mermaid", cfg.markdown.mermaid, "table", false)
  util.validate("markdown.mermaid.enabled", cfg.markdown.mermaid.enabled, "boolean", false)
  util.validate("markdown.mermaid.src", cfg.markdown.mermaid.src, "string", true)
  util.validate("markdown.theme", cfg.markdown.theme, function(v)
    return v == "auto" or v == "light" or v == "dark"
  end, false, '"auto" | "light" | "dark"')
  local diagram_themes = { auto = true, default = true, dark = true, forest = true, neutral = true, base = true }
  util.validate("markdown.mermaid.theme", cfg.markdown.mermaid.theme, function(v)
    return diagram_themes[v] == true
  end, false, "a supported Mermaid theme or auto")
  util.validate("markdown.allow_raw_html", cfg.markdown.allow_raw_html, function(v)
    return type(v) == "boolean" or v == "safe"
  end, false, 'boolean | "safe"')
  util.validate("markdown.extensions", cfg.markdown.extensions, "table", false)

  local function is_non_neg_int(v)
    return type(v) == "number" and v >= 0 and math.floor(v) == v
  end
  util.validate("plantuml", cfg.plantuml, "table", false)
  util.validate("plantuml.enabled", cfg.plantuml.enabled, "boolean", false)
  util.validate("plantuml.extensions", cfg.plantuml.extensions, "table", false)
  util.validate("plantuml.live_buffer_sync", cfg.plantuml.live_buffer_sync, "boolean", false)
  util.validate(
    "plantuml.live_sync_debounce",
    cfg.plantuml.live_sync_debounce,
    is_non_neg_int,
    false,
    "non-negative integer"
  )
  util.validate("plantuml.theme", cfg.plantuml.theme, function(v)
    return v == "auto" or v == "light" or v == "dark"
  end, false, '"auto" | "light" | "dark"')
  util.validate("plantuml.max_svg_size", cfg.plantuml.max_svg_size, is_non_neg_int, false, "non-negative integer")
  util.validate("plantuml.backend", cfg.plantuml.backend, function(v)
    return v == "js" or v == "cli" or v == "server"
  end, false, '"js" | "cli" | "server"')

  util.validate("plantuml.js", cfg.plantuml.js, "table", false)
  util.validate("plantuml.js.src", cfg.plantuml.js.src, "string", true)
  util.validate("plantuml.js.stdlib_base", cfg.plantuml.js.stdlib_base, "string", true)
  util.validate("plantuml.js.allow_local_include", cfg.plantuml.js.allow_local_include, "boolean", false)

  util.validate("plantuml.cli", cfg.plantuml.cli, "table", false)
  util.validate("plantuml.cli.cmd", cfg.plantuml.cli.cmd, "table", false)
  util.validate("plantuml.cli.dark_args", cfg.plantuml.cli.dark_args, "table", false)
  util.validate("plantuml.cli.timeout_ms", cfg.plantuml.cli.timeout_ms, is_non_neg_int, false, "non-negative integer")

  util.validate("plantuml.server", cfg.plantuml.server, "table", false)
  util.validate("plantuml.server.url", cfg.plantuml.server.url, "string", true)
  util.validate(
    "plantuml.server.timeout_ms",
    cfg.plantuml.server.timeout_ms,
    is_non_neg_int,
    false,
    "non-negative integer"
  )

  util.validate("security.allow_remote_buffers", cfg.security.allow_remote_buffers, "boolean", false)
  if not cfg.security.allow_remote and not M.is_loopback(cfg.server.host) then
    -- Notify instead of raising, so users get a readable message rather than a
    -- Lua stack trace, and keep the plugin usable on a safe loopback address.
    vim.notify(
      string.format(
        "refusing to bind to non-loopback host '%s'; falling back to '%s' (set security.allow_remote = true to override)",
        cfg.server.host,
        FALLBACK_HOST
      ),
      vim.log.levels.WARN,
      { title = "prelive" }
    )
    cfg.server.host = FALLBACK_HOST
  end
end

--- Setup config.
--- @param opts? prelive.Config
function M.setup(opts)
  local merged = vim.tbl_deep_extend("force", {}, M.defaults, opts or {})
  validate_config(merged)
  options = merged

  local log = require("prelive.core.log")
  local logger = log.new_logger()
  logger.add_notify_handler(options.log.print_level, { title = "prelive" })
  logger.add_file_handler(options.log.file_level, {
    file_path = M.LOG_FILE_PATH,
    max_backups = options.log.max_backups,
    max_file_size = options.log.max_file_size,
  })
  log.set_default(logger)
end

--- Get config (non-mutating).
--- @param opts? prelive.Config
--- @return prelive.Config
function M.get(opts)
  if not options then
    M.setup()
  end
  if not opts then
    return options --[[@as prelive.Config]]
  end
  return vim.tbl_deep_extend("force", {}, options, opts)
end

return M

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
