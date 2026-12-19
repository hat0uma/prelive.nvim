--- @diagnostic disable: await-in-sync
local PreLiveServer = require("prelive.server")
local config = require("prelive.config")

local function http_request(port, raw_req)
  local client = vim.uv.new_tcp()
  local buf = ""
  local done = false

  client:connect("127.0.0.1", port, function(err)
    if err then
      done = true
      return
    end
    client:read_start(function(rerr, chunk)
      if rerr or not chunk then
        done = true
        return
      end
      buf = buf .. chunk
    end)
    client:write(raw_req)
  end)

  vim.wait(3000, function()
    return done
  end, 10)
  if not client:is_closing() then
    client:close()
  end
  return buf
end

describe("PreLiveServer E2E integration (Markdown, SSE, Security)", function()
  local tmp_dir, server, port, dir_id

  before_each(function()
    tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    vim.fn.writefile(
      { "# Hello World", "", "- [x] Done", "", "![ok](./img.png)" },
      vim.fs.joinpath(tmp_dir, "README.md")
    )

    local cfg = vim.deepcopy(config.defaults)
    cfg.markdown.live_buffer_sync = false
    server = PreLiveServer:new("127.0.0.1", 0, cfg)
    assert.is_true(server:start_serve())
    port = server._instance:get_bound_port()
    local url = assert(server:add_directory(tmp_dir, false))
    dir_id = url:match("/static/(%d+)/")
  end)

  after_each(function()
    if server then
      server:close()
    end
    vim.fn.delete(tmp_dir, "rf")
  end)

  it("should render README.md on directory root, ?fragment=1, and ?raw=1 with security headers", function()
    local full_res = http_request(
      port,
      ("GET /static/%s/ HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id, port)
    )
    assert.is_truthy(full_res:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(full_res:find("X-Content-Type-Options: nosniff", 1, true))
    assert.is_truthy(full_res:find("Content-Security-Policy:", 1, true))
    assert.is_truthy(full_res:find('<h1 id="hello-world" data-source-line="1">Hello World</h1>', 1, true))
    assert.is_truthy(full_res:find("/__prelive/md.js", 1, true))

    local frag_res = http_request(
      port,
      ("GET /static/%s/README.md?fragment=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
        dir_id,
        port
      )
    )
    assert.is_truthy(frag_res:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(frag_res:find('<h1 id="hello-world"', 1, true))
    assert.is_nil(frag_res:find("<!DOCTYPE html>", 1, true))

    local raw_res = http_request(
      port,
      ("GET /static/%s/README.md?raw=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
        dir_id,
        port
      )
    )
    assert.is_truthy(raw_res:find("HTTP/1.1 200", 1, true))
    for _, response in ipairs({ full_res, frag_res, raw_res }) do
      assert.is_truthy(response:find("Cache-Control: no-store", 1, true))
    end
    assert.is_truthy(raw_res:find("text/markdown", 1, true))
    assert.is_truthy(raw_res:find("# Hello World", 1, true))
  end)

  it("should reject DNS rebinding with invalid Host header (403 Forbidden)", function()
    local res = http_request(
      port,
      ("GET /static/%s/ HTTP/1.1\r\nHost: evil.attacker.example:%d\r\nConnection: close\r\n\r\n"):format(dir_id, port)
    )
    assert.is_truthy(res:find("HTTP/1.1 403", 1, true))
  end)

  it("should broadcast SSE reload events to multiple tabs simultaneously", function()
    local sse_req = table.concat({
      ("GET /events/%s?gen=0 HTTP/1.1"):format(dir_id),
      ("Host: 127.0.0.1:%d"):format(port),
      "Accept: text/event-stream",
      "",
      "",
    }, "\r\n")

    local tab1_buf, tab2_buf = "", ""
    local c1, c2 = vim.uv.new_tcp(), vim.uv.new_tcp()
    local c1_ready, c2_ready = false, false

    local function open_sse(sock, on_chunk)
      sock:connect("127.0.0.1", port, function(err)
        assert(not err, err)
        sock:read_start(function(_, chunk)
          if chunk then
            on_chunk(chunk)
          end
        end)
        sock:write(sse_req)
      end)
    end

    open_sse(c1, function(c)
      tab1_buf = tab1_buf .. c
      if tab1_buf:find("text/event-stream", 1, true) then
        c1_ready = true
      end
    end)
    open_sse(c2, function(c)
      tab2_buf = tab2_buf .. c
      if tab2_buf:find("text/event-stream", 1, true) then
        c2_ready = true
      end
    end)

    assert.is_true(vim.wait(2000, function()
      return c1_ready and c2_ready
    end, 10))

    server:notify_update(tmp_dir)

    local both_received = vim.wait(2000, function()
      return tab1_buf:find("event: reload", 1, true) ~= nil and tab2_buf:find("event: reload", 1, true) ~= nil
    end, 10)

    if not c1:is_closing() then
      c1:close()
    end
    if not c2:is_closing() then
      c2:close()
    end

    assert.is_true(both_received, "expected both tabs to receive SSE reload event")
  end)
end)

describe("PreLive generic primitive extensions (morph, broadcast, set_root, dir security)", function()
  local prelive = require("prelive")
  local root_a, root_b, root_default

  before_each(function()
    root_a = vim.fn.tempname()
    root_b = vim.fn.tempname()
    root_default = vim.fn.tempname()
    vim.fn.mkdir(root_a, "p")
    vim.fn.mkdir(root_b, "p")
    vim.fn.mkdir(root_default, "p")

    vim.fn.writefile({
      "<!DOCTYPE html>",
      "<html><head><title>Doc A</title></head>",
      '<body><div id="doc-content"><p>Version A</p></div></body></html>',
    }, vim.fs.joinpath(root_a, "index.html"))

    vim.fn.writefile({
      "<!DOCTYPE html>",
      "<html><head><title>Doc B</title></head>",
      '<body><div id="doc-content"><p>Version B</p></div></body></html>',
    }, vim.fs.joinpath(root_b, "index.html"))

    vim.fn.writefile({
      "<!DOCTYPE html>",
      "<html><head><title>Default</title></head><body><p>Default</p></body></html>",
    }, vim.fs.joinpath(root_default, "index.html"))

    prelive.setup({
      server = { host = "127.0.0.1", port = 0 },
      markdown = { live_buffer_sync = false },
    })
  end)

  after_each(function()
    pcall(prelive.close)
    vim.fn.delete(root_a, "rf")
    vim.fn.delete(root_b, "rf")
    vim.fn.delete(root_default, "rf")
  end)

  it(
    "should inject morph attributes, escape selector, apply per-dir security headers, swap root, and broadcast SSE",
    function()
      local url_a = assert(prelive.go(root_a, "index.html", {
        open = false,
        watch = false,
        reload_mode = "morph",
        morph_selector = "#doc-content",
        security = {
          allow_svg_object = true,
          allow_same_origin_frame = true,
        },
      }))

      local url_default = assert(prelive.go(root_default, "index.html", {
        open = false,
        watch = false,
      }))

      local port = assert(prelive._server._instance:get_bound_port())
      local dir_id_a = assert(url_a:match("/static/(%d+)/"))
      local dir_id_def = assert(url_default:match("/static/(%d+)/"))

      -- 1. Check morph script attributes and relaxed per-directory security headers
      local res_a = http_request(
        port,
        ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id_a, port)
      )
      assert.is_truthy(res_a:find("HTTP/1.1 200", 1, true))
      assert.is_truthy(res_a:find("X-Frame-Options: SAMEORIGIN", 1, true))
      assert.is_truthy(res_a:find("Content-Security-Policy: frame-ancestors 'self'; object-src 'self'", 1, true))
      assert.is_truthy(
        res_a:find(
          ('<script src="/__prelive/reload.js" data-dir-id="%s" data-gen="0" data-reload-mode="morph" data-morph-selector="#doc-content" defer></script>'):format(
            dir_id_a
          ),
          1,
          true
        )
      )
      assert.is_truthy(res_a:find("Version A", 1, true))

      -- 2. Check default directory retains strict security headers and default reload attributes
      local res_def = http_request(
        port,
        ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
          dir_id_def,
          port
        )
      )
      assert.is_truthy(res_def:find("HTTP/1.1 200", 1, true))
      assert.is_truthy(res_def:find("X-Frame-Options: DENY", 1, true))
      assert.is_truthy(res_def:find("Content-Security-Policy: frame-ancestors 'none'; object-src 'none'", 1, true))
      assert.is_truthy(res_def:find('data-reload-mode="full" data-morph-selector="body"', 1, true))

      -- 3. Check attribute escaping for data-morph-selector
      local entry_a = prelive._server._dirs[tonumber(dir_id_a)]
      entry_a.morph_selector = 'div[data-x="a&b"]'
      local res_esc = http_request(
        port,
        ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id_a, port)
      )
      assert.is_truthy(res_esc:find('data-morph-selector="div[data-x=&quot;a&amp;b&quot;]"', 1, true))
      entry_a.morph_selector = "#doc-content"

      -- 4. Open SSE connection and verify set_root (with reload) and broadcast (table & string)
      local sse_buf = ""
      local sse_ready = false
      local sock = vim.uv.new_tcp()
      sock:connect("127.0.0.1", port, function(err)
        assert(not err, err)
        sock:read_start(function(_, chunk)
          if chunk then
            sse_buf = sse_buf .. chunk
            if sse_buf:find("text/event-stream", 1, true) then
              sse_ready = true
            end
          end
        end)
        sock:write(table.concat({
          ("GET /events/%s?gen=0 HTTP/1.1"):format(dir_id_a),
          ("Host: 127.0.0.1:%d"):format(port),
          "Accept: text/event-stream",
          "",
          "",
        }, "\r\n"))
      end)

      assert.is_true(vim.wait(2000, function()
        return sse_ready
      end, 10))

      -- 4a. Atomic set_root swap + reload event
      assert.is_true(prelive.set_root(root_a, root_b, { reload = true }))

      local res_b = http_request(
        port,
        ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id_a, port)
      )
      assert.is_truthy(res_b:find("HTTP/1.1 200", 1, true))
      assert.is_truthy(res_b:find("Version B", 1, true))
      assert.is_nil(res_b:find("Version A", 1, true))

      assert.is_true(vim.wait(2000, function()
        return sse_buf:find("event: reload", 1, true) ~= nil
      end, 10))

      -- 4b. Broadcast navigate (table -> JSON), anchor (table -> JSON), and custom string payload
      assert.is_true(prelive.broadcast(root_a, "navigate", { path = "guide.html", anchor = "sec-2" }))
      assert.is_true(prelive.broadcast(root_a, "anchor", { anchor = "heading-1" }))
      assert.is_true(prelive.broadcast(root_a, "ping", "raw-payload"))

      local got_events = vim.wait(2000, function()
        return sse_buf:find("event: navigate", 1, true) ~= nil
          and sse_buf:find('"path":"guide.html"', 1, true) ~= nil
          and sse_buf:find('"anchor":"sec-2"', 1, true) ~= nil
          and sse_buf:find("event: anchor", 1, true) ~= nil
          and sse_buf:find('"anchor":"heading-1"', 1, true) ~= nil
          and sse_buf:find("event: ping", 1, true) ~= nil
          and sse_buf:find("data: raw-payload", 1, true) ~= nil
      end, 10)

      if not sock:is_closing() then
        sock:close()
      end

      assert.is_true(got_events, "expected navigate, anchor, and raw string SSE events")
    end
  )

  it("should serve custom mermaid.min.js with dynamic stat ETag and reject http:// mermaid.src", function()
    local tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    local custom_js = vim.fs.joinpath(tmp_dir, "custom_mermaid.js")
    vim.fn.writefile({ "window.mermaid = { v: 1 };" }, custom_js)
    vim.fn.writefile({ "# Test" }, vim.fs.joinpath(tmp_dir, "README.md"))

    local cfg = vim.deepcopy(config.defaults)
    cfg.markdown.live_buffer_sync = false
    cfg.markdown.mermaid = { enabled = true, src = custom_js }

    local s = PreLiveServer:new("127.0.0.1", 0, cfg)
    assert.is_true(s:start_serve())
    local p = s._instance:get_bound_port()

    local r1 = http_request(
      p,
      ("GET /__prelive/mermaid.min.js HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(p)
    )
    assert.is_truthy(r1:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(r1:find("Cache-Control: no-cache", 1, true))
    local etag1 = r1:match("ETag: ([^\r\n]+)")
    assert.is_not_nil(etag1)
    assert.is_nil(etag1:find("prelive-mermaid-11.17.2", 1, true))

    -- Update custom file -> ETag must change
    vim.fn.writefile({ "window.mermaid = { v: 2, updated: true };" }, custom_js)
    local r2 = http_request(
      p,
      ("GET /__prelive/mermaid.min.js HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nIf-None-Match: %s\r\nConnection: close\r\n\r\n"):format(
        p,
        etag1
      )
    )
    assert.is_truthy(r2:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(r2:find("updated: true", 1, true))

    s:close()

    -- Non-HTTPS URL must fall back to bundled /__prelive/mermaid.min.js (never emit http://)
    local cfg_http = vim.deepcopy(config.defaults)
    cfg_http.markdown.live_buffer_sync = false
    cfg_http.markdown.mermaid = { enabled = true, src = "http://insecure.example/mermaid.js" }
    local s2 = PreLiveServer:new("127.0.0.1", 0, cfg_http)
    assert.is_true(s2:start_serve())
    local p2 = s2._instance:get_bound_port()
    local u2 = assert(s2:add_directory(tmp_dir, false))
    local id2 = u2:match("/static/(%d+)/")
    local page =
      http_request(p2, ("GET /static/%s/ HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(id2, p2))
    assert.is_nil(page:find("http://insecure.example", 1, true))
    assert.is_truthy(page:find('data-mermaid-src="/__prelive/mermaid.min.js"', 1, true))

    s2:close()
    vim.fn.delete(tmp_dir, "rf")
  end)

  it("should clear stale watcher and route markdown buffer changes to serve_dir after set_root()", function()
    local base = vim.fn.tempname()
    local dir_a = vim.fs.joinpath(base, "a")
    local dir_b = vim.fs.joinpath(base, "b")
    vim.fn.mkdir(dir_a, "p")
    vim.fn.mkdir(dir_b, "p")
    local file_a = vim.fs.joinpath(dir_a, "doc.md")
    local file_b = vim.fs.joinpath(dir_b, "doc.md")
    vim.fn.writefile({ "# A" }, file_a)
    vim.fn.writefile({ "# B" }, file_b)

    local cfg = vim.deepcopy(config.defaults)
    local s = PreLiveServer:new("127.0.0.1", 0, cfg)
    assert.is_true(s:start_serve())
    local url = assert(s:add_directory(dir_a, true))
    local id = tonumber(url:match("/static/(%d+)/"))
    local entry = s._dirs[id]

    entry.watcher:add_watch_file(file_a)
    assert.is_not_nil(next(entry.watcher._watch_files))

    assert.is_true(s:set_root(dir_a, dir_b))
    -- Stale watcher entries from dir_a must be cleared
    assert.is_nil(next(entry.watcher._watch_files))

    -- Simulated buffer change under dir_b (serve_dir) must trigger update for entry
    local gen_before = entry.generation
    s._markdown_service._on_buffer_change(file_b, false)
    vim.wait(150, function()
      return entry.generation > gen_before
    end, 10)
    assert.is_true(entry.generation > gen_before)

    s:close()
    vim.fn.delete(base, "rf")
  end)

  it("should prevent static HTML reload loop, rewrite root-relative markdown URLs, and enforce fragment CSP", function()
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    vim.fn.writefile(
      { "<!DOCTYPE html><html><head></head><body><p>hi</p></body></html>" },
      vim.fs.joinpath(tmp, "index.html")
    )
    vim.fn.writefile(
      { "# Doc", "", "[Home](/) [Docs](/docs/a.md)", "", "![Img](/assets/a.png)" },
      vim.fs.joinpath(tmp, "c++#notes.md")
    )

    local cfg = vim.deepcopy(config.defaults)
    cfg.markdown.live_buffer_sync = false
    local s = PreLiveServer:new("localhost", 0, cfg)
    assert.is_true(s:start_serve())
    local p = s._instance:get_bound_port()
    local url = assert(s:add_directory(tmp, true))
    local id = assert(url:match("/static/(%d+)/"))

    -- 1. H1: Static HTML ETag must change when generation bumps (no infinite 304 reload loop)
    local h1 = http_request(
      p,
      ("GET /static/%s/index.html HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n"):format(id, p)
    )
    assert.is_truthy(h1:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(h1:find('data-gen="0"', 1, true))
    local etag0 = assert(h1:match("ETag: ([^\r\n]+)"))

    s:_broadcast_reload(tonumber(id))
    local h2 = http_request(
      p,
      ("GET /static/%s/index.html HTTP/1.1\r\nHost: localhost:%d\r\nIf-None-Match: %s\r\nConnection: close\r\n\r\n"):format(
        id,
        p,
        etag0
      )
    )
    assert.is_truthy(h2:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(h2:find('data-gen="1"', 1, true))

    -- 2. M1 + L1 + L2: Literal `+` and encoded `#` in Markdown path + root-relative href/src rewrite
    local md_page = http_request(
      p,
      ("GET /static/%s/c++%%23notes.md HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n"):format(id, p)
    )
    assert.is_truthy(md_page:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(md_page:find(('href="/static/%s/"'):format(id), 1, true))
    assert.is_truthy(md_page:find(('href="/static/%s/docs/a.md"'):format(id), 1, true))
    assert.is_truthy(md_page:find(('src="/static/%s/assets/a.png"'):format(id), 1, true))
    assert.is_truthy(
      md_page:find(('data-fragment-url="/static/%s/c%%2B%%2B%%23notes.md?fragment=1"'):format(id), 1, true)
    )

    -- 3. Fragment response must carry strict Markdown CSP and X-PreLive-Fragment header
    local frag = http_request(
      p,
      ("GET /static/%s/c++%%23notes.md?fragment=1 HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n"):format(
        id,
        p
      )
    )
    assert.is_truthy(frag:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(frag:find("X-Prelive-Fragment: 1", 1, true))
    assert.is_truthy(frag:find("default-src 'none'", 1, true))
    assert.is_truthy(frag:find("script-src 'self'", 1, true))

    -- 4. HEAD on built-in assets must return 200 OK with empty body
    for _, asset_path in ipairs({
      "/__prelive/reload.js",
      "/__prelive/md.css",
      "/__prelive/md.js",
      "/__prelive/mermaid.min.js",
    }) do
      local head_res =
        http_request(p, ("HEAD %s HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n"):format(asset_path, p))
      assert.is_truthy(head_res:find("HTTP/1.1 200", 1, true), "expected 200 on HEAD " .. asset_path)
      local body = head_res:match("\r\n\r\n(.*)$") or ""
      assert.are_equal("", body, "HEAD response body must be empty for " .. asset_path)
    end

    -- 5. M2: attach_buffer with live_buffer_sync = false must not freeze stale snapshot
    local buf = vim.api.nvim_create_buf(false, false)
    local md_file = vim.fs.joinpath(tmp, "live_off.md")
    vim.fn.writefile({ "# V1" }, md_file)
    vim.api.nvim_buf_set_name(buf, md_file)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# V1" })
    s:attach_buffer(tmp, buf)
    vim.fn.writefile({ "# V2 FROM DISK" }, md_file)
    local disk_res = http_request(
      p,
      ("GET /static/%s/live_off.md?fragment=1 HTTP/1.1\r\nHost: localhost:%d\r\nConnection: close\r\n\r\n"):format(
        id,
        p
      )
    )
    assert.is_truthy(disk_res:find("V2 FROM DISK", 1, true))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })

    s:close()
    vim.fn.delete(tmp, "rf")
  end)

  it("should invalidate same-size file ETag across set_root() and bracket IPv6 URLs", function()
    local url_a = assert(prelive.go(root_a, "index.html", { open = false, watch = false }))
    local port = assert(prelive._server._instance:get_bound_port())
    local dir_id = assert(url_a:match("/static/(%d+)/"))

    local res_a = http_request(
      port,
      ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id, port)
    )
    local etag_a = assert(res_a:match("ETag: ([^\r\n]+)"))

    assert.is_true(prelive.set_root(root_a, root_b))
    local res_b = http_request(
      port,
      ("GET /static/%s/index.html HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nIf-None-Match: %s\r\nConnection: close\r\n\r\n"):format(
        dir_id,
        port,
        etag_a
      )
    )
    assert.is_truthy(res_b:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(res_b:find("Version B", 1, true))

    -- IPv6 URL formatting
    local cfg = vim.deepcopy(config.defaults)
    cfg.markdown.live_buffer_sync = false
    local s6 = PreLiveServer:new("::1", 0, cfg)
    if s6:start_serve() then
      local u6 = assert(s6:add_directory(root_a, false))
      assert.is_truthy(u6:match("^http://%[::1%]:%d+/static/%d+/$"))
      s6:close()
    end
  end)
end)
