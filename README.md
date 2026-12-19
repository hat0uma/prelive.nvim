# prelive.nvim

`prelive.nvim` is a simple luv-based development server with live reloading and built-in Markdown preview for Neovim.

![prelive](https://github.com/user-attachments/assets/bc9b5ee5-22c8-4137-93c1-f0d964b67c72)

## ✨ Features

- **Instant SSE live reloading**: Event-driven Server-Sent Events (`/events/{id}`) with multi-tab broadcast, automatic reconnect, and hybrid `fs_event`/adaptive polling file watcher.
- **Built-in offline Markdown (GFM) preview**: Pure-Lua GFM renderer with zero external dependencies (no Node.js or pandoc required), featuring:
  - Live unsaved buffer sync (`TextChanged`/`TextChangedI`) with zero-flicker DOM patching and scroll preservation.
  - Smooth cursor-line scroll sync (`CursorMoved`/`CursorMovedI` via `data-source-line`).
  - GitHub alerts (`NOTE`, `TIP`, `IMPORTANT`, `WARNING`, `CAUTION`) and angle-bracket URL links.
  - Embedded HTML including headings (h1–h6), collapsible details, summaries, keyboard keys, aligned paragraphs, images and tables.
  - Offline Tree-sitter syntax highlighting for fenced code blocks (automatically uses installed Neovim parsers) and Mermaid diagram preview (`securityLevel: "strict"`, theme-synced, bundled Mermaid v11.17.2 for 100% offline rendering).
  - Use Source to inspect a diagram and Copy to copy its Mermaid text. Click a Mermaid diagram or press Enter to open it at full size. Use the wheel or buttons to zoom, drag to pan, Fit to see the entire diagram, and Esc to close. Save the diagram as SVG or PNG from the viewer.
  - Browser UI theme toggle (**Auto / Light / Dark**, persisted in `localStorage`) and hover **Copy** button on code blocks.
  - Automatic `README.md` rendering when `index.html` is absent, plus `?raw=1` and `?fragment=1` endpoints.
- **Built-in offline PlantUML preview (`.pu` / `.puml` / `.plantuml` / `.iuml`)**:
  - Powered by bundled offline `@plantuml/core` (TeaVM + Viz.js, MIT) with zero external dependencies (no Java or PlantUML server required), while supporting switching to custom local/HTTPS `@plantuml/core` assets (`plantuml.js.src`) and extensible `backend` configuration.
  - Live unsaved buffer sync (`TextChanged`/`TextChangedI`), local `!include` resolution within the served root, interactive pan/zoom/Fit canvas, SVG/PNG export, Auto/Light/Dark theme sync, Source/Copy controls, and error banners that preserve the last valid diagram while editing.
- **Asynchronous & non-blocking**: Implemented in Lua using `vim.uv`, keeping Neovim's UI responsive.
- **Security hardened by default**: Loopback-only binding, DNS rebinding `Host` validation, strict CSP and security headers, symlink/path-traversal protection, and XSS-safe Markdown escaping.
- **Plugin-friendly Lua API**: Easy integration with other Neovim plugins and workflows.

> [!IMPORTANT]
> For security reasons, it is recommended to use this plugin only in a trusted environment.

## ⚡ Requirements

- Neovim v0.10.1 or later

## 📦 Installation

Install the plugin using your favorite package manager:

lazy.nvim:

```lua
{
  "hat0uma/prelive.nvim",
  opts = {},
  cmd = {
    "PreLiveGo",
    "PreLiveReload",
    "PreLiveStatus",
    "PreLiveClose",
    "PreLiveCloseAll",
    "PreLiveLog",
  },
}
```

vim-plug:

```vim
Plug 'hat0uma/prelive.nvim'
lua require('prelive').setup {}
```

## 🛠️ Configuration

The `setup` function accepts a table with the following options:

```lua
require('prelive').setup {
  server = {
    --- The host to bind the server to.
    --- Non-loopback hosts fall back to "127.0.0.1" (with a warning) unless `security.allow_remote = true`.
    host = "127.0.0.1",

    --- The port to bind the server to.
    --- If the value is 0, the server will bind to a random port.
    port = 2255,
  },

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

    --- HTTP keep-alive timeout in milliseconds.
    --- @type integer
    keep_alive_timeout = 60 * 1000,

    --- Request body size limit (returns 413 Payload Too Large when exceeded).
    --- @type integer
    max_body_size = 1024 * 1024 * 1,

    --- Request line size limit (returns 414 URI Too Long when exceeded).
    --- @type integer
    max_request_line_size = 1024 * 4,

    --- Header field size limit (`key + value`, returns 431 when exceeded).
    --- @type integer
    max_header_field_size = 1024 * 4,

    --- Max header count (returns 431 when exceeded).
    --- @type integer
    max_header_num = 100,

    --- Max chunk-ext size limit for chunked body (returns 400 when exceeded).
    --- @type integer
    max_chunk_ext_size = 1024 * 1,
  },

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

    --- Initial preview color theme: "auto" (prefers-color-scheme), "light", or "dark".
    --- Can also be switched from the browser UI toggle.
    --- @type "auto" | "light" | "dark"
    theme = "auto",

    --- "safe" renders common tags and filters attributes. false escapes all HTML.
    --- Use true only for trusted Markdown to pass raw HTML through.
    --- @type boolean | "safe"
    allow_raw_html = "safe",

    --- Allow remote `https:` images in the Markdown preview CSP.
    --- @type boolean
    allow_remote_images = true,

    --- Synchronize browser scroll position with the Neovim cursor line.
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
      --- When nil (default), serves bundled offline Mermaid v11.17.2 (MIT).
      --- @type string?
      src = nil,
    },
  },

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

    --- Initial preview color theme: "auto" (prefers-color-scheme), "light", or "dark".
    --- @type "auto" | "light" | "dark"
    theme = "auto",

    --- Maximum SVG dimension in pixels for browser rendering (0 disables the check).
    --- @type integer
    max_svg_size = 8192,

    --- Rendering backend: "js" (default, browser @plantuml/core), "cli", or "server".
    --- @type "js" | "cli" | "server"
    backend = "js",

    js = {
      --- Optional HTTPS base URL or local directory path containing `@plantuml/core` assets.
      --- UNC paths are unsupported. When nil (default), serves bundled offline `@plantuml/core` (MIT).
      --- @type string?
      src = nil,

      --- Optional HTTPS base URL or local directory path for PlantUML standard library bundles.
      --- When nil (default), external stdlib fetches are disabled.
      --- @type string?
      stdlib_base = nil,

      --- Resolve local `!include` files inside the served directory.
      --- @type boolean
      allow_local_include = true,
    },
  },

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
```

## 🚀 Usage

### Commands

- `:PreLiveGo [dir] [file]`: Start the server and open the specified directory or file (`.html`, `.md`, `.markdown`, `.pu`, `.puml`, etc.) via `vim.ui.open()`. With 0 arguments, previews the current buffer (serving cwd if inside cwd, or the file's parent directory). With 1 file argument, automatically serves its parent directory and opens the file.
- `:PreLiveReload [dir]`: Force reload a served directory (defaults to cwd).
- `:PreLiveStatus`: Show the status of the served directories and open one via `vim.ui.open()`.
- `:PreLiveClose`: Select a directory to stop serving.
- `:PreLiveCloseAll`: Stop serving all directories.
- `:PreLiveLog`: Open the log file in a new tab.

### Example

Preview the current buffer (HTML or Markdown):

```vim
:PreLiveGo
```

Start the server and serve a specific directory or file:

```vim
:PreLiveGo ./folder
:PreLiveGo ./docs/README.md
:PreLiveGo ./folder file.html
```

### Lua API

The following functions are available for use in Lua:

```lua
local prelive = require('prelive')

-- Start the server and open the specified file in the browser.
-- Returns the opened preview URL (or nil on failure).
local opts = {
  watch = true,
  open = true,
  bufnr = vim.api.nvim_get_current_buf(), -- Optional buffer to attach.
  reload_mode = "full", -- Use "morph" for in-place static HTML updates.
  morph_selector = "body", -- CSS selector to patch in morph mode.
  security = { -- Per-directory overrides for static responses.
    allow_same_origin_frame = false, -- Allow same-origin framing if true.
    allow_svg_object = false, -- Allow same-origin objects, including SVG.
  },
}
local url = prelive.go(dir, file, opts)

-- Preview a Neovim buffer directly (0 or nil for current buffer).
prelive.preview_buffer(0)

-- Show the status of the served directories and open one via `vim.ui.open()`.
prelive.status()

-- Force reload the served directory (defaults to cwd when omitted).
prelive.reload(dir)

-- Send an SSE event to clients of dir (nil uses the current directory).
-- Data can be a string or a JSON-encodable table. Static HTML previews
-- handle "anchor" and "navigate". Custom events need a client listener.
local sent = prelive.broadcast(dir, "anchor", { anchor = "intro" })
prelive.broadcast(dir, "navigate", { path = "guide.html", anchor = "setup" })

-- Switch to another existing directory without changing the preview URL.
-- Keep using the original dir as the key. Set reload = true to notify
-- clients immediately (default false). Both APIs return a boolean.
local switched = prelive.set_root(dir, new_dir, { reload = true })

-- Select a directory to stop serving (using `vim.ui.select`).
prelive.select_close()

-- Stop serving the specified directory. If no arguments are provided, stops all.
prelive.close()

-- Open the log file in a new tab.
prelive.open_log()
```


> **Note (`reload_mode = "morph"`)**: Morph mode patches `morph_selector` and `document.title` without a full reload, and automatically falls back to a full reload if `<head>` inline `<style>` content or stylesheet/script URLs change. Because content changes inside external CSS/JS files with unchanged URLs cannot be detected, use `reload_mode = "full"` when editing external CSS/JS files.

## 🤝 Contributing

Contributions are welcome! Please open an issue or submit a pull request on GitHub.

To run the test suite locally without external plugins:

```sh
nvim --headless --clean -u NONE -c "luafile tests/runner.lua"
```

Run the Markdown client tests with Node.js. The browser test also requires Chrome and Neovim on the test machine. It starts a temporary loopback server and checks diagram navigation, live edits and file recovery.

```sh
node tests/client_js_test.mjs
npm ci --prefix tests/browser --ignore-scripts
node tests/browser/preview.mjs
npx --prefix tests/browser --no-install playwright-core install firefox webkit
node tests/browser/preview.mjs firefox
node tests/browser/preview.mjs webkit
```

The Chrome run includes a rapid-edit test with 51 diagrams and 1,000 paragraphs. Set `PRELIVE_STRESS_SECONDS=300` before running it to sample the JavaScript and Lua heaps after garbage collection for five minutes. These measurements exclude native memory and GPU allocations.
