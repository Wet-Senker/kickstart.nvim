-- Reminders voor de vaste rubrieken met een beurtrotatie.
--
--   <leader>kp  planning voor Raadspraat en Ondernemen in Kampen
--
-- Beide rubrieken gebruiken dezelfde reminder- en overzichtslogica. Artikel
-- maken hoort bij de templates en loopt daarom via <leader>kt.

local M = {}

local texttools_commands = require('texttools_commands')
local notifications = require('texttools_notify')
local context_help = require('context_help')
local mail_script = texttools_commands.path('nvim', 'raadspraat_mail.applescript')

local RUBRIEKEN = {
  raadspraat = {
    naam = 'Raadspraat',
  },
  ondernemen = {
    naam = 'Ondernemen in Kampen',
  },
}

local RUBRIEK_VOLGORDE = { 'raadspraat', 'ondernemen' }

local function is_sent(item)
  return type(item.sent_at) == 'string' and item.sent_at ~= ''
end

-- Een overzicht opent in dezelfde mailbuffer als een reminder, maar hoort geen
-- verzendstatus te krijgen: er valt niets af te vinken.
local function markable(item)
  return type(item.id) == 'string' and item.id ~= ''
end

local function run(series, args)
  local output = vim.fn.system(vim.list_extend({ texttools_commands.bin(series .. '-reminder') }, args))
  if vim.v.shell_error ~= 0 then
    notifications.notify(vim.trim(output), vim.log.levels.ERROR)
    return nil
  end
  return output
end

local function reload_menu(series)
  vim.schedule(function() M.reminders(series) end)
end

local function mark(item, sent)
  if not markable(item) then return end
  local result = run(item.series, { sent and 'sent' or 'unsent', item.id })
  if not result then return end
  notifications.workflow(
    sent and 'Reminder gemarkeerd als verstuurd.' or 'Verzendmarkering verwijderd.',
    nil,
    { annote = 'Planning' }
  )
  reload_menu(item.series)
end

local function mail_from_buffer(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local recipient = (lines[1] or ''):match('^Aan:%s*(.-)%s*$')
  local subject = (lines[2] or ''):match('^Onderwerp:%s*(.-)%s*$')
  local body_lines = {}
  for index = 4, #lines do table.insert(body_lines, lines[index]) end
  local body = table.concat(body_lines, '\n'):gsub('%s+$', '')

  if not recipient or recipient == '' then return nil, 'Een geldig veld Aan: ontbreekt.' end
  if not subject or subject == '' then return nil, 'Een geldig veld Onderwerp: ontbreekt.' end
  if body == '' then return nil, 'De berichttekst is leeg.' end
  return { recipient = recipient, subject = subject, body = body }
end

M._sent_confirm = function(label)
  return require('user_dialog').confirm('Reminder voor ' .. label .. ' verstuurd?', '&Ja\n&Nee', 2)
end

local function confirm_sent_on_return(item)
  local group = vim.api.nvim_create_augroup('ColumnMailReturn', { clear = true })
  vim.api.nvim_create_autocmd('FocusGained', {
    group = group,
    once = true,
    callback = function()
      require('texttools_notify').defer_fn(function()
        if M._sent_confirm(item.label) == 1 then mark(item, true) end
      end, 150)
    end,
  })
end

M._confirm_sent_on_return = confirm_sent_on_return

local function open_in_mail(item, buf)
  local message, error_message = mail_from_buffer(buf)
  if not message then
    notifications.notify(error_message, vim.log.levels.ERROR, { buf = buf })
    return
  end

  if M._mail_pending then return end
  M._mail_pending = true
  local function finished(result)
    notifications.schedule(function()
      M._mail_pending = false
      if result.code ~= 0 then
        notifications.notify('Apple Mail kon niet worden geopend; de mailtekst is behouden.', vim.log.levels.ERROR, { buf = buf })
        return
      end
      if markable(item) then confirm_sent_on_return(item) end
      notifications.workflow(
        'Concept voor ' .. item.label .. ' geopend in Apple Mail.',
        nil,
        { annote = 'Planning' }
      )
    end)
  end
  local ok = pcall(notifications.system, {
    'osascript', mail_script, message.recipient, message.subject, message.body,
  }, { text = true, timeout = 30000 }, finished)
  if not ok then finished({ code = 1 }) end
end

local function copy_mail(item, buf)
  local message, error_message = mail_from_buffer(buf)
  if not message then
    notifications.notify(error_message, vim.log.levels.ERROR, { buf = buf })
    return
  end

  vim.fn.setreg('+', table.concat({
    'Aan: ' .. message.recipient,
    'Onderwerp: ' .. message.subject,
    '',
    message.body,
    '',
  }, '\n'))
  local soort = markable(item) and ('Reminder voor ' .. item.label) or 'Planningsmail'
  notifications.workflow(
    soort .. ' staat volledig op het klembord. De verzendstatus is niet gewijzigd.',
    nil,
    { annote = 'Planning', ttl = 10 }
  )
end

local function open_preview(item)
  local rubriek = RUBRIEKEN[item.series] or { naam = item.series }
  vim.cmd('new')
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'mail'
  vim.api.nvim_buf_set_name(buf, rubriek.naam .. ' – ' .. item.label)

  local lines = { 'Aan: ' .. item.email, 'Onderwerp: ' .. item.subject, '' }
  vim.list_extend(lines, vim.split(item.body, '\n', { plain = true }))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  context_help.register(buf, function()
    local reminder = markable(item)
    local status = reminder
        and (is_sent(item) and 'Reminder staat als verstuurd gemarkeerd.' or 'Reminder staat nog niet als verstuurd gemarkeerd.')
      or 'Bewerkbaar planningsoverzicht; hier hoort geen verzendstatus bij.'
    local actions = {
      '<leader>aw  Open de actuele tekst als concept in Apple Mail.',
      'c            Kopieer de volledige mail; de status blijft gelijk.',
      'q            Sluit deze mailbuffer.',
    }
    if reminder then table.insert(actions, 3, 's            Corrigeer de verzendstatus handmatig.') end
    return {
      title = 'Rubriekplanning · ' .. item.label,
      status = status,
      sections = {
        {
          heading = 'Nu doen',
          lines = { 'Controleer of bewerk Aan, Onderwerp en de berichttekst.' },
        },
        {
          heading = 'Hoofdopties',
          lines = actions,
        },
        {
          heading = 'Daarna',
          lines = {
            reminder
                and 'Na terugkeer uit Apple Mail wordt gevraagd of de reminder werkelijk is verstuurd.'
              or 'Een planningsoverzicht wordt nooit als reminder afgevinkt.',
          },
        },
      },
    }
  end)

  require("user_dialog").keymap('n', 'c', function() copy_mail(item, buf) end,
    { buffer = buf, silent = true, desc = 'Kopieer volledige mail' })
  require("user_dialog").keymap('n', '<leader>aw', function() open_in_mail(item, buf) end,
    { buffer = buf, silent = true, desc = 'Open concept in Apple Mail' })
  if markable(item) then
    require("user_dialog").keymap('n', 's', function() mark(item, not is_sent(item)) end,
      { buffer = buf, silent = true, desc = 'Corrigeer verzendstatus handmatig' })
  end
  require("user_dialog").keymap('n', 'q', '<cmd>close<cr>',
    { buffer = buf, silent = true, desc = 'Sluiten' })
  require("user_dialog").keymap('n', '?', function() context_help.show(buf) end,
    { buffer = buf, silent = true, desc = 'Toon toetsen' })

  local hint = '<leader>aw = Apple Mail  •  c = volledige mail kopiëren  •  ? = hulp  •  q = sluiten'
  if markable(item) then
    hint = '<leader>aw = Apple Mail  •  c = volledige mail kopiëren  •  s = status corrigeren  •  ? = hulp  •  q = sluiten'
  end
  notifications.workflow(hint, nil, { annote = 'Planning', ttl = 12 })
end

local function fetch_rotation(series)
  local output = run(series, { 'list', '--around-current', '--json' })
  if not output then return nil end
  local ok, items = pcall(vim.json.decode, output)
  if not ok or type(items) ~= 'table' then
    notifications.notify('De planning kon niet worden gelezen.', vim.log.levels.ERROR)
    return nil
  end
  return items
end

-- `items` mag vooraf opgehaald zijn, zodat terugnavigeren niet opnieuw Python
-- hoeft te starten.
function M.reminders(series, items)
  items = items or fetch_rotation(series)
  if not items then return end

  local choices = {}
  -- Python bepaalt is_current uit de reminderweek (niet de deadline/publicatie).
  -- Behoud de chronologische lijst; alleen de cursor wijst deze week aan.
  local current_index = 1
  for index, item in ipairs(items) do
    table.insert(choices, item)
    if item.is_current == true then current_index = index end
  end
  table.insert(choices, {
    _back = true,
    label = '← Terug naar ' .. ((RUBRIEKEN[series] or {}).naam or 'rubriekmenu'),
  })

  local breedte = 0
  for _, item in ipairs(items) do breedte = math.max(breedte, #item.label) end

  vim.ui.select(choices, {
    prompt = (RUBRIEKEN[series] or {}).naam or 'Reminder',
    default = current_index,
    native = true, -- Fuzzy pickers ondersteunen geen betrouwbare beginindex.
    format_item = function(item)
      if item._back then return item.label end
      local status = is_sent(item) and '✓' or '○'
      -- ▶ = de reminder van deze week; die hoor je nu te versturen.
      local marker = item.is_current and '▶' or ' '
      return string.format(
        '%s %s %-' .. breedte .. 's  Reminder W%02d - aanleveren W%02d - pub W%02d',
        marker, status, item.label,
        item.reminder_week,
        item.deadline_week,
        item.publication_week
      )
    end,
  }, function(item)
    if not item then return end
    if item._back then
      vim.schedule(function() M.series_menu(series, items) end)
    else
      open_preview(item)
    end
  end)
end

-- Het overzicht is óók gewoon een mail, dus het opent in dezelfde buffer.
function M.overview(series, items)
  items = items or fetch_rotation(series)
  if not items then return end

  local choices = {
    { label = 'Gezamenlijke planning voor alle deelnemers' },
  }
  for _, item in ipairs(items) do
    table.insert(choices, { label = item.label, wie = item.label })
  end
  table.insert(choices, {
    _back = true,
    label = '← Terug naar ' .. ((RUBRIEKEN[series] or {}).naam or 'rubriekmenu'),
  })

  vim.ui.select(choices, {
    prompt = 'Planningsoverzicht voor:',
    searchable = true,
    format_item = function(choice) return choice.label end,
  }, function(choice)
    if not choice then return end
    if choice._back then
      vim.schedule(function() M.series_menu(series, items) end)
      return
    end

    local args = { 'overzicht', '--json' }
    if choice.wie then table.insert(args, 2, choice.wie) end
    local output = run(series, args)
    if not output then return end

    local ok, mail = pcall(vim.json.decode, output)
    if not ok or type(mail) ~= 'table' or type(mail.body) ~= 'string' then
      notifications.notify('Het overzicht kon niet worden gelezen.', vim.log.levels.ERROR)
      return
    end

    -- Waarschuwing bóven de tekst, niet erin: de mail moet schoon blijven.
    for _, warning in ipairs(mail.warnings or {}) do
      notifications.notify(warning, vim.log.levels.WARN)
    end

    open_preview({
      series = series,
      label = choice.wie or 'iedereen',
      email = table.concat(mail.recipients or {}, ', '),
      subject = mail.subject,
      body = mail.body,
    })
  end)
end

function M.series_menu(series, items)
  local rubriek = RUBRIEKEN[series]
  items = items or fetch_rotation(series)
  if not items then return end

  local entries = {
    {
      label = 'Reminders',
      action = function() M.reminders(series, items) end,
    },
    {
      label = 'Planningsoverzicht',
      action = function() M.overview(series, items) end,
    },
    {
      label = '← Terug naar rubriekplanning',
      action = function() M.menu() end,
    },
  }

  vim.ui.select(entries, {
    prompt = rubriek.naam .. ':',
    format_item = function(entry) return entry.label end,
  }, function(entry)
    if entry then entry.action() end
  end)
end

function M.menu()
  local entries = {}
  for _, series in ipairs(RUBRIEK_VOLGORDE) do
    table.insert(entries, { series = series, label = RUBRIEKEN[series].naam })
  end

  vim.ui.select(entries, {
    prompt = 'Rubriekplanning:',
    format_item = function(entry) return entry.label end,
  }, function(entry)
    if entry then M.series_menu(entry.series) end
  end)
end

require("user_dialog").command('RubriekPlanning', M.menu, {
  desc = 'Planning en reminders voor Raadspraat en Ondernemen in Kampen',
  force = true,
})

require("user_dialog").keymap('n', '<leader>kp', M.menu, {
  desc = '[K]rant [P]lanning rubrieken',
})

return M
