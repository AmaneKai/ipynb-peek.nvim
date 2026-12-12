--- Cell outputs drawn under their code cells as virtual lines: text, markdown,
--- errors, PNG images where the terminal can show them (image.lua), and
--- one-line stand-ins for the rest. The outputs come from the notebook state
--- ipynb.lua keeps; buffer text and the saved file are untouched.
local cells = require("ipynb-peek.cells")
local image = require("ipynb-peek.image")
local session = require("ipynb-peek.session")
local uv = vim.uv or vim.loop

local M = {}

local ns = vim.api.nvim_create_namespace("ipynb-peek-output")
local MIN_WIDTH = 20
local FALLBACK_WIDTH = 80
local REDRAW_DELAY_MS = 40
local UTF8_CHAR = "[%z\1-\127\194-\244][\128-\191]*"
local UTF8_AT = "^" .. UTF8_CHAR
local IMAGE_ORDER = { "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml" }
-- The full-output split starts with the notebook window's options.
local READING_OPTIONS = {
  colorcolumn = "",
  signcolumn = "no",
  foldcolumn = "0",
  relativenumber = false,
  list = false,
  spell = false,
  wrap = true,
  linebreak = true,
}

local HL = {
  text = "IpynbPeekOutput",
  gutter = "IpynbPeekOutputGutter",
  stderr = "IpynbPeekOutputStderr",
  error = "IpynbPeekOutputError",
  heading = "IpynbPeekOutputHeading",
  code = "IpynbPeekOutputCode",
  placeholder = "IpynbPeekOutputPlaceholder",
  more = "IpynbPeekOutputMore",
  header = "IpynbPeekOutputHeader",
  block = "IpynbPeekOutputBlock",
  gap = "IpynbPeekOutputGap",
}

local HL_LINKS = {
  [HL.text] = "Normal",
  [HL.gutter] = "NonText",
  [HL.stderr] = "DiagnosticWarn",
  [HL.error] = "DiagnosticError",
  [HL.heading] = "Title",
  [HL.code] = "Special",
  [HL.placeholder] = "Comment",
  [HL.more] = "Comment",
  [HL.header] = "IpynbPeekOutputGutter",
}

local opts = {
  enable = false,
  max_lines = 12,
  images = "placeholder",
  image_lines = 20,
  gutter = "│ ",
  header = false,
  fill = false,
  gap = 0,
  edge = false,
  margin = 0,
}
local gutter, gutter_width = "│ ", 2
local gap_rows = 0
local margin = 0
local open_hint = ":IpynbPeekOutputOpen"
local buffers = {}
local next_id = 0
local group = nil

local function join(value)
  if type(value) == "string" then
    return value
  end
  local parts = {}
  for _, item in ipairs(type(value) == "table" and value or {}) do
    if type(item) == "string" then
      parts[#parts + 1] = item
    end
  end
  return table.concat(parts)
end

local function strip_ansi(text)
  if not text:find("\27", 1, true) then
    return text
  end
  return (
    text
      :gsub("\27%][^\7\27]*\7", "")
      :gsub("\27%][^\7\27]*\27\\", "")
      :gsub("\27%[[0-?]*[ -/]*[@-~]", "")
      :gsub("\27[ -/]+[0-~]", "")
      :gsub("\27[@-_]?", "")
  )
end

local function strwidth(text)
  return text:find("[\128-\255]") and vim.api.nvim_strwidth(text) or #text
end

--- {line}, whose only control characters are carriage returns, replayed a
--- segment at a time: each one covers the start of what is shown. Nil when
--- a segment would cut into text that is not ASCII.
local function overlay(line)
  local shown, cells, from = "", 0, 1
  while from do
    local cr = line:find("\r", from, true)
    local segment = line:sub(from, (cr or 0) - 1)
    from = cr and cr + 1
    local width = strwidth(segment)
    if width >= cells then
      shown, cells = segment, width
    elseif width > 0 then
      if shown:find("[\128-\255]") then
        return nil
      end
      shown = segment .. shown:sub(width + 1)
    end
  end
  return shown
end

--- Replays carriage returns, backspaces and tabs on one line the way a
--- terminal would, so a progress bar shows only its last state.
local function settle(line)
  local replayed = line:find("\r", 1, true) and not line:find("[%z\1-\12\14-\31\127]") and overlay(line)
  if replayed then
    line = replayed
  elseif line:find("[\r\b\t]") then
    -- a wide character fills its first cell and leaves "" in the rest;
    -- spans holds the first and last cell of the one covering a cell
    local screen, spans, col, last = {}, {}, 0, 0
    for ch in line:gmatch(UTF8_CHAR) do
      if ch == "\r" then
        col = 0
      elseif ch == "\b" then
        col = math.max(0, col - 1)
      elseif ch == "\t" then
        col = col + 8 - col % 8
      else
        local width = #ch > 1 and math.max(1, vim.api.nvim_strwidth(ch)) or 1
        -- written over in part, a wide character goes, as in a terminal
        for i = col + 1, col + width do
          local span = spans[i]
          if span then
            for j = span[1], span[2] do
              screen[j], spans[j] = " ", nil
            end
          end
        end
        local span = width > 1 and { col + 1, col + width } or nil
        for i = col + 1, col + width do
          screen[i], spans[i] = "", span
        end
        screen[col + 1] = ch
        col = col + width
      end
      last = math.max(last, col)
    end
    for i = 1, last do
      screen[i] = screen[i] or " "
    end
    line = table.concat(screen, "", 1, last)
  end
  if line:find("[%z\1-\31\127]") then
    line = line:gsub("[%z\1-\31\127]", "")
  end
  return (line:gsub("%s+$", ""))
end

local function add_text(out, text, hl)
  if text == "" then
    return
  end
  text = strip_ansi(text)
  local plain = not text:find("[%z\1-\9\11-\31\127]")
  if text:sub(-1) == "\n" then
    text = text:sub(1, -2)
  end
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    if not plain then
      line = settle(line)
    elseif line:byte(-1) == 32 then
      line = line:gsub(" +$", "")
    end
    out[#out + 1] = { line, hl }
  end
end

--- Lines of a stream's {text}. When it only grew since an {earlier} part,
--- that part's ended lines are taken over: escapes other than OSC never span
--- a newline, so text added after one leaves the lines above it as they were.
--- Escapes alone after the last newline make no line of their own.
local function add_stream(out, text, hl, earlier)
  local from, old = 1, earlier and earlier.stream
  if
    old
    and #old <= #text
    and earlier.lines[1][2] == hl
    and not old:find("\27]", 1, true)
    and text:sub(1, #old) == old
  then
    from = old:match("^.*\n()") or 1
  end
  if from == 1 then
    add_text(out, text, hl)
    return
  end
  for i = 1, #earlier.lines - (strip_ansi(old:sub(from)) == "" and 0 or 1) do
    out[i] = earlier.lines[i]
  end
  if strip_ansi(text:sub(from)) ~= "" then
    add_text(out, text:sub(from), hl)
  end
end

--- Markdown as text, with heading lines and fenced code picked out.
local function add_markdown(out, text)
  local first = #out + 1
  add_text(out, text, HL.text)
  local fence = nil
  for i = first, #out do
    local line = out[i][1]
    local mark = line:match("^ ? ? ?(```+)") or line:match("^ ? ? ?(~~~+)")
    if fence then
      out[i][2] = HL.code
      if mark and mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence and not line:find("[^`~ ]") then
        fence = nil
      end
    elseif mark then
      fence = mark
      out[i][2] = HL.code
    else
      local hashes = line:match("^ ? ? ?(#+) ") or line:match("^ ? ? ?(#+)$")
      if hashes and #hashes <= 6 then
        out[i][2] = HL.heading
      end
    end
  end
end

local function head(value, n)
  if type(value) == "table" then
    local parts, len = {}, 0
    for _, item in ipairs(value) do
      if len >= n or type(item) ~= "string" then
        break
      end
      parts[#parts + 1] = item
      len = len + #item
    end
    value = table.concat(parts)
  end
  return type(value) == "string" and value:sub(1, n) or ""
end

--- Pixel size from a base64 PNG, decoding only the signature and IHDR chunk.
local function png_size(data)
  local b64 = head(data, 64):gsub("%s", ""):sub(1, 32)
  if #b64 < 32 then
    return nil
  end
  local ok, bytes = pcall(vim.base64.decode, b64)
  if not ok or #bytes < 24 or bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" or bytes:sub(13, 16) ~= "IHDR" then
    return nil
  end
  local function u32(at)
    local a, b, c, d = bytes:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

--- Lines that stand in for an image output, as { text, hl_group } pairs.
function M.image_lines(mime, data)
  local label = mime
  if mime == "image/png" then
    local width, height = png_size(data)
    if width then
      label = string.format("%s %dx%d", mime, width, height)
    end
  end
  return { { "[" .. label .. ": open the preview]", HL.placeholder } }
end

-- IPython's HTML, Javascript and similar objects carry only Python's default
-- repr as text/plain, which says less than the placeholder for their type.
local function is_default_repr(value)
  local text = join(value)
  return text:match("^<[%w_.]+ object>$") ~= nil or text:match("^<[%w_.]+ object at 0x%x+>$") ~= nil
end

--- Whether {text} ends in the line {line}; IPython ends a traceback in
--- "ename: evalue", with a bare ": " when the exception has no message.
local function ends_with_line(text, line)
  line = line:gsub("%s+$", "")
  for _, last in ipairs({ line, line .. ":" }) do
    if text == last or vim.endswith(text, "\n" .. last) then
      return true
    end
  end
  return false
end

local function pick(data)
  if data["text/markdown"] ~= nil then
    return "text/markdown"
  end
  for _, mime in ipairs(IMAGE_ORDER) do
    if data[mime] ~= nil then
      return mime
    end
  end
  local mimes = vim.tbl_keys(data)
  table.sort(mimes)
  for _, mime in ipairs(mimes) do
    if vim.startswith(mime, "image/") then
      return mime
    end
  end
  local plain = data["text/plain"]
  if plain ~= nil and (#mimes == 1 or not is_default_repr(plain)) then
    return "text/plain"
  end
  if data["text/html"] ~= nil then
    return "text/html"
  end
  for _, mime in ipairs(mimes) do
    if mime ~= "text/plain" then
      return mime
    end
  end
end

--- nbformat outputs as display parts, one per output with something to show:
--- { lines = { { text, hl_group }, ... }, kind = "error" | "markdown" | "image"
--- | nil }. An image part also has image = { mime, data, meta }; a stream
--- part has its text and output index, so given an earlier call's parts as
--- {previous}, a stream that only grew keeps the lines it had ended.
function M.format_outputs(outputs, previous)
  local parts, earlier = {}, {}
  for _, part in ipairs(previous or {}) do
    if part.stream then
      earlier[part.index] = part
    end
  end
  for i, output in ipairs(type(outputs) == "table" and outputs or {}) do
    local lines, kind, img, text = {}, nil, nil, nil
    local otype = type(output) == "table" and output.output_type or nil
    if otype == "stream" then
      text = join(output.text)
      add_stream(lines, text, output.name == "stderr" and HL.stderr or HL.text, earlier[i])
    elseif otype == "error" then
      kind = "error"
      local ename, evalue = join(output.ename), join(output.evalue)
      local header = evalue ~= "" and ename .. ": " .. evalue or ename
      local traceback = output.traceback
      if type(traceback) == "table" then
        local frames = {}
        for _, frame in ipairs(traceback) do
          frames[#frames + 1] = join(frame)
        end
        traceback = table.concat(frames, "\n")
      end
      traceback = join(traceback)
      if not ends_with_line(strip_ansi(traceback):gsub("%s+$", ""), header) then
        add_text(lines, header, HL.error)
      end
      add_text(lines, traceback, HL.error)
    elseif (otype == "execute_result" or otype == "display_data") and type(output.data) == "table" then
      local mime = pick(output.data)
      if mime == "text/markdown" then
        kind = "markdown"
        add_markdown(lines, join(output.data[mime]))
      elseif mime and vim.startswith(mime, "image/") then
        kind = "image"
        vim.list_extend(lines, M.image_lines(mime, output.data[mime]))
        local meta = type(output.metadata) == "table" and output.metadata[mime] or nil
        img = { mime = mime, data = output.data[mime], meta = meta }
      elseif mime == "text/plain" then
        add_text(lines, join(output.data[mime]), HL.text)
      elseif mime then
        local label = mime == "text/html" and "html" or mime
        lines[1] = { "[" .. label .. " output: open the preview]", HL.placeholder }
      end
    end
    if #lines > 0 then
      parts[#parts + 1] = { lines = lines, kind = kind, image = img, stream = text, index = text and i }
    end
  end
  return parts
end

--- Last byte and display width of the character starting at byte {at}.
local function char_at(text, at)
  local _, last = text:find(UTF8_AT, at)
  if not last or last == at then
    return at, 1
  end
  return last, vim.api.nvim_strwidth(text:sub(at, last))
end

--- Splits {text} into rows of at most {width} cells, breaking at the last
--- space that fits and inside words only when one is longer than a row.
--- With {limit}, stops after that many rows and also returns an estimate of
--- the rows the rest of the text would take, if any is left.
function M.wrap(text, width, limit)
  local ascii = not text:find("[\128-\255]")
  if (ascii and #text or vim.api.nvim_strwidth(text)) <= width then
    return { text }
  end
  local rows, first, n = {}, 1, #text
  while first <= n do
    if limit and #rows >= limit then
      local rest = ascii and n - first + 1 or vim.api.nvim_strwidth(text:sub(first))
      return rows, math.max(1, math.ceil(rest / width))
    end
    local last
    if ascii then
      last = math.min(n, first + width - 1)
    else
      local used = 0
      last = first - 1
      while last < n do
        local char_end, char_width = char_at(text, last + 1)
        if used + char_width > width then
          break
        end
        used = used + char_width
        last = char_end
      end
    end
    local stop = last
    if last < first then
      stop = char_at(text, first)
    elseif last < n and text:byte(last + 1) ~= 32 then
      local space = text:sub(first, last):match("^ *[^ ].*() ")
      if space then
        stop = first + space - 2
      end
    end
    rows[#rows + 1] = (text:sub(first, stop):gsub("%s+$", ""))
    first = text:find("[^ ]", stop + 1) or n + 1
  end
  return rows
end

--- Rows a line not wrapped for display would take, from its display width.
local function row_estimate(text, width)
  if #text <= width then
    return 1
  end
  return math.max(1, math.ceil(strwidth(text) / width))
end

--- The first {limit} rows of {lines} wrapped to {width}, each with the index
--- of its line, and an estimate of the rows left out. Only text that can show
--- is wrapped.
local function head_rows(lines, width, limit)
  local rows, hidden = {}, 0
  for li, line in ipairs(lines) do
    if #rows >= limit then
      hidden = hidden + row_estimate(line[1], width)
    else
      local wrapped, more = M.wrap(line[1], width, limit - #rows)
      for _, text in ipairs(wrapped) do
        rows[#rows + 1] = { text, line[2], li }
      end
      hidden = hidden + (more or 0)
    end
  end
  return rows, hidden
end

--- The last rows {text} wraps to, at most {limit} of them, and an estimate of
--- the rows before them. A long line wraps only a slice of its end, so its
--- breaks can fall elsewhere than in a wrap from the start of the line.
local function last_rows(text, width, limit)
  local from = #text - (limit + 1) * width * 4
  if from > 1 then
    from = text:find("[^\128-\191]", from) or from
    local rows = M.wrap(text:sub(from), width)
    if #rows > limit then
      local hidden = row_estimate(text:sub(1, from - 1), width) + #rows - limit
      return vim.list_slice(rows, #rows - limit + 1), hidden
    end
  end
  local rows = M.wrap(text, width)
  local keep = math.min(#rows, limit)
  return vim.list_slice(rows, #rows - keep + 1), #rows - keep
end

--- The last {limit} rows of {lines} wrapped to {width}, each with the index of
--- its line, and an estimate of the rows left out.
local function tail_rows(lines, width, limit)
  local reversed, hidden = {}, 0
  for i = #lines, 1, -1 do
    local line = lines[i]
    if #reversed >= limit then
      hidden = hidden + row_estimate(line[1], width)
    else
      local rows, before = last_rows(line[1], width, limit - #reversed)
      for r = #rows, 1, -1 do
        reversed[#reversed + 1] = { rows[r], line[2], i }
      end
      hidden = hidden + before
    end
  end
  local rows = {}
  for i = #reversed, 1, -1 do
    rows[#rows + 1] = reversed[i]
  end
  return rows, hidden
end

--- With fill, every chunk of a block also takes IpynbPeekOutputBlock, on top.
local function band(hl)
  return opts.fill and { hl, HL.block } or hl
end

--- Ends {line} in the {n} cells it leaves of the block's width: blank before
--- an {edge}, under the block group with fill, then the edge chunk. Every row
--- of a block ends here.
local function finish(line, n, edge)
  if n > 0 and (opts.fill or edge) then
    line[#line + 1] = { string.rep(" ", n), opts.fill and { HL.text, HL.block } or nil }
  end
  if edge then
    line[#line + 1] = { edge[1], edge[2] }
  end
  return line
end

local function chunks(row, width, edge)
  local line = { { gutter, band(HL.gutter) } }
  if row[1] ~= "" then
    line[2] = { row[1], band(row[2]) }
  end
  return finish(line, width - strwidth(row[1]), edge)
end

--- virt_lines for {parts} wrapped to {width}. Past {max_lines} rows the block
--- keeps the first rows, or an error's last ones (where the error itself is),
--- or with {follow} the last rows of the whole block, the end of output that
--- is still coming in. A row naming {hint} stands where the rows left out are:
--- "... N more lines" after kept rows, "... N earlier lines" above them, N the
--- lines none of whose rows show. Each
--- part wraps only the rows it could show, so output far over the cap stays
--- cheap. {image_rows}, if given, returns the virt_lines of an image part, or
--- nil to show its placeholder line; those rows are shown whole and are not
--- counted against {max_lines}. An {edge} chunk ends every text row, after
--- {width}.
function M.virt_lines(parts, width, max_lines, hint, follow, image_rows, edge)
  local wrapped, pictures, from_end, sizes, total, end_total = {}, {}, {}, {}, 0, 0
  for i, part in ipairs(parts) do
    from_end[i] = follow == true or part.kind == "error"
    pictures[i] = part.image and image_rows and image_rows(part) or nil
    if pictures[i] then
      wrapped[i], sizes[i] = {}, 0
    else
      local rows, hidden = (from_end[i] and tail_rows or head_rows)(part.lines, width, max_lines)
      wrapped[i] = rows
      sizes[i] = #rows + hidden
      total = total + sizes[i]
      if from_end[i] then
        end_total = end_total + sizes[i]
      end
    end
  end
  if total == 0 and next(pictures) == nil then
    return nil
  end

  local take = {}
  if total <= max_lines then
    for i, rows in ipairs(wrapped) do
      take[i] = #rows
    end
  else
    local budget = max_lines - 1
    local start_total = total - end_total
    local start_left = math.min(start_total, math.max(budget - end_total, math.floor(budget / 2)))
    local end_left = math.min(end_total, budget - start_left)
    for i = 1, #parts do
      if not from_end[i] then
        take[i] = math.min(#wrapped[i], start_left)
        start_left = start_left - take[i]
      end
    end
    for i = #parts, 1, -1 do
      if from_end[i] then
        take[i] = math.min(#wrapped[i], end_left)
        end_left = end_left - take[i]
      end
    end
  end

  -- Rows left out follow the kept rows of a part read from the start and
  -- precede those of a part read from the end. Adjacent ones make one gap;
  -- with several gaps the row goes last.
  local virt, shown, gap, gaps, left = {}, 0, nil, 0, 0
  local function leave_out(n)
    if n > 0 and gap ~= #virt + 1 then
      gap, gaps = #virt + 1, gaps + 1
    end
  end
  for i, rows in ipairs(wrapped) do
    if pictures[i] then
      vim.list_extend(virt, pictures[i])
    else
      local first = 1
      if from_end[i] then
        leave_out(sizes[i] - take[i])
        first = #rows - take[i] + 1
      end
      for r = first, first + take[i] - 1 do
        virt[#virt + 1] = chunks(rows[r], width, edge)
      end
      shown = shown + take[i]
      if take[i] == 0 then
        left = left + #parts[i].lines
      elseif from_end[i] then
        left = left + rows[first][3] - 1
      else
        left = left + #parts[i].lines - rows[take[i]][3]
      end
      if not from_end[i] then
        leave_out(sizes[i] - take[i])
      end
    end
  end
  local hidden = total - shown
  if hidden > 0 then
    if gaps > 1 then
      gap = #virt + 1
    end
    local where = gap == 1 and #virt > 0 and "earlier" or "more"
    -- no count when only the rest of a line that shows in part is left out
    local text = string.format("... %s: %s", where, hint)
    if left > 0 then
      text = string.format("... %d %s %s: %s", left, where, left == 1 and "line" or "lines", hint)
    end
    -- cut to the block, or the edge or the window clips it mid-word
    if strwidth(text) > width then
      text = M.wrap(text, width, 1)[1]
    end
    local row = { { gutter, band(HL.gutter) }, { text, band(HL.more) } }
    table.insert(virt, gap, finish(row, width - strwidth(text), edge))
  end
  return virt
end

--- The row opts.header gives a block {width} cells wide, or nil.
local function header_row(width, info, edge)
  local row = opts.header(width, info)
  if type(row) == "string" then
    row = { { row } }
  end
  if type(row) ~= "table" then
    return nil
  end
  local line, used = {}, 0
  for _, chunk in ipairs(row) do
    if type(chunk) == "table" and type(chunk[1]) == "string" and chunk[1] ~= "" then
      line[#line + 1] = { chunk[1], band(chunk[2] or HL.header) }
      used = used + strwidth(chunk[1])
    end
  end
  return #line > 0 and finish(line, width - used, edge) or nil
end

--- The edge opts.edge gives the cell at 1-based {cell}, its block anchored on
--- 1-based {row}, as a fresh { text, hl } chunk, or nil.
local function edge_at(bufnr, cell, row)
  local edge = opts.edge
  if type(edge) == "function" then
    edge = edge({ bufnr = bufnr, cell = cell, row = row })
  end
  if type(edge) == "table" and type(edge[1]) == "string" and edge[1] ~= "" then
    return { edge[1], edge[2] or HL.gutter }
  end
  return nil
end

local function edge_text(edge)
  return edge and edge[1]
end

--- Gives the edge chunk ending every row of {entry} the highlight of {edge}.
local function recolor(entry, edge)
  for _, line in ipairs(entry.virt or {}) do
    line[#line] = { line[#line][1], edge[2] }
  end
  entry.edge = edge
end

local function line_cap()
  local n = tonumber(opts.max_lines) or 12
  return math.max(1, math.floor(n))
end

local function image_cap()
  local n = tonumber(opts.image_lines) or 20
  return math.max(1, math.floor(n))
end

local function set_highlights()
  for name, link in pairs(HL_LINKS) do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
  vim.api.nvim_set_hl(0, HL.block, { default = true })
  vim.api.nvim_set_hl(0, HL.gap, { default = true })
  image.set_highlights()
end

--- image_rows for virt_lines: the placeholder grid of each image {bufnr} can
--- show at {width}, with the image keys collected in {keys}.
local function image_rows(bufnr, width, keys, edge)
  return function(part)
    local img = image.grid(bufnr, part.image, width, image_cap())
    if not img then
      return nil
    end
    keys[#keys + 1] = img.key
    local rows = {}
    for r, text in ipairs(img.lines) do
      -- the placeholder cells keep their own group: its color is the image id
      rows[r] = finish({ { gutter, band(HL.gutter) }, { text, img.hl } }, width - img.cols, edge)
    end
    return rows
  end
end

--- Text width of the current window if it shows {bufnr}, else of the first
--- window that does, less the margin; virtual lines are shared by every window
--- on the buffer.
local function text_width(bufnr, fallback)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    win = vim.fn.bufwinid(bufnr)
  end
  if win == -1 then
    return fallback or FALLBACK_WIDTH
  end
  local info = vim.fn.getwininfo(win)[1]
  return math.max(MIN_WIDTH, info.width - info.textoff - gutter_width - margin)
end

local function new_entry(nb_cell, id, previous)
  if not id then
    next_id = next_id + 1
    id = next_id
  end
  return {
    id = id,
    keys = {},
    cell_type = nb_cell.cell_type or "code",
    execution_count = type(nb_cell.execution_count) == "number" and nb_cell.execution_count or nil,
    source = join(nb_cell.source),
    dropped_at = nb_cell.dropped_at,
    parts = M.format_outputs(nb_cell.outputs, previous),
  }
end

local function new_entries(nb_cells)
  local list = {}
  for _, nb_cell in ipairs(type(nb_cells) == "table" and nb_cells or {}) do
    if type(nb_cell) == "table" then
      list[#list + 1] = new_entry(nb_cell)
    end
  end
  return list
end

--- Every entry of {state}, the ones left out of the buffer included.
local function all_entries(state)
  return vim.list_extend(vim.list_extend({}, state.cells or {}), state.detached or {})
end

--- Parsed cells of {bufnr} and, for each, the entry of {stored} (the notebook
--- state or its mirror here) that a save would take its outputs from.
local function match(bufnr, stored)
  local parsed, lines = cells.snapshot(bufnr)
  local ipynb = require("ipynb-peek.ipynb")
  local saved, sources, lead = ipynb.saved_cells(lines, parsed)
  local matched = ipynb.match_cells(stored, saved, sources)
  if lead then
    -- Text above the first marker saves as a cell of its own, with no block.
    local shifted = {}
    for i = 1, #parsed do
      shifted[i] = matched[i + 1]
    end
    matched, sources = shifted, vim.list_slice(sources, 2)
  end
  return parsed, lines, matched, sources
end

--- End of the row the cell's code ends on, the row being typed included
--- ({hold}, see cells.code_end). The mark has right gravity there: text typed
--- at that end or put in place of the row's text keeps it at the line end, and
--- at one spot its lines come after those of a left gravity mark, such as the
--- bottom edge of a frame drawn around the cell.
local function anchor(lines, cell, hold)
  local row = cells.code_end(lines, cell, hold)
  return row - 1, #lines[row]
end

--- The row cells.held_row gives when it moves where its cell's code ends,
--- else nil: a blank row amid the code holds nothing.
local function held(bufnr, insert)
  local row = cells.held_row(bufnr, insert)
  if not row then
    return nil
  end
  local parsed, lines = cells.snapshot(bufnr)
  local _, cell = cells.cell_index_at(parsed, row)
  return cell and cells.code_end(lines, cell) < row and row or nil
end

local function kind(line)
  if not line then
    return nil
  end
  if cells.is_marker(line) then
    return "marker"
  end
  return line:find("%S") and "text" or "blank"
end

--- With {now}, a draw from an edit that can move where a cell's code ends: it
--- keeps the last width, as the window reports no text offset right after the
--- line count changed. {insert} goes to cells.held_row.
local function draw(bufnr, insert, now)
  local state = buffers[bufnr]
  if not (state and state.cells and vim.api.nvim_buf_is_loaded(bufnr)) then
    return
  end
  -- Closing the session on exit reports the cells idle after image.clear ran;
  -- a draw then would send the images to the terminal again.
  if vim.v.exiting ~= vim.NIL then
    return
  end
  local width = now and state.width or text_width(bufnr, state.width)
  state.width = width
  local hold = held(bufnr, insert)
  local parsed, lines, matched = match(bufnr, state)
  state.hold, state.lines, state.tick = hold, lines, vim.api.nvim_buf_get_changedtick(bufnr)
  local sess = session.get(bufnr)
  local running = sess ~= nil and sess:is_active()
  local inline = opts.images == "inline"
  local header = type(opts.header) == "function"
  local shown, used = {}, {}
  for i, cell in ipairs(parsed) do
    local entry = matched[i]
    if entry and cell.cell_type == "code" and #entry.parts > 0 then
      local follow = running and sess.runtime:is_busy(i - 1)
      local moved = header and entry.index ~= i
      local row, col = anchor(lines, cell, hold)
      local edge = edge_at(bufnr, i, row + 1)
      if
        entry.width ~= width
        or entry.follow ~= follow
        or moved
        or edge_text(edge) ~= edge_text(entry.edge)
        or not image.known(entry.keys)
      then
        -- the edge takes the last cells of every row
        local inner = edge and math.max(1, width - strwidth(edge[1])) or width
        entry.keys = {}
        local rows = inline and image_rows(bufnr, inner, entry.keys, edge) or nil
        entry.virt = M.virt_lines(entry.parts, inner, line_cap(), open_hint, follow, rows, edge)
        local top = entry.virt
          and header
          and header_row(
            inner + gutter_width,
            { cell = i, execution_count = entry.execution_count, running = follow },
            edge
          )
        if top then
          table.insert(entry.virt, 1, top)
        end
        -- the block's full width, so a background on the gap group is a solid row
        for _ = 1, entry.virt and gap_rows or 0 do
          table.insert(entry.virt, 1, finish({ { string.rep(" ", inner + gutter_width), HL.gap } }, 0, edge))
        end
        entry.width = width
        entry.follow = follow
        entry.index = i
        entry.edge = edge
        entry.dirty = true
      elseif edge and not vim.deep_equal(edge[2], entry.edge[2]) then
        recolor(entry, edge)
        entry.dirty = true
      end
      for _, key in ipairs(entry.keys) do
        used[key] = true
      end
      shown[#shown + 1] = { entry = entry, cell = i, row = row, col = col }
    end
  end
  state.shown = shown
  -- images reach the terminal before the cells that show them
  image.acquire(bufnr, used)
  local live = {}
  for _, item in ipairs(shown) do
    local entry, row, col = item.entry, item.row, item.col
    local at = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, entry.id, {})
    if entry.dirty or at[1] ~= row or at[2] ~= col then
      vim.api.nvim_buf_set_extmark(bufnr, ns, row, col, { id = entry.id, virt_lines = entry.virt })
      entry.dirty = false
    end
    live[entry.id] = true
  end
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})) do
    if not live[mark[1]] then
      vim.api.nvim_buf_del_extmark(bufnr, ns, mark[1])
    end
  end
  image.release(bufnr, used)
end

--- Whether where a cell's code ends may have moved since the last draw: the
--- line count, the held row or the kind of the cursor row (marker, text or
--- blank) changed. Typing within a row of text changes none of them.
local function moved(bufnr, insert)
  local state = buffers[bufnr]
  local drawn = state.lines or {}
  if vim.api.nvim_buf_line_count(bufnr) ~= #drawn or held(bufnr, insert) ~= state.hold then
    return true
  end
  if bufnr ~= vim.api.nvim_get_current_buf() then
    return false
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  return kind(vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]) ~= kind(drawn[row])
end

local function schedule(bufnr)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  state.timer = state.timer or uv.new_timer()
  state.timer:stop()
  state.timer:start(
    REDRAW_DELAY_MS,
    0,
    vim.schedule_wrap(function()
      draw(bufnr)
    end)
  )
end

local function stop_timer(state)
  if state.timer and not state.timer:is_closing() then
    state.timer:stop()
    state.timer:close()
  end
  state.timer = nil
end

local function init()
  if group then
    return
  end
  group = vim.api.nvim_create_augroup("IpynbPeekOutput", { clear = true })
  set_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      for _, win in ipairs(vim.v.event.windows or {}) do
        if vim.api.nvim_win_is_valid(win) then
          schedule(vim.api.nvim_win_get_buf(win))
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      for bufnr in pairs(buffers) do
        schedule(bufnr)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      local state = buffers[args.buf]
      if state then
        stop_timer(state)
        buffers[args.buf] = nil
        image.forget(args.buf)
      end
    end,
  })
  -- an unloaded notebook frees its images in the terminal; a reload reads
  -- the outputs again
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function(args)
      if buffers[args.buf] then
        image.release(args.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = image.resend })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = image.clear })
  image.on_ready(function()
    for bufnr, state in pairs(buffers) do
      for _, entry in ipairs(all_entries(state)) do
        entry.width = nil
      end
      schedule(bufnr)
    end
  end)
end

--- The entries mirror the notebook state entry for entry, in its order and
--- with its detached cells, so matching them to the buffer pairs each cell
--- with the outputs a save would write for it.
local function enable(bufnr, nb_state)
  init()
  local state = buffers[bufnr] or {}
  buffers[bufnr] = state
  state.enabled = true
  state.cells = new_entries(nb_state.cells)
  state.detached = new_entries(nb_state.detached)
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
  -- Edits that can move where a cell's code ends place the blocks at once: any
  -- Normal mode change, which is one command, and in Insert mode the ones
  -- moved() sees. The debounced draw after every change stays the full pass.
  vim.api.nvim_create_autocmd("TextChanged", {
    group = group,
    buffer = bufnr,
    callback = function()
      -- after Ctrl-C it arrives before ModeChanged, with the hold still set
      if vim.api.nvim_buf_get_changedtick(bufnr) ~= state.tick or held(bufnr) ~= state.hold then
        draw(bufnr, nil, true)
      end
      schedule(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd("TextChangedI", {
    group = group,
    buffer = bufnr,
    callback = function()
      if moved(bufnr, true) then
        draw(bufnr, true, true)
      end
      schedule(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertEnter", "CursorMovedI" }, {
    group = group,
    buffer = bufnr,
    callback = function()
      if moved(bufnr, true) then
        draw(bufnr, true, true)
      end
    end,
  })
  -- Ctrl-C leaves Insert mode without InsertLeave, so the mode change itself
  -- ends the hold; it fires while this buffer is current, before InsertLeave.
  vim.api.nvim_create_autocmd("ModeChanged", {
    group = group,
    buffer = bufnr,
    callback = function()
      if held(bufnr) ~= state.hold then
        draw(bufnr, nil, true)
      end
    end,
  })
  -- Insert mode goes on in the window or buffer switched to.
  vim.api.nvim_create_autocmd("BufLeave", {
    group = group,
    buffer = bufnr,
    callback = function()
      if state.hold then
        draw(bufnr, false, true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = bufnr,
    callback = function()
      draw(bufnr)
    end,
  })
  draw(bufnr)
end

local function disable(bufnr)
  local state = buffers[bufnr] or {}
  buffers[bufnr] = state
  stop_timer(state)
  state.enabled = false
  state.cells = nil
  state.detached = nil
  state.shown = nil
  state.lines = nil
  image.release(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    if group then
      vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
    end
  end
end

local function notebook_state(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) or not vim.api.nvim_buf_get_name(bufnr):match("%.ipynb$") then
    return nil
  end
  local state = vim.b[bufnr].ipynb_state
  return type(state) == "table" and type(state.cells) == "table" and state or nil
end

function M.is_enabled(bufnr)
  return buffers[bufnr] ~= nil and buffers[bufnr].cells ~= nil
end

--- Called when {bufnr} is read, with its fresh notebook state.
function M.attach(bufnr, nb_state)
  local state = buffers[bufnr]
  local on = opts.enable
  if state and state.enabled ~= nil then
    on = state.enabled
  end
  if on then
    enable(bufnr, nb_state)
  end
end

--- Called when a report gave the code cell at 1-based {pos} the outputs of
--- {nb_cell}, after ipynb.lua put the stored cells in the order of {parsed},
--- the cells a save writes.
--- The entries follow the same way.
function M.update(bufnr, parsed, sources, pos, nb_cell)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  local aligned, detached = require("ipynb-peek.ipynb").align_cells(state, parsed, sources, function(cell)
    return new_entry({ cell_type = cell.cell_type })
  end)
  aligned[pos] = new_entry(nb_cell, aligned[pos].id, aligned[pos].parts)
  state.cells, state.detached = aligned, detached
  draw(bufnr)
end

--- Called when a cell of {bufnr} starts or stops running; while it runs, its
--- block shows the end of its output.
function M.running_changed(bufnr)
  draw(bufnr)
end

--- Asks opts.edge again for each block the last draw of {bufnr} placed, at
--- the row its mark is on now, without parsing the buffer. A block whose edge
--- only changed highlight takes it in place; one whose edge text came, went
--- or changed is drawn again after the usual delay.
function M.restyle(bufnr)
  local state = buffers[bufnr]
  if not (state and state.cells and state.shown) or type(opts.edge) ~= "function" then
    return
  end
  local stale = false
  for _, item in ipairs(state.shown) do
    local entry = item.entry
    local at = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, entry.id, {})
    if at[1] and entry.virt then
      local edge = edge_at(bufnr, item.cell, at[1] + 1)
      if edge_text(edge) ~= edge_text(entry.edge) then
        stale = true
      elseif edge and not vim.deep_equal(edge[2], entry.edge[2]) then
        recolor(entry, edge)
        vim.api.nvim_buf_set_extmark(bufnr, ns, at[1], at[2], { id = entry.id, virt_lines = entry.virt })
      end
    end
  end
  if stale then
    schedule(bufnr)
  end
end

--- Called after a save with the cells of the fresh notebook state, one per
--- buffer cell in buffer order; cells left out of the buffer are gone.
function M.resync(bufnr, nb_cells)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  local parsed, _, matched, sources = match(bufnr, state)
  local list = {}
  for i, cell in ipairs(parsed) do
    local entry = matched[i] or new_entry({ cell_type = cell.cell_type })
    local saved = type(nb_cells) == "table" and nb_cells[i]
    entry.cell_type = cell.cell_type
    entry.source = type(saved) == "table" and join(saved.source) or sources[i]
    entry.dropped_at = nil
    list[i] = entry
  end
  state.cells, state.detached = list, {}
end

--- Turns the output block of {bufnr} "on", "off" or, with "toggle" or nil,
--- the other way.
function M.set(bufnr, mode)
  if mode == nil or mode == "" or mode == "toggle" then
    mode = M.is_enabled(bufnr) and "off" or "on"
  end
  if mode == "off" then
    disable(bufnr)
    return
  end
  if mode ~= "on" then
    vim.notify("[ipynb-peek] output must be on, off or toggle", vim.log.levels.ERROR)
    return
  end
  if M.is_enabled(bufnr) then
    return
  end
  local nb_state = notebook_state(bufnr)
  if not nb_state then
    vim.notify("[ipynb-peek] the current buffer is not an .ipynb notebook", vim.log.levels.WARN)
    return
  end
  enable(bufnr, nb_state)
end

local function shows_error(entry)
  if entry.parts then
    for _, part in ipairs(entry.parts) do
      if part.kind == "error" then
        return true
      end
    end
    return false
  end
  for _, out in ipairs(type(entry.outputs) == "table" and entry.outputs or {}) do
    if type(out) == "table" and out.output_type == "error" then
      return true
    end
  end
  return false
end

--- A function of a 0-based cell index of {bufnr}: whether the outputs that
--- cell shows, the saved ones before any run, hold an error.
function M.error_cells(bufnr)
  local stored = M.is_enabled(bufnr) and buffers[bufnr] or notebook_state(bufnr)
  local matched = stored and select(3, match(bufnr, stored)) or {}
  return function(index)
    local entry = matched[index + 1]
    return entry ~= nil and shows_error(entry)
  end
end

--- Opens the full output of the code cell at {row} in a scratch split.
function M.open(bufnr, row)
  local stored = M.is_enabled(bufnr) and buffers[bufnr] or notebook_state(bufnr)
  if not stored then
    vim.notify("[ipynb-peek] the current buffer is not an .ipynb notebook", vim.log.levels.WARN)
    return
  end
  local parsed, _, matched = match(bufnr, stored)
  local index, cell = cells.cell_index_at(parsed, row)
  if not cell or cell.cell_type ~= "code" then
    vim.notify("[ipynb-peek] cursor is not inside a code cell", vim.log.levels.WARN)
    return
  end
  local entry = matched[index + 1]
  local parts = entry and (entry.parts or M.format_outputs(entry.outputs)) or {}
  if #parts == 0 then
    vim.notify("[ipynb-peek] cell " .. (index + 1) .. " has no output", vim.log.levels.INFO)
    return
  end
  local text, is_markdown = {}, true
  for _, part in ipairs(parts) do
    is_markdown = is_markdown and part.kind == "markdown"
    for _, line in ipairs(part.lines) do
      text[#text + 1] = line[1]
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  pcall(vim.api.nvim_buf_set_name, buf, string.format("cell %d output", index + 1))
  if is_markdown then
    vim.bo[buf].filetype = "markdown"
  end
  local cap = math.floor(vim.o.lines / 2)
  local win = vim.api.nvim_open_win(buf, true, { split = "below", win = 0, height = math.max(3, cap) })
  for option, value in pairs(READING_OPTIONS) do
    vim.api.nvim_set_option_value(option, value, { scope = "local", win = win })
  end
  -- sized by the rows the text wraps to; past the cap there is nothing to measure
  if #text < cap then
    local rows = vim.api.nvim_win_text_height(win, {}).all
    vim.api.nvim_win_set_height(win, math.max(3, math.min(rows, cap)))
  end
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true, desc = "Close output" })
  return buf
end

--- {open_key} is the mapping named in the "... more lines" row.
function M.setup(user_opts, open_key)
  opts = vim.tbl_extend("force", opts, user_opts or {})
  gutter = type(opts.gutter) == "string" and opts.gutter or "│ "
  gutter_width = vim.api.nvim_strwidth(gutter)
  gap_rows = math.max(0, math.floor(tonumber(opts.gap) or 0))
  margin = math.max(0, math.floor(tonumber(opts.margin) or 0))
  open_hint = open_key or ":IpynbPeekOutputOpen"
  for bufnr, state in pairs(buffers) do
    for _, entry in ipairs(all_entries(state)) do
      entry.width = nil
    end
    draw(bufnr)
  end
  if opts.enable then
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      local nb_state = buffers[bufnr] == nil and notebook_state(bufnr)
      if nb_state then
        enable(bufnr, nb_state)
      end
    end
  end
end

return M
