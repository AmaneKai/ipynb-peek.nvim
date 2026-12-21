--- Pure Lua `.ipynb` <-> `# %%` buffer reader/writer (BufReadCmd / BufWriteCmd).
local cells = require("ipynb-peek.cells")
local markdown = require("ipynb-peek.markdown")
local output = require("ipynb-peek.output")
local uv = vim.uv or vim.loop

local M = {}

local format_aug = vim.api.nvim_create_augroup("IpynbPeekFormat", { clear = true })
local EMPTY_DICT_MT = getmetatable(vim.empty_dict())
local id_counter = 0

local function is_empty_table(t)
  return type(t) == "table" and next(t) == nil
end

local function is_empty_dict(val)
  return type(val) == "table" and getmetatable(val) == EMPTY_DICT_MT and next(val) == nil
end

local function as_json_object(t)
  if type(t) ~= "table" or is_empty_table(t) then
    return vim.empty_dict()
  end
  return t
end

local function clone_dict(t)
  if type(t) ~= "table" or is_empty_table(t) then
    return vim.empty_dict()
  end
  return vim.deepcopy(t)
end

local function is_valid_cell_id(id)
  return type(id) == "string" and #id >= 1 and #id <= 64 and id:match("^[a-zA-Z0-9%-_]+$") ~= nil
end

local function generate_cell_id(used_ids)
  while true do
    id_counter = id_counter + 1
    local stamp = (uv.hrtime() % 0xffffffff)
    local candidate = string.format("cell-%x-%x", stamp, id_counter)
    if not used_ids[candidate] then
      used_ids[candidate] = true
      return candidate
    end
  end
end

local function normalize_source_str(raw)
  if type(raw) == "table" then
    local parts = {}
    for i, item in ipairs(raw) do
      parts[i] = tostring(item)
    end
    return table.concat(parts, "")
  end
  return type(raw) == "string" and raw or ""
end

local function source_to_nb_lines(str)
  if type(str) ~= "string" or str == "" then
    return {}
  end
  local parts = vim.split(str, "\n", { plain = true })
  local out = {}
  for i = 1, #parts do
    if i < #parts then
      out[i] = parts[i] .. "\n"
    elseif parts[i] ~= "" then
      out[i] = parts[i]
    end
  end
  return out
end

local function normalize_output(output)
  if type(output) ~= "table" then
    return output
  end
  local copy = vim.deepcopy(output)
  if copy.output_type == "execute_result" or copy.output_type == "display_data" then
    copy.data = as_json_object(copy.data)
    copy.metadata = as_json_object(copy.metadata)
  end
  if copy.output_type == "execute_result" and copy.execution_count == nil then
    copy.execution_count = vim.NIL
  end
  return copy
end

local function normalize_outputs(outputs)
  if type(outputs) ~= "table" then
    return {}
  end
  local out = {}
  for i, item in ipairs(outputs) do
    out[i] = normalize_output(item)
  end
  return out
end

-- \n \r \v \f, FS GS RS, and 0xc2 / 0xe2, the first bytes of U+0085 and U+2028/2029
local LINE_BREAK_LEAD = "[\n\r\11\12\28-\30\194\226]"
local SPLIT_MIMES = { ["application/javascript"] = true, ["image/svg+xml"] = true }

--- Python's `str.splitlines(keepends=True)`, which nbformat uses for multiline strings.
local function split_lines(str)
  local out, start, pos = {}, 1, 1
  while true do
    local i = str:find(LINE_BREAK_LEAD, pos)
    if not i then
      break
    end
    local lead, stop = str:byte(i), i
    if lead == 0x0d then
      stop = str:byte(i + 1) == 0x0a and i + 1 or i
    elseif lead == 0xc2 then -- U+0085
      stop = str:byte(i + 1) == 0x85 and i + 1 or nil
    elseif lead == 0xe2 then -- U+2028, U+2029
      local last = str:byte(i + 2)
      stop = str:byte(i + 1) == 0x80 and (last == 0xa8 or last == 0xa9) and i + 2 or nil
    end
    if stop then
      out[#out + 1] = str:sub(start, stop)
      start = stop + 1
    end
    pos = (stop or i) + 1
  end
  if start <= #str then
    out[#out + 1] = str:sub(start)
  end
  return out
end

local function split_output_lines(output)
  if type(output) ~= "table" then
    return
  end
  if output.output_type == "stream" then
    if type(output.text) == "string" then
      output.text = split_lines(output.text)
    end
  elseif output.output_type == "execute_result" or output.output_type == "display_data" then
    for mime, value in pairs(output.data) do
      if type(value) == "string" and (vim.startswith(mime, "text/") or SPLIT_MIMES[mime]) then
        output.data[mime] = split_lines(value)
      end
    end
  end
end

--- Decodes `.ipynb` JSON text into a normalized nbformat v4.5 table.
function M.decode_notebook(raw_json)
  if raw_json == nil or vim.trim(tostring(raw_json)) == "" then
    return {
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {},
    }
  end
  local ok, nb = pcall(vim.json.decode, raw_json)
  if not ok or type(nb) ~= "table" then
    error("invalid .ipynb JSON: " .. tostring(nb), 0)
  end
  if type(nb.cells) ~= "table" then
    error("no cells list (only nbformat 4 is supported)", 0)
  end
  nb.nbformat = type(nb.nbformat) == "number" and nb.nbformat or 4
  nb.nbformat_minor = type(nb.nbformat_minor) == "number" and nb.nbformat_minor or 5
  nb.metadata = as_json_object(nb.metadata)
  nb.cells = type(nb.cells) == "table" and nb.cells or {}
  return nb
end

local function format_marker(cell)
  local parts = { "# %%" }
  if cell.cell_type == "markdown" then
    table.insert(parts, "[markdown]")
  elseif cell.cell_type == "raw" then
    table.insert(parts, "[raw]")
  end

  local meta = type(cell.metadata) == "table" and cell.metadata or {}
  if type(meta.tags) == "table" and #meta.tags > 0 then
    local quoted = {}
    for _, tag in ipairs(meta.tags) do
      table.insert(quoted, vim.json.encode(tostring(tag)))
    end
    table.insert(parts, "tags=[" .. table.concat(quoted, ", ") .. "]")
  end
  if meta.editable == false then
    table.insert(parts, "editable=false")
  end
  if meta.deletable == false then
    table.insert(parts, "deletable=false")
  end
  return table.concat(parts, " ")
end

local function append_cell_body_lines(lines, cell_type, source)
  if source == "" then
    return
  end
  local body_lines = vim.split(source, "\n", { plain = true })
  local is_commented = cell_type == "markdown" or cell_type == "raw"
  for _, bl in ipairs(body_lines) do
    if is_commented then
      table.insert(lines, bl == "" and "#" or ("# " .. bl))
    else
      table.insert(lines, bl)
    end
  end
end

function M.to_lines(nb)
  local lines = {}
  local preserved_cells = {}
  local nb_cells = type(nb) == "table" and type(nb.cells) == "table" and nb.cells or {}

  for idx, cell in ipairs(nb_cells) do
    if type(cell) == "table" then
      if idx > 1 then
        table.insert(lines, "")
      end
      local cell_type = type(cell.cell_type) == "string" and cell.cell_type or "code"
      local source = normalize_source_str(cell.source)
      table.insert(lines, format_marker(cell))
      append_cell_body_lines(lines, cell_type, source)

      local ec = cell.execution_count == nil and vim.NIL or cell.execution_count
      table.insert(preserved_cells, {
        id = cell.id,
        cell_type = cell_type,
        metadata = clone_dict(cell.metadata),
        outputs = cell_type == "code" and normalize_outputs(cell.outputs) or nil,
        execution_count = cell_type == "code" and ec or nil,
        attachments = cell_type ~= "code" and type(cell.attachments) == "table"
          and clone_dict(cell.attachments) or nil,
        source = source,
      })
    end
  end

  local state = {
    nbformat = type(nb) == "table" and nb.nbformat or 4,
    nbformat_minor = type(nb) == "table" and nb.nbformat_minor or 5,
    metadata = clone_dict(type(nb) == "table" and nb.metadata or nil),
    cells = preserved_cells,
  }
  return lines, state
end

local function find_exact_unused(prev_cells, used_prev, cell_type, source, first, last, alt)
  for j = first, last do
    local prev = prev_cells[j]
    if not used_prev[j] and prev.cell_type == cell_type and (prev.source == source or (alt ~= nil and prev.source == alt)) then
      return j
    end
  end
end

--- Share of the longer text kept as a common prefix and suffix, from 0 to 1.
local function similarity(a, b)
  local len = math.max(#a, #b)
  if len == 0 then
    return 1
  end
  local short = math.min(#a, #b)
  local head = 0
  while head < short and a:byte(head + 1) == b:byte(head + 1) do
    head = head + 1
  end
  local tail = 0
  while tail < short - head and a:byte(#a - tail) == b:byte(#b - tail) do
    tail = tail + 1
  end
  return (head + tail) / len
end

--- The unused entry among `candidates` whose source shares the most text with
--- `source`, at least half of it.
local function most_similar(prev_cells, used_prev, candidates, cell_type, source)
  local best, best_score
  for _, j in ipairs(candidates) do
    local prev = prev_cells[j]
    if not used_prev[j] and prev.cell_type == cell_type and type(prev.source) == "string" then
      local score = similarity(prev.source, source)
      if score >= 0.5 and (not best or score > best_score) then
        best, best_score = j, score
      end
    end
  end
  return best
end

--- Only the first `positional` entries of `prev_cells` can match by position.
local function reconcile_cells(parsed, sources, prev_cells, positional)
  local matched, used_prev, anchor, at = {}, {}, {}, {}
  -- A blank row closing the buffer may be the separator of a cell moved there
  -- with it, so the last cell also matches without it.
  local alt = {}
  alt[#parsed] = #parsed > 0 and sources[#parsed]:match("^(.*)\n$") or nil

  local function same_text(prev, i)
    return prev.source == sources[i] or (alt[i] ~= nil and prev.source == alt[i])
  end

  --- Range of stored entries between the exact matches around buffer cell i.
  local function between_anchors(i)
    local lo, hi = i - 1, i + 1
    while lo > 0 and not anchor[lo] do
      lo = lo - 1
    end
    while hi <= #parsed and not anchor[hi] do
      hi = hi + 1
    end
    local last = math.min(hi <= #parsed and anchor[hi] - 1 or positional, positional)
    return lo > 0 and anchor[lo] + 1 or 1, last
  end

  local by_text

  --- With the cell count unchanged, the stored entry between the one the cell
  --- above buffer cell i matches and the one whose text the cell below holds,
  --- whatever i's text, so a cell emptied above an empty one does not take
  --- that one's entry.
  local function between_neighbors(i)
    local k, below = anchor[i - 1], parsed[i + 1]
    if #parsed ~= positional or not k or not below or k + 2 > positional or used_prev[k + 1] then
      return nil
    end
    local own, next_prev = prev_cells[k + 1], prev_cells[k + 2]
    if own.cell_type ~= parsed[i].cell_type or next_prev.cell_type ~= below.cell_type then
      return nil
    end
    -- A cell swapped with this one still holds that entry's text.
    if not by_text then
      by_text = {}
      for x, source in ipairs(sources) do
        for _, text in ipairs({ source, alt[x] }) do
          by_text[text] = by_text[text] or {}
          table.insert(by_text[text], x)
        end
      end
    end
    for _, x in ipairs(own.source and by_text[own.source] or {}) do
      if x ~= i and not matched[x] and parsed[x].cell_type == own.cell_type then
        return nil
      end
    end
    if not matched[i + 1] and not used_prev[k + 2] and same_text(next_prev, i + 1) then
      return k + 1
    end
  end

  local copies = {}
  for j = 1, positional do
    local source = prev_cells[j].source
    if source ~= nil then
      copies[source] = (copies[source] or 0) + 1
    end
  end

  -- A text stored more than once matches by position only by chance after a
  -- cell was added or removed above it, so then those cells go by order below.
  local same_count = #parsed == positional
  for i, cell in ipairs(parsed) do
    local prev = i <= positional and prev_cells[i] or nil
    if
      prev
      and prev.cell_type == cell.cell_type
      and same_text(prev, i)
      and (same_count or copies[prev.source] == 1)
    then
      matched[i] = prev
      used_prev[i] = true
      anchor[i] = i
      at[i] = i
    end
  end

  -- Of several stored cells with this text, the one between the exact matches
  -- around it, so a delete or edit of one of two identical cells leaves the
  -- other its own entry.
  for i, cell in ipairs(parsed) do
    if not matched[i] then
      local first, last = between_anchors(i)
      local j = between_neighbors(i)
        or find_exact_unused(prev_cells, used_prev, cell.cell_type, sources[i], first, last, alt[i])
        or find_exact_unused(prev_cells, used_prev, cell.cell_type, sources[i], 1, #prev_cells, alt[i])
      if j then
        matched[i] = prev_cells[j]
        used_prev[j] = true
        anchor[i] = j
        at[i] = j
      end
    end
  end

  -- Cells with the same text keep the order of their stored entries, so a
  -- moved cell's copy lined up by position does not swap with it.
  local groups = {}
  for i, cell in ipairs(parsed) do
    local j = anchor[i]
    local source = j and j <= positional and prev_cells[j].source
    if source and copies[source] > 1 then
      groups[cell.cell_type] = groups[cell.cell_type] or {}
      local group = groups[cell.cell_type][source] or { cells = {}, entries = {} }
      groups[cell.cell_type][source] = group
      table.insert(group.cells, i)
      table.insert(group.entries, j)
    end
  end
  for _, by_source in pairs(groups) do
    for _, group in pairs(by_source) do
      table.sort(group.entries)
      for n, i in ipairs(group.cells) do
        local j = group.entries[n]
        matched[i], anchor[i], at[i] = prev_cells[j], j, j
      end
    end
  end

  -- An edited cell goes by its text among the stored cells between the exact
  -- matches around it, and the cells a report dropped from its position. By
  -- position alone, a cell inserted above an edited one takes that cell's entry,
  -- and a cell undo brings back no longer matches its stored source exactly.
  for i, cell in ipairs(parsed) do
    if not matched[i] then
      local candidates = {}
      local first, last = between_anchors(i)
      for j = first, last do
        candidates[#candidates + 1] = j
      end
      for j = positional + 1, #prev_cells do
        if prev_cells[j].dropped_at == i then
          candidates[#candidates + 1] = j
        end
      end
      local j = most_similar(prev_cells, used_prev, candidates, cell.cell_type, sources[i])
      if j then
        matched[i] = prev_cells[j]
        used_prev[j] = true
        at[i] = j
      end
    end
  end

  if #parsed == positional then
    for i, cell in ipairs(parsed) do
      local prev = prev_cells[i]
      if not matched[i] and not used_prev[i] and prev.cell_type == cell.cell_type then
        matched[i] = prev
        used_prev[i] = true
        at[i] = i
      end
    end
  end

  -- The cells left between two matched ones take the unused stored entries
  -- between those in order when there are as many of each. With a different
  -- number, one of those entries may be a deleted cell's, so they get new ones.
  local lo, waiting = 0, {}
  for i = 1, #parsed + 1 do
    local hi = i > #parsed and positional + 1 or at[i]
    if hi and hi <= positional + 1 then
      local free = {}
      for j = lo + 1, #waiting > 0 and hi - 1 or lo do
        if not used_prev[j] then
          free[#free + 1] = j
          if #free > #waiting then
            break
          end
        end
      end
      if #free == #waiting then
        for n, w in ipairs(waiting) do
          local prev = prev_cells[free[n]]
          if prev.cell_type == parsed[w].cell_type then
            matched[w] = prev
            used_prev[free[n]] = true
          end
        end
      end
      lo, waiting = hi, {}
    elseif not matched[i] then
      waiting[#waiting + 1] = i
    end
  end

  return matched, used_prev
end

local function table_entries(list)
  local out = {}
  for _, item in ipairs(type(list) == "table" and list or {}) do
    if type(item) == "table" then
      out[#out + 1] = item
    end
  end
  return out
end

--- Matches the buffer's cells against the stored ones. `detached` cells (dropped
--- from the buffer since the last save) come back on an exact match, e.g. when a
--- cut cell is pasted elsewhere, or at the position they were dropped from with
--- similar text, e.g. after an undo. When the last cell's stored text lacks
--- only the blank row closing the buffer, its entry in `sources` drops it too.
local function match_stored(state, parsed, sources)
  local kept = table_entries(state.cells)
  local pool = vim.list_extend(vim.list_extend({}, kept), table_entries(state.detached))
  local matched, used = reconcile_cells(parsed, sources, pool, #kept)
  local last = matched[#parsed]
  if last and type(last.source) == "string" and last.source .. "\n" == sources[#parsed] then
    sources[#parsed] = last.source
  end
  return matched, used, pool, kept
end

--- For each parsed cell, the entry of `stored` a save takes its outputs and id
--- from. `stored` is the notebook state or a mirror of it: `cells` and
--- `detached` lists whose entries carry cell_type, source and dropped_at.
function M.match_cells(stored, parsed, sources)
  return (match_stored(stored, parsed, sources))
end

--- Rebuilds the stored cell list in buffer order, one entry per buffer cell, so
--- an output report for buffer position i lands on the entry that cell saves
--- with. `create` makes the entry of a cell nothing matches. The third result
--- is false when the list already matched the buffer.
function M.align_cells(state, parsed, sources, create)
  local matched, used, pool, kept = match_stored(state, parsed, sources)
  local aligned, moved = {}, #parsed ~= #kept
  for i, cell in ipairs(parsed) do
    local entry = matched[i] or create(cell)
    moved = moved or entry ~= kept[i] or entry.source ~= sources[i]
    entry.source = sources[i]
    entry.dropped_at = nil
    aligned[i] = entry
  end
  local detached = {}
  for j, prev in ipairs(pool) do
    if not used[j] then
      prev.dropped_at = j <= #kept and j or prev.dropped_at
      detached[#detached + 1] = prev
    end
  end
  return aligned, detached, moved
end

local function blank_entry(cell)
  local entry = { cell_type = cell.cell_type, metadata = vim.empty_dict() }
  if cell.cell_type == "code" then
    entry.execution_count = vim.NIL
    entry.outputs = {}
  end
  return entry
end

local function build_nb_cell(cell, source, prev, used_ids)
  local meta = {}
  if prev and type(prev.metadata) == "table" and not is_empty_table(prev.metadata) then
    meta = vim.deepcopy(prev.metadata)
  end
  -- Change only what the marker changed; it never shows editable=true or tags=[].
  local shown_tags = {}
  for _, tag in ipairs(type(meta.tags) == "table" and meta.tags or {}) do
    shown_tags[#shown_tags + 1] = tostring(tag)
  end
  if not vim.deep_equal(shown_tags, cell.tags) then
    meta.tags = #cell.tags > 0 and vim.deepcopy(cell.tags) or nil
  end
  for _, key in ipairs({ "editable", "deletable" }) do
    if cell[key] == false then
      meta[key] = false
    elseif meta[key] == false then
      meta[key] = nil
    end
  end

  local cell_id = prev and prev.id or nil
  if not is_valid_cell_id(cell_id) or used_ids[cell_id] then
    cell_id = generate_cell_id(used_ids)
  else
    used_ids[cell_id] = true
  end

  local entry = {
    id = cell_id,
    cell_type = cell.cell_type,
    metadata = as_json_object(meta),
    source = source_to_nb_lines(source),
  }
  if cell.cell_type == "code" then
    local ec = prev and prev.execution_count or vim.NIL
    entry.execution_count = ec == nil and vim.NIL or ec
    entry.outputs = prev and normalize_outputs(prev.outputs) or {}
  elseif prev and type(prev.attachments) == "table" then
    entry.attachments = as_json_object(vim.deepcopy(prev.attachments))
  end
  return entry
end

--- A code cell for the text above the first marker, from its first non-blank
--- row on; nil when those rows are blank.
local function lead_cell(lines, parsed)
  local stop = parsed[1] and parsed[1].start_line - 1 or #lines
  for row = 1, stop do
    if type(lines[row]) == "string" and lines[row]:find("%S") then
      return { start_line = row - 1, end_line = stop, cell_type = "code", tags = {}, editable = true, deletable = true }
    end
  end
end

--- The cells the buffer `lines` (parsed as `parsed`) saves as, with their
--- sources: a cell for text above the first marker comes first when there is
--- any, and the third result is then true. Saves and output blocks both match
--- these to the stored cells.
function M.saved_cells(lines, parsed)
  local lead = lead_cell(lines, parsed)
  local list = lead and vim.list_extend({ lead }, parsed) or parsed
  local sources = {}
  for i, cell in ipairs(list) do
    sources[i] = cells.display_source_from_lines(lines, cell)
  end
  return list, sources, lead ~= nil
end

--- The notebook the buffer `lines` save as. The second result is true when
--- text above the first marker became the first cell.
function M.from_lines(lines, prev_state)
  prev_state = type(prev_state) == "table" and prev_state or {}
  local parsed, sources, lead = M.saved_cells(lines, cells.parse_lines(lines))

  local matched = match_stored(prev_state, parsed, sources)
  local used_ids = {}
  local nb_cells = {}
  for i, cell in ipairs(parsed) do
    nb_cells[i] = build_nb_cell(cell, sources[i], matched[i], used_ids)
  end

  return {
    nbformat = prev_state.nbformat or 4,
    nbformat_minor = prev_state.nbformat_minor or 5,
    metadata = as_json_object(clone_dict(prev_state.metadata)),
    cells = nb_cells,
  }, lead
end

local function is_json_array(t)
  if is_empty_dict(t) then
    return false
  end
  local n = #t
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
      return false
    end
    count = count + 1
  end
  return count == n
end

local function pretty_json(val, level)
  if val == nil or val == vim.NIL then
    return "null"
  end
  local vtype = type(val)
  if vtype ~= "table" then
    return vim.json.encode(val)
  end
  if is_empty_dict(val) then
    return "{}"
  end
  local pad = string.rep("  ", level)
  local child_pad = string.rep("  ", level + 1)

  if is_json_array(val) then
    if #val == 0 then
      return "[]"
    end
    local items = {}
    for i = 1, #val do
      items[i] = child_pad .. pretty_json(val[i], level + 1)
    end
    return "[\n" .. table.concat(items, ",\n") .. "\n" .. pad .. "]"
  end

  local keys = {}
  for k in pairs(val) do
    table.insert(keys, tostring(k))
  end
  table.sort(keys)
  local pairs_out = {}
  for i, k in ipairs(keys) do
    pairs_out[i] = child_pad .. vim.json.encode(k) .. ": " .. pretty_json(val[k], level + 1)
  end
  return "{\n" .. table.concat(pairs_out, ",\n") .. "\n" .. pad .. "}"
end

function M.encode_notebook(nb)
  nb = type(nb) == "table" and nb or {}
  local used_ids = {}
  local normalized = {
    nbformat = nb.nbformat or 4,
    nbformat_minor = nb.nbformat_minor or 5,
    metadata = as_json_object(nb.metadata),
    cells = {},
  }
  -- Cell ids came with nbformat 4.5; the 4.0-4.4 schemas reject them.
  local with_ids = normalized.nbformat > 4 or normalized.nbformat_minor >= 5
  for i, cell in ipairs(type(nb.cells) == "table" and nb.cells or {}) do
    if type(cell) == "table" then
      local cid = with_ids and cell.id or nil
      if with_ids and (not is_valid_cell_id(cid) or used_ids[cid]) then
        cid = generate_cell_id(used_ids)
      elseif cid then
        used_ids[cid] = true
      end
      local c = {
        id = cid,
        cell_type = cell.cell_type or "code",
        metadata = as_json_object(cell.metadata),
        source = cell.source or {},
      }
      if c.cell_type == "code" then
        c.execution_count = cell.execution_count ~= nil and cell.execution_count or vim.NIL
        c.outputs = normalize_outputs(cell.outputs)
      elseif type(cell.attachments) == "table" then
        c.attachments = as_json_object(cell.attachments)
      end
      normalized.cells[#normalized.cells + 1] = c
    end
  end
  return pretty_json(normalized, 0) .. "\n"
end

function M.update_cell_outputs(bufnr, index, execution_count, outputs)
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if type(index) ~= "number" or index < 0 then
    return
  end
  local parsed, lines = cells.snapshot(bufnr)
  local pos = index + 1
  -- A report can arrive after its cell was deleted or turned into markdown.
  if not parsed[pos] or parsed[pos].cell_type ~= "code" then
    return
  end
  local state = vim.b[bufnr].ipynb_state
  if type(state) ~= "table" then
    state = { nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict() }
  end

  local saved, sources, lead = M.saved_cells(lines, parsed)
  if lead then
    pos = pos + 1
  end
  local aligned, detached, moved = M.align_cells(state, saved, sources, blank_entry)
  local entry = aligned[pos]
  local new_ec = execution_count ~= nil and execution_count or vim.NIL
  local new_outputs = normalize_outputs(outputs)
  for _, output in ipairs(new_outputs) do
    split_output_lines(output)
  end

  local prev_ec = entry.execution_count == nil and vim.NIL or entry.execution_count
  local changed = prev_ec ~= new_ec or not vim.deep_equal(entry.outputs or {}, new_outputs)
  -- A running cell reports many times; writing b:ipynb_state copies the whole notebook.
  if not changed and not moved then
    return
  end
  entry.execution_count = new_ec
  entry.outputs = new_outputs
  state.cells = aligned
  state.detached = #detached > 0 and detached or nil
  vim.b[bufnr].ipynb_state = state
  if changed and not vim.bo[bufnr].modified then
    vim.bo[bufnr].modified = true
  end
  output.update(bufnr, saved, sources, pos, entry)
end

function M.buffer_to_json(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local nb, lead = M.from_lines(lines, vim.b[bufnr].ipynb_state)
  -- the preview keeps the cells Neovim counts, so cell indices agree
  if lead then
    table.remove(nb.cells, 1)
  end
  return M.encode_notebook(nb)
end

local function write_in_place(path, content)
  local fd, open_err = uv.fs_open(path, "w", tonumber("644", 8))
  if not fd then
    error("failed to open file: " .. tostring(open_err))
  end
  local ok_w, write_err = uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  if not ok_w then
    error("failed to write file: " .. tostring(write_err))
  end
end

local function atomic_write(path, content)
  -- The rename would replace a symlink with a regular file, so write to its target.
  path = vim.fn.resolve(path)
  local stat = uv.fs_stat(path)
  -- It would also cut the file's other hard links.
  if stat and stat.nlink > 1 then
    return write_in_place(path, content)
  end
  local tmp = path .. ".ipynb-peek.tmp." .. tostring(uv.hrtime())
  local fd, open_err = uv.fs_open(tmp, "w", tonumber("644", 8))
  if not fd and stat then
    -- A directory the user cannot write to may still hold a file they can.
    return write_in_place(path, content)
  elseif not fd then
    error("failed to open temp file: " .. tostring(open_err))
  end
  if stat then
    uv.fs_fchmod(fd, bit.band(stat.mode, tonumber("7777", 8)))
  end
  local ok_w, write_err = uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  if not ok_w then
    pcall(uv.fs_unlink, tmp)
    error("failed to write temp file: " .. tostring(write_err))
  end
  local ok_r, rename_err = uv.fs_rename(tmp, path)
  if not ok_r then
    pcall(uv.fs_unlink, tmp)
    error("failed to rename temp file: " .. tostring(rename_err))
  end
end

local function load_lines(bufnr, lines)
  local prev_modifiable = vim.bo[bufnr].modifiable
  local prev_undolevels = vim.bo[bufnr].undolevels
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].undolevels = -1
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].undolevels = prev_undolevels
  vim.bo[bufnr].modifiable = prev_modifiable
end

--- Shows the file as plain text; write_buffer refuses to save while
--- b:ipynb_read_error is set, so the original bytes stay on disk.
local function show_unreadable(bufnr, path, file_lines, err)
  vim.b[bufnr].ipynb_read_error = tostring(err)
  vim.b[bufnr].ipynb_state = nil
  local lines = {}
  for i, line in ipairs(file_lines or {}) do
    -- readfile() hands NUL bytes back as newlines, which the API rejects.
    lines[i] = (line:gsub("\n", "\0"))
  end
  load_lines(bufnr, lines)
  vim.bo[bufnr].filetype = "json"
  vim.bo[bufnr].modified = false
  vim.notify(
    string.format(
      "[ipynb-peek] %s could not be read as a notebook (%s); showing its text, saving is off",
      vim.fn.fnamemodify(path, ":~:."),
      tostring(err)
    ),
    vim.log.levels.ERROR
  )
end

function M.read_buffer(bufnr, path)
  local raw = ""
  local file_lines
  -- filereadable() is 0 for a file without read permission; it must not open as a new notebook
  if type(path) == "string" and path ~= "" and uv.fs_stat(path) then
    local ok, read = pcall(vim.fn.readfile, path)
    if not ok then
      show_unreadable(bufnr, path, nil, read)
      return
    end
    file_lines = read
    raw = table.concat(read, "\n")
  end

  local ok, nb = pcall(M.decode_notebook, raw)
  if not ok then
    show_unreadable(bufnr, path, file_lines, nb)
    return
  end
  vim.b[bufnr].ipynb_read_error = nil

  local lines, state = M.to_lines(nb)
  if #lines == 0 then
    lines = { "# %%", "" }
  end

  markdown.attach(bufnr)
  load_lines(bufnr, lines)

  vim.b[bufnr].ipynb_state = state
  vim.bo[bufnr].filetype = "python"
  vim.bo[bufnr].modified = false
  -- BufReadCmd skips Vim's check, so the first edit gives no W10 warning otherwise.
  -- A new notebook that is not on disk yet stays writable.
  if file_lines and vim.fn.filewritable(path) == 0 then
    vim.bo[bufnr].readonly = true
  end
  cells.invalidate(bufnr)
  cells.attach(bufnr)
  output.attach(bufnr, state)
end

local function full_path(path)
  return uv.fs_realpath(path) or vim.fn.fnamemodify(path, ":p")
end

function M.write_buffer(bufnr, path)
  if type(path) ~= "string" or path == "" then
    vim.notify("[ipynb-peek] cannot write unnamed .ipynb buffer", vim.log.levels.ERROR)
    return
  end
  if vim.b[bufnr].ipynb_read_error then
    vim.notify(
      "[ipynb-peek] not saving: this buffer holds the raw text of a file that could not be read as a notebook",
      vim.log.levels.ERROR
    )
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local state = vim.b[bufnr].ipynb_state
  local nb, lead = M.from_lines(lines, state)
  -- read_buffer shows a notebook without cells as one blank code cell; left blank, it saves as none.
  local cell = nb.cells[1]
  if
    #nb.cells == 1
    and type(state) == "table"
    and is_empty_table(state.cells)
    and cell.cell_type == "code"
    and is_empty_table(cell.metadata)
    and vim.trim(table.concat(cell.source)) == ""
  then
    nb.cells = {}
  end
  local json_text = M.encode_notebook(nb)

  local ok, err = pcall(atomic_write, path, json_text)
  if not ok then
    vim.notify("[ipynb-peek] failed to save notebook: " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  -- Like :w {file}, writing a copy leaves the buffer modified and its state alone.
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" and full_path(name) ~= full_path(path) then
    return
  end

  local _, fresh_state = M.to_lines(nb)
  -- The buffer has no marker above that text until it is read again.
  if lead then
    table.remove(fresh_state.cells, 1)
  end
  vim.b[bufnr].ipynb_state = fresh_state
  output.resync(bufnr, fresh_state.cells)
  vim.bo[bufnr].modified = false
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufnr, modeline = false })
end

function M.setup_autocmds()
  vim.api.nvim_clear_autocmds({ group = format_aug })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = format_aug,
    pattern = "*.ipynb",
    callback = function(args)
      M.read_buffer(args.buf, args.match)
    end,
  })
  vim.api.nvim_create_autocmd("BufNewFile", {
    group = format_aug,
    pattern = "*.ipynb",
    callback = function(args)
      M.read_buffer(args.buf, "")
    end,
  })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = format_aug,
    pattern = "*.ipynb",
    callback = function(args)
      M.write_buffer(args.buf, args.match)
    end,
  })
  -- A notebook is JSON written from the whole buffer, so lines cannot be
  -- appended to one or saved as one on their own.
  vim.api.nvim_create_autocmd({ "FileAppendCmd", "FileWriteCmd" }, {
    group = format_aug,
    pattern = "*.ipynb",
    callback = function(args)
      vim.notify(
        string.format(
          "[ipynb-peek] not written: %s takes the whole notebook, not %s",
          vim.fn.fnamemodify(args.match, ":~:."),
          args.event == "FileAppendCmd" and "appended lines" or "a range of lines"
        ),
        vim.log.levels.ERROR
      )
    end,
  })
end

return M
