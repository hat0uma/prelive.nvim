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
end)
