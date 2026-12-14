-- Echte aw-route tot de CLI-grens. Geen externe processen of CMS-writes.
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/werk', 'p')
vim.env.TEXTTOOLS_INBOX_DIR = root
local ai = require('ai_text')
require('article_activity').setup { preferences = root .. '/activity.json' }
local names = { B = 'De Brug', SW = 'De Swollenaer' }
require('editions')._set { { code = 'B', name = names.B }, { code = 'SW', name = names.SW } }
local codes, data, buf, menu, sends, schedule_reads
local function moment(time) return '2026-12-14T' .. time .. ':00+01:00' end
local function info(minutes, ...)
  local times = {}
  for _, time in ipairs({...}) do times[#times+1] = moment(time) end
  return { counts = {}, suggested = '2026-12-15', today_slots = {
    gap_minutes = minutes, times = times, reason = #times == 0 and 'Vandaag geen plek meer.' or nil,
  } }
end
vim.ui.select = function(items, opts, done)
  assert(not menu)
  menu = { items = items, prompt = opts.prompt, done = done }
end
local function wait(predicate)
  assert(vim.wait(3000, predicate, 5), 'planningsmenu of verzendopdracht ontbreekt')
end
local function select_item(label)
  wait(function() return menu ~= nil end)
  local current = menu
  menu = nil
  for i, item in ipairs(current.items) do
    if item:find(label, 1, true) then current.done(item, i); return end
  end
  error('ontbreekt: ' .. label .. ' in ' .. vim.inspect(current.items))
end
vim.system = function(cmd, _, done)
  local response
  if vim.tbl_contains(cmd, '--resolve-editions') then
    response = { editions = codes, names = vim.tbl_map(function(code) return names[code] end, codes),
      has_photo = true, has_explicit_editions = true, text_date_check_required = false,
      skip_newspaper_editions = codes }
  elseif cmd[1]:match('pubble%-schedule$') then
    schedule_reads = schedule_reads + 1
    response = data
  elseif vim.tbl_contains(cmd, '--create') then
    local function arg(name)
      local index = vim.fn.index(cmd, name)
      if index >= 0 then return vim.json.decode(cmd[index + 2]) end
    end
    sends[#sends + 1] = { dates = arg('--display-dates'), gaps = arg('--today-gaps') }
    vim.schedule(function()
      done { code = 1, stdout = '', stderr = 'PUBBLE_RESULT_JSON: ' .. vim.json.encode {
        mode = 'failed', phases = { { name = 'planning', status = 'failed', detail = 'Plek vervallen.' } }
      } }
    end)
    return {}
  else
    error('Onverwacht extern werk: ' .. table.concat(cmd, ' '))
  end
  vim.schedule(function() done { code = 0, stdout = vim.json.encode(response), stderr = '' } end)
  return {}
end
local function start(editions, schedule, rubric)
  codes, data, sends, menu, schedule_reads = editions, schedule, {}, nil, 0
  buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_name(buf, root .. '/werk/artikel-' .. buf .. '.md')
  local lines = {
    'e: ' .. table.concat(codes, ', '), 'krant: nee', 'agenda: nee', '', '=== ARTIKEL ===', '',
    'Binnenstad', '', 'REGIO - Een regionaal nieuwsbericht.',
  }
  if rubric then table.insert(lines, 2, 'r: ' .. rubric) end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  ai._mark_duplicate_check_done(buf)
  ai.pubble_send(buf, true, true)
  wait(function() return menu ~= nil end)
end
local function check(dates, gaps)
  wait(function() return #sends == 1 and not vim.b[buf].publication_in_progress end)
  assert(schedule_reads == 1 and not vim.b[buf].publication_planning_pending)
  assert(vim.deep_equal(sends[1].dates, dates), vim.inspect(sends))
  assert(vim.deep_equal(sends[1].gaps, gaps))
  assert(not vim.b[buf].publication_review_state and not vim.b[buf].failed_send_file)
end
local hour = info(60, '14:15', '16:30')
local half = info(30, '19:30', '20:30')
local rubric_advice = vim.tbl_extend('force', hour, { earliest_date = hour.suggested })
for _, rubric in ipairs({ 'Ondernemen', 'Gemeentenieuws', 'Lezersnieuws' }) do
  start({ 'B' }, { B = rubric_advice }, rubric)
  assert(menu.items[1]:find('Aanbevolen'))
  select_item('vandaag 14:15')
  check({ B = moment('14:15') }, { B = 60 })
end
start({ 'B' }, { B = rubric_advice }, 'Ondernemen')
select_item('Aanbevolen')
check({ B = rubric_advice.suggested .. ':0' })

start({ 'B' }, { B = half })
select_item('halfuurplekken')
assert(#sends == 0 and menu.items[1]:find('19:30') and menu.items[2]:find('20:30'))
select_item('Terug')
select_item('halfuurplekken')
select_item('20:30')
check({ B = moment('20:30') }, { B = 30 })

start({ 'B', 'SW' }, { B = hour, SW = half })
select_item('Eerstvolgende vrije plek')
assert(#sends == 0 and menu.items[1]:find('14:15') and menu.items[2]:find('halfuurplekken'))
select_item('De Swollenaer')
select_item('19:30')
select_item('De Brug')
select_item('16:30')
select_item('Tijdstippen accepteren')
check({ B = moment('16:30'), SW = moment('19:30') }, { B = 60, SW = 30 })

local full = info(nil)
start({ 'B' }, { B = full })
select_item('geen plek')
assert(#sends == 0)
menu.done(nil)
assert(not vim.b[buf].publication_planning_pending)

local no_advice = vim.deepcopy(half)
no_advice.suggested = nil
start({ 'B' }, { B = no_advice })
select_item('halfuurplekken')
select_item('19:30')
check({ B = moment('19:30') }, { B = 30 })

start({ 'B' }, { B = half })
select_item('halfuurplekken')
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'Nieuwere tekst' })
select_item('19:30')
assert(#sends == 0 and not vim.b[buf].publication_planning_pending)
assert(vim.api.nvim_buf_get_lines(buf, -2, -1, false)[1] == 'Nieuwere tekst')
print('publication slots: OK')

-- Tekstcorrectie bewaart de planning. Een handmatig gewijzigde webdatum
-- verwijdert alleen de afstandscontrole van de betreffende editie.
local review_count = 0
require('publication_dates').review = function(_, _, _, dates, done)
  review_count = review_count + 1
  if review_count == 1 then
    done('edit', nil, dates)
  else
    local changed = vim.deepcopy(dates)
    changed.SW = '2026-12-16:2'
    done('ready', nil, changed)
  end
end
local previous_system = vim.system
vim.system = function(cmd, opts, done)
  if vim.tbl_contains(cmd, '--resolve-editions') then
    return previous_system(cmd, opts, function(result)
      local resolved = vim.json.decode(result.stdout)
      resolved.text_date_check_required = true
      result.stdout = vim.json.encode(resolved)
      done(result)
    end)
  end
  return previous_system(cmd, opts, done)
end
start({ 'B', 'SW' }, { B = half, SW = hour })
select_item('Eerstvolgende vrije plek')
select_item('De Brug')
select_item('19:30')
select_item('Tijdstippen accepteren')
assert(#sends == 0 and vim.b[buf].publication_review_state.today_gaps.B == 30)
ai.pubble_send(buf, true, true)
check({ B = moment('19:30'), SW = '2026-12-16:2' }, { B = 30 })
assert(review_count == 2)
print('publication slots review: OK')
