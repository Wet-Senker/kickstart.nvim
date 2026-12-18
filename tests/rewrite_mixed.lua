package.preload['fidget.progress'] = function()
  return { handle = { create = function() return { finish = function() end } end } }
end

local ai = require 'ai_text'
local review = ai._edition_review
local dialog = require 'user_dialog'
local original_system, original_select = vim.system, dialog.select
local source = 'Bronkop\n\nIn IJsselmuiden en Dronten zijn energieprojecten.'
local requested = {}
local streamer_calls = 0
local function wait(predicate) assert(vim.wait(5000, predicate, 10), 'gemengde flow bleef hangen') end
local function text(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') end
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split('e: all\n\n=== ARTIKEL ===\n\n' .. source, '\n'))
ai._mark_duplicate_check_done(buf)
vim.b[buf].calendar_autodetect_suppressed = true
ai._capture_import_baseline(buf)
local menu_count = 0
dialog.select = function(items, opts, done)
  menu_count = menu_count + 1
  assert(items[1].index == 2, 'gerichte adviesoptie staat niet bovenaan')
  assert(opts.prompt:find('IJsselmuiden → De Brug', 1, true), 'motivatie uit de echte kern ontbreekt')
  assert(next(requested) == nil, 'AI startte voor de moduskeuze')
  done(items[1])
end
vim.system = function(command, opts, callback)
  if command[1] == 'bash' then error('overbodige tussenherschrijving') end
  if command[2] == 'krantversie' or command[2] == 'krantversie_algemeen' then
    assert(vim.tbl_contains(command, '--edit-mode') and vim.tbl_contains(command, 'auto'),
      'een unieke kranttaak verloor het interne artikelplan')
    assert(opts.stdin == source, 'definitieve tekst kreeg niet het origineel')
    local code = command[4]:match('^([^,]+)')
    requested[code] = command
    local body = { code .. ' kop', '', '**Een definitieve intro.**', '' }
    for i = 1, 7 do
      table.insert(body, string.rep('Deze definitieve alinea bevat concrete informatie over de projecten. ', 12))
      table.insert(body, '')
      if i == 3 then table.insert(body, '**Projecten**'); table.insert(body, '') end
    end
    callback { code = 0, stdout = table.concat(body, '\n'), stderr = vim.json.encode({ editorial_notice = 'Advies ' .. code }) }
    return { kill = function() end }
  end
  if command[2] == 'tussenkopjes' then error('losse tussenkopjesaanvraag') end
  if command[2] == 'streamer' then
    streamer_calls = streamer_calls + 1
    callback { code = 0, stdout = 'Een detail uit deze krantversie', stderr = '' }
    return { kill = function() end }
  end
  -- De echte lokale Python-resolver en het echte workspacecontract, geen HTTP.
  if not callback or command[2] == 'inspect' or vim.tbl_contains(command, '--resolve-editions')
      or command[2] == '-m' then return original_system(command, opts, callback) end
  callback { code = 0, stdout = '', stderr = '' }
  return { kill = function() end }
end
ai.rewrite_article_buffer()
wait(function() return review._review_buffers[buf] ~= nil end)
assert(menu_count == 1, 'modusmenu werd niet precies eenmaal gevraagd')
assert(vim.tbl_count(requested) == 3, 'niet precies drie unieke teksten aangevraagd')
assert(requested.SW[2] == 'krantversie_algemeen' and requested.SW[4] == 'SW,ST,Z,K')
-- Eén buffer per unieke tekst: De Brug, De Drontenaar en één gedeelde voor de
-- vier kranten die dezelfde algemene tekst krijgen. Een eigen buffer per krant
-- zou alleen zin hebben voor een afwijkende social- of kalendertekst, en die
-- wijkt binnen zo'n groep niet af.
local entries = review._review_buffers[buf]
assert(vim.tbl_count(entries) == 3 and entries.B and entries.D and entries.SW,
  'niet één reviewbuffer per unieke tekst')
assert(entries.ST == nil and entries.Z == nil and entries.K == nil,
  'kranten met dezelfde tekst kregen toch een eigen buffer')
assert(#vim.api.nvim_tabpage_list_wins(0) == 1, 'reviewtab opent niet als één volle-breedte-venster')
local general = vim.b[entries.SW].edition_variant
assert(table.concat(general.editions, ',') == 'SW,ST,Z,K')
assert(general.name:find('De Swollenaer', 1, true))
assert(streamer_calls == 3, 'streamer draaide niet één keer per unieke kranttekst')
assert(text(entries.SW):find('> Een detail uit deze krantversie', 1, true), 'gedeelde streamer ontbreekt')
for _, code in ipairs { 'B', 'D', 'SW' } do
  local marks = vim.api.nvim_buf_get_extmarks(entries[code], require('editorial_notice').ns, 0, -1, { details = true })
  assert(#marks == 1 and marks[1][4].virt_lines[2][1][1] == 'Advies ' .. code)
  assert(not text(entries[code]):find('Advies', 1, true))
  local done = false
  review.sync(entries[code], true, function(ok) assert(ok); done = true end)
  wait(function() return done end)
end
assert(vim.b[buf].edition_workspace_ready, 'drie goedkeuringen maakten niet alle zes kranten klaar')
assert(ai._send_safeguard_reason(buf, vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == nil,
  'gereviewde varianten vroegen onterecht goedkeuring voor de ongewijzigde gedeelde bron')
local done = false
vim.api.nvim_buf_set_lines(entries.SW, -1, -1, false, { 'Redactionele wijziging.' })
review.sync(entries.SW, false, function(ok) assert(ok); done = true end)
wait(function() return done end)
assert(vim.b[buf].edition_workspace_ready, 'handmatige edit trok het groepsakkoord in')
review.mark_rewritten(entries.SW)
vim.api.nvim_buf_set_lines(entries.SW, -1, -1, false, { 'Nieuwe AI-herschrijving.' })
done = false
review.sync(entries.SW, false, function(ok) assert(ok); done = true end)
wait(function() return done end)
assert(not vim.b[buf].edition_workspace_ready, 'AI-rewrite behield het groepsakkoord')
assert(vim.b[entries.B].edition_variant.status == 'approved'
  and vim.b[entries.D].edition_variant.status == 'approved', 'groepsrewrite trok andere kranten in')
assert(text(buf):find('shared-editions: SW,ST,Z,K', 1, true),
  'de gedeelde groep is niet in de werkruimte vastgelegd')
review.close(buf, true)
vim.system, dialog.select = original_system, original_select
print 'rewrite mixed: OK'
