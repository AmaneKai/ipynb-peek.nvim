--- PNG outputs drawn in the terminal with the kitty graphics protocol. Each
--- image is a virtual placement shown through Unicode placeholder cells, so it
--- lives in the output block's virtual lines: it scrolls, moves and goes away
--- with them, and tmux passes it on as plain text. snacks.nvim detects the
--- terminal and writes the escape sequences (wrapped for tmux); without it, or
--- in a terminal without placeholder support, callers fall back to text.
local bit = require("bit")

local M = {}

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
-- stylua: ignore
local DIACRITICS = vim.split("0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244", ",")
local MAX_CELLS = #DIACRITICS
local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local CHUNK_SIZE = 4096
-- ids carry the process in their high bits so Neovims sharing one kitty window
-- (tmux panes) do not draw each other's images; the low half of the counter
-- is left to snacks.nvim's own images
local ID_FIRST, ID_COUNT = 0x2000, 0x2000

local images = {} -- "hash:colsxrows" -> { key, id, hl, path, cols, rows, lines, bufs, backend }
local files = {} -- content hash -> { path, width, height }
local buf_files = {} -- bufnr -> { [hash] = true }
local detected = nil -- backend, false when the terminal cannot show images, nil until known
local detecting = false
local ready_callbacks = {}
local id_base = nil
local next_id = 0

local function cache_dir()
  local dir = vim.fn.stdpath("cache") .. "/ipynb-peek/images"
  vim.fn.mkdir(dir, "p")
  return dir
end

local function join(value)
  if type(value) == "table" then
    local parts = {}
    for _, item in ipairs(value) do
      if type(item) == "string" then
        parts[#parts + 1] = item
      end
    end
    return table.concat(parts)
  end
  return type(value) == "string" and value or ""
end

local function new_id()
  if not id_base then
    local pid = vim.fn.getpid()
    id_base = bit.lshift(bit.band(bit.bxor(pid, bit.rshift(pid, 10)), 0x3FF), 14)
  end
  local id = id_base + ID_FIRST + next_id
  next_id = (next_id + 1) % ID_COUNT
  return id
end

local function terminal_backend(terminal)
  return {
    cell_size = function()
      local size = terminal.size()
      return size.cell_width, size.cell_height
    end,
    transmit = function(id, path, cols, rows)
      if terminal.env().remote then
        local fd = io.open(path, "rb")
        if not fd then
          return
        end
        local data = vim.base64.encode(fd:read("*a"))
        fd:close()
        for at = 1, #data, CHUNK_SIZE do
          local more = at + CHUNK_SIZE <= #data and 1 or 0
          local chunk = data:sub(at, at + CHUNK_SIZE - 1)
          if at == 1 then
            terminal.request({ a = "t", t = "d", f = 100, i = id, m = more, data = chunk })
          else
            terminal.request({ m = more, data = chunk })
          end
        end
      else
        terminal.request({ a = "t", t = "f", f = 100, i = id, data = vim.base64.encode(path) })
      end
      terminal.request({ a = "p", U = 1, i = id, p = 1, C = 1, c = cols, r = rows })
    end,
    delete = function(id)
      terminal.request({ a = "d", d = "I", i = id })
    end,
  }
end

local function snacks_terminal()
  if #vim.api.nvim_list_uis() == 0 then
    return nil
  end
  local ok, terminal = pcall(function()
    return require("snacks").image.terminal
  end)
  return ok and type(terminal) == "table" and terminal or nil
end

--- The terminal backend, or nil while the terminal is being detected and when
--- it cannot show images. Detection runs once, in the background; callbacks
--- given to on_ready run when it finds a usable terminal.
function M.backend()
  if not vim.o.termguicolors then
    return nil
  end
  if detected ~= nil or detecting then
    return detected or nil
  end
  local terminal = snacks_terminal()
  if not terminal then
    detected = false
    return nil
  end
  detecting = true
  terminal.detect(function()
    local env = terminal.env()
    detected = env.supported and env.placeholders and terminal_backend(terminal) or false
    detecting = false
    if detected then
      for _, fn in ipairs(ready_callbacks) do
        fn()
      end
    end
  end)
  return detected or nil
end

function M.on_ready(fn)
  ready_callbacks[#ready_callbacks + 1] = fn
end

--- Cells an image of {px_w}x{px_h} pixels takes in a box of at most {max_cols}
--- by {max_rows} cells of {cell_w}x{cell_h} pixels: aspect ratio kept, never
--- scaled up.
function M.fit(px_w, px_h, cell_w, cell_h, max_cols, max_rows)
  max_cols = math.max(1, math.min(max_cols, MAX_CELLS))
  max_rows = math.max(1, math.min(max_rows, MAX_CELLS))
  local scale = math.min(1, max_cols * cell_w / px_w, max_rows * cell_h / px_h)
  local cols = math.floor(px_w * scale / cell_w + 0.5)
  local rows = math.floor(px_h * scale / cell_h + 0.5)
  return math.max(1, math.min(cols, max_cols)), math.max(1, math.min(rows, max_rows))
end

--- Writes a base64 PNG to the cache, once per content, and returns
--- { path, width, height }, or nil when it is not a PNG.
local function decode(data)
  local b64 = join(data):gsub("%s", "")
  local hash = vim.fn.sha256(b64):sub(1, 32)
  if files[hash] then
    return files[hash], hash
  end
  local ok, bytes = pcall(vim.base64.decode, b64)
  if not ok or #bytes < 24 or bytes:sub(1, 8) ~= PNG_SIGNATURE or bytes:sub(13, 16) ~= "IHDR" then
    return nil
  end
  local function u32(at)
    local a, b, c, d = bytes:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local path = cache_dir() .. "/" .. hash .. ".png"
  local fd = io.open(path, "wb")
  if not fd then
    return nil
  end
  fd:write(bytes)
  fd:close()
  files[hash] = { path = path, width = u32(17), height = u32(21) }
  return files[hash], hash
end

local marks = setmetatable({}, {
  __index = function(t, n)
    t[n] = vim.fn.nr2char(tonumber(DIACRITICS[n], 16))
    return t[n]
  end,
})

--- Placeholder rows; the diacritics after each cell give its row and column.
local function grid_lines(cols, rows)
  local lines = {}
  for r = 1, rows do
    local cells = {}
    for c = 1, cols do
      cells[c] = PLACEHOLDER .. marks[r] .. marks[c]
    end
    lines[r] = table.concat(cells)
  end
  return lines
end

local function set_hl(img)
  -- the placeholder's foreground color is the image id
  vim.api.nvim_set_hl(0, img.hl, { fg = string.format("#%06x", img.id), nocombine = true })
end

--- The placeholder grid for {image} ({ mime, data, meta } of an output) in
--- {bufnr}, at most {max_cols} wide and {max_rows} tall:
--- { key, hl, lines = { row text, ... } }, or nil when it cannot be drawn.
--- The image is sent to the terminal by acquire.
function M.grid(bufnr, image, max_cols, max_rows)
  if not (image and image.mime == "image/png") then
    return nil
  end
  local backend = M.backend()
  if not backend then
    return nil
  end
  if image.file == nil then
    image.file, image.hash = decode(image.data)
    image.file = image.file or false
  end
  if not image.file then
    return nil
  end
  buf_files[bufnr] = buf_files[bufnr] or {}
  buf_files[bufnr][image.hash] = true

  -- IPython gives retina figures their logical size in the metadata
  local meta = type(image.meta) == "table" and image.meta or {}
  local px_w = tonumber(meta.width) or image.file.width
  local px_h = tonumber(meta.height) or image.file.height
  local cell_w, cell_h = backend.cell_size()
  local cols, rows = M.fit(px_w, px_h, cell_w, cell_h, max_cols, max_rows)
  local key = string.format("%s:%dx%d", image.hash, cols, rows)
  local img = images[key]
  if not img then
    local id = new_id()
    img = {
      key = key,
      id = id,
      hl = "IpynbPeekImage" .. id,
      path = image.file.path,
      cols = cols,
      rows = rows,
      lines = grid_lines(cols, rows),
      bufs = {},
    }
    set_hl(img)
    images[key] = img
  end
  return img
end

--- Whether every image of {keys} (a list) is still known; a released one has
--- to be placed again through grid.
function M.known(keys)
  for _, key in ipairs(keys) do
    if not images[key] then
      return false
    end
  end
  return true
end

--- Marks the images of {keys} ({ [key] = true }) as shown in {bufnr} and sends
--- the ones the terminal does not have yet.
function M.acquire(bufnr, keys)
  for key in pairs(keys) do
    local img = images[key]
    if img then
      img.bufs[bufnr] = true
      if not img.backend then
        img.backend = M.backend()
        if img.backend then
          img.backend.transmit(img.id, img.path, img.cols, img.rows)
        end
      end
    end
  end
end

--- Sends every shown image again. A terminal attaching to tmux later, such as
--- a new kitty window, has none of them and would leave their cells blank.
function M.resend()
  for _, img in pairs(images) do
    if img.backend then
      img.backend.transmit(img.id, img.path, img.cols, img.rows)
    end
  end
end

--- Drops the images {bufnr} shows that are not in {keep} (all with nil), and
--- frees them in the terminal once no buffer shows them.
function M.release(bufnr, keep)
  for key, img in pairs(images) do
    if not (keep and keep[key]) and (img.bufs[bufnr] or not next(img.bufs)) then
      img.bufs[bufnr] = nil
      if not next(img.bufs) then
        if img.backend then
          img.backend.delete(img.id)
        end
        images[key] = nil
      end
    end
  end
end

local function remove_file(hash)
  local file = files[hash]
  if file then
    os.remove(file.path)
    files[hash] = nil
  end
end

--- Called when {bufnr} is wiped: its images go, and the cache files no other
--- buffer uses.
function M.forget(bufnr)
  M.release(bufnr)
  local own = buf_files[bufnr] or {}
  buf_files[bufnr] = nil
  for hash in pairs(own) do
    local shared = false
    for _, other in pairs(buf_files) do
      shared = shared or other[hash] ~= nil
    end
    if not shared then
      remove_file(hash)
    end
  end
end

--- Frees every image in the terminal and removes every cache file.
function M.clear()
  for key, img in pairs(images) do
    if img.backend then
      img.backend.delete(img.id)
    end
    images[key] = nil
  end
  for hash in pairs(files) do
    remove_file(hash)
  end
  buf_files = {}
end

function M.set_highlights()
  for _, img in pairs(images) do
    set_hl(img)
  end
end

return M
