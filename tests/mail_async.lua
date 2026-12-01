local notify = require('texttools_notify')
local original_system, original_schedule = notify.system, notify.schedule
local pending, calls = nil, 0
notify.system = function(command, options, callback)
  calls = calls + 1
  assert(command[1] == 'osascript')
  assert(options.timeout == 30000)
  pending = callback
  return {}
end
notify.schedule = function(callback) callback() end
local reminders = dofile(vim.fn.getcwd() .. '/plugin/column_reminders.lua')
local original_select = vim.ui.select
vim.ui.select = function(items, opts, callback) callback(items[1]) end
reminders.reminders('raadspraat', {
  { series = 'raadspraat', label = 'Test', email = 'test@example.org', subject = 'Testconcept', body = 'Bericht', reminder_week = 1, deadline_week = 2, publication_week = 3 },
})
local mapping = vim.fn.maparg('<leader>aw', 'n', false, true)
assert(type(mapping.callback) == 'function')
mapping.callback()
assert(calls == 1 and reminders._mail_pending)
mapping.callback()
assert(calls == 1, 'dubbel klikken opent twee concepten')
pending({ code = 1 })
assert(not reminders._mail_pending, 'fout laat de actie hangen')
mapping.callback()
assert(calls == 2)
pending({ code = 0 })
assert(not reminders._mail_pending)
vim.ui.select = original_select
notify.system, notify.schedule = original_system, original_schedule
print('mail async: OK')
