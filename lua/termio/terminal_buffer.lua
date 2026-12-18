local helpers = require("termio.util.helpers")
local config = require("termio.config")

local M = {}

local function configured_patterns(option_name)
  return (config.options or config.defaults)[option_name] or {}
end

local function configured_prompt_patterns()
  return configured_patterns("prompt_patterns")
end

---Match a line against a configured list of vim regexes.
---@param line string
---@param option_name string
---@return integer?, integer?
local function match_configured_pattern(line, option_name)
  for _, pattern in ipairs(configured_patterns(option_name)) do
    if type(pattern) ~= "string" then
      error("termio: " .. option_name .. " entries must be strings")
    end
    local ok, regex = pcall(vim.regex, pattern)
    if not ok then
      error("termio: invalid " .. option_name .. " entry: " .. tostring(pattern))
    end
    local start_col, end_col = regex:match_str(line)
    if start_col then
      return start_col, end_col
    end
  end
end

local function prompt_pattern_scan_start_row(state)
  if state.prompt_start_cursor then
    return state.prompt_start_cursor[1] + 1
  end
  return 1
end

local function match_prompt(line)
  return match_configured_pattern(line, "prompt_patterns")
end

---Byte offset in a command row where trailing TUI chrome starts.
---@param line string
---@return integer?
local function command_end_col(line)
  return (match_configured_pattern(line, "command_end_patterns"))
end

---Update prompt start/end cursors from configured prompt regexes.
---@param buffers table<integer, table>
---@param buf? integer
---@return integer[]?, integer[]?
function M.update_prompt_cursors_from_patterns(buffers, buf)
  if #configured_prompt_patterns() == 0 then
    return nil, nil
  end
  local state = helpers.ensure_buffer_state(buffers, buf)
  local top_row = prompt_pattern_scan_start_row(state)
  local bottom_row = vim.api.nvim_buf_line_count(buf)
  for row = bottom_row, top_row, -1 do
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    local start_col, end_col = match_prompt(line)
    if start_col then
      state.prompt_start_cursor = { row, start_col }
      state.prompt_end_cursor = { row, end_col }
      state.active_prompt_cursor = state.prompt_end_cursor
      state.active_prompt_source = "regex"
      state.active_prompt_process = nil
      state.shell_phase = "input"
      return state.prompt_start_cursor, state.prompt_end_cursor
    end
  end
  return nil, nil
end

---Return prompt range for a terminal buffer.
---@param buffers table<integer, table>
---@param buf integer
---@return integer[]?, integer[]?
function M.prompt_range(buffers, buf)
  local state = helpers.ensure_buffer_state(buffers, buf)
  return state.prompt_start_cursor, state.prompt_end_cursor
end

---Read command rows from a terminal buffer after start_cursor.
---@param buf integer
---@param start_cursor integer[]
---@param stop_at_blank? boolean
---@return string[]
function M.command_rows(buf, start_cursor, stop_at_blank)
  local row, start_col = unpack(start_cursor)
  local rows = {}
  for index = row, vim.api.nvim_buf_line_count(buf) do
    local line = vim.api.nvim_buf_get_lines(buf, index - 1, index, false)[1] or ""
    if stop_at_blank and line == "" then
      break
    end
    if index == row then
      line = line:sub(start_col + 1)
    end
    local end_col = command_end_col(line)
    if end_col then
      -- A row that is chrome from its first byte contributes no command text.
      -- Callers join rows with "\n", so appending "" would add a trailing line.
      if end_col > 0 then
        rows[#rows + 1] = line:sub(1, end_col)
      end
      break
    end
    rows[#rows + 1] = line
  end
  return rows
end

---Read command text from a terminal buffer after start_cursor.
---@param buf integer
---@param start_cursor integer[]
---@param stop_at_blank? boolean
---@return string
function M.command_text(buf, start_cursor, stop_at_blank)
  return table.concat(M.command_rows(buf, start_cursor, stop_at_blank), "")
end

---@param buf integer
---@param start_cursor integer[]?|fun(): integer[]?
---@param command? string
---@param stop_at_blank? boolean
---@param opts? { allow_whitespace?: boolean }
---@return boolean
function M.wait_until_command_is_rendered(buf, start_cursor, command, stop_at_blank, opts)
  if not command then
    return true
  end
  local function is_rendered()
    local cursor = type(start_cursor) == "function" and start_cursor() or start_cursor
    if not cursor then
      return false
    end
    local rendered_command = M.command_text(buf, cursor, stop_at_blank)
    -- Currently just a special case for clearing command, could be generalized
    if opts and opts.allow_whitespace and command == "" and rendered_command:match("^%s*$") then
      rendered_command = ""
    end
    -- Avoid accepting empty text before the prompt row has rendered to start_col.
    local line = vim.api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1] or ""
    return #line >= cursor[2] and rendered_command == command
  end
  if is_rendered() then
    return true
  end
  local timeout = config.options.timeouts.render_command
  return vim.wait(timeout.limit_ms, is_rendered, timeout.interval_ms)
end

---Unreliable, used only to check if there might be completions currently
---@param rows string[]
---@param position? integer[] Position relative to rows. Rows before it are always command rows.
---@return string[], string[]
function M.split_completion_rows(rows, position)
  -- Heuristics for completion UI detection:
  -- 1. [USED] Current command row does not end in a newline, but the following line has text.
  -- 2. [NOT USED] Following lines contain evenly spaced words.
  local first_candidate = position and position[1] or 1
  for command_end_row = first_candidate, #rows - 1 do
    local next_row = rows[command_end_row + 1]
    local next_row_has_text = next_row and next_row:find("%S") ~= nil
    if not next_row_has_text then
      return rows, {}
    end
    local current_row_ends_with_newline = rows[command_end_row]:sub(-1) == "\n"
    if not current_row_ends_with_newline then
      return vim.list_slice(rows, 1, command_end_row), vim.list_slice(rows, command_end_row + 1)
    end
  end
  return rows, {}
end

---@param rows string[]
---@return boolean
function M.maybe_has_completions(rows)
  -- Unreliable for wrapped commands; kept only as a best-effort helper.
  local _, completion_rows = M.split_completion_rows(rows)
  return #completion_rows > 0
end

---@param buffers table<integer, table>
---@param buf integer
---@param win integer?
---@param prompt_end_cursor integer[]
---@return { rows: string[], cursor: integer[]?, cursor_index: integer? }
function M.read_state(buffers, buf, win, prompt_end_cursor)
  local rows = M.command_rows(buf, prompt_end_cursor, true)
  local cursor = win and vim.api.nvim_win_get_cursor(win) or nil
  local cursor_index = cursor and M.cursor_index_from_start_cursor(cursor, buf, prompt_end_cursor)
  return {
    rows = rows,
    cursor = cursor,
    cursor_index = cursor_index,
  }
end

---Return the cursor byte index inside command text.
---@param cursor integer[]
---@param buf integer
---@param start_cursor integer[]
---@return integer
function M.cursor_index_from_start_cursor(cursor, buf, start_cursor)
  local row, start_col = unpack(start_cursor)
  local command_col = 0
  for index = row, cursor[1] do
    local line = vim.api.nvim_buf_get_lines(buf, index - 1, index, false)[1] or ""
    if index == row then
      line = line:sub(start_col + 1)
    end
    if index == cursor[1] then
      local line_col = index == row and math.max(cursor[2] - start_col, 0) or cursor[2]
      return command_col + math.min(line_col, #line)
    end
    command_col = command_col + #line
  end
  return command_col
end

---Convert a command-text byte offset back to a terminal buffer cursor.
---Terminal buffers may contain blank/padded cells after the prompt line. This
---walks forward by command bytes, so command zones end at command text, not at
---the terminal buffer edge.
---@param buf integer
---@param start_cursor integer[]
---@param offset integer
---@return integer[]
function M.location_from_offset(buf, start_cursor, offset)
  local row, col = unpack(start_cursor)
  col = col + offset
  while row < vim.api.nvim_buf_line_count(buf) do
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    if col <= #line then
      return { row, col }
    end
    col = col - #line
    row = row + 1
  end
  return { row, col }
end

---Run a local edit without changing the terminal buffer's line count.
---Removed lines are added back as empty lines at the buffer end. A terminal
---refresh would otherwise re-add the missing grid rows and move windows that
---have their cursor on the last line down with them.
---@param buf integer
---@param edit fun()
function M.preserve_line_count(buf, edit)
  local line_count = vim.api.nvim_buf_line_count(buf)
  edit()
  local removed_count = line_count - vim.api.nvim_buf_line_count(buf)
  if removed_count > 0 then
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, vim.fn["repeat"]({ "" }, removed_count))
  end
end

return M
