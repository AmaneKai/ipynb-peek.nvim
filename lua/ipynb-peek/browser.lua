--- Minimal browser launcher: no OS window-closing hacks, no Chromium/Firefox drivers.
local M = {}

--- Pure helper: returns the command list when `preference` is a custom command
--- table, or nil otherwise. Arguments containing "{url}" get the URL substituted
--- (e.g. `{ "chromium", "--app={url}" }`); without a placeholder the URL is
--- appended (e.g. `{ "surf" }`).
function M.command(url, preference)
  if type(preference) ~= "table" or #preference == 0 then
    return nil
  end
  local cmd, substituted = {}, false
  for _, arg in ipairs(preference) do
    local replaced, n = tostring(arg):gsub("{url}", function()
      return url
    end)
    cmd[#cmd + 1] = replaced
    substituted = substituted or n > 0
  end
  if not substituted then
    cmd[#cmd + 1] = url
  end
  return cmd
end

M.app_browsers = {
  "brave",
  "brave-browser",
  "chromium",
  "chromium-browser",
  "google-chrome-stable",
  "google-chrome",
}
M.app_profile = "ipynb-peek"

-- One app window per notebook slot, each on its own profile dir, so a window
-- lives and closes with its own session. Per slot: job; handoff_url, launched
-- into a browser another Neovim owns; fallback_url, handed to vim.ui.open.
-- Neither URL can be tracked, so reopening the same one is skipped.
local windows = {}

local function window(slot)
  slot = slot or 1
  windows[slot] = windows[slot] or {}
  return windows[slot]
end

--- Returns `configured` when it is executable, else the first installed
--- Chromium-family browser from `M.app_browsers`, or nil.
function M.find_app_browser(configured)
  if type(configured) == "string" and configured ~= "" then
    return vim.fn.executable(configured) == 1 and configured or nil
  end
  for _, exe in ipairs(M.app_browsers) do
    if vim.fn.executable(exe) == 1 then
      return exe
    end
  end
  return nil
end

--- Pure helper: an app window (no tabs or URL bar) on a dedicated profile, so it
--- never merges into the everyday browser session. On Wayland the window class is
--- "<browser>-127.0.0.1__-<M.app_profile>"; `--class` only applies on X11.
function M.app_command(url, exe, data_dir)
  return {
    exe,
    "--user-data-dir=" .. data_dir,
    "--profile-directory=" .. M.app_profile,
    "--class=" .. M.app_profile,
    "--no-first-run",
    "--no-default-browser-check",
    "--app=" .. url,
  }
end

--- Profile dir of the app window for notebook slot `slot` (default 1): slot 1
--- keeps the original dir, slot k gets a sibling with the suffix "-k".
function M.profile_dir(slot)
  local dir = vim.fn.stdpath("state") .. "/ipynb-peek/browser"
  if slot and slot > 1 then
    return dir .. "-" .. slot
  end
  return dir
end

--- True while the app window of `slot` (default 1) runs.
function M.app_running(slot)
  local job = window(slot).job
  return job ~= nil and vim.fn.jobwait({ job }, 0)[1] == -1
end

--- True when a live browser process on this host holds the profile in
--- `data_dir` (Chromium's SingletonLock is a symlink to "<hostname>-<pid>"). A
--- launch then only hands the URL to that process and exits.
function M.profile_in_use(data_dir)
  local target = vim.uv.fs_readlink(data_dir .. "/SingletonLock")
  local pid = target and target:match("^" .. vim.pesc(vim.uv.os_gethostname()) .. "%-(%d+)$")
  return pid ~= nil and vim.uv.kill(tonumber(pid), 0) == 0
end

local function notify(msg, level)
  vim.notify("[ipynb-peek] " .. msg, level)
end

local function open_app(url, app_browser, slot)
  local win = window(slot)
  local data_dir = M.profile_dir(slot)
  if M.app_running(slot) then
    notify("preview window already open", vim.log.levels.INFO)
    return
  end
  if win.handoff_url == url and M.profile_in_use(data_dir) then
    notify(
      "preview window is open in another Neovim's browser; :IpynbPeekClose first for a new one",
      vim.log.levels.INFO
    )
    return
  end
  if win.fallback_url == url then
    notify(
      "preview already opened in the default browser; :IpynbPeekClose first to open it again",
      vim.log.levels.INFO
    )
    return
  end
  local exe = M.find_app_browser(app_browser)
  if not exe then
    local reason = type(app_browser) == "string"
        and app_browser ~= ""
        and ("app_browser " .. app_browser .. " is not executable")
      or ('browser = "app" needs one of: ' .. table.concat(M.app_browsers, ", "))
    notify(reason .. "; opening the default browser instead", vim.log.levels.WARN)
    win.fallback_url = url
    vim.ui.open(url)
    return
  end
  vim.fn.mkdir(data_dir, "p", 448)
  local handoff = M.profile_in_use(data_dir)
  local job, last_error
  -- Not detached: the window closes with :IpynbPeekClose and with Neovim.
  job = vim.fn.jobstart(M.app_command(url, exe, data_dir), {
    on_stderr = function(_, data)
      for _, line in ipairs(data) do
        if line:find("%S") then
          last_error = vim.trim(line):sub(1, 200)
        end
      end
    end,
    on_exit = function(_, code)
      if win.job ~= job then
        return
      end
      win.job = nil
      if code ~= 0 then
        notify(
          ("%s exited (code %d)%s; preview at %s"):format(
            exe,
            code,
            last_error and (": " .. last_error) or "",
            url
          ),
          vim.log.levels.ERROR
        )
      end
    end,
  })
  if job <= 0 then
    notify("failed to start " .. exe .. "; preview at " .. url, vim.log.levels.ERROR)
    return
  end
  win.job = job
  win.handoff_url = handoff and url or nil
end

local function close_window(slot)
  local win = windows[slot]
  windows[slot] = nil
  local job = win and win.job
  if job then
    -- cleared first, so the exit it causes is not reported as a crash
    win.job = nil
    pcall(vim.fn.jobstop, job)
  end
end

--- Closes the app window `browser = "app"` opened for notebook slot `slot`, if
--- it still runs; with no slot, every one.
function M.close(slot)
  if slot then
    close_window(slot)
    return
  end
  for open_slot in pairs(windows) do
    close_window(open_slot)
  end
end

--- Opens `url` according to `preference`:
---   - `false`: headless / SSH mode (notify URL only, do not launch a browser)
---   - `"app"`: Chromium-family app window, reused while it is open
---   - `table` (e.g. `{ "surf" }`): spawn detached process with `url` substituted
---     for "{url}" or appended
---   - `"default"` or `nil`: `vim.ui.open(url)`
--- `opts.app_browser` overrides the executable for `"app"`; `opts.copy_url` also
--- copies the URL over OSC 52 when `preference` is false. `slot` (default 1) is
--- the notebook's slot, which picks its `"app"` window.
function M.open(url, preference, opts, slot)
  opts = opts or {}
  if preference == false then
    local copied = opts.copy_url
      and pcall(function()
        require("vim.ui.clipboard.osc52").copy("+")({ url }, "v")
      end)
    vim.notify(
      "[ipynb-peek] preview available at " .. url .. (copied and " (copied)" or ""),
      vim.log.levels.INFO
    )
    return
  end
  if preference == "app" then
    open_app(url, opts.app_browser, slot)
    return
  end
  local cmd = M.command(url, preference)
  if cmd then
    vim.fn.jobstart(cmd, { detach = true })
    return
  end
  vim.ui.open(url)
end

return M
