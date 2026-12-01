-- Dunne async-client van de gedeelde Python-documentconverter.
local M = {}
local notices = require('texttools_notify')
local commands = require('texttools_commands')

function M.read(args)
  local buf, path = args.buf, vim.api.nvim_buf_get_name(args.buf)
  local stem = path:gsub('%.%w+$', '')
  local destination, index = stem .. '.md', 0
  while vim.uv.fs_stat(destination) or vim.fn.bufnr(destination) ~= -1 do
    index = index + 1
    destination = stem .. '.converted-' .. index .. '.md'
  end
  -- Bescherm de binaire bron al vóór de asynchrone grens tegen :write.
  vim.api.nvim_buf_set_name(buf, destination)
  vim.bo[buf].filetype = 'markdown'
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local function fail()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.bo[buf].buftype = 'nofile'
    notices.notify('Documentconversie mislukt; de bron is behouden. Controleer de documenttools of gebruik pv bestand.',
      vim.log.levels.ERROR, { buf = buf })
  end
  local ok = pcall(notices.system,
    { commands.bin('python'), '-m', 'texttools.inbox_cli', 'convert', path },
    { text = true, timeout = 65000 }, function(result)
      notices.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf)
          or vim.api.nvim_buf_get_name(buf) ~= destination then return end
        if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
          notices.notify('Documentconversie niet toegepast: de buffer is intussen gewijzigd. De bron is behouden.',
            vim.log.levels.WARN, { buf = buf })
          return
        end
        if result.code ~= 0 or not (result.stdout or ''):match('%S') then fail(); return end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(result.stdout, '\n', { plain = true }))
        vim.bo[buf].filetype = 'markdown'
        vim.bo[buf].modified = false
        vim.api.nvim_exec_autocmds('BufReadPost', { buffer = buf })
      end)
    end)
  if not ok then fail() end
end

function M.setup()
  vim.api.nvim_create_autocmd('BufReadCmd', {
    group = vim.api.nvim_create_augroup('TexttoolsDocumentImport', { clear = true }),
    pattern = { '*.doc', '*.docx', '*.rtf', '*.odt', '*.pdf' },
    callback = M.read,
  })
end
return M
