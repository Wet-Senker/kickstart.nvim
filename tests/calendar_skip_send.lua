local ai = require('ai_text')
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/werk', 'p')
vim.env.TEXTTOOLS_INBOX_DIR = root
local path = root .. '/werk/artikel.md'
local lines = {
  'e: B', 'agenda: ja', '', '=== ARTIKEL ===', '', 'Open dag', '',
  'KAMPEN - De zaal is drie dagen geopend.',
  '', '## Kalender', '', 'Titel: Open dag', 'Datum: 2099-12-28',
  'Einddatum: 2099-12-30', 'Agendavorm: kiezen', '',
  '## Dagreminder', '', 'Voorbereide vervolgtekst.',
}
local function open_source()
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.b[buf].weekend_display_date = 'direct'
  ai._mark_duplicate_check_done(buf)
  return buf
end
vim.fn.writefile(lines, path)
local buf = open_source()
local question, sends, timing, resolve, resume_file = nil, 0, 0, 0, nil
local archive = root .. '/archief.md'
local completion_hint = 'Vul Herhaling, Dagen, Herhaal tot, Tijd en Eindtijd in. Open in de browser het tabblad Herhaling.'
local function wait(predicate) assert(vim.wait(4000, predicate, 5), 'agenda overslaan bleef hangen') end
require('publication_dates').review = function(_, _, _, _, done) done('ready') end
vim.ui.select = function(items, opts, done)
  assert(opts.prompt:find('Openingsschema', 1, true) and items[1] == 'Web en print toch plaatsen')
  assert(opts.prompt:find('in de browser', 1, true) and items[3] == 'Agenda uitzetten (agenda: nee)')
  assert(not question, 'dubbele agendavraag')
  question = function(index)
    question = nil
    done(items[index or 1])
  end
end
vim.system = dofile('tests/helpers/calendar_core.lua')(function(cmd, _, done)
  local response, code
  if cmd[1]:match('pubble%-send$') and vim.tbl_contains(cmd, '--resolve-editions') then
    resolve = resolve + 1
    local missing = not vim.tbl_contains(cmd, '--without-calendar')
    response = vim.json.encode({
      editions = { 'B' }, names = { 'De Brug' }, has_photo = true, has_explicit_editions = true,
      calendar_missing = missing and { 'Openingsschema' } or {},
      calendar_completion_hint = missing and completion_hint or nil,
    })
  elseif cmd[1]:match('pubble%-print%-timing$') then
    timing = timing + 1
    assert(vim.tbl_contains(cmd, '--dry-run'))
    response = vim.json.encode({ markdown = table.concat(lines, '\n'), changed = false, requires_review = false })
  elseif cmd[1]:match('pubble%-send$') and vim.tbl_contains(cmd, '--create') then
    sends = sends + 1
    assert(vim.tbl_contains(cmd, '--without-calendar'))
    local current = vim.fn.readfile(cmd[2])
    assert(vim.tbl_contains(current, 'agenda: ja') and vim.tbl_contains(current, '## Kalender'))
    if sends == 1 then
      resume_file = cmd[2]
      assert(not vim.tbl_contains(current, '  article_join_id: 123'))
      vim.fn.writefile(vim.list_extend({ '---', 'newspaper:', '  article_join_id: 123', '---', '' }, current), cmd[2])
      response, code = '', 1
    else
      assert(cmd[2] == resume_file and vim.tbl_contains(current, '  article_join_id: 123'),
        'retry verloor het statusbestand of het reeds opgeslagen ID')
      response = 'PUBBLE_RESULT_JSON: ' .. vim.json.encode({
        mode = 'published', outcome = 'success', phases = { { name = 'calendar', status = 'skipped' } },
      })
    end
  elseif cmd[3] == 'texttools.pubble_archive' then
    vim.fn.writefile(vim.fn.readfile(cmd[4]), archive)
    response = vim.json.encode({ path = archive })
  else
    error('onverwacht subprocess: ' .. table.concat(cmd, ' '))
  end
  vim.schedule(function() done { code = code or 0, stdout = response, stderr = code and 'Offline deelfout' or '' } end)
  return {}
end)

ai.pubble_send(buf, true, true)
wait(function() return question ~= nil end)
ai.pubble_send(buf, true, true)
question()
wait(function() return sends == 1 and vim.b[buf].publication_in_progress == false end)
assert(resolve == 2 and timing == 1, 'keuze omzeilde de kranttijdcontrole of deed dubbel werk')
local marker = path .. '.pubble-recovery.json'
assert(vim.json.decode(table.concat(vim.fn.readfile(marker), '\n')).without_calendar == true)

-- Nieuwe buffersessie zonder tijdelijke keuze. Alleen het herstelbestand
-- en de bestaande zijcar mogen de eerdere verzendkeuze overdragen.
vim.api.nvim_buf_delete(buf, { force = true })
buf = open_source()
require('user_dialog').confirm = function() return 1 end
ai.pubble_send(buf)
wait(function() return vim.api.nvim_get_current_buf() ~= buf end)
local target = vim.api.nvim_get_current_buf()
assert(vim.b[target].publication_calendar_skip == nil and vim.b[target].recovery_without_calendar == true)
vim.b[target].weekend_display_date = 'direct'
ai._mark_duplicate_check_done(target)
ai.pubble_send(target, true, true)
wait(function() return sends == 2 and vim.b[target].publication_in_progress == false end)
assert(resolve == 3 and timing == 2)
assert(vim.tbl_contains(vim.fn.readfile(archive), '## Dagreminder'),
  'de ongeplaatste vervolgtekst is niet behouden')
assert(vim.json.decode(table.concat(vim.fn.readfile(marker), '\n')).completed == true)

vim.fn.writefile(lines, root .. '/werk/gewijzigd.md')
local changed = vim.fn.bufadd(root .. '/werk/gewijzigd.md')
vim.fn.bufload(changed)
ai.pubble_send(changed, true, true)
wait(function() return question ~= nil end)
vim.api.nvim_buf_set_lines(changed, 7, 8, false, { 'KAMPEN - Nieuwe artikelversie.' })
question()
assert(sends == 2 and resolve == 4 and vim.b[changed].publication_calendar_skip == nil)

local message
require('texttools_notify').notify = function(text) message = text end
ai.pubble_send(changed, true, true)
wait(function() return question ~= nil end)
question(2)
assert(message == completion_hint .. ' Druk daarna opnieuw <leader>aw.')
assert(sends == 2)

ai.pubble_send(changed, true, true)
wait(function() return question ~= nil end)
question(3)
wait(function()
  return not vim.b[changed].calendar_send_review_pending
    and vim.tbl_contains(vim.api.nvim_buf_get_lines(changed, 0, -1, false), 'agenda: nee')
end)
local disabled = vim.api.nvim_buf_get_lines(changed, 0, -1, false)
assert(vim.tbl_contains(disabled, 'calendar_disabled: true') and vim.tbl_contains(disabled, '## Kalender'))
assert(sends == 2, 'agenda uitzetten startte ten onrechte een verzending')
print('calendar skip send: OK')
