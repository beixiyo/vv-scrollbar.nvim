local H = dofile('tests/helpers.lua')
local T, child = H.new_set()

T['删除当前 buffer 后接替显示的文件保留行号，滚动条重建'] = function()
  child.lua_func(function()
    -- 滚动条是真实的 split：:bdelete 当前 buffer 时 Neovim 会关掉显示它的编辑窗口，
    -- 只剩滚动条窗口；滚动条随后删掉自己的 buffer，别的 buffer 就被换进这个窗口
    local api = vim.api
    vim.o.number = true
    vim.o.relativenumber = true

    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    for _, name in ipairs({ 'first.txt', 'second.txt' }) do
      vim.fn.writefile({ 'one', 'two', 'three' }, dir .. '/' .. name)
    end
    vim.cmd('edit ' .. vim.fn.fnameescape(dir .. '/first.txt'))

    local scrollbar = require('vv-scrollbar')
    scrollbar.setup({
      throttle_ms = 0,
      show_on_short_buffers = true,
      markers = { diagnostics = false, git = false, search = false, marks = false, quickfix = false, cursor = false },
    })
    local view = require('vv-scrollbar.core.view')
    local state = require('vv-scrollbar.core.state')

    vim.cmd('edit ' .. vim.fn.fnameescape(dir .. '/second.txt'))
    view.refresh({ strict = true })
    assert(vim.tbl_count(state.bars) == 1, '应先有一个滚动条')

    vim.cmd('bdelete!')
    view.refresh({ strict = true })
    -- 被还原的窗口在本轮刷新里已被跳过，滚动条由随后的补刷重建
    vim.wait(500, function() return vim.tbl_count(state.bars) == 1 end, 10)

    local win = api.nvim_get_current_win()
    assert(api.nvim_buf_get_name(0):find('first.txt', 1, true), '接替显示的应是另一个文件')
    assert(vim.wo[win].number and vim.wo[win].relativenumber, '接替显示的文件必须保留行号')
    assert(not vim.wo[win].winfixbuf, '编辑窗口不应锁定 buffer')
    assert(vim.tbl_count(state.bars) == 1, '滚动条应为新的编辑窗口重建')

    -- 之后换进来的 buffer 同样正常（minimal 样式不得被重新套用）
    vim.cmd('edit ' .. vim.fn.fnameescape(dir .. '/second.txt'))
    assert(vim.wo.number and not vim.wo.winfixbuf)

    vim.fn.delete(dir, 'rf')
  end)
end

T['QuitPre 先拆掉滚动条，最后一个窗口才能被 :q 关掉；退出取消时滚动条重建'] = function()
  child.lua_func(function()
    local api = vim.api
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ 'one', 'two', 'three' }, dir .. '/file.txt')
    vim.cmd('edit ' .. vim.fn.fnameescape(dir .. '/file.txt'))

    local scrollbar = require('vv-scrollbar')
    scrollbar.setup({
      throttle_ms = 0,
      show_on_short_buffers = true,
      markers = { diagnostics = false, git = false, search = false, marks = false, quickfix = false, cursor = false },
    })
    local view = require('vv-scrollbar.core.view')
    local state = require('vv-scrollbar.core.state')
    view.refresh({ strict = true })
    assert(vim.tbl_count(state.bars) == 1, '应先有一个滚动条')
    assert(#api.nvim_list_wins() == 2)

    -- :q 在关闭窗口前触发 QuitPre；此时不拆滚动条，父窗口关闭后它就变成最后一个窗口，退出无法完成
    api.nvim_exec_autocmds('QuitPre', {})
    assert(vim.tbl_count(state.bars) == 0, 'QuitPre 应清掉当前窗口的滚动条状态')
    assert(#api.nvim_list_wins() == 1, 'QuitPre 后应只剩一个可关闭的编辑窗口')
    assert(not vim.wo.winfixbuf, '剩下的必须是普通编辑窗口')
    assert(api.nvim_buf_get_name(0):find('file.txt', 1, true), '编辑窗口不应换成滚动条 buffer')

    -- 退出被取消（如 E37）时，补刷把滚动条建回来
    vim.wait(500, function() return vim.tbl_count(state.bars) == 1 end, 10)
    assert(vim.tbl_count(state.bars) == 1, '退出取消后滚动条应重建')
    assert(#api.nvim_list_wins() == 2)

    vim.fn.delete(dir, 'rf')
  end)
end

T['真实 :q 能退出 Neovim'] = function()
  local file = vim.fn.tempname() .. '.txt'
  vim.fn.writefile({ 'one', 'two', 'three' }, file)

  -- 独立进程里真的执行 :q，确认进程按退出码 0 结束（修复前会卡住直到超时）
  local result = vim.system({
    vim.v.progpath,
    '--headless', '-u', 'NONE', '-i', 'NONE', '-n',
    '--cmd', 'set rtp^=' .. vim.env.VV_TEST_REPO,
    '--cmd', 'set rtp^=' .. vim.env.VV_UTILS,
    '-c', 'set lines=40 columns=120',
    '-c', 'edit ' .. vim.fn.fnameescape(file),
    '-c', 'lua require("vv-scrollbar").setup({ throttle_ms = 0, show_on_short_buffers = true })',
    '-c', 'lua require("vv-scrollbar.core.view").refresh()',
    '-c', 'q',
  }, {
    text = true,
    timeout = 10000,
    env = { NVIM = vim.NIL, NVIM_LISTEN_ADDRESS = vim.NIL },
  }):wait()

  vim.fn.delete(file)
  assert(
    result.code == 0,
    ':q 应让 Neovim 正常退出，实际 code=' .. tostring(result.code) .. ' stderr=' .. tostring(result.stderr)
  )
end

return T
