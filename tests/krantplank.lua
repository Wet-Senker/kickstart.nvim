local started, opened, callbacks = 0, 0, nil
local bin = require('texttools_commands').bin 'krantplank'
local start, system = vim.fn.jobstart, vim.system
vim.fn.jobstart = function(cmd, opts)
  assert(vim.deep_equal(cmd, { bin, '--no-browser' }))
  started = started + 1
  callbacks = opts
  return started
end
vim.system = function(cmd)
  assert(vim.deep_equal(cmd, { 'open', '-a', 'Google Chrome', 'http://127.0.0.1:1234/test-url_1/' }))
  opened = opened + 1
end
dofile 'plugin/krantplank.lua'
local mapping = vim.fn.maparg('<leader>kb', 'n', false, true)
mapping.callback()
vim.cmd 'Krantplank'
assert(started == 1 and opened == 0)
callbacks.on_stdout(1, { 'http://example.org/', 'http://127.0.0.1:1234/test-' })
callbacks.on_stdout(1, { 'url_1/', '' })
assert(opened == 1)
mapping.callback()
assert(opened == 2 and started == 1)
callbacks.on_exit(1, 0)
mapping.callback()
assert(started == 2)
vim.fn.jobstart, vim.system = start, system
