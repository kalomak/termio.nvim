local helpers = require("termio.util.helpers")
local config = require("termio.config")
local shell_integration = require("termio.shell_integration")

local M = {}

---@class CommandState
---@field command string
---@field cursor integer

local function prompt_cursor_is_rendered(buf, cursor)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local line = vim.api.nvim_buf_get_lines(buf, cursor[1] - 1, cursor[1], false)[1] or ""
  local prompt_end_column_is_rendered = #line >= cursor[2]
  return prompt_end_column_is_rendered
end

local function emit_prompt_rendered(buf, cursor)
  local timeout = config.options.timeouts.render_command
  local deadline = vim.uv.now() + timeout.limit_ms

  local function check_rendered(delay)
    vim.defer_fn(function()
      if not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      if prompt_cursor_is_rendered(buf, cursor) then
        vim.api.nvim_exec_autocmds("User", {
          pattern = "TermioPromptRendered",
          data = { buf = buf, cursor = cursor },
        })
      elseif vim.uv.now() < deadline then
        check_rendered(timeout.interval_ms)
      end
    end, delay)
  end

  check_rendered(0)
end

---@param sequence string
---@param marker string
---@return CommandState?
local function parse_command_state(sequence, marker)
  local payload = sequence:match("^\27]633;" .. marker .. ";(.*)$")
  if not payload then
    return nil
  end
  payload = payload:gsub("\7$", ""):gsub("\27\\$", "")
  local cursor, command = payload:match("^(%d+);(.*)$")
  return command and { command = command, cursor = tonumber(cursor) } or nil
end

---Convert a terminal cursor column (display cells) into a byte column in the
---buffer line, so multi-byte prompt glyphs (e.g. starship's "❯") do not shift
---the start of command text.
---@param buf integer
---@param cursor integer[]
---@return integer[]
local function cursor_to_byte_cursor(buf, cursor)
  local row, cell_col = cursor[1], cursor[2] or 0
  if cell_col <= 0 or not vim.api.nvim_buf_is_valid(buf) then
    return { row, 0 }
  end
  local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
  if not line then
    return cursor
  end
  local width, byte_col = 0, 0
  for _, ch in ipairs(vim.fn.split(line, "\\zs")) do
    byte_col = byte_col + #ch
    local w = vim.fn.strdisplaywidth(ch)
    width = width + w
    if width >= cell_col then
      break
    end
  end
  return { row, byte_col }
end

---Apply a byte cursor once the prompt line has rendered at the raw display column.
---@param buf integer
---@param raw_cursor integer[]
---@param callback fun(cursor: integer[])
local function when_prompt_cursor_rendered(buf, raw_cursor, callback)
  local timeout = config.options.timeouts.render_command
  local deadline = vim.uv.now() + timeout.limit_ms

  local function current_line()
    if not vim.api.nvim_buf_is_valid(buf) then
      return nil
    end
    return vim.api.nvim_buf_get_lines(buf, raw_cursor[1] - 1, raw_cursor[1], false)[1]
  end

  local function apply()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    callback(cursor_to_byte_cursor(buf, raw_cursor))
  end

  local function is_ready(line)
    local cell_col = raw_cursor[2] or 0
    return line == nil
      or cell_col <= 0
      or (#line >= cell_col and vim.fn.strdisplaywidth(line) >= cell_col)
  end

  local line = current_line()
  if is_ready(line) then
    apply()
    return
  end

  local function attempt()
    line = current_line()
    if is_ready(line) then
      apply()
    elseif vim.uv.now() < deadline then
      vim.defer_fn(attempt, timeout.interval_ms)
    end
  end
  vim.schedule(attempt)
end

---@param state { shell_state: CommandState }
---@param command_state CommandState
local function update_command_state(state, command_state)
  state.shell_state.command = command_state.command
  state.shell_state.cursor = command_state.cursor
end

---@param sequence string
---@return string?
local function parse_title(sequence)
  return sequence:match("^\27%][012];(.-)\7") or sequence:match("^\27%][012];(.-)\27\\")
end

---@param buffers table<integer, table>
---@param args vim.api.keyset.create_autocmd.callback_args
---@return boolean handled
function M.handle_term_request(buffers, args)
  local state = helpers.ensure_buffer_state(buffers, args.buf)
  local sequence = args.data.sequence
  local command_state = parse_command_state(sequence, "E")
  if command_state then
    update_command_state(state, command_state)
    state.shell_query_pending = false
    return true
  end
  local completion_state = parse_command_state(sequence, "CL")
  if completion_state then
    update_command_state(state, completion_state)
    state.might_have_completions = true
    return true
  end
  local title = parse_title(sequence)
  if title then
    state.terminal_title = title
    return true
  end
  if sequence:match("^\27]133;A") then
    state.prompt_start_cursor = args.data.cursor
    state.shell_phase = "prompt"
    state.might_have_completions = false
    when_prompt_cursor_rendered(args.buf, args.data.cursor, function(cursor)
      state.prompt_start_cursor = cursor
    end)
    return true
  end
  if sequence:match("^\27]133;B") then
    state.prompt_end_cursor = args.data.cursor
    state.active_prompt_cursor = args.data.cursor
    state.active_prompt_source = "osc133"
    state.active_prompt_process = nil
    state.shell_phase = "input"
    when_prompt_cursor_rendered(args.buf, args.data.cursor, function(cursor)
      state.prompt_end_cursor = cursor
      state.active_prompt_cursor = cursor
      emit_prompt_rendered(args.buf, cursor)
    end)
    return true
  end
  if sequence:match("^\27]133;C") then
    state.active_prompt_cursor = nil
    state.active_prompt_source = nil
    state.active_prompt_process = nil
    state.shell_phase = "output"
    return true
  end
  if sequence:match("^\27]133;D") then
    state.shell_phase = "finished"
    state.shell_exit_status = tonumber(sequence:match("^\27]133;D;?(%d*)"))
    state.shell_state.command = ""
    state.shell_state.cursor = nil
    return true
  end
  local shell = shell_integration.parse_shell(sequence)
  if shell then
    state.shell_kind = shell.kind
    state.shell_integration = shell
    return true
  end
  return false
end

return M
