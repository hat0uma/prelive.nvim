local browser = require("prelive.core.webbrowser")

describe("preview URL handling", function()
  local original = vim.ui.open
  local url = "http://127.0.0.1:2255/static/1/doc%201.md"
  local opts = { allowed_hosts = { ["127.0.0.1"] = true } }

  after_each(function()
    vim.ui.open = original
  end)

  it("passes the original URL to the current vim.ui.open handler", function()
    local opened, command = nil, {}
    vim.ui.open = function(path)
      opened = path
      return command
    end
    local result, err = browser.open(url, opts)
    assert.are_equal(url, opened)
    assert.are_equal(command, result)
    assert.is_nil(err)
  end)

  it("rejects unsafe URLs before calling the handler", function()
    local called = false
    vim.ui.open = function()
      called = true
    end
    for _, path in ipairs({ "javascript:alert(1)", "http://example.org/", url .. ";bad" }) do
      local result, err = browser.open(path, opts)
      assert.is_nil(result)
      assert.is_truthy(err)
    end
    assert.is_false(called)
  end)

  it("reports both returned and thrown launcher errors", function()
    vim.ui.open = function()
      return nil, "no handler"
    end
    local _, err = browser.open(url, opts)
    assert.are_equal("no handler", err)
    vim.ui.open = function()
      error("launch failed", 0)
    end
    _, err = browser.open(url, opts)
    assert.are_equal("launch failed", err)
  end)
end)
