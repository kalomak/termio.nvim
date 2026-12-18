local config = require("termio.config")
local api = require("termio.api")
local debounced_sync = require("termio.editors.debounced_sync")
local editable_zone = require("termio.editable_zone")
local helpers = require("termio.util.helpers")
local keymaps = require("termio.util.keymaps")
local log = require("termio.util.log")
local terminal_buffer = require("termio.terminal_buffer")
local M = {}
local DELETE_OPERATOR_FUNC = "v:lua.require'termio.editors.integrated'.apply_delete_operator"
local YANK_OPERATOR_FUNC = "v:lua.require'termio.editors.integrated'.apply_yank_operator"
-- `g@` calls operatorfunc after the keymap returns, so keep the selected
-- after-delete behavior in an upvalue until `apply_delete_operator()` runs.
local pending_after_delete_operator
local pending_after_yank_cursor

local function build_context(ctx)
  ctx = ctx or {}
  local target_buf = ctx.target_buf or vim.api.nvim_get_current_buf()
  return {
    target_buf = target_buf,
    target_win = ctx.target_win or vim.fn.bufwinid(target_buf),
  }
end

local function has_command_start_cursor(buf)
  return api.command_start_cursor(buf) ~= nil
end

local function ensure_command_start_cursor(buf)
  if has_command_start_cursor(buf) then
    return true
  end
  api.update_prompt_range(buf)
  return has_command_start_cursor(buf)
end

---Read shell state, defaulting to an empty command when it cannot be read.
---@param buf integer
---@param win integer
---@param opts? TermioReadOptions
---@return CommandState
local function read_state_or_empty(buf, win, opts)
  local state = ensure_command_start_cursor(buf) and api.read_state(buf, win, opts) or nil
  return state or { command = "", cursor = 0 }
end

local function read_editor_state(buf, win)
  return read_state_or_empty(buf, win, { backend = "buffer", cache = false })
end

local function read_debounced_state(buf)
  if not has_command_start_cursor(buf) then
    return
  end
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    return read_editor_state(buf, win)
  end
end

local function sync_debounced_command(buf, state)
  if has_command_start_cursor(buf) then
    M.write(buf, state, "debounce")
  end
end

local function sync_debounced_cursor(buf, state)
  if has_command_start_cursor(buf) and state.command == api.buffers[buf].shell_state.command then
    M.write(buf, state, "debounce")
  end
end

---Wait for integrated text to match shell state after query/write markers.
---Bash readline redraw can arrive after the marker that updates shell state.
---@param buf integer
---@param command? string
local function wait_until_command_is_rendered(buf, command)
  terminal_buffer.wait_until_command_is_rendered(buf, api.command_start_cursor(buf), command)
end

local function is_position_after(row, col, target)
  return row > target[1] or (row == target[1] and col > target[2])
end

---Convert a command-text byte offset back to a terminal buffer cursor.
---@param buf integer
---@param offset integer offset from prompt end
---@return integer[] cursor 1-based row, 0-based column
local function get_buffer_location_from_shell_offset(buf, offset)
  return terminal_buffer.location_from_offset(buf, api.command_start_cursor(buf), offset)
end

---@param cursor integer[]
---@param min_cursor integer[]
---@param max_cursor integer[]
---@return integer[] cursor
local function clamp_cursor(cursor, min_cursor, max_cursor)
  if is_position_after(min_cursor[1], min_cursor[2], max_cursor) then
    max_cursor = min_cursor
  end
  if cursor[1] == min_cursor[1] and cursor[2] < min_cursor[2] then
    return min_cursor
  end
  if is_position_after(cursor[1], cursor[2], max_cursor) then
    return max_cursor
  end
  return cursor
end

---@param buf integer
---@param cursor integer[]
---@param command_length? integer
---@return integer[] cursor
local function clamp_cursor_to_editable_zone(buf, cursor, command_length)
  local zone = editable_zone.get(buf)
  if not zone then
    return cursor
  end
  local min_cursor = { zone.start_row, zone.start_col }
  local max_cursor = { zone.end_row, zone.end_col }
  if command_length then
    max_cursor = get_buffer_location_from_shell_offset(buf, math.max(command_length - 1, 0))
  end
  return clamp_cursor(cursor, min_cursor, max_cursor)
end

---@param win integer
---@param current_cursor integer[]
---@param target_cursor integer[]
local function move_cursor_if_needed(win, current_cursor, target_cursor)
  if current_cursor[1] ~= target_cursor[1] or current_cursor[2] ~= target_cursor[2] then
    vim.api.nvim_win_set_cursor(win, target_cursor)
  end
end

---@param buf integer
---@param cursor integer[]
---@param win? integer
---@param command_length? integer
---@return integer[] cursor
local function move_cursor_back_to_editable_zone(buf, cursor, win, command_length)
  win = win or 0
  local clamped_cursor = clamp_cursor_to_editable_zone(buf, cursor, command_length)
  move_cursor_if_needed(win, cursor, clamped_cursor)
  return clamped_cursor
end

---Refresh integrated state from the current cursor position.
---@param buf integer
---@param cursor integer[]
---@param win? integer
local function refresh_integrated_state(buf, cursor, win)
  win = win or 0
  local current_cursor = vim.api.nvim_win_get_cursor(win)
  cursor = editable_zone.canonicalize_cursor_at_wrapped_command_end(buf, cursor)
  move_cursor_if_needed(win, current_cursor, cursor)
  vim.bo[buf].modifiable = editable_zone.contains(buf, cursor)
  if vim.bo[buf].modifiable then
    M.buffers[buf].last_integrated_cursor = vim.deepcopy(cursor)
  end
end

---@param buf integer
---@param target? { command?: string, cursor?: integer }
---@param source? "explicit_write"|"debounce"
function M.write(buf, target, source)
  local bufinfo = M.buffers[buf]
  target = target or {}
  source = source or "explicit_write"
  local command_state = helpers.ensure_buffer_state(api.buffers, buf).shell_state
  if target.command == nil or target.cursor == nil then
    local current = read_editor_state(buf, vim.api.nvim_get_current_win())
    if target.command == nil then
      if bufinfo.has_unsynced_edits then
        -- Normal-mode edits such as x, p, or d change the buffer first.
        -- Send that edited buffer text to the shell.
        target.command = current.command
      else
        -- Explicit writes, submits, and terminal-redraw TextChanged events can
        -- reach here without a marked edit. Keep the tracked shell command
        -- because terminal redraws may leave stale text in the buffer.
        target.command = command_state.command
      end
    end
    target.cursor = target.cursor or current.cursor
  end
  local command = target.command
  local cursor = math.max(0, math.min(target.cursor, #command))
  local delay = config.options.waits.integrated_write_guard_ms
  log.debug("integrated.write.start", {
    buf = buf,
    has_target = next(target) ~= nil,
    delay = delay,
    active_write_source = bufinfo.active_write_source,
    has_unsynced_edits = bufinfo.has_unsynced_edits,
  })
  debounced_sync.cancel(buf)
  bufinfo.write_generation = bufinfo.write_generation + 1
  local current_write_generation = bufinfo.write_generation
  bufinfo.active_write_source = source
  vim.defer_fn(function()
    if
      M.buffers[buf]
      and M.buffers[buf].write_generation == current_write_generation
      and M.buffers[buf].active_write_source == source
    then
      M.buffers[buf].active_write_source = nil
    end
    log.debug("integrated.writing.stop")
  end, delay)
  local command_changed = command_state.command ~= command
  bufinfo.has_unsynced_edits = false
  api.sync({ command = command, cursor = cursor }, buf)
  if command_changed then
    wait_until_command_is_rendered(buf, command)
  end
  log.debug("integrated.write.done")
end

local function override_state(current, target)
  if not target then
    return current
  end
  if target.command ~= nil then
    current.command = type(target.command) == "function" and target.command(current)
      or target.command
  end
  if target.cursor ~= nil then
    current.cursor = type(target.cursor) == "function" and target.cursor(current) or target.cursor
  end
  return current
end

local function enter_insert_with_target(buf, target_state)
  local win = vim.api.nvim_get_current_win()
  if not ensure_command_start_cursor(buf) then
    vim.cmd.startinsert()
    return
  end
  local target = override_state(read_editor_state(buf, win), target_state)
  M.write(buf, target)
  vim.cmd.startinsert()
end

local function run_termio_action(buf, event, action, disabled_return)
  if helpers.is_editor_disabled(buf) then
    log.debug(event .. ".disabled", { buf = buf })
    return disabled_return
  end
  return action()
end

local function set_termio_keymap(buf, mode, lhs, event, action, opts)
  opts = opts or {}
  local disabled_return = opts.expr and "" or nil
  M.buffers[buf].editor_keymaps:map(mode, lhs, function()
    return run_termio_action(buf, event, action, disabled_return)
  end, opts)
end

---@param buf integer
local function mark_unsynced_edit(buf)
  M.buffers[buf].has_unsynced_edits = true
end

local function paste_register_into_integrated_buffer(after, register)
  -- `normal! p` can take terminal-buffer paste paths. Keep paste as a plain
  -- buffer edit so the integrated draft stays desynced from the shell state.
  local text = vim.fn.getreg(register or vim.v.register)
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  if after then
    col = col + 1
  end
  local lines = vim.split(text, "\n", { plain = true })
  vim.api.nvim_buf_set_text(0, row - 1, col, row - 1, col, lines)
  -- Cursor should land on the last inserted character, matching normal paste.
  vim.api.nvim_win_set_cursor(0, { row + #lines - 1, col + #lines[#lines] - 1 })
end

---Paste the selected register using integrated normal-mode semantics.
---The register comes from an optional prefix and defaults to the unnamed register (`"`).
---@param buf integer
---@param after boolean paste after the cursor when true
local function paste_register_from_normal_mode(buf, after)
  if not editable_zone.contains(buf) then
    helpers.send_bytes(vim.fn.getreg(vim.v.register), buf)
    return
  end
  mark_unsynced_edit(buf)
  paste_register_into_integrated_buffer(after)
end

local function delete_visual_selection_then(action)
  local buf = vim.api.nvim_get_current_buf()
  mark_unsynced_edit(buf)
  terminal_buffer.preserve_line_count(buf, function()
    vim.cmd("normal! d")
  end)
  if action then
    action()
  end
end

---Replace the visual selection with a register using integrated-buffer writes.
---The delete step changes `vim.v.register`, so preserve and pass the original
---register explicitly to paste the user's intended text.
---@param after boolean paste after cursor when true, before cursor when false
local function paste_register_over_visual_selection(after)
  local register = vim.v.register
  -- TODO: check if this is needed, diverges from normal behaviour
  local text = vim.fn.getreg(register):gsub("%s+$", "")
  local register_type = vim.fn.getregtype(register)
  delete_visual_selection_then(function()
    vim.fn.setreg(register, text, register_type)
    paste_register_into_integrated_buffer(after, register)
  end)
end

---Convert a buffer cursor to a command-text byte offset from the prompt end.
---@param buf integer
---@param cursor integer[] 1-based row, 0-based column
---@return integer offset
local function get_shell_cursor_offset(buf, cursor)
  local prompt_row, prompt_col = unpack(api.command_start_cursor(buf))
  local offset = 0
  for row = prompt_row, cursor[1] do
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    local start_col = row == prompt_row and prompt_col or 0
    local end_col = row == cursor[1] and cursor[2] or #line
    offset = offset + math.max(end_col - start_col, 0)
  end
  return offset
end

---Return the command offset where the current operator motion started.
---@param buf integer
---@return integer offset
local function command_offset_at_operator_start(buf)
  local mark = vim.api.nvim_buf_get_mark(buf, "[")
  return get_shell_cursor_offset(buf, mark)
end

---Delete the range Vim resolved for the pending `g@` operator motion.
---@param motion_type string
local function delete_operator_motion_range(motion_type)
  -- `g@` stores the resolved motion range in `[ and `]. Delete that range
  -- after Vim has handled the motion instead of reimplementing motions here.
  vim.cmd("normal! " .. (motion_type == "line" and "`[V`]d" or "`[v`]d"))
end

local function keep_cursor_at_command_offset(buf, offset)
  local cursor = get_buffer_location_from_shell_offset(buf, offset)
  local clamped_cursor = clamp_cursor_to_editable_zone(buf, cursor)
  move_cursor_if_needed(0, vim.api.nvim_win_get_cursor(0), clamped_cursor)
end

local function command_end_offset(buf)
  return #terminal_buffer.command_text(buf, api.command_start_cursor(buf))
end

local function add_mark_at_command_offset(buf, offset)
  local cursor = get_buffer_location_from_shell_offset(buf, offset)
  vim.api.nvim_buf_set_mark(buf, "z", cursor[1], cursor[2], {})
  return "`z"
end

-- Motion used by `0` and `^`: jump to the first byte of the command.
local function add_mark_to_command_start(buf)
  return add_mark_at_command_offset(buf, 0)
end

-- Motion used by `$`: jump to the last command byte, not the exclusive end.
local function add_mark_to_command_last_byte(buf)
  return add_mark_at_command_offset(buf, math.max(command_end_offset(buf) - 1, 0))
end

-- Operator-pending `$` needs an explicit charwise range for wrapped commands.
local function charwise_command_end_operator_motion(buf)
  -- `g@` needs a real motion range. Jumping to a temporary mark gives Vim that
  -- range; `v` forces charwise selection so multi-row wrapped commands are not
  -- treated as linewise deletions.
  return "v" .. add_mark_to_command_last_byte(buf)
end

local function move_to_command_start(buf)
  keep_cursor_at_command_offset(buf, 0)
end

local function move_to_command_end(buf)
  keep_cursor_at_command_offset(buf, math.max(command_end_offset(buf) - 1, 0))
end

---@param offset integer
local function wait_for_shell_cursor(offset)
  local wait_ms = config.options.editor.integrated.change_sync_wait_ms
  if wait_ms ~= nil then
    vim.wait(wait_ms)
  end
end

---Sync the deleted draft to the shell and continue in terminal insert mode.
---@param buf integer
---@param offset integer command offset where insert mode should continue
local function enter_insert_at_command_offset(buf, offset)
  M.write(buf, { cursor = offset })
  wait_for_shell_cursor(offset)
  vim.cmd.startinsert()
end

---Delete the range captured by `g@` and run the pending after-delete callback.
---@param motion_type string
function M.apply_delete_operator(motion_type)
  local buf = vim.api.nvim_get_current_buf()
  -- pending_after_delete_operator should handle keeping cursor at correct position
  -- for c{motion}, this happens by going to 't' mode which clamps cursor
  -- for d{motion}, we manually apply keep_cursor_at_command_offset
  local after_delete = pending_after_delete_operator or keep_cursor_at_command_offset
  pending_after_delete_operator = nil
  local start_cursor = vim.api.nvim_buf_get_mark(buf, "[")
  local end_cursor = vim.api.nvim_buf_get_mark(buf, "]")
  if not editable_zone.contains_range(buf, start_cursor, end_cursor) then
    return
  end
  local offset = command_offset_at_operator_start(buf)
  mark_unsynced_edit(buf)
  terminal_buffer.preserve_line_count(buf, function()
    delete_operator_motion_range(motion_type)
  end)
  after_delete(buf, offset)
end

function M.apply_yank_operator()
  local buf = vim.api.nvim_get_current_buf()
  local command = terminal_buffer.command_text(buf, api.command_start_cursor(buf))
  local start_offset = command_offset_at_operator_start(buf)
  -- `]` points at the last included byte; convert it to an exclusive end.
  local end_offset = get_shell_cursor_offset(buf, vim.api.nvim_buf_get_mark(buf, "]")) + 1
  if end_offset < start_offset then
    start_offset, end_offset = end_offset, start_offset
  end
  vim.fn.setreg(vim.v.register, command:sub(start_offset + 1, math.min(end_offset, #command)), "V")
  if pending_after_yank_cursor then
    vim.api.nvim_win_set_cursor(0, pending_after_yank_cursor)
    pending_after_yank_cursor = nil
  end
end

local function start_delete_operator(after_delete)
  -- `g@` lets Vim collect the motion range before `apply_delete_operator()`
  -- handles shared delete-side effects and the key-specific follow-up.
  pending_after_delete_operator = after_delete
  vim.go.operatorfunc = DELETE_OPERATOR_FUNC
  return "g@"
end

local function start_change_operator()
  return start_delete_operator(enter_insert_at_command_offset)
end

local function start_yank_operator()
  pending_after_yank_cursor = vim.api.nvim_win_get_cursor(0)
  vim.go.operatorfunc = YANK_OPERATOR_FUNC
  return "g@"
end

---Handle terminal text changes with the concurrent-write guard.
---@param buf integer
function M.handle_text_changed(buf)
  local bufinfo = M.buffers[buf]
  log.trace("integrated.text_changed", {
    buf = buf,
    active_write_source = bufinfo.active_write_source,
    pending_sync_event = bufinfo.pending_sync_event,
    has_unsynced_edits = bufinfo.has_unsynced_edits,
    line = vim.api.nvim_get_current_line(),
  })
  if not has_command_start_cursor(buf) then
    log.trace("integrated.text_changed.skip.nostart")
    return
  end
  if bufinfo.pending_sync_event == "term_leave" then
    bufinfo.pending_sync_event = nil
    log.trace("integrated.text_changed.skip.termleave")
    return
  end
  if bufinfo.active_write_source or bufinfo.has_unsynced_edits then
    log.trace("integrated.text_changed.skip.writing")
    return
  end
  -- Unmarked TextChanged comes from terminal redraws, which can move the
  -- window cursor. Follow the tracked shell cursor instead of syncing it.
  keep_cursor_at_command_offset(buf, api.buffers[buf].shell_state.cursor)
end

---Open the integrated terminal editor for the target terminal.
---@param ctx? table
---@return boolean opened
function M.open(ctx)
  ctx = build_context(ctx)
  local buf, win = ctx.target_buf, ctx.target_win
  if not helpers.is_enabled_terminal(buf) then
    error("termio: terminal buffer name does not match editor.terminal_name_pattern")
  end
  -- TODO: this guard should be outside this function
  if helpers.is_editor_disabled(buf) then
    log.debug("integrated.open.disabled", { buf = buf, win = win })
    return false
  end
  local buffer_state = helpers.ensure_buffer_state(api.buffers, buf)
  local shell_state = read_state_or_empty(buf, win)
  local cursor = vim.api.nvim_win_get_cursor(win)
  -- HACK: Entering normal mode moves cursor back by one in neovim, if we read state from the
  -- buffer, we need to undo this cursor move in shell_state
  if buffer_state.active_prompt_source ~= "osc133" and editable_zone.contains(buf, cursor) then
    shell_state.cursor = math.min(shell_state.cursor + 1, #shell_state.command)
  end
  buffer_state.shell_state = shell_state
  api.clear_completion_suggestions(buf)
  log.debug("integrated.open", { buf = buf, win = win, shell_state = buffer_state.shell_state })
  if has_command_start_cursor(buf) then
    wait_until_command_is_rendered(buf, buffer_state.shell_state.command)
  end
  cursor = move_cursor_back_to_editable_zone(buf, cursor, win, #buffer_state.shell_state.command)
  refresh_integrated_state(buf, cursor, win)
  M.buffers[buf].editor_open = true
  M.buffers[buf].editor_keymaps:enable()
  return true
end

---Close the integrated terminal editor.
---@param buf integer
function M.close(buf)
  local buffer_state = M.buffers[buf]
  buffer_state.editor_open = false
  buffer_state.editor_keymaps:disable()
end

local function create_open_handler(buf, lhs)
  return function()
    log.debug("integrated.key.open", { buf = buf, mode = vim.api.nvim_get_mode().mode })
    return run_termio_action(buf, "integrated.key.open", function()
      vim.cmd("stopinsert")
    end, helpers.term_codes(lhs))
  end
end

local function create_submit_handler(buf)
  return function()
    return run_termio_action(buf, "integrated.key.submit", function()
      local mode = vim.api.nvim_get_mode().mode
      log.debug("integrated.key.submit", { buf = buf, mode = mode })
      if mode:sub(1, 1) == "t" then
        helpers.send_keys("<CR>", buf)
      else
        M.write(buf)
        helpers.send_keys("<CR>", buf)
      end
      vim.cmd("startinsert")
    end)
  end
end

local function create_write_handler(buf)
  return function()
    return run_termio_action(buf, "integrated.key.write", function()
      log.debug("integrated.key.write", { buf = buf, mode = vim.api.nvim_get_mode().mode })
      M.write(buf)
    end)
  end
end

local function create_toggle_handler(buf)
  return function()
    log.debug("integrated.key.toggle", { buf = buf, mode = vim.api.nvim_get_mode().mode })
    require("termio").toggle()
  end
end

local function map_configured_keymaps(group, mode, configured, action_specs, buf)
  for lhs, action in pairs(configured) do
    local spec = action_specs[action]
    if spec then
      local map = spec.always and group.always or group.map
      map(group, mode, lhs, spec.create(buf, lhs))
    end
  end
end

local function map_config_keymaps(buf)
  local action_specs = {
    open = { create = create_open_handler },
    submit = { create = create_submit_handler },
    write = { create = create_write_handler },
    toggle = {
      always = true,
      create = create_toggle_handler,
    },
  }
  local buffer_state = M.buffers[buf]
  map_configured_keymaps(
    buffer_state.terminal_keymaps,
    "t",
    config.options.editor.keys.t,
    action_specs,
    buf
  )
  map_configured_keymaps(
    buffer_state.editor_keymaps,
    "n",
    config.options.editor.keys.n,
    action_specs,
    buf
  )
end

local function log_integrated_key(event, buf)
  log.debug(event, { buf = buf, cursor = vim.api.nvim_win_get_cursor(0) })
end

-- Enter terminal insert mode at Vim-like insertion targets.
local function map_insert_keymaps(buf)
  local insert_targets = {
    A = {
      cursor = function(current)
        return #current.command
      end,
    },
    I = { cursor = 0 },
    i = false,
    a = {
      cursor = function(current)
        return current.cursor + 1
      end,
    },
  }
  for lhs, target in pairs(insert_targets) do
    set_termio_keymap(buf, "n", lhs, "integrated.key." .. lhs, function()
      log_integrated_key("integrated.key." .. lhs, buf)
      enter_insert_with_target(buf, target or nil)
    end)
  end
end

-- Apply immediate normal-mode edits that do not need a motion.
local function map_normal_edit_keymaps(buf)
  local normal_edits = {
    p = function()
      paste_register_from_normal_mode(buf, true)
    end,
    P = function()
      paste_register_from_normal_mode(buf, false)
    end,
  }
  for lhs, action in pairs(normal_edits) do
    set_termio_keymap(buf, "n", lhs, "integrated.key." .. lhs, function()
      log_integrated_key("integrated.key." .. lhs, buf)
      action()
    end)
  end
end

local function map_normal_motion_keymaps(buf)
  local normal_motions =
    { ["0"] = move_to_command_start, ["^"] = move_to_command_start, ["$"] = move_to_command_end }
  for lhs, action in pairs(normal_motions) do
    set_termio_keymap(buf, "n", lhs, "integrated.key." .. lhs, function()
      log_integrated_key("integrated.key." .. lhs, buf)
      action(buf)
    end)
  end
end

local function map_operator_pending_motion_keymaps(buf)
  local operator_motions = {
    ["0"] = add_mark_to_command_start,
    ["^"] = add_mark_to_command_start,
    ["$"] = charwise_command_end_operator_motion,
  }
  for lhs, action in pairs(operator_motions) do
    set_termio_keymap(buf, "o", lhs, "integrated.key.operator_" .. lhs, function()
      log_integrated_key("integrated.key.operator_" .. lhs, buf)
      return action(buf)
    end, { expr = true })
  end
end

local function map_visual_motion_keymaps(buf)
  local visual_motions = {
    ["0"] = add_mark_to_command_start,
    ["^"] = add_mark_to_command_start,
    ["$"] = add_mark_to_command_last_byte,
  }
  for lhs, action in pairs(visual_motions) do
    set_termio_keymap(buf, "x", lhs, "integrated.key.visual_" .. lhs, function()
      log_integrated_key("integrated.key.visual_" .. lhs, buf)
      return action(buf)
    end, { expr = true })
  end
end

-- Start Vim's operator flow for normal-mode delete/change commands.
local function map_normal_operator_keymaps(buf)
  local normal_operators = {
    dd = {
      start = function()
        return "0d$"
      end,
      motion = function()
        return ""
      end,
      remap = true,
    },
    d = {
      start = start_delete_operator,
      motion = function()
        return ""
      end,
    },
    D = {
      start = start_delete_operator,
      motion = function()
        return "$"
      end,
      remap = true,
    },
    c = {
      start = start_change_operator,
      motion = function()
        return ""
      end,
    },
    C = {
      start = start_change_operator,
      motion = function()
        return "$"
      end,
      remap = true,
    },
    s = {
      start = start_change_operator,
      motion = function()
        return vim.v.count1 .. "l"
      end,
    },
    x = {
      start = start_delete_operator,
      motion = function()
        return vim.v.count1 .. "l"
      end,
    },
    yy = {
      start = function()
        return "0" .. start_yank_operator() .. "$"
      end,
      motion = function()
        return ""
      end,
      remap = true,
    },
  }
  for lhs, operator in pairs(normal_operators) do
    set_termio_keymap(buf, "n", lhs, "integrated.key." .. lhs, function()
      log_integrated_key("integrated.key." .. lhs, buf)
      return operator.start() .. operator.motion()
    end, { expr = true, remap = operator.remap })
  end
end

local function map_visual_operator_keymaps(buf)
  -- Visual mode already has a selected range, so no extra motion suffix is needed.
  local visual_operators = {
    c = start_change_operator,
    d = start_delete_operator,
    s = start_change_operator,
    x = start_delete_operator,
  }
  for lhs, start_operator in pairs(visual_operators) do
    set_termio_keymap(buf, "x", lhs, "integrated.key.visual_" .. lhs, function()
      log_integrated_key("integrated.key.visual_" .. lhs, buf)
      return start_operator()
    end, { expr = true })
  end
end

-- Replace a visual selection with the selected paste register.
local function map_visual_paste_keymaps(buf)
  local visual_pastes = { p = true, P = false }
  for lhs, after in pairs(visual_pastes) do
    set_termio_keymap(buf, "x", lhs, "integrated.key.visual_" .. lhs, function()
      log_integrated_key("integrated.key.visual_" .. lhs, buf)
      local anchor = vim.fn.getpos("v")
      if
        not editable_zone.contains_range(
          buf,
          { anchor[2], anchor[3] - 1 },
          vim.api.nvim_win_get_cursor(0)
        )
      then
        helpers.send_bytes(vim.fn.getreg(vim.v.register), buf)
        return
      end
      paste_register_over_visual_selection(after)
    end)
  end
end

local function map_integrated_keymaps(buf)
  map_insert_keymaps(buf)
  map_normal_edit_keymaps(buf)
  map_normal_motion_keymaps(buf)
  map_operator_pending_motion_keymaps(buf)
  map_visual_motion_keymaps(buf)
  map_normal_operator_keymaps(buf)
  map_visual_operator_keymaps(buf)
  map_visual_paste_keymaps(buf)
end

-- enable/disable calls this to update mappings in all terminals
local function update_buffer_keymaps(update)
  for buf, buffer_state in pairs(M.buffers or {}) do
    if vim.api.nvim_buf_is_valid(buf) then
      update(buffer_state)
    else
      -- TODO: Remove this? cleanup through BufDelete.
      log.debug("integrated.buffer.invalid", { buf = buf })
      M.buffers[buf] = nil
    end
  end
end

function M.enable()
  update_buffer_keymaps(function(buffer_state)
    buffer_state.terminal_keymaps:enable()
    if buffer_state.editor_open then
      buffer_state.editor_keymaps:enable()
    end
  end)
end

function M.disable()
  update_buffer_keymaps(function(buffer_state)
    buffer_state.terminal_keymaps:disable()
    buffer_state.editor_keymaps:disable()
  end)
end

M.setup = function()
  M.buffers = M.buffers or {}
  vim.api.nvim_create_autocmd("TermOpen", {
    group = vim.api.nvim_create_augroup("integrated-term", {}),
    callback = function(args)
      if not helpers.is_enabled_terminal(args.buf) then
        return
      end
      vim.b[args.buf].termio_editor = "integrated"
      M.buffers[args.buf] = {
        editor_keymaps = keymaps.group({ buffer = args.buf, enabled = false }),
        editor_open = false,
        has_unsynced_edits = false,
        terminal_keymaps = keymaps.group({
          buffer = args.buf,
          enabled = not helpers.is_editor_disabled(args.buf),
        }),
        pending_sync_event = "term_leave",
        write_generation = 0,
      }
      log.debug("integrated.term_open", { buf = args.buf })
      map_config_keymaps(args.buf)
      map_integrated_keymaps(args.buf)
      debounced_sync.register(args.buf, read_debounced_state, {
        command = sync_debounced_command,
        cursor = sync_debounced_cursor,
      })
      local editgroup =
        vim.api.nvim_create_augroup("integrated-term-text-change" .. args.buf, { clear = true })
      vim.api.nvim_create_autocmd("TextChanged", {
        buffer = args.buf,
        group = editgroup,
        callback = function(args)
          M.handle_text_changed(args.buf)
        end,
      })
      vim.api.nvim_create_autocmd("TermLeave", {
        group = editgroup,
        buffer = args.buf,
        callback = function(args)
          debounced_sync.resume(args.buf)
          -- Any TextChanged immediately after leaving terminal mode may come
          -- from the mode switch or shell redraw instead of a deliberate edit.
          M.buffers[args.buf].pending_sync_event = "term_leave"
          log.debug("integrated.term_leave", { buf = args.buf })
          local ok, opened = pcall(M.open, { target_buf = args.buf })
          if not ok then
            log.warn("integrated.open.failed", { buf = args.buf, error = opened })
          end
        end,
      })
      vim.api.nvim_create_autocmd("TermEnter", {
        group = editgroup,
        buffer = args.buf,
        callback = function(args)
          debounced_sync.suspend(args.buf)
          M.close(args.buf)
        end,
      })
      vim.api.nvim_create_autocmd("BufDelete", {
        group = editgroup,
        buffer = args.buf,
        callback = function(args)
          M.buffers[args.buf] = nil
          vim.api.nvim_del_augroup_by_id(editgroup)
        end,
      })
      vim.api.nvim_create_autocmd("CursorMoved", {
        group = editgroup,
        buffer = args.buf,
        callback = function(args)
          if M.buffers[args.buf].pending_sync_event == "term_leave" then
            return
          end
          refresh_integrated_state(args.buf, vim.api.nvim_win_get_cursor(0))
        end,
      })
    end,
  })
end

return M
