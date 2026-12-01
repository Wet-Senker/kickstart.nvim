local ai_text = require('ai_text')

local allowed, message = ai_text._active_publication_photo_guard({ has_photo = false })
assert(not allowed, 'actief publiceren zonder foto werd niet geblokkeerd')
assert(
  message and message:find('geen foto gekoppeld', 1, true),
  'fotobeveiliging gaf geen begrijpelijke reden'
)

assert(
  ai_text._active_publication_photo_guard({ has_photo = true }),
  'actief publiceren met foto werd geblokkeerd'
)
assert(
  ai_text._active_publication_photo_guard({}),
  'een oudere resolver zonder fotoveld werd lokaal onterecht geblokkeerd'
)

local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/werk', 'p')
vim.env.TEXTTOOLS_INBOX_DIR = root
local activity = require('article_activity')
activity.setup { preferences = root .. '/activity.json' }
local article = { 'e: B', 'agenda: nee', '', '=== ARTIKEL ===', '', 'Kop', '', 'KAMPEN - Nieuws.' }
local buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_name(buf, root .. '/werk/go-ahead.md')
vim.api.nvim_buf_set_lines(buf, 0, -1, false, article)
vim.fn.writefile(article, vim.api.nvim_buf_get_name(buf))
ai_text._mark_duplicate_check_done(buf)

local original_system, original_echo = vim.system, vim.api.nvim_echo
local echoed, staged, attempts
attempts = 0
vim.api.nvim_echo = function(chunks) echoed = chunks[1][1] end
vim.system = function(command, _, done)
  attempts = attempts + 1
  assert(vim.tbl_contains(command, '--resolve-editions'), 'verzending gestart vóór correctie')
  staged = command[2]
  local result = { code = 1, stderr = 'Meerdere bestanden hebben fotonummer 1: image1.jpeg, Unknown-1.jpeg. '
    .. 'Geef de foto’s unieke eindnummers.' }
  if attempts == 2 then
    result = { code = 0, stdout = vim.json.encode({ editions = { 'B' }, has_photo = false }) }
  end
  vim.schedule(function() done(result) end)
  return {}
end
require('krant').ensure_category_export = function() return true end
ai_text._missing_photo_choice = function() return 2 end

ai_text.pubble_send(buf)
assert(vim.wait(1000, function() return echoed ~= nil end), 'geen directe melding bij de verzendcontrole')
assert(echoed:find('image1.jpeg, Unknown-1.jpeg', 1, true))
assert(echoed:find('unieke eindnummers', 1, true) and echoed:find('<leader>aw', 1, true))
assert(activity.snapshot(buf).issues['publication-preflight'].message == echoed)
assert(vim.fn.filereadable(staged) == 0, 'tijdelijk verzendbestand achtergebleven na invoerfout')
assert(not vim.b[buf].publication_in_progress)

ai_text.pubble_send(buf)
assert(vim.wait(1000, function()
  return attempts == 2 and not activity.snapshot(buf).issues['publication-preflight']
end), 'geslaagde verzendcontrole ruimde de oude waarschuwing niet op')
assert(vim.fn.filereadable(staged) == 0)
assert(vim.deep_equal(require('buffer_revision').capture(buf).lines,
  require('article_notices').content_lines(article)), 'artikel gewijzigd door foutmelding')

vim.system, vim.api.nvim_echo = original_system, original_echo
vim.fn.delete(root, 'rf')
print('publication photo guard: OK')
