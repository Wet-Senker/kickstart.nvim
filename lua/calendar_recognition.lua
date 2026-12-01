-- Transport en hergebruik voor exact dezelfde artikeltekst.
local M = {}
local notifications = require('texttools_notify')

function M.remember(buf, body, result)
  if type(result) ~= 'table' or result.version ~= 1
      or type(result.score) ~= 'number' or type(result.date_count) ~= 'number'
      or type(result.candidate) ~= 'boolean' then return end
  vim.b[buf].calendar_signals = { body = body, result = result }
  return result
end

function M.cached(buf, body)
  local cache = vim.b[buf].calendar_signals
  return cache and cache.body == body and cache.result or nil
end

function M.inspect(buf, body, done)
  local cached = M.cached(buf, body)
  if cached then done(cached); return end
  local command = { require('texttools_commands').bin('python'), '-m', 'texttools.calendar_signal' }
  local started = pcall(notifications.system, command, {
    text = true, stdin = body, timeout = 3000,
    texttools_activity = { buf = buf, action = 'Artikel · Kalenderherkenning' },
  },
    notifications.bind(buf, function(response)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        local ok, result = pcall(vim.json.decode, response.stdout or '')
        done(response.code == 0 and ok and M.remember(buf, body, result) or nil)
      end)
    end))
  if not started then done(nil) end
end

return M
