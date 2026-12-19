--- @diagnostic disable: await-in-sync
local HTTPHeaders = require("prelive.core.http.headers")
local HTTPRequest = require("prelive.core.http.request").HTTPRequest
local HTTPResponse = require("prelive.core.http.response")
local PreLiveServer = require("prelive.server")
local StreamReader = require("prelive.core.http.stream_reader")
local config = require("prelive.config")
local date = require("prelive.core.http.util.date")
local markdown_mw = require("prelive.core.http.middleware.markdown")
local md_parser = require("prelive.markdown.parser")
local md_template = require("prelive.markdown.template")
local request = require("prelive.core.http.request")
local static = require("prelive.core.http.middleware.static")
local status = require("prelive.core.http.status")
local url_util = require("prelive.core.http.util.url")
local util = require("prelive.util")
local webbrowser = require("prelive.core.webbrowser")

local function create_dummy_socket()
  local sock = { data = "" }
  function sock:is_closing()
    return false
  end
  function sock:write(chunk, cb)
    vim.schedule(function()
      sock.data = sock.data .. chunk
      cb()
    end)
  end
  return sock
end

local function make_req(method, path, headers)
  return HTTPRequest:new({
    version = "HTTP/1.1",
    method = method,
    path = path,
    headers = HTTPHeaders:new(headers or { Host = "127.0.0.1:2255" }),
    body = "",
    fragment = "",
    query = "",
    client_ip = "127.0.0.1",
  })
end

local function parse_raw_request(lines, opts)
  local dummy = vim.uv.new_tcp()
  local reader = StreamReader:new(dummy, coroutine.running())
  reader._buffer = table.concat(lines, "\r\n") .. "\r\n"
  local req, err_code, err_msg = request.read_request_async(reader, "127.0.0.1", opts or config.defaults.http)
  reader:close()
  return req, err_code, err_msg
end

local function http_request_tcp(port, raw_req)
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

describe("security regressions", function()
  describe("1. HTTPHeaders CRLF/NUL injection & case normalization", function()
    it("should reject CR/LF/NUL in header values and invalid header names on set()", function()
      local h = HTTPHeaders:new({})
      assert.has_error(function()
        h:set("X-Test", "ok\r\nSet-Cookie: evil=1")
      end)
      assert.has_error(function()
        h:set("X-Test", "ok\nInjected: 1")
      end)
      assert.has_error(function()
        h:set("X-Test", "ok\rInjected: 1")
      end)
      assert.has_error(function()
        h:set("X-Test", "ok\0null")
      end)
      assert.has_error(function()
        h:set("X-Test\r\nEvil", "val")
      end)
      assert.has_error(function()
        h:set("X-Test:Evil", "val")
      end)
      assert.has_error(function()
        h:set("X Test", "val")
      end)
    end)

    it("should reject CRLF in constructor table", function()
      assert.has_error(function()
        HTTPHeaders:new({ ["Content-Type"] = "text/html\r\nX-Evil: 1" })
      end)
    end)

    it("should normalize ALL-CAPS headers like CONTENT-LENGTH properly", function()
      local h = HTTPHeaders:new({ ["CONTENT-LENGTH"] = "42" })
      assert.are_equal("42", h:get("Content-Length"))
      assert.are_equal("42", h:get("content-length"))
    end)
  end)

  describe("2. HTTP request smuggling, URL decode & DoS protections", function()
    it("should reject uppercase CONTENT-LENGTH + Transfer-Encoding smuggling", function()
      local req, code = parse_raw_request({
        "POST / HTTP/1.1",
        "Host: 127.0.0.1:2255",
        "CONTENT-LENGTH: 5",
        "TRANSFER-ENCODING: chunked",
        "",
        "0",
        "",
      })
      assert.are_nil(req)
      assert.are_equal(status.BAD_REQUEST, code)
    end)

    it("should reject duplicate singleton headers (Host, Content-Length, Transfer-Encoding)", function()
      for _, dup_lines in ipairs({
        { "GET / HTTP/1.1", "Host: 127.0.0.1:2255", "Host: evil.com", "" },
        { "POST / HTTP/1.1", "Host: 127.0.0.1:2255", "Content-Length: 1", "Content-Length: 2", "", "a" },
        {
          "POST / HTTP/1.1",
          "Host: 127.0.0.1:2255",
          "Transfer-Encoding: chunked",
          "Transfer-Encoding: chunked",
          "",
          "0",
          "",
        },
      }) do
        local req, code = parse_raw_request(dup_lines)
        assert.are_nil(req)
        assert.are_equal(status.BAD_REQUEST, code)
      end
    end)

    it("should reject whitespace before colon in header names (RFC 9112)", function()
      local req, code = parse_raw_request({
        "GET / HTTP/1.1",
        "Host: 127.0.0.1:2255",
        "Content-Length : 0",
        "",
      })
      assert.are_nil(req)
      assert.are_equal(status.BAD_REQUEST, code)
    end)

    it("should reject unsupported Transfer-Encoding (TE.0 smuggling) with 501", function()
      local req, code = parse_raw_request({
        "POST / HTTP/1.1",
        "Host: 127.0.0.1:2255",
        "Transfer-Encoding: gzip, chunked",
        "",
        "0",
        "",
      })
      assert.are_nil(req)
      assert.are_equal(status.NOT_IMPLEMENTED, code)
    end)

    it("should reject NUL byte (%00) and backslash (%5c) in request path", function()
      local p1, err1 = url_util.decode_path("/secret.txt%00.html")
      assert.are_nil(p1)
      assert.is_not_nil(err1)

      local p2, err2 = url_util.decode_path("/..%5c..%5csecret.txt")
      assert.are_nil(p2)
      assert.is_not_nil(err2)

      local req, code = parse_raw_request({
        "GET /secret.txt%00.html HTTP/1.1",
        "Host: 127.0.0.1:2255",
        "",
      })
      assert.are_nil(req)
      assert.are_equal(status.BAD_REQUEST, code)
    end)

    it("should cap excessive leading empty lines and chunk trailer fields (DoS)", function()
      local dummy = vim.uv.new_tcp()
      local reader = StreamReader:new(dummy, coroutine.running())
      reader._buffer = string.rep("\r\n", 15) .. "GET / HTTP/1.1\r\n"
      local line, err = reader:readline_skip_empty_async(1024, 4)
      reader:close()
      assert.are_nil(line)
      assert.is_truthy(err and err:find("empty lines", 1, true))

      local small_opts = vim.tbl_extend("force", config.defaults.http, { max_header_num = 2 })
      local req, code = parse_raw_request({
        "POST / HTTP/1.1",
        "Host: 127.0.0.1:2255",
        "Transfer-Encoding: chunked",
        "",
        "0",
        "X-T1: 1",
        "X-T2: 2",
        "X-T3: 3",
        "",
      }, small_opts)
      assert.are_nil(req)
      assert.are_equal(status.REQUEST_HEADER_FIELDS_TOO_LARGE, code)
    end)

    it("should validate Host allowlist in request.lua (DNS rebinding)", function()
      local opts = vim.tbl_extend("force", config.defaults.http, {
        allowed_hosts = { "127.0.0.1:2255", "localhost:2255", "[::1]:2255" },
      })
      for _, ok_host in ipairs({ "127.0.0.1:2255", "localhost:2255", "[::1]:2255" }) do
        local req = parse_raw_request({ "GET / HTTP/1.1", "Host: " .. ok_host, "" }, opts)
        assert.is_not_nil(req)
      end
      for _, bad_host in ipairs({
        "evil.com",
        "127.0.0.1.evil.com:2255",
        "localhost.attacker.example:2255",
        "127.0.0.1:9999",
      }) do
        local req, code = parse_raw_request({ "GET / HTTP/1.1", "Host: " .. bad_host, "" }, opts)
        assert.are_nil(req)
        assert.are_equal(status.FORBIDDEN, code)
      end
    end)
  end)

  describe("3. Path boundary, webbrowser & config remote-bind guard", function()
    it("should prevent sibling prefix-match bypass (/tmp/site vs /tmp/site_secret)", function()
      assert.are_nil(util.relative_path("/tmp/site_secret/a.txt", "/tmp/site", false))
      assert.are_equal("a.txt", util.relative_path("/tmp/site/a.txt", "/tmp/site", false))
      assert.are_nil(util.relative_path("/tmp/site", "/tmp/site", false))
      assert.are_equal("", util.relative_path("/tmp/site", "/tmp/site", true))
    end)

    it("should validate browser URLs, allowed_hosts, and length limits", function()
      assert.is_true(webbrowser.validate_url("http://127.0.0.1:2255/static/1/doc%201%2F%1.md"))
      assert.is_true(webbrowser.validate_url("http://127.0.0.1:2255/", { allowed_hosts = { ["127.0.0.1"] = true } }))
      assert.is_false(
        webbrowser.validate_url("http://evil.example:2255/", { allowed_hosts = { ["127.0.0.1"] = true } })
      )
      assert.is_false(webbrowser.validate_url("http://127.0.0.1:2255/" .. string.rep("a", 2100)))

      for _, u in ipairs({
        "file:///etc/passwd",
        "javascript:alert(1)",
        "-a /Applications/Calculator.app",
        "http://127.0.0.1:2255/a;id",
        "http://evil.example@127.0.0.1:2255/",
      }) do
        assert.is_false(webbrowser.validate_url(u), "should reject: " .. u)
      end
    end)

    it("requires separate consent for remote buffer and cursor sync without changing local previews", function()
      local cfg = vim.deepcopy(config.defaults)
      cfg.security.allow_remote = true
      local remote = PreLiveServer:new("0.0.0.0", 0, cfg)
      assert.is_false(remote._markdown_options.live_buffer_sync)
      assert.is_false(remote._markdown_options.sync_scroll)
      for _, host in ipairs({ "127.0.0.1", "::1", "[::1]", "localhost" }) do
        assert.is_true(config.is_loopback(host))
        assert.is_true(PreLiveServer:new(host, 0, cfg)._markdown_options.live_buffer_sync)
      end
      cfg.security.allow_remote_buffers = true
      assert.is_true(PreLiveServer:new("0.0.0.0", 0, cfg)._markdown_options.live_buffer_sync)
    end)

    it("should block binding to non-loopback host unless security.allow_remote = true", function()
      -- Rejected without raising: warns and falls back to loopback.
      local notified ---@type string?
      local orig_notify = vim.notify
      vim.notify = function(msg)
        notified = msg
      end
      local ok = pcall(config.setup, { server = { host = "0.0.0.0" } })
      vim.notify = orig_notify
      assert.is_true(ok)
      assert.are_equal("127.0.0.1", config.get().server.host)
      assert.is_truthy(notified and notified:find("non%-loopback"))

      config.setup({ server = { host = "0.0.0.0" }, security = { allow_remote = true } })
      assert.are_equal("0.0.0.0", config.get().server.host)

      -- Restore defaults
      config.setup({})
    end)
  end)

  describe("4. Static & Markdown middleware traversal, symlink, XSS, ETag & HEAD", function()
    local base_dir, root_dir, sibling_dir, mw, md_mw, has_symlinks

    before_each(function()
      base_dir = vim.fn.tempname()
      root_dir = vim.fs.joinpath(base_dir, "site")
      sibling_dir = vim.fs.joinpath(base_dir, "site_secret")
      vim.fn.mkdir(root_dir, "p")
      vim.fn.mkdir(sibling_dir, "p")

      vim.fn.writefile({ "<h1>hello</h1>" }, vim.fs.joinpath(root_dir, "index.html"))
      vim.fn.writefile({ "TOP_SECRET" }, vim.fs.joinpath(sibling_dir, "secret.txt"))
      vim.fn.writefile({ "# SECRET MD" }, vim.fs.joinpath(sibling_dir, "secret.md"))
      local ok_link1 =
        vim.uv.fs_symlink(vim.fs.joinpath(sibling_dir, "secret.txt"), vim.fs.joinpath(root_dir, "escape_link.txt"))
      local ok_link2 =
        vim.uv.fs_symlink(vim.fs.joinpath(sibling_dir, "secret.md"), vim.fs.joinpath(root_dir, "escape_link.md"))
      has_symlinks = ok_link1 == true and ok_link2 == true

      mw = static("/static/1/", root_dir)
      md_mw = markdown_mw("/static/1/", root_dir, {
        directory_id = 1,
        provider = function()
          return "<h1>SHOULD_NOT_BE_CALLED</h1>", '"etag"', nil
        end,
      })
    end)

    after_each(function()
      vim.fn.delete(base_dir, "rf")
    end)

    it("should block directory traversal, sibling prefix bypass, and symlink escape in static", function()
      local bad_paths = {
        "/static/1/../../etc/passwd",
        "/static/1/../site_secret/secret.txt",
      }
      if has_symlinks then
        bad_paths[#bad_paths + 1] = "/static/1/escape_link.txt"
      end
      for _, bad_path in ipairs(bad_paths) do
        local sock = create_dummy_socket()
        local res = HTTPResponse:new(sock)
        mw(make_req("GET", bad_path), res, function() end)
        assert.are_equal(status.FORBIDDEN, res:get_status(), "expected 403 for " .. bad_path)
        assert.is_nil(sock.data:find("TOP_SECRET", 1, true))
      end
    end)

    it("should block traversal and symlink escape in markdown middleware", function()
      local bad_paths = {
        "/static/1/../site_secret/secret.md",
      }
      if has_symlinks then
        bad_paths[#bad_paths + 1] = "/static/1/escape_link.md"
      end
      for _, bad_path in ipairs(bad_paths) do
        local sock = create_dummy_socket()
        local res = HTTPResponse:new(sock)
        md_mw(make_req("GET", bad_path), res, function() end)
        assert.are_equal(status.FORBIDDEN, res:get_status(), "expected 403 for " .. bad_path)
        assert.is_nil(sock.data:find("SHOULD_NOT_BE_CALLED", 1, true))
      end
    end)

    it("should escape HTML special characters in directory listing", function()
      local subdir = vim.fs.joinpath(root_dir, "list")
      vim.fn.mkdir(subdir, "p")
      -- Portable filename with `&` and `'` (valid on both POSIX and Windows NTFS)
      vim.fn.writefile({ "x" }, vim.fs.joinpath(subdir, "a'&b.txt"))

      local sock_disk = create_dummy_socket()
      local res_disk = HTTPResponse:new(sock_disk)
      mw(make_req("GET", "/static/1/list/"), res_disk, function() end)
      assert.are_equal(status.OK, res_disk:get_status())
      assert.is_truthy(sock_disk.data:find("a&#39;&amp;b.txt", 1, true))

      -- Mock vim.fs.dir to also verify escaping of `"`, `<`, `>` on all platforms including Windows
      local orig_fs_dir = vim.fs.dir
      vim.fs.dir = function()
        local items = { { '"><img src=x onerror=alert(1)>.txt', "file" } }
        local idx = 0
        return function()
          idx = idx + 1
          local item = items[idx]
          if item then
            return item[1], item[2]
          end
        end
      end
      local ok, err = pcall(function()
        local sock = create_dummy_socket()
        local res = HTTPResponse:new(sock)
        mw(make_req("GET", "/static/1/list/"), res, function() end)
        assert.are_equal(status.OK, res:get_status())
        assert.is_nil(sock.data:find("<img src=x onerror=alert(1)>", 1, true))
        assert.is_truthy(sock.data:find("&quot;&gt;&lt;img", 1, true))
      end)
      vim.fs.dir = orig_fs_dir
      assert(ok, err)
    end)

    it("should return 304 Not Modified on ETag / If-Modified-Since match and support HEAD", function()
      local stat = assert(vim.uv.fs_stat(vim.fs.joinpath(root_dir, "index.html")))
      local ims = date.to_rfc1123_GMT(stat.mtime.sec)

      local sock304 = create_dummy_socket()
      local res304 = HTTPResponse:new(sock304)
      mw(make_req("GET", "/static/1/index.html", { ["If-Modified-Since"] = ims }), res304, function() end)
      assert.are_equal(status.NOT_MODIFIED, res304:get_status())
      assert.is_not_nil(res304.headers:get("ETag"))

      local sock_head = create_dummy_socket()
      local res_head = HTTPResponse:new(sock_head)
      mw(make_req("HEAD", "/static/1/index.html"), res_head, function() end)
      assert.are_equal(status.OK, res_head:get_status())
      assert.are_equal("text/html", res_head.headers:get("Content-Type"))
      local body = sock_head.data:match("\r\n\r\n(.*)$") or ""
      assert.are_equal("", body)
    end)
  end)

  describe("5. Markdown XSS edge cases & strict CSP + security headers E2E", function()
    it("should block protocol-relative URLs, file://, data:image/svg+xml, and code-lang attribute breakout", function()
      local h1 = md_parser.render("[x](//evil.example/a)")
      assert.is_nil(h1:find('href="//evil.example', 1, true))

      local h2 = md_parser.render("[x](file:///etc/passwd)")
      assert.is_nil(h2:find("file://", 1, true))

      local h3 = md_parser.render(
        "![svg](data:image/svg+xml;base64,PHN2ZyBvbmxvYWQ9YWxlcnQoMSk+PC9zdmc+)",
        { allow_data_images = true }
      )
      assert.is_nil(h3:find("data:image/svg", 1, true))

      local h4 = md_parser.render('```lua" onclick="alert(1)\ncode\n```')
      assert.is_nil(h4:find("onclick=", 1, true))
    end)

    it("should emit all security headers, strict non-unsafe-inline CSP, and never reflect Connection header", function()
      local tmp_dir = vim.fn.tempname()
      vim.fn.mkdir(tmp_dir, "p")
      vim.fn.writefile({ "# Sec Test" }, vim.fs.joinpath(tmp_dir, "README.md"))

      local cfg = vim.deepcopy(config.defaults)
      cfg.markdown.live_buffer_sync = false
      local server = PreLiveServer:new("127.0.0.1", 0, cfg)
      assert.is_true(server:start_serve())
      local port = server._instance:get_bound_port()
      local url = assert(server:add_directory(tmp_dir, false))
      local dir_id = url:match("/static/(%d+)/")

      local res = http_request_tcp(
        port,
        table.concat({
          ("GET /static/%s/ HTTP/1.1"):format(dir_id),
          ("Host: localhost:%d"):format(port),
          "Connection: custom-injected-token",
          "",
          "",
        }, "\r\n")
      )

      server:close()
      vim.fn.delete(tmp_dir, "rf")

      assert.is_truthy(res:find("HTTP/1.1 200", 1, true))
      assert.is_truthy(res:find("X-Content-Type-Options: nosniff", 1, true))
      assert.is_truthy(res:find("Referrer-Policy: no-referrer", 1, true))
      assert.is_truthy(res:find("X-Frame-Options: DENY", 1, true))
      assert.is_truthy(res:find("Cross-Origin-Resource-Policy: same-origin", 1, true))
      assert.is_nil(res:find("custom-injected-token", 1, true))

      local strict_csp = md_template.build_csp_header({ mermaid_enabled = false })
      assert.is_truthy(strict_csp:find("script-src 'self';", 1, true))
      assert.is_nil(strict_csp:find("unsafe-inline", 1, true))
      assert.is_nil(strict_csp:find("unsafe-eval", 1, true))

      local active_csp = md_template.build_csp_header({
        mermaid_enabled = cfg.markdown.mermaid.enabled,
        mermaid_src = cfg.markdown.mermaid.src,
      })
      assert.is_nil(active_csp:find("script-src[^;]*unsafe%-inline"))
      assert.is_nil(active_csp:find("unsafe-eval", 1, true))
      assert.is_truthy(res:find(active_csp, 1, true))
    end)
  end)
end)
