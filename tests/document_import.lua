local original = package.loaded.texttools_notify
local pending, calls, notices = nil, 0, {}
package.loaded.texttools_notify = {
  system = function(cmd, opts, callback)
    calls = calls + 1
    assert(cmd[2] == '-m' and cmd[3] == 'texttools.inbox_cli' and cmd[4] == 'convert')
    assert(opts.timeout == 65000)
    pending = callback
    return {}
  end,
  schedule = function(callback) callback() end,
  notify = function(message) notices[#notices + 1] = message end,
}
local importer = require('document_import')
local directory = vim.fn.tempname()
vim.fn.mkdir(directory, 'p')
local path = directory .. '/bron.docx'
vim.fn.writefile({ 'binaire bron' }, path)
vim.fn.writefile({ 'eigen bestaande tekst' }, directory .. '/bron.md')
local function start()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_name(buf, path)
  importer.read({ buf = buf })
  assert(vim.api.nvim_buf_get_name(buf) ~= path, 'bron blijft overschrijfbaar tijdens conversie')
  assert(vim.api.nvim_buf_get_name(buf) ~= directory .. '/bron.md', 'bestaand werk wordt overschreven')
  return buf
end
local buf = start()
assert(calls == 1 and pending, 'conversie moet exact één async-opdracht gebruiken')
pending({ code = 0, stdout = 'Geconverteerde tekst' })
assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == 'Geconverteerde tekst')
assert(vim.fn.readfile(path)[1] == 'binaire bron')
assert(vim.fn.readfile(directory .. '/bron.md')[1] == 'eigen bestaande tekst')
vim.api.nvim_buf_delete(buf, { force = true })
buf = start()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Eigen wijziging' })
pending({ code = 0, stdout = 'Late tekst' })
assert(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == 'Eigen wijziging')
assert(notices[#notices]:find('intussen gewijzigd', 1, true))
vim.api.nvim_buf_delete(buf, { force = true })
buf = start()
pending({ code = 1, stdout = '' })
assert(vim.bo[buf].buftype == 'nofile')
vim.api.nvim_buf_delete(buf, { force = true })
buf = start()
vim.api.nvim_buf_delete(buf, { force = true })
pending({ code = 0, stdout = 'Late tekst' })
vim.fn.delete(directory, 'rf')
package.loaded.texttools_notify = original
print('document import: OK')
