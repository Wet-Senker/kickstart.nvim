local M = {}
local commands = require 'texttools_commands'
local notify = require 'texttools_notify'
local navigation = require 'buffer_navigation'
local browser = require 'ordered_browser'
local chrome = { bundle_id = 'com.google.Chrome' }

local function run(action, context, entries, done, failed)
  local cmd = { commands.bin 'python', '-m', 'texttools.submitted_articles_cli', action }
  if context.code then vim.list_extend(cmd, { '--editie', context.code }) end
  if context.issue then vim.list_extend(cmd, { '--nummer', tostring(context.issue) }) end
  local options = { text = true, texttools_activity = { action = 'Krant · Ingezonden · ' .. action } }
  if entries then
    options.stdin = vim.json.encode({
      version = 1, edition = context.code, issue = context.issue, entries = entries,
    })
  end
  notify.system(cmd, options, function(process)
    notify.schedule(function()
      if process.code ~= 0 then
        local reason = vim.trim(process.stderr or '')
        notify.notify(reason ~= '' and reason or 'Ingezonden-actie mislukt.', vim.log.levels.ERROR)
        if failed then failed() end
        return
      end
      local ok, response = pcall(vim.json.decode, process.stdout or '', { luanil = { object = true } })
      if not ok or type(response) ~= 'table' or response.version ~= 1 then
        notify.notify('Onleesbaar antwoord van Texttools voor Ingezonden.', vim.log.levels.ERROR)
        if failed then failed() end
        return
      end
      done(response.result)
    end)
  end)
end

local function set_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function open_buffer(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = 'markdown'
  vim.bo[buf].bufhidden = 'wipe'
  set_lines(buf, lines)
  navigation.show(buf)
  vim.keymap.set('n', 'q', function() navigation.back(buf) end,
    { buffer = buf, silent = true, desc = 'Ingezonden sluiten' })
  return buf
end

local review_labels = {
  foto = 'AANDACHT VEREIST · Ingezonden foto',
  opinie = 'AANDACHT VEREIST · Ingezonden brief of opinie',
  regio = 'Verspreidingsgebied controleren',
}
local status_labels = { verwerkt = 'Verwerkt', onvolledig = 'Deels verwerkt', overgeslagen = 'Overgeslagen' }

local function needs_attention(entry)
  return entry.manual ~= nil or entry.error ~= nil or entry.status ~= 'verwerkt'
    or entry.reason ~= nil or entry.print_notice ~= nil or entry.agenda_attention
end

function M.render(context, result, only_attention, decisions)
  local lines = {
    '# Ingezonden · ' .. context.label .. ' · ' .. context.day,
    '`o` opent het artikel in Pubble in Chrome · `q` sluit dit overzicht',
    '`Bevestigd` toont wat is gecontroleerd · `Deels verwerkt` noemt de stap waar het stopte',
    '',
  }
  local entries_by_line = {}
  decisions = decisions or {}
  if vim.iter(result.entries):any(function(entry) return entry.manual ~= nil end) then
    table.insert(lines, '`b` alsnog bewerken · `n` niet bewerken · `s` bewerkt alle gekozen berichten')
    table.insert(lines, '')
  end
  local start = #lines
  for _, entry in ipairs(result.entries) do
    if not only_attention or needs_attention(entry) then
      local first = #lines + 1
      table.insert(lines, '## ' .. entry.article.headline)
      local manual = entry.manual
      if manual then
        local decision = decisions[entry.article.article_id]
        local label = review_labels[manual.category] or 'Redactionele controle'
        local status = ({ bewerken = 'Alsnog bewerken', overslaan = 'Niet bewerken' })[decision]
        table.insert(lines, '**' .. label .. '**' .. (status and (' · ' .. status) or ''))
        table.insert(lines, manual.reason)
        if entry.retry_error then table.insert(lines, entry.retry_error) end
        table.insert(lines, '')
        vim.list_extend(lines, vim.split(manual.source or '', '\n', { plain = true }))
        if manual.web_source then
          table.insert(lines, '')
          table.insert(lines, '### Oorspronkelijke webtekst')
          vim.list_extend(lines, vim.split(manual.web_source, '\n', { plain = true }))
        end
      else
        local status = status_labels[entry.status] or 'Verwerking gestopt'
        if entry.print_notice and entry.status == 'verwerkt' then status = 'Website verwerkt' end
        table.insert(lines, entry.stage and (status .. ' · ' .. entry.stage) or status)
        if entry.error then table.insert(lines, entry.error) end
        if entry.reason then table.insert(lines, entry.reason) end
        if entry.print_notice then table.insert(lines, entry.print_notice) end
        if entry.working_title then
          local label = entry.print_notice and 'Krantplanning · ' or 'Werktitel · '
          table.insert(lines, label .. entry.working_title)
        end
        if entry.completed and #entry.completed > 0 then
          table.insert(lines, 'Bevestigd · ' .. table.concat(entry.completed, ', '))
        end
        if entry.agenda then table.insert(lines, entry.agenda) end
      end
      for row = first, #lines do entries_by_line[row] = entry end
      table.insert(lines, '')
    end
  end
  if #lines == start then table.insert(lines, 'Geen open punten.') end
  return lines, entries_by_line
end

local function show_outcome(context, result, only_attention, decisions)
  local lines, entries_by_line = M.render(context, result, only_attention, decisions)
  local buf = open_buffer(lines)
  for row = 1, #lines do
    local entry = entries_by_line[row]
    if entry and (entry.editor_url or (entry.manual and entry.manual.editor_url)) then
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      break
    end
  end
  local function at_cursor()
    return entries_by_line[vim.api.nvim_win_get_cursor(0)[1]]
  end
  local function redraw()
    local updated
    updated, entries_by_line = M.render(context, result, only_attention, decisions)
    set_lines(buf, updated)
  end
  local function map(key, callback, desc)
    vim.keymap.set('n', key, callback, { buffer = buf, silent = true, desc = desc })
  end
  map('o', function()
    local entry = at_cursor()
    local url = entry and (entry.editor_url or (entry.manual and entry.manual.editor_url))
    if url then
      browser.open_urls({ url }, chrome)
    else
      notify.notify('Zet de cursor op een bericht met een Pubble-link.', vim.log.levels.INFO)
    end
  end, 'Open artikel in Chrome')
  local function mark(decision)
    local entry = at_cursor()
    if not entry or not entry.manual or M.running then return end
    local id = entry.article.article_id
    if decisions[id] == decision then decisions[id] = nil else decisions[id] = decision end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    redraw()
    vim.api.nvim_win_set_cursor(0, { row, 0 })
  end
  map('b', function() mark('bewerken') end, 'Alsnog bewerken')
  map('n', function() mark('overslaan') end, 'Niet bewerken')
  map('s', function()
    if M.running then return end
    local entries, positions = {}, {}
    for index, entry in ipairs(result.entries) do
      local id = entry.article.article_id
      if entry.manual and decisions[id] == 'bewerken' then
        table.insert(entries, { article = entry.article, reviewed_web_revision = entry.manual.web_revision })
        positions[id] = index
      end
    end
    if #entries == 0 then
      notify.notify('Markeer eerst de berichten die je alsnog wilt bewerken met b.', vim.log.levels.INFO)
      return
    end
    M.running = true
    notify.workflow('Geselecteerde Ingezonden-berichten bewerken…', vim.log.levels.INFO, { kind = 'progress' })
    run('alsnog-verwerken', context, entries, function(outcome)
      M.running = false
      local completed = 0
      for _, entry in ipairs(outcome.entries) do
        local id = entry.article.article_id
        local index = positions[id]
        if index then
          if entry.error and not entry.status then
            result.entries[index].retry_error = entry.error
          else
            result.entries[index] = entry
            decisions[id] = nil
          end
          if entry.status == 'verwerkt' then completed = completed + 1 end
        end
      end
      if vim.api.nvim_buf_is_valid(buf) then redraw() end
      notify.notify(('Alsnog bewerkt: %d van %d. Bekijk de uitkomst in :KrantIngezondenResultaat.'):format(
        completed, #entries), vim.log.levels.INFO)
    end, function() M.running = false end)
  end, 'Bewerk de gekozen berichten')
end

local function report_outcome(context, result, origin)
  M.last_outcome = { context = context, result = result, decisions = {} }
  local completed, review, issues = 0, 0, 0
  for _, entry in ipairs(result.entries) do
    if entry.manual then
      review = review + 1
    elseif entry.status == 'verwerkt' then
      completed = completed + 1
      if needs_attention(entry) then issues = issues + 1 end
    else
      issues = issues + 1
    end
  end
  local summary = ('Ingezonden · %d verwerkt'):format(completed)
  if review > 0 then summary = summary .. (' · %d te beoordelen'):format(review) end
  if issues > 0 then summary = summary .. (' · %d met een melding'):format(issues) end
  if review + issues > 0 then
    if vim.api.nvim_get_current_buf() == origin then
      show_outcome(context, result, true, M.last_outcome.decisions)
    else
      summary = summary .. '. Open :KrantIngezondenResultaat.'
    end
    notify.notify(summary, vim.log.levels.WARN)
  else
    notify.workflow(summary, vim.log.levels.INFO, { kind = 'success' })
  end
end

local function choose_dossiers(context)
  notify.workflow('Ingezonden-dossiers zoeken…', vim.log.levels.INFO, { kind = 'progress' })
  run('scan', context, nil, function(result)
    if #result.failed > 0 then
      notify.notify(('Van %d artikel(en) kon Pubble het dossier niet uitlezen.'):format(#result.failed),
        vim.log.levels.WARN)
    end
    if #result.articles == 0 then
      notify.notify('Geen passende Ingezonden-dossiers gevonden.', vim.log.levels.INFO)
      return
    end
    local all = 'Alle Ingezonden-dossiers'
    local dossiers = {}
    for _, article in ipairs(result.articles) do dossiers[article.dossier] = true end
    local choices = vim.tbl_keys(dossiers)
    table.sort(choices)
    table.insert(choices, 1, all)
    vim.ui.select(choices, { prompt = 'Welke dossiers wil je direct verwerken?' }, function(dossier)
      if not dossier or M.running then return end
      local entries = {}
      for _, article in ipairs(result.articles) do
        if dossier == all or dossier == article.dossier then table.insert(entries, { article = article }) end
      end
      local origin = vim.api.nvim_get_current_buf()
      M.running = true
      notify.workflow('Ingezonden-berichten beoordelen en verwerken…', vim.log.levels.INFO, { kind = 'progress' })
      run('verwerken', context, entries, function(outcome)
        M.running = false
        report_outcome(context, outcome, origin)
      end, function() M.running = false end)
    end)
  end)
end

function M.menu()
  if M.running then
    notify.notify('De vorige selectie wordt nog verwerkt.', vim.log.levels.INFO)
    return
  end
  run('publicaties', {}, nil, function(publications)
    vim.ui.select(publications, {
      prompt = 'Voor welke krant?', format_item = function(item) return item.label end, searchable = true,
    }, function(publication)
      if not publication then return end
      run('edities', publication, nil, function(issues)
        if #issues == 0 then
          notify.notify('Geen aanstaande kranteditie gevonden.', vim.log.levels.INFO)
          return
        end
        vim.ui.select(issues, {
          prompt = 'Welke kranteditie?', format_item = function(item) return item.day end,
        }, function(issue)
          if issue then
            choose_dossiers({ code = publication.code, label = publication.label, issue = issue.id, day = issue.day })
          end
        end)
      end)
    end)
  end)
end

function M.setup()
  if M._setup_done then return end
  M._setup_done = true
  local log = require 'workflow_log'
  log.keymap('n', '<leader>ki', M.menu, { desc = '[K]rant [i]ngezonden redigeren' })
  log.command('KrantIngezonden', M.menu, { desc = 'Ingezonden-berichten redigeren' })
  log.command('KrantIngezondenVoorstel', function()
    if M.last_outcome then show_outcome(M.last_outcome.context, M.last_outcome.result, true, M.last_outcome.decisions) end
  end, { desc = 'Ingezonden-berichten voor beoordeling tonen' })
  log.command('KrantIngezondenResultaat', function()
    if M.last_outcome then show_outcome(M.last_outcome.context, M.last_outcome.result, false, M.last_outcome.decisions) end
  end, { desc = 'Resultaat van Ingezonden-verwerking tonen' })
end

return M
