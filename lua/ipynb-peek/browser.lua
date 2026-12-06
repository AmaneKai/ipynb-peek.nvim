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

--- Opens `url` according to `preference`:
---   - `false`: headless / SSH mode (notify URL only, do not launch a browser)
---   - `table` (e.g. `{ "surf" }`): spawn detached process with `url` substituted
---     for "{url}" or appended
---   - `"default"` or `nil`: `vim.ui.open(url)`
function M.open(url, preference)
  if preference == false then
    vim.notify("[ipynb-peek] preview available at " .. url, vim.log.levels.INFO)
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
