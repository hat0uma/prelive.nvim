local Watcher = require("prelive.watcher")

describe("Watcher", function()
  local tmp_dir, tmp_file, watcher

  before_each(function()
    tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    tmp_file = vim.fs.joinpath(tmp_dir, "target.md")
    vim.fn.writefile({ "initial" }, tmp_file)
  end)

  after_each(function()
    if watcher then
      watcher:close()
      watcher = nil
    end
    vim.fn.delete(tmp_dir, "rf")
  end)

  it("should detect sub-second changes via mtime.nsec and inode changes", function()
    watcher = Watcher:new(50)
    local prev = { mtime = { sec = 1700000000, nsec = 100 }, size = 10, ino = 1 }
    local curr_nsec = { mtime = { sec = 1700000000, nsec = 200 }, size = 10, ino = 1 }
    local curr_ino = { mtime = { sec = 1700000000, nsec = 100 }, size = 10, ino = 2 }
    local curr_same = { mtime = { sec = 1700000000, nsec = 100 }, size = 10, ino = 1 }

    assert.is_true(watcher:_is_modified(prev, curr_nsec))
    assert.is_true(watcher:_is_modified(prev, curr_ino))
    assert.is_false(watcher:_is_modified(prev, curr_same))
  end)

  it("should honor configured polling interval in poll mode", function()
    watcher = Watcher:new({ mode = "poll", interval = 250 })
    assert.are_equal(250, watcher._interval)
    assert.are_equal(250, watcher._current_interval)
  end)

  it("should coalesce rapid edits via debounce", function()
    watcher = Watcher:new({ mode = "poll", interval = 20, debounce_ms = 80 })
    local count = 0
    watcher:add_watch_file(tmp_file)
    vim.wait(40, function()
      return false
    end)

    watcher:watch(function()
      count = count + 1
    end)

    for i = 1, 4 do
      vim.fn.writefile({ "burst-" .. i .. string.rep("x", i) }, tmp_file)
      vim.wait(15, function()
        return false
      end)
    end

    vim.wait(300, function()
      return count > 0
    end, 10)
    vim.wait(120, function()
      return false
    end)
    assert.are_equal(1, count)
  end)

  it("should not fire callbacks after close()", function()
    watcher = Watcher:new({ mode = "poll", interval = 20, debounce_ms = 20 })
    local called = false
    watcher:add_watch_file(tmp_file)
    watcher:watch(function()
      called = true
    end)
    watcher:close()
    watcher:close() -- idempotent

    vim.fn.writefile({ "after-close-longer-content" }, tmp_file)
    vim.wait(100, function()
      return false
    end)
    assert.is_false(called)
    assert.are.same({}, watcher._watch_files)
  end)

  it("should bound missing watched files and drop stale callbacks across clear()", function()
    watcher = Watcher:new({ mode = "hybrid", max_files = 10, max_missing_files = 4, debounce_ms = 20 })
    local called = false
    watcher:watch(function()
      called = true
    end)

    for i = 1, 12 do
      watcher:add_watch_file(vim.fs.joinpath(tmp_dir, ("missing_%d.md"):format(i)))
    end
    vim.wait(80, function()
      return false
    end)

    local count = 0
    for _ in pairs(watcher._watch_files) do
      count = count + 1
    end
    assert.is_true(count <= 5, "expected bounded missing files, got " .. tostring(count))

    watcher:_enqueue_change(tmp_file)
    watcher:clear()
    vim.wait(80, function()
      return false
    end)
    assert.is_false(called, "callbacks queued before clear() must not fire after clear()")
  end)

  it("should not drop deletion notifications when max_missing_files is reached", function()
    local util = require("prelive.util")
    local file2 = vim.fs.joinpath(tmp_dir, "target2.md")
    vim.fn.writefile({ "second" }, file2)

    watcher = Watcher:new({ mode = "poll", interval = 20, max_missing_files = 1, debounce_ms = 60 })
    local deleted_seen = {}
    watcher:add_watch_file(tmp_file)
    watcher:add_watch_file(file2)
    vim.wait(60, function()
      return false
    end)

    watcher:watch(function(_, files)
      for i = 1, #files do
        deleted_seen[files[i]] = true
      end
    end)

    -- Delete both files within the same debounce window so eviction runs before flush
    vim.fn.delete(tmp_file)
    vim.fn.delete(file2)
    local norm1 = util.normalize_dir(tmp_file)
    local norm2 = util.normalize_dir(file2)
    assert.is_true(vim.wait(400, function()
      return deleted_seen[norm1] == true and deleted_seen[norm2] == true
    end, 10))
  end)
end)
