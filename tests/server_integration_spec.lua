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
