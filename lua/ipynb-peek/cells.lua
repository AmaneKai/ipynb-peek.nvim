local M = {}

local cached_bufnr = nil
local cached_changedtick = nil
local cached_cells = nil
local cached_lines = nil

--- Scans one quoted token starting at `start_idx` in `list`.
--- Returns (token_or_nil, next_index).
local function scan_quoted_token(list, start_idx)
  local quote = list:sub(start_idx, start_idx)
  local j, len = start_idx + 1, #list
  local buf = {}
  while j <= len do
    local ch = list:sub(j, j)
    if ch == "\\" and j < len then
      table.insert(buf, list:sub(j + 1, j + 1))
      j = j + 2
    elseif ch == quote then
      -- format_marker writes tags as JSON strings
      local ok, decoded = false, nil
      if quote == '"' then
        ok, decoded = pcall(vim.json.decode, list:sub(start_idx, j))
      end
      return ok and type(decoded) == "string" and decoded or table.concat(buf), j + 1
    else
      table.insert(buf, ch)
      j = j + 1
    end
  end
  return nil, len + 1
end

--- Scans quoted tag strings inside `tags=[...]` in a single pass so mixed
--- quotes and embedded apostrophes/quotes preserve exact order and values.
--- Also returns `line` without the list, so a tag cannot pass for an attribute.
local function parse_tags(line)
  local tags = {}
  local open_at, list_start = line:find("tags%s*=%s*%[")
  if not open_at then
    return tags, line
  end
  local i, len = list_start + 1, #line
  while i <= len do
    local ch = line:sub(i, i)
    if ch == "]" then
      return tags, line:sub(1, open_at - 1) .. line:sub(i + 1)
    elseif ch == '"' or ch == "'" then
      local tok, next_i = scan_quoted_token(line, i)
      if tok ~= nil then
        table.insert(tags, tok)
      end
      i = next_i
    else
      i = i + 1
    end
  end
  return {}, line
end

--- Extracts a marker-line boolean attribute (`editable=false` / `deletable=false`)
--- with strict word boundaries so `uneditable=false` does not match `editable=false`.
local function parse_bool_attr(line, name)
  return line:match("%f[%w_]" .. name .. "%s*=%s*false%f[^%w_]") == nil
end

--- Matches `# %%` or `#%%` only when followed by end-of-line or whitespace,
--- so IPython cell magics like `# %%timeit` or `# %%bash` do NOT split cells.
local function match_marker(line)
  if line:match("^# ?%%%%$") then
    return ""
  end
  return line:match("^# ?%%%%(%s.*)$")
end

--- Whether {line} is a cell marker.
function M.is_marker(line)
  return type(line) == "string" and match_marker(line) ~= nil
end

local leader_aug = vim.api.nvim_create_augroup("IpynbPeekMarkerLeader", { clear = true })

--- bufnr -> token of the change listener attach() left on it. A listener whose
--- token was replaced detaches on its next call.
local listeners = {}

--- Python's 'comments' take a marker for a comment, so with "o" or "r" in
--- 'formatoptions' a row opened from one by o, O or Enter starts with "# ".
--- Clears that leader when the row lands in a code cell or before the first
--- marker; markdown and raw rows are stored as "# " comments and keep it, as
--- do rows opened from ordinary comments.
function M.attach(bufnr)
  vim.api.nvim_clear_autocmds({ group = leader_aug, buffer = bufnr })
  local token = {}
  listeners[bufnr] = token
  -- row and changedtick of the last change when it added exactly one row
  local opened
  local seen_row

  vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, _, tick, first, last, new_last)
      if listeners[bufnr] ~= token then
        return true
      end
      opened = nil
      if new_last == last + 1 then
        -- o and O insert a row; Enter splits one and the tail is the new row
        if last == first then
          opened = { row = first + 1, tick = tick }
        elseif last == first + 1 then
          opened = { row = first + 2, tick = tick }
        end
      end
    end,
    on_detach = function()
      if listeners[bufnr] == token then
        listeners[bufnr] = nil
      end
    end,
  })

  local function note()
    if vim.api.nvim_get_current_buf() == bufnr then
      seen_row = vim.api.nvim_win_get_cursor(0)[1]
    end
  end

  -- o, O and Enter reach Insert mode with no Normal-mode event in between,
  -- so a row added before one fires was not opened by them
  local function forget()
    opened = nil
    note()
  end

  local function clear_opened_leader()
    if vim.api.nvim_get_current_buf() ~= bufnr then
      return
    end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if
      seen_row
      and opened
      and opened.row == row
      and opened.tick == vim.api.nvim_buf_get_changedtick(bufnr)
    then
      -- o and Enter open the row below the cursor's old row, O the row above it
      local from = (row == seen_row + 1 and row - 1) or (row == seen_row and row + 1)
      local text = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]
      local source = from and vim.api.nvim_buf_get_lines(bufnr, from - 1, from, false)[1]
      if source and text:match("^#%s*$") and match_marker(source) then
        local _, cell = M.cell_index_at(M.snapshot(bufnr), row)
        if not cell or cell.cell_type == "code" then
          vim.api.nvim_buf_set_text(bufnr, row - 1, 0, row - 1, #text, {})
          vim.api.nvim_win_set_cursor(0, { row, 0 })
        end
      end
    end
    opened = nil
    note()
  end

  vim.api.nvim_create_autocmd({ "CursorMoved", "TextChanged" }, {
    group = leader_aug,
    buffer = bufnr,
    callback = forget,
  })
  vim.api.nvim_create_autocmd({ "InsertEnter", "CursorMovedI", "TextChangedI" }, {
    group = leader_aug,
    buffer = bufnr,
    callback = clear_opened_leader,
  })
  note()
end

--- Pure line-array parser (no buffer required). Returns an array of
--- { start_line, end_line, cell_type, tags, editable, deletable } (1-based inclusive).
function M.parse_lines(lines)
  local parsed = {}
  local current = nil
  if type(lines) ~= "table" then
    return parsed
  end

  for line_number, line in ipairs(lines) do
    local rest = type(line) == "string" and match_marker(line) or nil
    if rest ~= nil then
      if current then
        current.end_line = line_number - 1
        table.insert(parsed, current)
      end
      local is_md = rest:match("^%s*%[markdown%]") ~= nil
      local is_raw = rest:match("^%s*%[raw%]") ~= nil
      local tags, attrs = parse_tags(rest)
      current = {
        start_line = line_number,
        cell_type = is_md and "markdown" or (is_raw and "raw" or "code"),
        tags = tags,
        editable = parse_bool_attr(attrs, "editable"),
        deletable = parse_bool_attr(attrs, "deletable"),
      }
    end
  end

  if current then
    current.end_line = #lines
    table.insert(parsed, current)
  end

  return parsed
end

function M.snapshot(bufnr)
  local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  if bufnr == cached_bufnr and changedtick == cached_changedtick then
    return cached_cells, cached_lines
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local parsed = M.parse_lines(lines)
  cached_bufnr = bufnr
  cached_changedtick = changedtick
  cached_cells = parsed
  cached_lines = lines
  return parsed, lines
end

function M.invalidate(bufnr)
  if bufnr ~= nil and bufnr ~= cached_bufnr then
    return
  end
  cached_bufnr = nil
  cached_changedtick = nil
  cached_cells = nil
  cached_lines = nil
end

function M.parse(bufnr)
  local parsed = M.snapshot(bufnr)
  return parsed
end

function M.cell_index_at(parsed, line)
  for position, cell in ipairs(parsed) do
    if line >= cell.start_line and line <= cell.end_line then
      return position - 1, cell
    end
  end
  return nil
end

--- Position of buffer `line` inside its cell: 0-based cell index, offset from
--- the `# %%` marker (0 is the marker itself) and the number of body lines.
function M.line_in_cell(parsed, line)
  local index, cell = M.cell_index_at(parsed, line)
  if index == nil then
    return nil
  end
  return index, line - cell.start_line, cell.end_line - cell.start_line
end

--- Buffer row of line `line` of cell `cell_index` (0 is the marker), clamped to the
--- cell. With `tail` (0..1) the target lies that far into the cell's lines from
--- `line` on. Returns nil for a cell or line that is not there.
function M.line_row(bufnr, cell_index, line, tail)
  local cell = type(cell_index) == "number" and M.parse(bufnr)[cell_index + 1]
  if not cell or type(line) ~= "number" then
    return nil
  end
  local lines = cell.end_line - cell.start_line
  local offset = line
  if type(tail) == "number" then
    offset = line + math.floor(tail * math.max(0, lines - line + 1))
  end
  local row = cell.start_line + math.max(0, math.min(offset, lines))
  return math.min(row, vim.api.nvim_buf_line_count(bufnr))
end

--- Moves the cursor of `win` to the line_row() target and scrolls so it sits at
--- `ratio` of the window height, as near as wrapping, virtual lines and 'scrolloff'
--- allow. Returns the buffer row, or nil.
function M.place_line(win, bufnr, cell_index, line, tail, ratio)
  local row = M.line_row(bufnr, cell_index, line, tail)
  if not row or type(ratio) ~= "number" then
    return nil
  end
  local height = vim.api.nvim_win_get_height(win)
  local want = math.max(1, math.min(height, math.floor(ratio * height) + 1))
  vim.api.nvim_win_call(win, function()
    local top = math.max(1, row - want + 1)
    -- winline() counts wrapped rows and virtual lines, so settle on the real offset
    for _ = 1, 3 do
      vim.fn.winrestview({ lnum = row, topline = top, topfill = 0 })
      local next_top = math.max(1, math.min(row, vim.fn.line("w0") + vim.fn.winline() - want))
      if next_top == top then
        break
      end
      top = next_top
    end
  end)
  return row
end

--- 1-based row the code of {cell} ends on, given all buffer {lines}: its last
--- non-blank body row, or its last row when the body is blank. A {hold} row
--- below that and inside the cell, the row being typed, ends it instead.
function M.code_end(lines, cell, hold)
  local last = cell.end_line
  for row = cell.end_line, cell.start_line + 1, -1 do
    if lines[row]:find("%S") then
      last = row
      break
    end
  end
  if hold and hold > last and hold <= cell.end_line then
    return hold
  end
  return last
end

--- 1-based cursor row when {bufnr} is the current buffer, Insert mode is on
--- and the row is blank, else nil: the row code_end holds. A row with text
--- needs no hold, the code ends on or below it anyway. {insert}, when given,
--- replaces the mode check, which reads wrong inside InsertEnter and
--- InsertLeave.
function M.held_row(bufnr, insert)
  if bufnr ~= vim.api.nvim_get_current_buf() then
    return nil
  end
  if insert == nil then
    local mode = vim.api.nvim_get_mode().mode
    insert = mode:find("^[iR]") ~= nil or mode == "niI" or mode == "niR" or mode == "niV"
  end
  if not insert then
    return nil
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]
  return line and not line:find("%S") and row or nil
end

function M.cell_after(parsed, index)
  return parsed[index + 2]
end

function M.cell_before(parsed, index)
  return parsed[index]
end

--- Shared window/buffer-validated cell jump helper used by init.lua and outline.lua.
--- `cell_index` is 0-based; `line_offset` defaults to 1 (first body line).
function M.jump_to_cell_in_window(origin, bufnr, cell_index, line_offset, center)
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if type(cell_index) ~= "number" then
    return false
  end
  local win = origin or vim.fn.bufwinid(bufnr)
  if win == -1 or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    return false
  end
  local parsed = M.parse(bufnr)
  local cell = parsed[cell_index + 1]
  if not cell then
    return false
  end
  local offset = type(line_offset) == "number" and line_offset or 1
  local clamped = math.max(cell.start_line + 1, math.min(cell.start_line + offset, cell.end_line))
  local target = math.min(clamped, vim.api.nvim_buf_line_count(bufnr))
  if center then
    vim.api.nvim_set_current_win(win)
  end
  vim.api.nvim_win_set_cursor(win, { target, 0 })
  if center then
    vim.cmd("normal! zz")
  end
  return true
end

--- Extracts body lines after the marker, trimming a single trailing blank
--- inter-cell separator line when another cell follows.
local function cell_body(lines, cell)
  local body = {}
  for line_number = cell.start_line + 1, cell.end_line do
    table.insert(body, lines[line_number])
  end
  if #body > 0 and body[#body] == "" and cell.end_line < #lines then
    table.remove(body)
  end
  return body
end

function M.source_from_lines(lines, cell)
  return table.concat(cell_body(lines, cell), "\n")
end

function M.source(bufnr, cell)
  local _, lines = M.snapshot(bufnr)
  return M.source_from_lines(lines, cell)
end

function M.display_source_from_lines(lines, cell)
  if cell.cell_type ~= "markdown" and cell.cell_type ~= "raw" then
    return M.source_from_lines(lines, cell)
  end
  local body = cell_body(lines, cell)
  for line_number, line in ipairs(body) do
    body[line_number] = (line:gsub("^# ?", "", 1))
  end
  return table.concat(body, "\n")
end

function M.display_source(bufnr, cell)
  local _, lines = M.snapshot(bufnr)
  return M.display_source_from_lines(lines, cell)
end

return M
