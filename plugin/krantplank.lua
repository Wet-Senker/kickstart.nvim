local workflow = require 'workflow_log'
local job, url

local function warn(message)
  require('texttools_notify').notify(message, vim.log.levels.ERROR)
end

local function show()
  vim.system({ 'open', '-a', 'Google Chrome', url }, { stdout = false, stderr = false }, function(result)
    if result.code ~= 0 then
      vim.schedule(function() warn('Krantplank kon niet in Google Chrome worden geopend.') end)
    end
  end)
end

local function open()
  if url then return show() end
  if job then return end
  local executable = require('texttools_commands').bin 'krantplank'
  if vim.fn.executable(executable) ~= 1 then
    return warn('Krantplank ontbreekt. Draai uv sync --locked in de Texttools-map.')
  end
  local pending = ''
  job = vim.fn.jobstart({ executable, '--no-browser' }, {
    on_stdout = function(id, data)
      if job ~= id or url then return end
      data[1] = pending .. data[1]
      pending = table.remove(data)
      for _, line in ipairs(data) do
        if line:match '^http://127%.0%.0%.1:%d+/[%w_-]+/$' then
          url = line
          show()
          return
        end
      end
    end,
    on_exit = function(id, code)
      if job ~= id then return end
      job, url = nil, nil
      if code ~= 0 and vim.v.exiting == vim.NIL then warn('Krantplank is gestopt. Open opnieuw met <leader>kb.') end
    end,
  })
  if job <= 0 then
    job = nil
    warn('Krantplank kon niet starten.')
  end
end

local options = { desc = 'Krantplank in de browser openen' }
workflow.keymap('n', '<leader>kb', open, options)
workflow.command('Krantplank', open, { desc = options.desc })
