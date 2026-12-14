-- Echte aw-route t/m datumoverdracht, zonder AI/CMS. Dezelfde SW-telling mag
-- niet veranderen wanneer andere kranten vol zitten of de primaire krant B is.
vim.env.TEXTTOOLS_INBOX_DIR = vim.fn.tempname() .. '-planning-inbox'
vim.fn.mkdir(vim.env.TEXTTOOLS_INBOX_DIR, 'p')
local ai = require('ai_text')
local dates = require('publication_dates')
local native_review = dates.review
local codes, current, response, transferred, menu, schedule_options
local resolves, schedules, scans = 0, 0, 0
local review_case
local slot_case, sent, confirms
local first_slot = '2026-12-14T14:15:00+01:00'
local half_hour_slots = { '2026-12-14T17:30:00+01:00', '2026-12-14T18:00:00+01:00' }
require('article_activity').setup { preferences = vim.fn.tempname() .. '/activity.json' }
require('editions')._set {
  { code = 'B', name = 'De Brug' }, { code = 'SW', name = 'De Swollenaer' },
  { code = 'ST', name = 'De Stadskoerier' }, { code = 'K', name = 'De Kop' },
  { code = 'Z', name = 'Zeewolde Actueel' }, { code = 'D', name = 'De Drontenaar' },
}

vim.system = function(command, options, done)
  local result
  if vim.tbl_contains(command, '--resolve-editions') then
    resolves = resolves + 1
    result = { code = 0, stdout = vim.json.encode {
      editions = codes, names = codes, has_photo = true, has_explicit_editions = true,
      text_date_check_required = true, source = 'expliciete e:-regel',
    }, stderr = '' }
  elseif command[1]:match('pubble%-schedule$') then
    schedules = schedules + 1
    assert(command[2] == table.concat(codes, ', '), 'verkeerde selectie naar de planning')
    schedule_options = options
    assert(options.env.TEXTTOOLS_RUN_ID == require('workflow_log').workflow_id(current),
      'planning krijgt niet het artikelbrede logspoor')
    assert(options.env.TEXTTOOLS_RUN_SOURCE:find('planning%-isolation'), 'bronpad ontbreekt')
    result = response
  elseif command[1]:match('pubble%-send$') and vim.tbl_contains(command, '--create') then
    assert(slot_case == 'half_hour' and not sent, 'onverwachte verzending')
    local function value(flag)
      local index = vim.fn.index(command, flag)
      assert(index >= 0, flag .. ' ontbreekt')
      return vim.json.decode(command[index + 2])
    end
    sent = { dates = value('--display-dates'), gaps = value('--today-gaps') }
    result = { code = 1, stderr = '', stdout = 'PUBBLE_RESULT_JSON: ' .. vim.json.encode {
      mode = 'failed', phases = { { name = 'planning', status = 'failed', detail = 'Plek bezet.' } },
    } }
  else
    error('Onverwacht extern werk: ' .. table.concat(command, ' '))
  end
  vim.schedule(function() done(result) end)
  return { kill = function() end }
end

dates.review = function(buf, _, editions, display_dates, done)
  assert(buf == current and vim.deep_equal(editions, codes))
  transferred = display_dates
  if slot_case == 'half_hour' then
    done(vim.b[buf].publication_review_state and 'ready' or 'edit')
  else
    done('cancel')
  end
end

vim.ui.select = function(items, options, done)
  if slot_case and items[1] == half_hour_slots[1] then
    assert(options.format_item(items[2]) == '18:00')
    done(items[2], 2)
    return
  elseif slot_case and items[1] == 'Tijdstippen accepteren' then
    confirms = confirms + 1
    assert(options.prompt:find('B 14:15', 1, true) and options.prompt:find('SW 18:00', 1, true))
    done(items[1], 1)
    return
  end
  menu = { items = items, options = options }
  if slot_case then
    assert(items[1]:find('Aanbevolen', 1, true) and items[1]:find('28-10', 1, true))
    local label = #codes == 1 and 'Eerstvolgende vrije plek — vandaag 14:15 uur'
      or 'Eerstvolgende vrije plekken — vandaag'
    assert(items[2] == label, vim.inspect(items))
    local decision = slot_case == 'advice' and 1 or 2
    done(items[decision], decision)
  elseif response.code == 0 then
    assert(items[1]:find('Aanbevolen', 1, true), 'adviesmenu ontbreekt')
    done(items[1], 1)
  else
    assert(not items[1]:find('Aanbevolen', 1, true), 'onvolledig antwoord kreeg automatisch advies')
    assert(items[1]:find('(?)', 1, true), 'onbekende bezetting werd als nul getoond')
    done(nil)
  end
end

ai._duplicate_stage_runner = function(_, callback, options)
  scans = scans + 1
  assert(review_case and not schedule_options, 'planning startte voor de doublurecontrole')
  if review_case == 'cancel' then callback(false); return end
  if review_case == 'different' or review_case == 'edited' then
    local report = { combined = true, checks = {
      web = { requested = true, performed = true, complete = true },
    } }
    if review_case == 'edited' then
      vim.api.nvim_buf_set_lines(current, -1, -1, false, { 'Een nieuwere gebruikersbewerking.' })
    end
    options.on_apply(report, {}, function(ok)
      assert(ok)
      report.selection_applied = true
      callback(true, report)
    end)
    return
  end
  callback(true, { combined = true, checks = {
    web = { requested = true, performed = true, complete = true },
  } })
end
require('duplicate_review').apply = function(buf, _, _, done)
  local revision = require('buffer_revision')
  local before = revision.capture(buf)
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { '---', 'duplicate_selection: {}', '---', '' })
  done(true, { before = before, after = revision.capture(buf), review_current = true })
end

local function run(selected, failure, duplicate_case, slot_selection)
  codes, transferred, menu, schedule_options = selected, nil, nil, nil
  slot_case, sent, confirms = slot_selection, nil, 0
  current = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_current_buf(current)
  vim.api.nvim_buf_set_name(current, vim.fn.tempname() .. '-planning-isolation.md')
  vim.api.nvim_buf_set_lines(current, 0, -1, false, {
    'e: ' .. table.concat(codes, ', '), 'agenda: nee', '', '=== ARTIKEL ===', '',
    'Een regionaal nieuwsbericht', '', 'REGIO - Een gewone mededeling zonder datums.',
  })
  local data = {}
  local today = os.date('%Y-%m-%d')
  for _, code in ipairs(codes) do
    data[code] = { counts = { [today] = code == 'SW' and 4 or 7, ['2099-10-28'] = 0 },
      suggested = code == 'SW' and today or '2099-10-28', latest_date = vim.NIL,
      -- Ook op een gemarkeerde krantendag moet de bezetting naar Python; de
      -- client mag die niet meer vervangen door de oude marker `:krant`.
      publication_dates = code == 'SW' and { today } or {} }
    if slot_case then
      data[code].earliest_date = '2099-10-28'
      data[code].suggested = '2099-10-28'
      data[code].today_slots = code == 'SW' and { gap_minutes = 30, times = half_hour_slots }
        or { gap_minutes = 60, times = { first_slot } }
    end
  end
  response = failure and { code = 1, stdout = '', stderr = 'Onvolledige telling.' }
    or { code = 0, stdout = vim.json.encode(data), stderr = '' }
  review_case = duplicate_case
  local before_resolves, before_schedules, before_scans = resolves, schedules, scans
  ai.pubble_send(current, true, not duplicate_case)
  if duplicate_case == 'cancel' or duplicate_case == 'edited' then
    assert(vim.wait(3000, function() return scans == before_scans + 1 end, 5))
    vim.wait(30, function() return false end)
    assert(resolves == before_resolves + 1 and schedules == before_schedules and not menu)
    return
  end
  assert(vim.wait(3000, function() return menu ~= nil end, 5), 'planningsmenu bleef uit')
  assert(schedule_options, 'planning niet gestart')
  -- De review bepaalt haar eigen scope vóór staging. De planningsresolver
  -- leest daarna het resultaat, ook wanneer de review geen treffers gaf.
  assert(resolves == before_resolves + (duplicate_case and 2 or 1))
  assert(schedules == before_schedules + 1)
  assert(scans == before_scans + (duplicate_case and 1 or 0))
  if not failure then
    assert(vim.wait(3000, function() return transferred ~= nil end, 5), 'datums niet overgedragen')
    if slot_case == 'advice' then
      assert(vim.deep_equal(transferred, { B = '2099-10-28:0' }))
      return
    elseif slot_case == 'today' then
      assert(vim.deep_equal(transferred, { B = first_slot }))
      return
    elseif slot_case == 'half_hour' then
      local state = vim.b[current].publication_review_state
      assert(confirms == 1 and vim.deep_equal(state.display_dates, { B = first_slot, SW = half_hour_slots[2] }))
      assert(vim.deep_equal(state.today_gaps, { B = 60, SW = 30 }))
      state.skip_newspaper_editions = codes
      vim.b[current].publication_review_state = state
      ai._mark_duplicate_check_done(current)
      ai.pubble_send(current)
      assert(vim.wait(3000, function() return sent and not vim.b[current].publication_in_progress end, 5))
      assert(vim.deep_equal(sent.dates, state.display_dates) and vim.deep_equal(sent.gaps, state.today_gaps))
      assert(vim.b[current].publication_review_state == nil, 'bezette plek bleef bewaard voor de volgende poging')
      return
    end
    assert(transferred.SW == today .. ':4', 'SW kreeg een andere datum/bezetting door meerdere kranten')
    for _, code in ipairs(codes) do
      if code ~= 'SW' then assert(transferred[code] == '2099-10-28:0') end
    end
  else
    assert(transferred == nil, 'mislukte telling leidde toch tot verzending')
  end
end

run { 'SW' }
run { 'B', 'SW', 'ST', 'K' }
run { 'B', 'SW', 'ST', 'Z', 'D', 'K' }
run({ 'B', 'SW' }, true)
run({ 'B', 'SW' }, false, 'clear')
run({ 'B', 'SW' }, false, 'different')
run({ 'B', 'SW' }, false, 'edited')
run({ 'B', 'SW' }, false, 'cancel')
run({ 'B' }, false, nil, 'advice')
run({ 'B' }, false, nil, 'today')
run({ 'B', 'SW' }, false, nil, 'half_hour')
dates.review = native_review
print('publication planning isolation: OK')
