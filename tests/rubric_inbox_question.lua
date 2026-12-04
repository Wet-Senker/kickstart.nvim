local dialog = require('user_dialog')
local krant = require('krant')
local layout = require('layout_export')
local tmp = vim.fn.tempname()
local inbox, photos = tmp .. '/inbox', tmp .. '/photos'
local publication_photos = inbox .. '/Pubble-foto'
vim.fn.mkdir(publication_photos, 'p')
vim.fn.mkdir(photos .. '/raadspraat/CDA', 'p')
vim.fn.mkdir(tmp .. '/Desktop', 'p')
vim.fn.writefile({ 'vaste foto' }, photos .. '/raadspraat/CDA/Ada Raadslid.jpg')
vim.fn.writefile({ 'verkeerde foto' }, publication_photos .. '/image1.png')
vim.env.TEXTTOOLS_INBOX_DIR = inbox
krant.config.photo_root, krant.config.desktop = photos, tmp .. '/Desktop'
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'e: B', '', '=== ARTIKEL ===', '', 'Eigen kop', '', 'Eigen bijdrage.' })
local original_uis = vim.api.nvim_list_uis
vim.api.nvim_list_uis = function() return { {} } end
local function shown()
  assert(vim.wait(1000, function()
    return vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative == 'editor'
  end, 5), 'herstelvraag ontbreekt')
end
local function key(value)
  local mapping = vim.fn.maparg(value, 'n', false, true)
  assert(type(mapping.callback) == 'function', 'toets ontbreekt: ' .. value)
  mapping.callback()
end
local started, finished
require('texttools_notify').bind(buf, function()
  started = krant.raadspraat_menu(buf, { photo = photos .. '/raadspraat/CDA/Ada Raadslid.jpg' },
    function(ok) finished = ok end)
end)()
shown()
assert(started == nil and finished == nil and not layout.pending(buf), 'import ging door vóór beantwoording')
key('<Esc>')
assert(dialog.has_question(buf), 'uitstellen verloor de gekozen Raadspraat')
vim.fn.delete(publication_photos .. '/image1.png')
local published = false
dialog.action(function() published = true end)()
shown()
assert(not published, 'nieuwe artikelactie negeerde de uitgestelde rubriekvraag')
key('<CR>')
assert(vim.wait(2000, function() return finished ~= nil end, 5))
assert(started and finished and layout.pending(buf), 'uitgestelde rubriek hervatte niet')
local plan = assert(layout.pending(buf))
assert(vim.fn.filereadable(require('layout_export').preview_path(plan)) == 1, 'vaste foto ontbreekt')
assert(not dialog.has_question(buf), 'afgeronde herstelvraag bleef hangen')
local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(text:find('Raadspraat CDA:', 1, true) and text:find('Eigen bijdrage.', 1, true))
vim.api.nvim_list_uis = original_uis
vim.fn.delete(tmp, 'rf')
print('rubric inbox question: OK')
