local browser = require("ipynb-peek.browser")

describe("browser.command", function()
  it("appends url to a custom browser command table without mutating input", function()
    local pref = { "surf", "-z", "1.2" }
    local cmd = browser.command("http://127.0.0.1:9999/?token=abc", pref)
    assert.are.same({ "surf", "-z", "1.2", "http://127.0.0.1:9999/?token=abc" }, cmd)
    assert.are.same({ "surf", "-z", "1.2" }, pref)
  end)

  it("substitutes {url} in place instead of appending", function()
    local url = "http://127.0.0.1:9999/?token=a%2Fb"
    local pref = { "chromium", "--app={url}", "--new-window" }
    assert.are.same({ "chromium", "--app=" .. url, "--new-window" }, browser.command(url, pref))
    assert.are.same({ "chromium", "--app={url}", "--new-window" }, pref)
  end)

  it("returns nil for default or false preference", function()
    assert.is_nil(browser.command("http://127.0.0.1:1/", "default"))
    assert.is_nil(browser.command("http://127.0.0.1:1/", false))
    assert.is_nil(browser.command("http://127.0.0.1:1/", nil))
  end)
end)

describe("browser.open", function()
  it("notifies the URL and does not call vim.ui.open when browser = false", function()
    local notified = {}
    local opened = false
    local orig_notify = vim.notify
    local orig_open = vim.ui.open
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    vim.ui.open = function()
      opened = true
    end

    browser.open("http://127.0.0.1:1234/?token=tok", false)

    vim.notify = orig_notify
    vim.ui.open = orig_open

    assert.is_false(opened)
    assert.are.equal(1, #notified)
    assert.is_truthy(notified[1]:find("http://127.0.0.1:1234/?token=tok", 1, true))
  end)

  it("copies the URL over OSC 52 only when copy_url is set", function()
    local copied = {}
    local orig_notify = vim.notify
    local orig_osc52 = package.loaded["vim.ui.clipboard.osc52"]
    package.loaded["vim.ui.clipboard.osc52"] = {
      copy = function(reg)
        return function(lines)
          table.insert(copied, { reg, lines[1] })
        end
      end,
    }
    local notified
    vim.notify = function(msg)
      notified = msg
    end

    browser.open("http://127.0.0.1:1/?token=a", false)
    browser.open("http://127.0.0.1:1/?token=b", false, { copy_url = true })

    vim.notify = orig_notify
    package.loaded["vim.ui.clipboard.osc52"] = orig_osc52

    assert.are.same({ { "+", "http://127.0.0.1:1/?token=b" } }, copied)
    assert.is_truthy(notified:find("(copied)", 1, true))
  end)

  it("uses vim.ui.open when browser = 'default'", function()
    local opened_url = nil
    local orig_open = vim.ui.open
    vim.ui.open = function(url)
      opened_url = url
    end

    browser.open("http://127.0.0.1:1234/?token=tok", "default")
    vim.ui.open = orig_open

    assert.are.equal("http://127.0.0.1:1234/?token=tok", opened_url)
  end)
end)

describe("browser.open with browser = 'app'", function()
  it("launches one app window on its own profile and stops it on close", function()
    local url = "http://127.0.0.1:8899/?token=tok"
    local state = vim.fn.tempname()
    local spawned, stopped = {}, {}
    local orig_jobstart, orig_jobwait = vim.fn.jobstart, vim.fn.jobwait
    local orig_jobstop = vim.fn.jobstop
    local orig_executable, orig_stdpath, orig_notify = vim.fn.executable, vim.fn.stdpath, vim.notify
    vim.fn.jobstart = function(cmd)
      table.insert(spawned, cmd)
      return #spawned
    end
    vim.fn.jobwait = function()
      return { -1 }
    end
    vim.fn.jobstop = function(id)
      table.insert(stopped, id)
    end
    vim.fn.executable = function(exe)
      return exe == "chromium" and 1 or 0
    end
    vim.fn.stdpath = function()
      return state
    end
    vim.notify = function() end

    browser.open(url, "app")
    browser.open(url, "app")
    browser.close()

    vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop = orig_jobstart, orig_jobwait, orig_jobstop
    vim.fn.executable, vim.fn.stdpath, vim.notify = orig_executable, orig_stdpath, orig_notify

    assert.are.equal(1, #spawned)
    assert.are.equal("chromium", spawned[1][1])
    assert.is_true(vim.tbl_contains(spawned[1], "--app=" .. url))
    local data_dir = state .. "/ipynb-peek/browser"
    assert.is_true(vim.tbl_contains(spawned[1], "--user-data-dir=" .. data_dir))
    assert.are.same({ 1 }, stopped)
  end)

  it("gives each notebook slot its own window and profile", function()
    local url = "http://127.0.0.1:8899/?token=tok"
    local state = vim.fn.tempname()
    local spawned, stopped = {}, {}
    local orig_jobstart, orig_jobwait = vim.fn.jobstart, vim.fn.jobwait
    local orig_jobstop = vim.fn.jobstop
    local orig_executable, orig_stdpath, orig_notify = vim.fn.executable, vim.fn.stdpath, vim.notify
    vim.fn.jobstart = function(cmd)
      table.insert(spawned, cmd)
      return #spawned
    end
    vim.fn.jobwait = function(jobs)
      return { vim.tbl_contains(stopped, jobs[1]) and 0 or -1 }
    end
    vim.fn.jobstop = function(id)
      table.insert(stopped, id)
    end
    vim.fn.executable = function(exe)
      return exe == "chromium" and 1 or 0
    end
    vim.fn.stdpath = function()
      return state
    end
    vim.notify = function() end

    browser.open(url, "app", nil, 1)
    browser.open(url, "app", nil, 2)
    browser.close(1)
    local running = { browser.app_running(1), browser.app_running(2) }
    browser.close()

    vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop = orig_jobstart, orig_jobwait, orig_jobstop
    vim.fn.executable, vim.fn.stdpath, vim.notify = orig_executable, orig_stdpath, orig_notify

    local data_dir = state .. "/ipynb-peek/browser"
    assert.are.equal(2, #spawned)
    assert.is_true(vim.tbl_contains(spawned[1], "--user-data-dir=" .. data_dir))
    assert.is_true(vim.tbl_contains(spawned[2], "--user-data-dir=" .. data_dir .. "-2"))
    assert.are.same({ false, true }, running)
    assert.are.same({ 1, 2 }, stopped)
  end)
end)
