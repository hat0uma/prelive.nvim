--- @diagnostic disable: await-in-sync
local PreLiveServer = require("prelive.server")
local config = require("prelive.config")
local prelive = require("prelive")
local template = require("prelive.plantuml.template")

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

describe("PlantUML preview configuration and template", function()
  it("reports specific invalid configuration fields", function()
    for _, case in ipairs({
      { false, "plantuml" },
      { { enabled = "yes" }, "plantuml.enabled" },
      { { theme = "solarized" }, "plantuml.theme" },
      { { backend = "wasm" }, "plantuml.backend" },
      { { max_svg_size = -1 }, "plantuml.max_svg_size" },
      { { js = { src = 123 } }, "plantuml.js.src" },
      { { js = { allow_local_include = "true" } }, "plantuml.js.allow_local_include" },
      { { cli = { timeout_ms = -5 } }, "plantuml.cli.timeout_ms" },
      { { server = { url = 42 } }, "plantuml.server.url" },
    }) do
      local ok, err = pcall(config.setup, { plantuml = case[1] })
      assert.is_false(ok)
      assert.is_truthy(tostring(err):find(case[2], 1, true), tostring(err))
    end
    config.setup({})
  end)

  it("classifies bundled, local, and HTTPS js.src while rejecting unsafe schemes and UNC paths", function()
    local default_src = template.resolve_js_source({})
    assert.are_equal("bundled", default_src.kind)
    assert.are_equal("/__prelive/plantuml/", default_src.base_url)

    for _, bad in ipairs({
      "//cdn.invalid/plantuml/",
      [[\\server\share\plantuml]],
      [[/\server\plantuml]],
      "javascript:void(0)",
      "data:text/plain,abc",
      "file:/tmp/plantuml",
      "http://example.org/plantuml/",
    }) do
      local result = template.resolve_js_source({ src = bad })
      assert.are_equal("bundled", result.kind, bad)
      assert.are_equal(bad, result.invalid_url, bad)
      assert.is_nil(result.dir)
    end

    local local_dir = template.resolve_js_source({ src = "/tmp/custom-puml" })
    assert.are_equal("local", local_dir.kind)
    assert.are_equal("/__prelive/plantuml/", local_dir.base_url)
    assert.is_truthy(local_dir.dir:find("custom%-puml"))

    local local_file = template.resolve_js_source({ src = "/tmp/custom-puml/plantuml.js" })
    assert.are_equal("local", local_file.kind)
    assert.is_nil(local_file.dir:find("plantuml%.js$"))

    local https_src = template.resolve_js_source({ src = "https://cdn.example.org/plantuml/plantuml.js" })
    assert.are_equal("https", https_src.kind)
    assert.are_equal("https://cdn.example.org/plantuml/", https_src.base_url)
    assert.are_equal("https://cdn.example.org", https_src.csp_origin)
  end)

  it("builds strict CSP headers for js and non-js backends", function()
    local js_csp = template.build_csp_header({ backend = "js" })
    assert.is_truthy(js_csp:find("script-src 'self' 'wasm-unsafe-eval';", 1, true))
    assert.is_nil(js_csp:find("'unsafe-eval'", 1, true))
    assert.is_nil(js_csp:find("script-src[^;]*unsafe%-inline"))

    local cdn_csp = template.build_csp_header({
      backend = "js",
      js_origin = "https://cdn.jsdelivr.net/npm/@plantuml/core/",
      stdlib_origin = "https://plantuml.github.io/plantuml/js-plantuml/",
    })
    assert.is_truthy(
      cdn_csp:find("script-src 'self' 'wasm-unsafe-eval' https://cdn.jsdelivr.net https://plantuml.github.io;", 1, true)
    )
    assert.is_truthy(
      cdn_csp:find("connect-src 'self' https://cdn.jsdelivr.net https://plantuml.github.io;", 1, true)
    )

    local cli_csp = template.build_csp_header({ backend = "cli" })
    assert.is_truthy(cli_csp:find("script-src 'self';", 1, true))
    assert.is_nil(cli_csp:find("wasm-unsafe-eval", 1, true))

    local injected = template.build_csp_header({
      backend = "js",
      js_origin = "https://evil.example; script-src 'unsafe-inline'",
    })
    assert.is_nil(injected:find("evil.example", 1, true))
  end)

  it("renders page HTML with escaped source and bundled SRI metadata", function()
    local page = template.render_page({
      title = "diagram.pu",
      events_url = "/events/1?gen=0",
      source_url = "/static/1/diagram.pu?raw=1",
      svg_url = "/static/1/diagram.pu?render=svg",
      etag = '"abc:raw"',
      backend = "js",
      js_base = "/__prelive/plantuml/",
      bundled_js = true,
      initial_source = "@startuml\nAlice -> Bob: <script>alert(1)</script>\n@enduml",
    })
    assert.is_truthy(
      page:find('rel="modulepreload" href="/__prelive/plantuml/plantuml.js" integrity="sha256-', 1, true)
    )
    assert.is_truthy(page:find("&lt;script&gt;alert(1)&lt;/script&gt;", 1, true))
    assert.is_nil(page:find("<script>alert(1)</script>", 1, true))
    assert.is_truthy(page:find('data-viz-integrity="sha256-', 1, true))
  end)
end)

describe("PreLiveServer PlantUML E2E integration", function()
  local tmp_dir, server, port, dir_id

  before_each(function()
    tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    vim.fn.writefile({
      "@startuml",
      "Alice -> Bob: Hello",
      "@enduml",
    }, vim.fs.joinpath(tmp_dir, "diagram.pu"))

    local cfg = vim.deepcopy(config.defaults)
    cfg.plantuml.live_buffer_sync = true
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
    if prelive._server then
      prelive.close()
    end
    vim.fn.delete(tmp_dir, "rf")
  end)

  it("serves .pu viewer HTML, ?raw=1 with ETag/304, and bundled vendor assets", function()
    local page_res = http_request(
      port,
      ("GET /static/%s/diagram.pu HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(dir_id, port)
    )
    assert.is_truthy(page_res:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(page_res:find("Cache-Control: no-store", 1, true))
    assert.is_truthy(page_res:find("Content-Security-Policy:", 1, true))
    assert.is_truthy(page_res:find("wasm-unsafe-eval", 1, true))
    assert.is_truthy(page_res:find("/__prelive/plantuml.js", 1, true))
    assert.is_truthy(page_res:find("Alice -&gt; Bob: Hello", 1, true))

    local raw_res = http_request(
      port,
      ("GET /static/%s/diagram.pu?raw=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
        dir_id,
        port
      )
    )
    assert.is_truthy(raw_res:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(raw_res:find("X-Prelive-Plantuml-Raw: 1", 1, true))
    assert.is_truthy(raw_res:find("Alice -> Bob: Hello", 1, true))

    local etag = raw_res:match('ETag: ("[^"]+")')
    assert.is_not_nil(etag)
    local cached_req = table.concat({
      ("GET /static/%s/diagram.pu?raw=1 HTTP/1.1"):format(dir_id),
      ("Host: 127.0.0.1:%d"):format(port),
      ("If-None-Match: %s"):format(etag),
      "Connection: close",
      "",
      "",
    }, "\r\n")
    local cached_res = http_request(port, cached_req)
    assert.is_truthy(cached_res:find("HTTP/1.1 304", 1, true))

    local vendor_head = http_request(
      port,
      ("HEAD /__prelive/plantuml/plantuml.js HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(port)
    )
    assert.is_truthy(vendor_head:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(vendor_head:find("application/javascript", 1, true))

    local unknown_vendor = http_request(
      port,
      ("GET /__prelive/plantuml/secret.js HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(port)
    )
    assert.is_truthy(unknown_vendor:find("HTTP/1.1 404", 1, true))
  end)

  it("syncs unsaved Neovim buffer edits for .pu files", function()
    local target = vim.fs.joinpath(tmp_dir, "diagram.pu")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, target)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "@startuml", "Alice -> Carol: Unsaved", "@enduml" })
    vim.bo[bufnr].modified = true
    server:attach_buffer(tmp_dir, bufnr)

    local raw_res = http_request(
      port,
      ("GET /static/%s/diagram.pu?raw=1 HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
        dir_id,
        port
      )
    )
    assert.is_truthy(raw_res:find("Alice -> Carol: Unsaved", 1, true))
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)

  it("opens .pu file directly via prelive.go()", function()
    config.setup({ server = { port = 0 } })
    local url = prelive.go(tmp_dir, "diagram.pu", { open = false, watch = false })
    assert.is_not_nil(url)
    assert.is_truthy(url:match("/static/%d+/diagram%.pu$"))
  end)

  it("supports custom local js.src directory and returns 501 for unimplemented non-js backends", function()
    local custom_vendor = vim.fs.joinpath(tmp_dir, "custom_vendor")
    vim.fn.mkdir(custom_vendor, "p")
    vim.fn.writefile({ "/* custom plantuml */" }, vim.fs.joinpath(custom_vendor, "plantuml.js"))

    local custom_cfg = vim.deepcopy(config.defaults)
    custom_cfg.plantuml.js.src = custom_vendor
    local s2 = PreLiveServer:new("127.0.0.1", 0, custom_cfg)
    assert.is_true(s2:start_serve())
    local p2 = s2._instance:get_bound_port()
    local res = http_request(
      p2,
      ("GET /__prelive/plantuml/plantuml.js HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(p2)
    )
    assert.is_truthy(res:find("HTTP/1.1 200", 1, true))
    assert.is_truthy(res:find("/* custom plantuml */", 1, true))
    s2:close()

    local cli_cfg = vim.deepcopy(config.defaults)
    cli_cfg.plantuml.backend = "cli"
    local s3 = PreLiveServer:new("127.0.0.1", 0, cli_cfg)
    assert.is_true(s3:start_serve())
    local p3 = s3._instance:get_bound_port()
    local u3 = assert(s3:add_directory(tmp_dir, false))
    local id3 = u3:match("/static/(%d+)/")
    local svg_res = http_request(
      p3,
      ("GET /static/%s/diagram.pu?render=svg HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n"):format(
        id3,
        p3
      )
    )
    assert.is_truthy(svg_res:find("HTTP/1.1 501", 1, true))
    s3:close()
  end)
end)

-- vim:ts=2:sts=2:sw=2:et:ai:si:sta:
