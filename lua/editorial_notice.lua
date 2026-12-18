-- Uitsluitend schermtekst. Geen bufferregels, werksectie of publicatiemetadata.
local M = { ns = vim.api.nvim_create_namespace('texttools_editorial_notice') }
local group = vim.api.nvim_create_augroup('texttools_editorial_notice', { clear = true })

function M.read(stderr)
  for line in (stderr or ''):gmatch('[^\r\n]+') do
    if line:sub(1, 1) == '{' then
      local ok, report = pcall(vim.json.decode, line)
      if ok and type(report) == 'table' and type(report.editorial_notice) == 'string' then
        return report.editorial_notice
      end
    end
  end
end

function M.show(buf, message, split)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  if type(message) ~= 'string' or vim.trim(message) == '' then return end

  local function draw()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local _, _, body, sections = split(lines)
    local last = #lines - #sections
    while last > 0 and (vim.trim(lines[last]) == '' or vim.trim(lines[last]) == '---') do
      last = last - 1
    end
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    if #body == 0 or last < 1 then return end
    local win = vim.fn.bufwinid(buf)
    local width = win == -1 and 72 or math.max(20, math.min(80, vim.api.nvim_win_get_width(win) - 10))
    local rows = { { { 'Redactionele attentie', 'DiagnosticWarn' } } }
    local current = ''
    for word in message:gmatch('%S+') do
      if current ~= '' and vim.fn.strdisplaywidth(current .. ' ' .. word) > width then
        rows[#rows + 1] = { { current, 'DiagnosticWarn' } }
        current = ''
      end
      current = current == '' and word or current .. ' ' .. word
    end
    rows[#rows + 1] = { { current, 'DiagnosticWarn' } }
    vim.api.nvim_buf_set_extmark(buf, M.ns, last - 1, 0, { virt_lines = rows, right_gravity = false })
  end
  draw()
  vim.api.nvim_create_autocmd({ 'TextChanged', 'BufWinEnter' }, { buffer = buf, group = group, callback = draw })
end

return M
