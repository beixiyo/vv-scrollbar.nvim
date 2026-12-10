local api = vim.api
local fn = vim.fn

local config = require('vv-scrollbar.config')
local geometry = require('vv-scrollbar.core.geometry')
local state = require('vv-scrollbar.core.state')
local map_view = require('vv-scrollbar.features.map_view')
local render_ui = require('vv-scrollbar.ui.render')
local window = require('vv-scrollbar.ui.window')

local M = {}

local retry_pending = false

local function retry_refresh()
  if retry_pending then return end
  retry_pending = true

  vim.defer_fn(function()
    retry_pending = false
    M.refresh()
  end, 20)
end

---@param win integer
---@return boolean
local function should_show(win)
  local cfg = config.current()
  if not api.nvim_win_is_valid(win) or not geometry.is_ordinary_window(win) then return false end
  if cfg.current_only and win ~= api.nvim_get_current_win() then return false end
  if vim.w[win].vv_scrollbar_disabled then return false end

  local buf = api.nvim_win_get_buf(win)
  if cfg.window_filter then
    local ok, visible = pcall(cfg.window_filter, win, buf)
    if not ok then
      vim.notify_once(
        'vv-scrollbar: window_filter failed: ' .. tostring(visible),
        vim.log.levels.ERROR
      )
      return false
    end
    if visible == false then return false end
  end
  if geometry.list_has(cfg.excluded_filetypes, vim.bo[buf].filetype) then return false end
  if geometry.list_has(cfg.excluded_buftypes, vim.bo[buf].buftype) then return false end
  if vim.wo[win].winfixbuf then return false end
  if geometry.win_height(win) <= 0 or api.nvim_win_get_width(win) <= 0 then return false end

  if cfg.show_on_short_buffers then return true end
  if vim.w[win].vv_scrollbar_always_show then return true end

  local line_count = api.nvim_buf_line_count(buf)
  local topline = fn.line('w0', win)
  local botline = fn.line('w$', win)
  return line_count > 0 and botline - topline + 1 < line_count
end

---@param parent integer
function M.close(parent)
  local bar = state.bars[parent]
  if not bar then return end

  local win = bar.win
  window.close(bar)
  map_view.clear_window(parent)
  state.bars[parent] = nil

  -- 窗口没关掉说明它被还原成了编辑窗口（见 window.close）：本轮已经跳过它，补一轮给它建滚动条
  if state.enabled and win and api.nvim_win_is_valid(win) then retry_refresh() end
end

---QuitPre：当前窗口即将因 `:q` / `:wq` / `:qall` 关闭时先拆掉它的滚动条。
---滚动条是真实的 split 窗口，此时不拆，父窗口关闭后它就成了最后一个窗口：
---window.close 关不掉它，只能把父窗口的 buffer 换回来，`:q` 于是永远退不出去。
---`:h QuitPre` 正是用于这种「当前窗口是最后一个普通窗口时关掉非必要窗口」的场景。
function M.prepare_quit()
  if not state.enabled or state.layout_suspend_depth > 0 then return end

  -- 焦点落在滚动条窗口上时交给原生 :q 关它，不要在这里动窗口
  local parent = api.nvim_get_current_win()
  local bar = state.bars[parent]
  if not bar then return end

  state.bars[parent] = nil
  window.close(bar)
  map_view.clear_window(parent)

  -- QuitPre 里关窗口不会触发 WinClosed；退出被取消（如 E37）时补一轮把滚动条建回来。
  -- 退出成功时进程已结束，这个回调不会执行
  retry_refresh()
end

---@param parent integer
local function render(parent)
  local viewport = geometry.viewport(parent)
  local bar = state.bars[parent]

  if bar and not window.is_attached(parent, bar) then
    window.close(bar)
    bar = window.create(parent)
    state.bars[parent] = bar
  elseif not bar then
    bar = window.create(parent)
    state.bars[parent] = bar
  end

  local map_mode
  if not viewport.lightweight then
    map_mode = map_view.resolve_mode(parent, viewport.buf, viewport.display_height)
  end
  if not map_mode then map_view.clear_window(parent) end
  local has_map_view = map_mode ~= nil

  -- 自动降级是 window-local 的实际模式，不改写全局 map_view.enabled
  bar.parent = parent
  bar.lightweight = viewport.lightweight
  bar.source_buf = viewport.buf
  bar.height = viewport.height
  bar.thumb_row = viewport.thumb_row
  bar.thumb_height = viewport.thumb_height

  -- 父窗有 winbar 时，bar 是无 winbar 的右分屏兄弟窗：bar 的 buffer 行 0 落在父窗
  -- winbar 所在屏行，而 viewport（thumb_row/marker）是以父窗「内容区」为 0 的坐标
  -- 若不偏移，thumb/marker 会整体上移 1 行（winbar 行被画上 track、最底内容行无标记）
  -- 故把所有 extmark 行整体下移 winbar 高度，顶部空出的行留作空白 track
  local winbar_offset = geometry.win_has_winbar(parent) and 1 or 0

  window.sync(parent, bar, has_map_view)
  local dragging = state.dragging
  if not dragging or dragging.parent ~= parent then dragging = nil end
  if dragging and dragging.lightweight ~= nil and dragging.lightweight ~= bar.lightweight then
    geometry.end_cursor_follow(parent, dragging.cursor_anchor)
    state.dragging = nil
    dragging = nil
  end
  render_ui.render(
    parent,
    bar,
    viewport,
    map_mode,
    winbar_offset,
    dragging,
    M.refresh
  )
end

---@return integer[]
local function target_windows()
  if config.current().current_only then
    return { api.nvim_get_current_win() }
  end
  return api.nvim_tabpage_list_wins(api.nvim_get_current_tabpage())
end

---@param opts? { strict?: boolean }
function M.refresh(opts)
  if state.layout_suspend_depth > 0 then return end
  if not state.enabled then return end

  local keep = {}
  local errors = {}

  for _, win in ipairs(target_windows()) do
    if should_show(win) then
      keep[win] = true
      local ok, err = pcall(render, win)

      if not ok then
        M.close(win)
        if opts and opts.strict then
          errors[#errors + 1] = tostring(err)
        elseif tostring(err):find('E565:', 1, true) then
          retry_refresh()
        else
          vim.schedule(function()
            vim.notify('vv-scrollbar: render failed: ' .. tostring(err), vim.log.levels.ERROR)
          end)
        end
      end
    end
  end

  for parent in pairs(vim.deepcopy(state.bars)) do
    if not keep[parent] then M.close(parent) end
  end

  local buffers = {}
  for _, bar in pairs(state.bars) do
    if bar.source_buf then buffers[bar.source_buf] = true end
  end
  require('vv-scrollbar.features.conflicts').retain(buffers)

  if #errors > 0 then error(table.concat(errors, '\n'), 0) end
end

function M.close_all()
  for parent in pairs(vim.deepcopy(state.bars)) do
    M.close(parent)
  end
  require('vv-scrollbar.features.conflicts').retain({})
end

---@param screenrow integer
---@param screencol integer
---@return VVScrollbar.Bar?
function M.hit_test(screenrow, screencol)
  for _, bar in pairs(state.bars) do
    if api.nvim_win_is_valid(bar.win) then
      local position = fn.win_screenpos(bar.win)
      local top = position[1]
      local left = position[2]
      local width = bar.track_width
      local height = api.nvim_win_get_height(bar.win)
      local inside_rows = screenrow >= top and screenrow < top + height
      local inside_columns = screencol >= left and screencol < left + width
      if inside_rows and inside_columns then
        return bar
      end
    end
  end
  return nil
end

---@param bar VVScrollbar.Bar
---@param row integer
---@param screencol integer
---@return VVScrollbar.MarkerHit?
function M.marker_at(bar, row, screencol)
  ---@type VVScrollbar.MarkerHit[]?
  local hits = bar.marker_hits and bar.marker_hits[row]
  if not hits or not api.nvim_win_is_valid(bar.win) then return nil end

  local left = fn.win_screenpos(bar.win)[2]
  local col = screencol - left
  for _, hit in ipairs(hits) do
    if col >= hit.start_col and col < hit.end_col then return hit end
  end
  return nil
end

return M
