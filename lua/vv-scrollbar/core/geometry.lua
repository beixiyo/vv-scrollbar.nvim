-- 源窗口与滚动条的几何投影、显示行定位和光标跟随
local api = vim.api
local fn = vim.fn

local config = require('vv-scrollbar.config')
local projection = require('vv-scrollbar.core.projection')
local policy = require('vv-scrollbar.core.policy')

local M = {}

---@param list any[]?
---@param value any
---@return boolean
function M.list_has(list, value)
  for _, item in ipairs(list or {}) do
    if item == value then return true end
  end
  return false
end

---@param win integer
---@return boolean
function M.win_has_winbar(win)
  local info = fn.getwininfo(win)[1]
  return info and info.winbar and info.winbar ~= 0 or false
end

---@param win integer
---@return integer
function M.win_height(win)
  local height = api.nvim_win_get_height(win)
  if M.win_has_winbar(win) then height = height - 1 end
  return math.max(height, 0)
end

---@param win integer
---@return boolean
function M.is_ordinary_window(win)
  local ok, win_config = pcall(api.nvim_win_get_config, win)
  return ok and (win_config.relative or '') == ''
end

---@param win integer
---@param display_row integer
---@return integer
local function display_row_to_line(win, display_row)
  local line_count = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
  local height = api.nvim_win_text_height(win, {
    max_height = math.max(math.floor(display_row), 0) + 1,
  })
  return projection.clamp(height.end_row + 1, 1, line_count)
end

---读取视口；轻量分支只使用源码行数与当前可见范围，绝不计算全文显示高度
---@param win integer
---@param opts? { lightweight?: boolean }
---@return table
function M.viewport(win, opts)
  local buf = api.nvim_win_get_buf(win)
  local line_count = api.nvim_buf_line_count(buf)
  local view = api.nvim_win_call(win, fn.winsaveview)

  local topline = view.topline
  local botline = fn.line('w$', win)
  local visible = math.max(botline - topline + 1, 1)

  local height = M.win_height(win)
  local lightweight = opts and opts.lightweight

  if lightweight == nil then lightweight = policy.is_lightweight(win) end
  if lightweight then
    local page = math.min(visible, line_count)
    local thumb_height = projection.clamp(
      math.floor(height * page / line_count + 0.5),
      math.min(config.current().min_thumb, height),
      height
    )

    local max_row = math.max(height - thumb_height, 0)
    local max_top = math.max(line_count - page, 1)
    local row = math.floor((topline - 1) / max_top * max_row + 0.5)

    if botline == line_count then row = max_row end
    if topline == 1 then row = 0 end

    return {
      buf = buf, lightweight = true, line_count = line_count,
      topline = topline, botline = botline, visible = visible, height = height,
      thumb_row = projection.clamp(row, 0, max_row), thumb_height = thumb_height,
      max_row = max_row, max_top = max_top,
    }
  end

  local display_height = math.max(api.nvim_win_text_height(win, {}).all, 1)
  local page_height = math.min(height, display_height)
  local top_height = api.nvim_win_text_height(win, {
    end_row = topline - 1,
    end_vcol = view.skipcol,
  }).all

  local display_top = math.max(top_height - view.topfill, 0)
  local thumb_height =
    math.floor(height * page_height / display_height + 0.5)

  thumb_height = projection.clamp(
    thumb_height,
    math.min(config.current().min_thumb, height),
    height
  )

  local max_row = math.max(height - thumb_height, 0)
  local max_top = math.max(display_height - page_height, 1)
  local row = 0

  if max_row > 0 then
    row = math.floor((display_top / max_top) * max_row + 0.5)
  end

  return {
    buf = buf,
    lightweight = false,
    line_count = line_count,
    display_height = display_height,
    display_top = display_top,
    topline = topline,
    botline = botline,
    visible = visible,
    height = height,
    thumb_row = projection.clamp(row, 0, max_row),
    thumb_height = thumb_height,
    max_row = max_row,
    max_top = max_top,
  }
end

---仅检查目标行所在折叠，不遍历全文、不展开折叠
local function visible_line(win, line)
  local closed = api.nvim_get_current_win() == win
      and fn.foldclosed(line)
    or api.nvim_win_call(win, function() return fn.foldclosed(line) end)
  return closed >= 1 and closed or line
end

---@param display_height integer
---@param height integer
---@param row integer 0-based 滚动条行
---@return integer 该滚动条行覆盖的最大 1-based 显示行
local function max_display_line_for_row(display_height, height, row)
  if display_height <= 1
    or height <= 1
    or row >= height - 1
  then
    return display_height
  end

  local line = math.floor((row + 0.5) * (display_height - 1) / (height - 1) + 1)
  line = projection.clamp(line, 1, display_height)

  while line < display_height and projection.line_to_row(line + 1, display_height, height) <= row do
    line = line + 1
  end

  while line > 0 and projection.line_to_row(line, display_height, height) > row do
    line = line - 1
  end

  return line
end

---源码行 → 滚动条行区间的投影，按显示行（折行、折叠、diff 填充之后）计算，与 thumb 和点击定位用同一套坐标
---
---源码行号直接等比投影只在「一行源码占一行屏幕」时成立；开了 wrap 后长行占多个显示行，
---标记会偏离 thumb，相邻改动行之间也会留出空隙
---
---按滚动条行边界分段单趟扫描（最多 O(height) 次 nvim_win_text_height，折叠查询合入单次
---nvim_win_call），再二分查表返回区间；避免大批量 git 标记按哈希乱序逐行量高与反复切窗
---@param win integer
---@param viewport table 非 lightweight 的 viewport
---@return fun(line: integer): integer, integer first_row, last_row（0-based，含两端）
function M.display_projection(win, viewport)
  local display_height, height = viewport.display_height, viewport.height
  local line_count = viewport.line_count
  local has_folds = vim.wo[win].foldenable

  local seg_max, seg_first, seg_last
  local function span_to_rows(start, rows)
    local first = projection.line_to_row(start + 1, display_height, height)
    local last = projection.line_to_row(start + rows, display_height, height)
    -- 显示行少于滚动条高度时投影会被拉伸，填到下一行起点之前，相邻行的标记才连续
    if start + rows < display_height then
      last = math.max(last, projection.line_to_row(start + rows + 1, display_height, height) - 1)
    end
    return first, math.max(first, last)
  end

  local function push_segment(max_line, first, last)
    local n = #seg_max
    if n > 0 and seg_first[n] == first and seg_last[n] == last then
      seg_max[n] = max_line
    else
      seg_max[n + 1] = max_line
      seg_first[n + 1] = first
      seg_last[n + 1] = last
    end
  end

  local function build_segments()
    seg_max, seg_first, seg_last = {}, {}, {}

    local function fold_end_0(row0)
      if not has_folds then return row0 end
      local closed_end = fn.foldclosedend(row0 + 1)
      return closed_end > 0 and (closed_end - 1) or row0
    end

    local function push_lines(from_row, to_row, disp_start)
      local cursor_disp = disp_start
      local row0 = from_row
      while row0 <= to_row do
        local measured = api.nvim_win_text_height(win, { start_row = row0, end_row = row0 })
        local end0 = math.max(fold_end_0(row0), row0)
        local first, last = span_to_rows(cursor_disp, math.max(measured.all, 1))
        push_segment(end0 + 1, first, last)
        cursor_disp = cursor_disp + measured.all
        row0 = end0 + 1
      end
      return cursor_disp
    end

    local sr = 0
    local cur_disp = 0
    local row = 0
    while sr < line_count do
      local disp_limit = max_display_line_for_row(display_height, height, row)
      if disp_limit <= cur_disp and row < height - 1 then
        row = row + 1
      elseif display_height <= height then
        local measured = api.nvim_win_text_height(win, { start_row = sr, end_row = sr })
        local end0 = math.max(fold_end_0(sr), sr)
        local first, last = span_to_rows(cur_disp, math.max(measured.all, 1))
        push_segment(end0 + 1, first, last)
        cur_disp = cur_disp + measured.all
        sr = end0 + 1
        while row < height - 1 and max_display_line_for_row(display_height, height, row) <= cur_disp do
          row = row + 1
        end
      else
        local budget = math.max(disp_limit - cur_disp, 1)
        local measured = api.nvim_win_text_height(win, { start_row = sr, max_height = budget })
        local raw_end = math.max(measured.end_row, sr)
        local end0 = math.max(fold_end_0(raw_end), raw_end)
        local next_disp = cur_disp + measured.all

        if next_disp <= disp_limit then
          local first, last = span_to_rows(cur_disp, math.max(measured.all, 1))
          if first == last then
            push_segment(end0 + 1, first, last)
            cur_disp = next_disp
          else
            cur_disp = push_lines(sr, end0, cur_disp)
          end
        else
          -- 末行（长折行 / 带 diff filler 的行）跨过当前滚动条行上界：先归档前面整段，再单独定位末行
          local tail = api.nvim_win_text_height(win, { start_row = raw_end, end_row = raw_end })
          local tail_start = next_disp - tail.all
          if raw_end > sr then
            local prefix_first = projection.line_to_row(cur_disp + 1, display_height, height)
            local prefix_last = projection.line_to_row(
              math.max(tail_start, cur_disp + 1),
              display_height,
              height
            )
            if prefix_first == prefix_last then
              push_segment(raw_end, prefix_first, prefix_last)
            else
              push_lines(sr, raw_end - 1, cur_disp)
            end
          end

          local tail_first, tail_last = span_to_rows(tail_start, math.max(tail.all, 1))
          push_segment(end0 + 1, tail_first, tail_last)
          cur_disp = next_disp
        end

        sr = end0 + 1
        while row < height - 1 and max_display_line_for_row(display_height, height, row) <= cur_disp do
          row = row + 1
        end
      end
    end
  end

  local function ensure_built()
    if seg_max then return end
    if has_folds and api.nvim_get_current_win() ~= win then
      api.nvim_win_call(win, build_segments)
    else
      build_segments()
    end
  end

  return function(line)
    ensure_built()
    if #seg_max == 0 then return 0, 0 end
    line = projection.clamp(line, 1, line_count)
    local low, high = 1, #seg_max
    while low < high do
      local mid = math.floor((low + high) / 2)
      if seg_max[mid] < line then low = mid + 1 else high = mid end
    end
    return seg_first[low], seg_last[low]
  end
end

---@param win integer
---@param row integer
---@param opts? { lightweight?: boolean }
---@return integer
function M.bar_row_to_line(win, row, opts)
  local viewport = M.viewport(win, opts)
  if viewport.lightweight then
    return visible_line(win, projection.row_to_line(row, viewport.line_count, viewport.height))
  end
  local display_row =
    projection.row_to_line(row, viewport.display_height, viewport.height) - 1
  return display_row_to_line(win, display_row)
end

---@param win integer
---@param target integer
---@param cursor_anchor? VVScrollbar.CursorAnchor
---@param preferred_cursor_line? integer
local function set_topline(win, target, cursor_anchor, preferred_cursor_line)
  if not api.nvim_win_is_valid(win) then return end

  api.nvim_win_call(win, function()
    local cursor = api.nvim_win_get_cursor(win)
    local initial_line = cursor[1]
    local line_count = api.nvim_buf_line_count(0)
    target = projection.clamp(target, 1, line_count)

    if cursor_anchor then
      if preferred_cursor_line then
        local cursor_line = projection.clamp(preferred_cursor_line, 1, line_count)
        vim.cmd('keepjumps normal! ' .. cursor_line .. 'Gzz')
      else
        vim.cmd('keepjumps normal! ' .. target .. 'Gzt')
        if fn.line('w$') == fn.line('$') then
          vim.cmd('keepjumps normal! Gzb')
        end

        local screen_row = projection.clamp(
          cursor_anchor.screen_row,
          1,
          math.max(M.win_height(win), 1)
        )
        vim.cmd('keepjumps normal! ' .. screen_row .. 'H')
      end

      cursor_anchor.screen_row = fn.winline()
      fn.winrestview({ curswant = cursor_anchor.curswant })
      return
    end

    vim.cmd('keepjumps normal! ' .. target .. 'Gzt')
    if fn.line('w$') == fn.line('$') then
      vim.cmd('keepjumps normal! Gzb')
    end

    vim.cmd('keepjumps normal! H')
    local effective_top = fn.line('.')
    if initial_line < effective_top then return end

    vim.cmd('keepjumps normal! L')
    local effective_bottom = fn.line('.')

    if initial_line > effective_bottom then return end

    pcall(api.nvim_win_set_cursor, win, cursor)
  end)
end

---@param win integer
---@return VVScrollbar.CursorAnchor?
function M.begin_cursor_follow(win)
  if not api.nvim_win_is_valid(win) then return nil end

  local anchor
  api.nvim_win_call(win, function()
    local view = fn.winsaveview()

    anchor = {
      screen_row = fn.winline(),
      curswant = view.curswant,
      scrolloff = vim.wo[win].scrolloff,
    }
    vim.wo[win].scrolloff = 0
  end)
  return anchor
end

---@param win integer
---@param cursor_anchor? VVScrollbar.CursorAnchor
function M.end_cursor_follow(win, cursor_anchor)
  if not cursor_anchor or not api.nvim_win_is_valid(win) then return end
  vim.wo[win].scrolloff = cursor_anchor.scrolloff
end

---@param win integer
---@param row integer
---@param cursor_anchor? VVScrollbar.CursorAnchor
---@param opts? { lightweight?: boolean }
function M.scroll_to_bar_row(win, row, cursor_anchor, opts)
  if not api.nvim_win_is_valid(win) then return end

  local viewport = M.viewport(win, opts)
  local target = 1
  if viewport.max_row > 0 then
    local ratio = projection.clamp(row, 0, viewport.max_row) / viewport.max_row
    local display_row = math.floor(ratio * viewport.max_top + 0.5)
    if viewport.lightweight then
      target = row >= viewport.max_row and viewport.line_count or display_row + 1
      target = visible_line(win, target)
    else
      target = display_row_to_line(win, display_row)
    end
  end

  require('vv-utils.scroll').with_auto_suppressed(win, function()
    set_topline(win, target, cursor_anchor)
  end)
end

---@param win integer
---@param line integer
---@param align 'center'|'top'
---@param cursor_anchor? VVScrollbar.CursorAnchor
---@param preferred_cursor_line? integer
function M.scroll_to_line(win, line, align, cursor_anchor, preferred_cursor_line)
  if not api.nvim_win_is_valid(win) then return end

  -- 已知源行不需要全文显示高度；仅居中时读取当前可见源行范围
  local target = line
  if align == 'center' then
    local visible = math.max(fn.line('w$', win) - fn.line('w0', win) + 1, 1)
    target = line - math.floor(visible / 2)
  end

  require('vv-utils.scroll').with_auto_suppressed(win, function()
    set_topline(win, target, cursor_anchor, preferred_cursor_line)
  end)
end

---@param win integer
---@param line integer
function M.set_cursor_line(win, line)
  if not api.nvim_win_is_valid(win) then return end

  local line_count = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
  local target = projection.clamp(line, 1, line_count)

  require('vv-utils.scroll').with_auto_suppressed(win, function()
    pcall(api.nvim_win_set_cursor, win, { target, 0 })
  end)
end

---@param win integer
---@return integer
local function parent_screen_top(win)
  local position = fn.win_screenpos(win)
  local row = position[1]
  if M.win_has_winbar(win) then row = row + 1 end
  return row
end

---@param win integer
---@param screenrow integer
---@return integer?
function M.screenrow_to_bar_row_raw(win, screenrow)
  if not api.nvim_win_is_valid(win) then return nil end
  return screenrow - parent_screen_top(win)
end

---@param win integer
---@param screenrow integer
---@return integer?
function M.screenrow_to_bar_row(win, screenrow)
  local row = M.screenrow_to_bar_row_raw(win, screenrow)
  if row == nil then return nil end
  return projection.clamp(row, 0, math.max(M.win_height(win) - 1, 0))
end

return M
