local folds = require('article_metadata_fold')
local notices = require('article_notices')
vim.system = function() error('metadataweergave mag geen subprocess starten') end
folds.setup()
local function drain()
  local done = false
  vim.schedule(function() vim.schedule(function() done = true end) end)
  assert(vim.wait(1000, function() return done end, 5))
end
local article = { 'e: ST, B, SW', 'rubriek: sport', 'c: Landstede MBO.', '', '=== LOG ===',
  '[21:40] Import opgeschoond (zonder AI).', '', '=== ARTIKEL ===', '',
  'Judoles', '', 'GENEMUIDEN - Syon studeert in Zwolle.' }
local metadata = { '---', 'calendar:', '  event_candidate: true', "  event_date: '2027-01-15'",
  'calendar_preparation:', '  version: 1', '  state: prepared', '---', '' }
local tail = { '', '## Kalender', '', 'Titel: Open Dag Landstede MBO', 'Datum: 2027-01-15' }
local function document(meta, body, ending)
  return vim.list_extend(vim.list_extend(vim.deepcopy(meta), body), ending)
end
local buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_set_current_buf(buf)
vim.bo[buf].filetype = 'markdown'
vim.api.nvim_buf_set_lines(buf, 0, -1, false, article)
drain()
local win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(win, { 3, 4 })
vim.cmd('vsplit')
local other = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(other, { 12, 8 })
vim.api.nvim_set_current_win(win)
drain()
local expected = document(metadata, article, tail)
notices.replace_content(buf, expected)
drain()
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { #metadata + 3, 4 }),
  'metadata + kalender toevoegen verplaatste de cursor naar technische gegevens')
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(other), { #metadata + 12, 8 }),
  'de cursor in het andere artikelvenster verschoof')
assert(vim.fn.foldclosed(1) == 1 and vim.fn.foldclosedend(1) == #metadata - 1)
vim.cmd('normal! aX')
assert(vim.api.nvim_buf_get_lines(buf, #metadata + 2, #metadata + 3, false)[1] == 'c: LaXndstede MBO.',
  'doortypen wijzigde niet de fotocredit')
assert(vim.fn.foldclosed(1) == 1, 'doortypen opende de technische gegevens')
article[3] = 'c: LaXndstede MBO.'
-- Een volgende systeemupdate wijzigt bestaande metadata en de kalenderstaart.
-- De gesloten vouw en ongewijzigde tekst behouden hun positie en toestand.
local expanded = vim.deepcopy(metadata)
table.insert(expanded, 5, '  city: Zwolle')
local updated_tail = vim.deepcopy(tail)
updated_tail[#updated_tail + 1] = 'Stad: Zwolle'
notices.replace_content(buf, document(expanded, article, updated_tail))
drain()
assert(vim.fn.foldclosedend(1) == #expanded - 1, 'metadata bijwerken opende de vouw')
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { #expanded + 3, 5 }))
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(other), { #expanded + 12, 8 }))
-- Vrije invoer boven het artikel verandert niets aan de technische begrenzing.
local with_note = vim.deepcopy(article)
table.insert(with_note, 4, 'Een eigen notitie boven het artikel')
notices.replace_content(buf, document(expanded, with_note, updated_tail))
drain()
assert(vim.fn.foldclosedend(1) == #expanded - 1, 'vrije kopnotitie maakte metadata zichtbaar')
-- Bewust geopende metadata blijft open na een update, zonder gewijzigde tekst.
vim.cmd('1foldopen')
expanded[4] = "  event_date: '2027-01-16'"
notices.replace_content(buf, document(expanded, with_note, updated_tail))
drain()
assert(vim.fn.foldclosed(1) == -1, 'bewust geopende metadata werd gesloten')
assert(vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), document(expanded, with_note, updated_tail)))
-- Meer dan één wijzigingsbereik hoort bij één ongedaan te maken systeemactie.
-- Een nieuwe inputronde sluit de voorgaande undoactie expliciet af.
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('i<C-G>u<Esc>', true, false, true), 'xt', false)
local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local changed = vim.deepcopy(before)
changed[3] = '  event_candidate: false'
changed[#changed] = 'Stad: Kampen'
notices.replace_content(buf, changed)
vim.cmd('silent undo')
drain()
assert(vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), before), 'undo maakte slechts een deel van de update ongedaan')
vim.cmd('silent redo')
drain()
assert(vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), changed))
vim.api.nvim_win_close(other, true)
print('article metadata update: OK')
