local M = {}
local notifications = require("texttools_notify")
local article_recognition = require("article_recognition")
local calendar_recognition = require("calendar_recognition")
local texttools_paths = require("texttools_paths")
local pubble_duplicates = require("pubble_duplicates")
local context_help = require("context_help")
local workflow_log = require("workflow_log")
local publication_recovery = require("publication_recovery")
require("article_copy").setup()
workflow_log.setup()

-- Nieuwe pv-imports leven in de gedeelde werkmap. Desktop blijft als
-- compatibele invoerroute bestaan voor oude bestanden en handmatig geopende
-- Markdown, maar is niet langer de standaardopslag. Neovim canonicaliseert
-- paden bij onder meer --remote; registreer daarom zowel het zichtbare
-- symlinkpad als het echte iCloud-pad.
local function normalized_path(path)
  if type(path) ~= "string" or path == "" then return "" end
  local absolute = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  return vim.fs.normalize(vim.fn.resolve(absolute))
end

local function import_patterns_for(directory)
  local visible = vim.fs.normalize(
    vim.fn.fnamemodify(vim.fn.expand(directory), ":p")
  ):gsub("/+$", "")
  local canonical = normalized_path(directory):gsub("/+$", "")
  local patterns = { visible .. "/*.md" }
  if canonical ~= visible then table.insert(patterns, canonical .. "/*.md") end
  return patterns
end

local import_patterns = {}
for _, directory in ipairs({ vim.fn.expand("~/Desktop"), texttools_paths.work() }) do
  for _, pattern in ipairs(import_patterns_for(directory)) do
    table.insert(import_patterns, pattern)
  end
end
M._import_patterns = import_patterns

-- Alleen editor-AI-processen zijn met <leader>aq annuleerbaar. Pubble-writes,
-- uploads en archivering staan bewust niet in deze lijst: die kunnen extern al
-- effect hebben gehad en moeten hun idempotente herstelroute afmaken.
local active_ai_jobs = {}
local next_ai_job_id = 0
local AI_CANCELLED = "__AI_CANCELLED__"
local publication_success_hooks = {}

function M.set_publication_success_hook(buf, callback)
  if type(callback) ~= "function" then
    publication_success_hooks[buf] = nil
    return
  end
  publication_success_hooks[buf] = callback
end

local function run_publication_success_hook(buf, info)
  local callback = publication_success_hooks[buf]
  if not callback then return end
  publication_success_hooks[buf] = nil
  local ok, err = pcall(callback, info or {})
  if not ok then
    notifications.notify("Publicatie is geslaagd, maar de batchweergave kon niet worden bijgewerkt: " .. tostring(err), vim.log.levels.WARN)
  end
end

-- Artikelmeldingen blijven leesbaar in het compacte logboek. Buiten een
-- artikel verzorgt de meldingsadapter de bestaande fallback.
local function notify_workflow(message, level, options)
  notifications.workflow(message, level, options)
end

local function is_cancellable_ai_command(cmd)
  local executable = type(cmd) == "table" and cmd[1] or nil
  if type(executable) ~= "string" then return false end
  local name = vim.fs.basename(executable)
  return name == "aitext"
      or name == "aichat"
      or name == "articlemeta"
      or name == "pubble-print-timing"
      or (name == 'python' and cmd[2] == '-m' and cmd[3] == 'texttools.edition_versions_cli' and cmd[4] == 'advise')
      or (name == "pubble-event" and cmd[2] == "teksten")
end

local function register_ai_job(buf, title)
  next_ai_job_id = next_ai_job_id + 1
  local job = {
    id = next_ai_job_id,
    buf = buf,
    title = title or "AI",
    cancelled = false,
    done = false,
  }
  active_ai_jobs[buf] = active_ai_jobs[buf] or {}
  table.insert(active_ai_jobs[buf], job)
  return job
end

local function unregister_ai_job(job)
  if not job or job.done then return end
  job.done = true
  local jobs = active_ai_jobs[job.buf]
  if not jobs then return end
  for index, candidate in ipairs(jobs) do
    if candidate == job then
      table.remove(jobs, index)
      break
    end
  end
  if #jobs == 0 then active_ai_jobs[job.buf] = nil end
end

function M.cancel_ai(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local jobs = active_ai_jobs[buf]
  if not jobs or #jobs == 0 then return false end

  local cancelled = 0
  -- Kopieer de lijst: on_exit kan tijdens/na kill dezelfde registry opschonen.
  local snapshot = {}
  for _, job in ipairs(jobs) do table.insert(snapshot, job) end
  for _, job in ipairs(snapshot) do
    local process = job.process
    if not job.cancelled and not job.done and process
        and not process:is_closing() then
      -- Zet de vlag vóór SIGTERM: een zeer snel on_exit-callback mag het late
      -- resultaat niet nog net verwerken voordat kill() terugkeert.
      job.cancelled = true
      local ok = pcall(function() process:kill("sigterm") end)
      if ok then
        cancelled = cancelled + 1
      else
        job.cancelled = false
      end
    end
  end

  if cancelled == 0 then return false end
  local send_was_waiting = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].send_requested
  if vim.api.nvim_buf_is_valid(buf) then vim.b[buf].send_requested = false end
  notifications.schedule(function()
    local message = cancelled == 1
        and "AI-taak geannuleerd."
        or (cancelled .. " AI-taken geannuleerd.")
    if send_was_waiting then
      message = message .. " De wachtende verzending is ook geannuleerd."
    end
    notify_workflow(message, vim.log.levels.INFO)
  end)
  return true
end

-- Maak de gedeelde werk- en batchmappen aan als een importbestand wordt geopend.
vim.api.nvim_create_autocmd("BufNewFile", {
  pattern = import_patterns,
  callback = function()
    local inbox = texttools_paths.inbox()
    vim.fn.mkdir(texttools_paths.work(), "p")
    vim.fn.mkdir(inbox .. "/pubble-batch", "p")
  end,
})

-- Bestaande taakgrenzen voeden de statusregel; geen losse spinner per call.
local buffer_jobs = require('buffer_jobs')
local function start_buffer_job(buf, action) return buffer_jobs.start(buf, action) end

local function finish_buffer_job(token)
  if not token then return end
  local buf = token.buf
  -- De aanroeper plant zijn bufferwijziging eerst; deze schedule komt daar
  -- achter in de queue, zodat 'klaar' nooit te vroeg afgaat.
  notifications.schedule(function()
    if not buffer_jobs.finish(token) or not vim.api.nvim_buf_is_valid(buf) then return end
    M._on_buffer_jobs_idle(buf)
  end)
end

function M._on_buffer_jobs_idle(buf)
    if vim.api.nvim_buf_is_valid(buf) and buffer_jobs.count(buf) == 0 then
      -- Een geaccepteerd kalenderresultaat dat tijdens een gelijktijdige
      -- bewerking (typisch een herschrijving) niet direct kon worden
      -- toegepast, wordt nu als laatste aangehecht — ná alle herschrijvingen,
      -- zodat de beschermde ## Kalender-staartsectie behouden blijft.
      if vim.b[buf].pending_calendar_meta_lines and M._apply_pending_calendar_section then
        M._apply_pending_calendar_section(buf)
      end
      if buffer_jobs.count(buf) == 0 and vim.b[buf].send_requested then
        vim.b[buf].send_requested = false
        M.pubble_send(buf)
      end
    end
end

local function workflow_system(cmd, opts, callback, action, buf)
  local trace_buf = buf
  if not trace_buf or not vim.api.nvim_buf_is_valid(trace_buf) then
    trace_buf = vim.api.nvim_get_current_buf()
  end
  local trace = workflow_log.start(trace_buf, action, {
    command = vim.fn.fnamemodify(tostring(cmd[1] or ''), ':t'),
  })
  opts = workflow_log.with_environment(opts, trace)
  local settled = false
  local complete = notifications.bind(trace_buf, function(result)
    if settled then return end
    settled = true
    local ok, callback_error = pcall(callback, result)
    workflow_log.finish(trace, ok and (result.code == 0 and 'succeeded' or 'failed') or 'failed', {
      exit_code = result.code,
      signal = result.signal,
      error = not ok and 'LuaCallbackError' or (result.code ~= 0 and 'ProcessExit' or nil),
    })
    if not ok then
      notifications.schedule(function()
        notifications.notify('Achtergrondtaak gaf een Lua-fout: ' .. tostring(callback_error), vim.log.levels.ERROR)
      end)
    end
  end)
  local started, process_or_error = pcall(notifications.system, cmd, opts, complete)
  if started then return process_or_error end
  workflow_log.finish(trace, 'failed', { error = 'ProcessStartError' })
  notifications.schedule(function()
    complete({ code = -1, signal = 0, stdout = '', stderr = 'Proces kon niet starten.' })
  end)
  return nil
end

local function ai_system(cmd, opts, callback, title, job_buf, on_cancel)
  local job = start_buffer_job(job_buf, title)
  local trace_buf = job_buf
  if not trace_buf or not vim.api.nvim_buf_is_valid(trace_buf) then
    trace_buf = vim.api.nvim_get_current_buf()
  end
  local action = title or ('Texttools · ' .. vim.fn.fnamemodify(tostring(cmd[1] or 'taak'), ':t'))
  local quote_source_hash = vim.tbl_contains(cmd, '--quote-review-json') and type(opts.stdin) == 'string'
    and vim.fn.sha256(opts.stdin) or nil
  local trace = workflow_log.start(trace_buf, action, {
    command = vim.fn.fnamemodify(tostring(cmd[1] or ''), ':t'),
  })
  opts = workflow_log.with_environment(opts, trace)
  local ai_job = job_buf and is_cancellable_ai_command(cmd)
      and register_ai_job(job_buf, title)
      or nil
  local settled = false
  local started, process = pcall(notifications.system, cmd, opts, notifications.bind(trace_buf, function(result)
    if settled then return end
    settled = true
    if ai_job then unregister_ai_job(ai_job) end
    -- Een geannuleerde call mag zijn late resultaat nooit meer in de buffer
    -- schrijven en geeft ook geen misleidende foutmelding uit de gewone callback.
    if ai_job and ai_job.cancelled then
      if on_cancel then
        local ok, err = pcall(on_cancel)
        if not ok then
          notifications.schedule(function()
            notifications.notify("Annuleren van AI-taak gaf een Lua-fout: " .. tostring(err), vim.log.levels.ERROR)
          end)
        end
      end
    else
      local ok, err = pcall(callback, result)
      if not ok then
        workflow_log.finish(trace, 'failed', {
          exit_code = result.code,
          signal = result.signal,
          error = 'LuaCallbackError',
        })
        notifications.schedule(function()
          notifications.notify("Achtergrondtaak gaf een Lua-fout: " .. tostring(err), vim.log.levels.ERROR)
        end)
      else
        local needs_review = false
        if result.code == 3 and quote_source_hash then
          local decoded, report = pcall(vim.json.decode, result.stdout or '')
          needs_review = decoded and type(report) == 'table' and report.version == 1
            and report.kind == 'quote_review' and report.status == 'needs_review'
            and report.source_sha256 == quote_source_hash
        end
        workflow_log.finish(trace, needs_review and 'needs_review' or (result.code == 0 and 'succeeded' or 'failed'), {
          exit_code = result.code,
          signal = result.signal,
          error = result.code ~= 0 and not needs_review and 'ProcessExit' or nil,
        })
      end
    end
    if ai_job and ai_job.cancelled then
      workflow_log.finish(trace, 'cancelled', {
        exit_code = result.code,
        signal = result.signal,
      })
    end
    finish_buffer_job(job)
  end))
  if not started then
    settled = true
    if ai_job then unregister_ai_job(ai_job) end
    workflow_log.finish(trace, 'failed', { error = 'ProcessStartError' })
    finish_buffer_job(job)
    notifications.schedule(function()
      local ok = pcall(callback, { code = -1, signal = 0, stdout = '', stderr = 'Proces kon niet starten.', start_failed = true })
      if not ok and on_cancel then pcall(on_cancel) end
      notifications.notify('AI-taak kon niet starten: ' .. tostring(process), vim.log.levels.ERROR, { buf = trace_buf })
    end)
    return nil
  end
  if ai_job then ai_job.process = process end
  return process
end

-- Expliciete leadercombinatie: Escape blijft volledig beschikbaar voor normale
-- Vim-bediening en kan daardoor nooit per ongeluk een AI-taak stoppen.
require("user_dialog").keymap("n", "<leader>aq", function()
  if not M.cancel_ai(vim.api.nvim_get_current_buf()) then
    notify_workflow("Geen actieve AI-taak in deze buffer.", vim.log.levels.INFO)
  end
end, {
  desc = "Actieve AI-taak in huidige buffer annuleren",
})

require("user_dialog").command("AICancel", function()
  if not M.cancel_ai(vim.api.nvim_get_current_buf()) then
    notify_workflow("Geen actieve AI-taak in deze buffer.", vim.log.levels.INFO)
  end
end, { desc = "Actieve AI-taak in huidige buffer annuleren" })

local texttools_commands = require("texttools_commands")
local layout_export = require("layout_export")
local aitext = texttools_commands.bin("aitext")
-- Geef alleen een werkelijk gekozen, eenduidige webdatum door. Python bepaalt
-- de datuminterpretatie en gebruikt anders vandaag; hier geen tijdslogica.
local function append_reference_date(command, buf, editions)
  local review = vim.b[buf].publication_review_state
  local dates = type(review) == 'table' and review.display_dates or nil
  if type(dates) ~= 'table' then return end
  local values = {}
  if editions then
    for _, code in ipairs(editions) do values[#values + 1] = dates[code] or 'direct' end
  else
    for _, value in pairs(dates) do values[#values + 1] = value end
  end
  local reference
  for _, value in ipairs(values) do
    if type(value) ~= 'string' or not value:match('^%d%d%d%d%-%d%d%-%d%d') then return end
    -- Het bestaande datumkeuzemenu bewaart UI-waarden als datum:aantal of
    -- datum:krant. Alleen die keuzemarkering weglaten; ISO-tijdzones blijven
    -- intact zodat Python de Amsterdam-dag kan bepalen.
    local day, marker = value:match('^(%d%d%d%d%-%d%d%-%d%d):([^:]+)$')
    if day and (marker == 'krant' or marker:match('^%d+$')) then value = day end
    if reference and reference ~= value then return end
    reference = value
  end
  if reference then vim.list_extend(command, { '--reference-date', reference }) end
end
M._append_reference_date = append_reference_date
local redactie_adres = texttools_commands.bin("redactie-adres")
local article_dateline = texttools_commands.bin("article-dateline")
local rubriek_check = texttools_commands.bin("rubriek-check")
local article_headline = texttools_commands.bin("article-headline")
local aichat = texttools_commands.bin("aichat")
local articlemeta = texttools_commands.bin("articlemeta")
local pubble_send = texttools_commands.bin("pubble-send")
local pubble_schedule = texttools_commands.bin("pubble-schedule")
local pubble_duplicates_command = texttools_commands.bin("pubble-duplicates")
local pubble_event = texttools_commands.bin("pubble-event")
local pubble_print_timing = texttools_commands.bin("pubble-print-timing")
local texttools_python = texttools_commands.bin("python")
-- Kleine clientadapter: de Python-actie bezit de documentregel. Alleen een
-- resultaat voor exact dezelfde bufferrevisie mag worden toegepast.
local function apply_document_command(buf, command, done, action)
  if not vim.api.nvim_buf_is_valid(buf) then if done then done(false) end; return end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local input = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  ai_system(command, { text = true, stdin = input, timeout = 3000 }, function(result)
    notifications.schedule(function()
      local valid = vim.api.nvim_buf_is_valid(buf)
        and vim.api.nvim_buf_get_changedtick(buf) == tick
      local ok = valid and result.code == 0 and type(result.stdout) == 'string' and result.stdout ~= ''
      if ok then
        local output = result.stdout:gsub('\n$', '')
        if output ~= input then vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(output, '\n', { plain = true })) end
      elseif valid then
        notify_workflow((action or 'Documentactie') .. ' mislukt; de tekst is behouden.', vim.log.levels.WARN)
      end
      if done then done(ok == true) end
    end)
  end, action or 'Artikel · Document bijwerken', buf)
end
local publication_links_module = "texttools.publication_links_cli"
local ARTICLE_BOUNDARY = "=== ARTIKEL ==="

local function publication_status_from_output(stdout, stderr)
  local combined = (stdout or "") .. "\n" .. (stderr or "")
  local raw = combined:match("PUBBLE_RESULT_JSON:%s*(%b{})")
  if not raw then return nil end
  local ok, decoded = pcall(vim.json.decode, raw)
  if not ok or type(decoded) ~= "table" or type(decoded.phases) ~= "table" then
    return nil
  end
  return decoded
end

local PUBLICATION_PHASE_LABELS = {
  newspaper = "krant",
  web = "website",
  calendar = "agenda",
  social = "Facebook/LinkedIn",
  media = "media",
  teams = "Teams",
}

local function failed_publication_labels(status)
  local labels = {}
  if type(status) ~= "table" or type(status.phases) ~= "table" then return labels end
  for _, phase in ipairs(status.phases) do
    if type(phase) == "table" and phase.status == "failed" then
      table.insert(labels, PUBLICATION_PHASE_LABELS[phase.name] or tostring(phase.name))
    end
  end
  return labels
end

M._publication_status_from_output = publication_status_from_output
M._failed_publication_labels = failed_publication_labels

-- De kern beschrijft concept/planning/online. Bij een fout kan de noodrem
-- eerdere webplaatsingen weer offline hebben gezet: dan geen onlinebevestiging.
function M._notify_web_publication_result(buf, status)
  if not vim.api.nvim_buf_is_valid(buf) or type(status) ~= 'table'
      or status.mode ~= 'published' then return false end
  for _, phase in ipairs(type(status.phases) == 'table' and status.phases or {}) do
    if type(phase) == 'table' and phase.name == 'web' and phase.status == 'succeeded' then
      local messages = {}
      for _, message in ipairs(type(phase.messages) == 'table' and phase.messages or {}) do
        if type(message) == 'string' and message ~= '' then messages[#messages + 1] = message end
      end
      -- Compatibel met een oudere kern, zonder een publieke status te raden.
      if #messages == 0 then messages = { 'Webartikel opgeslagen in Pubble; controleer conceptstatus en planning.' } end
      notify_workflow(table.concat(messages, '\n'), vim.log.levels.INFO, { buf = buf, kind = 'success' })
      return true
    end
  end
  return false
end

local function skipped_calendar_items(status)
  if type(status) ~= "table" or type(status.phases) ~= "table" then return {} end
  for _, phase in ipairs(status.phases) do
    if type(phase) == "table" and phase.name == "calendar" and type(phase.skipped_items) == "table" then
      local items = {}
      for _, item in ipairs(phase.skipped_items) do
        if type(item) == "string" then table.insert(items, item) end
      end
      return items
    end
  end
  return {}
end
M._skipped_calendar_items = skipped_calendar_items

local function active_publication_photo_guard(resolution)
  if type(resolution) == "table" and resolution.has_photo == false then
    return false,
      "Publicatie afgebroken: er is geen foto gekoppeld. Kies ‘Ongepubliceerd plaatsen’ of voeg eerst een foto toe."
  end
  return true, nil
end
M._active_publication_photo_guard = active_publication_photo_guard

--- Zonder foto kan een artikel alleen als concept weg. Vraag dat meteen.
---
--- De keuze werd pas voorgelegd ná de doublurecontrole, de metadata-AI, de
--- planningsuggesties en het planningsscherm. Dat is allemaal voor niets als het
--- antwoord toch 'concept' of 'annuleren' is, en de fotostatus is al bekend
--- zodra de deterministische resolve klaar is.
M._missing_photo_choice = function()
  return require('user_dialog').confirm(
    "Er is geen foto gekoppeld.\n\n"
      .. "Een gepubliceerd artikel heeft er een nodig. Zet een foto in de "
      .. "Pubble Inbox en druk opnieuw <leader>aw, of plaats het artikel nu "
      .. "ongepubliceerd. Je kunt ook een bestaande Pubble-foto zoeken en kiezen.",
    "&Ongepubliceerd plaatsen\n&Annuleren\n&Foto zoeken",
    2
  )
end

local function shellescape(value)
  return vim.fn.shellescape(value)
end

local function run_on_visual_selection(prompt_name, append)
  local first_selected = vim.fn.line("'<")
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for marker_index, line in ipairs(lines) do
    if vim.trim(line) == ARTICLE_BOUNDARY and first_selected <= marker_index then
      notifications.notify(
        "Selecteer alleen artikeltekst onder " .. ARTICLE_BOUNDARY
          .. "; tags en de grens zijn beschermd.",
        vim.log.levels.ERROR
      )
      return
    end
  end

  local cmd

  if append then
    cmd = "'<,'>!" .. shellescape(aitext) .. " " .. shellescape(prompt_name) .. " --append"
  else
    cmd = "'<,'>!" .. shellescape(aitext) .. " " .. shellescape(prompt_name)
  end

  vim.cmd(cmd)
  if not append and prompt_name == "journalistiek_schrijven" and vim.v.shell_error == 0 then
    require("edition_review").mark_rewritten(vim.api.nvim_get_current_buf())
  end
end

-- Keys that are recognised as leading control lines (mirrors _CONTROL_KEY_PATTERN in Python).
local _control_keys = {
  p=true, r=true, e=true, b=true, c=true,
  prio=true, editie=true,
  fotocode=true, fotobestanden=true,
  koppel=true, ontkoppel=true, suggestiereden=true, doublures=true,
  agenda=true, calendar=true, cal=true,
  facebook=true, facebook_tekst=true,
  rewrite=true,
  embargo=true,
  -- Credit-/bijschriftlabels — gelijk aan photo_credit's vocabulaire in Python.
  bijschrift=true, fotobijschrift=true, onderschrift=true,
  foto=true, fotograaf=true, fotografie=true, credit=true,
  fotocredit=true, fotorechten=true, beeld=true,
  rubriek=true, week=true, web=true, wijk=true, krantuitzondering=true,
}
local function _is_control_key(k)
  k = k:lower()
  if _control_keys[k] then return true end
  -- b\d+, c\d+, bijschrift\d+, foto\d+, fotograaf\d+
  if k:match("^[bc]%d+$") then return true end
  if k:match("^bijschrift%d+$") or k:match("^foto%d+$") or k:match("^fotograaf%d+$") then return true end
  return false
end
M._is_control_key = _is_control_key

-- Agenda-schakelaar uit de controleregels lezen (mirror van agenda_mode in
-- calendar_signal.py). Retourneert "on" | "off" | "auto".
local _AGENDA_ON = { x=true, ja=true, aan=true, t=true, ["true"]=true, yes=true, y=true }
local _AGENDA_OFF = { f=true, nee=true, ["false"]=true, geen=true, uit=true, no=true, n=true }
function M._agenda_control_bounds(lines)
  local first = 1
  if lines[1] == "---" then
    for i = 2, #lines do
      if lines[i] == "---" then first = i + 1; break end
    end
  end
  for i = first, #lines do
    if vim.trim(lines[i]) == ARTICLE_BOUNDARY then return first, i - 1, true end
  end
  return first, #lines, false
end

local function _agenda_mode_from_lines(lines)
  local mode = "auto"
  local first, last, has_boundary = M._agenda_control_bounds(lines)
  local disabled_in_frontmatter = false
  if first > 1 then
    for i = 2, first - 2 do
      if vim.trim(lines[i]):lower():match("^calendar_disabled:%s*true%s*$") then
        disabled_in_frontmatter = true
        break
      end
    end
  end
  for i = first, last do
    local line = lines[i]
    local t = vim.trim(line)
    if t ~= "" then
      local k, v = t:match("^(%a[%a%d_]*)%s*:%s*(.-)%s*$")
      if k then
        k = k:lower()
        if k == "agenda" or k == "cal" or k == "calendar" then
          v = (v or ""):lower()
          if _AGENDA_OFF[v] then mode = "off"
          elseif _AGENDA_ON[v] then mode = "on"
          else mode = "auto" end
        end
      elseif not has_boundary then
        break -- legacy zonder grens: de eerste gewone tekst begint het artikel
      end
    end
  end
  return mode == "auto" and disabled_in_frontmatter and "off" or mode
end
M._agenda_mode_from_lines = _agenda_mode_from_lines

-- Splits het zichtbare tagblok van de artikeltekst. Met de nieuwe grens zijn
-- alle regels erboven beschermd; Python valideert hun betekenis centraal.
-- Zonder grens blijft alleen de oude prefixscanner als legacyfallback actief.
local function extract_leading_control_lines(lines)
  if lines[1] == "---" then return {}, lines end
  for marker_index, line in ipairs(lines) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      local ctrl = {}
      for i = 1, marker_index - 1 do
        if vim.trim(lines[i]) ~= "" then table.insert(ctrl, lines[i]) end
      end
      local body = {}
      local i = marker_index + 1
      while i <= #lines and vim.trim(lines[i]) == "" do i = i + 1 end
      for j = i, #lines do table.insert(body, lines[j]) end
      return ctrl, body, true
    end
  end
  local ctrl = {}
  local i = 1
  while i <= #lines do
    local trimmed = vim.trim(lines[i])
    if trimmed == "" then
      i = i + 1
    else
      local key = trimmed:match("^([%a][%a%d_]*)%s*:")
      if key and _is_control_key(key) then
        table.insert(ctrl, lines[i])
        i = i + 1
      else
        break
      end
    end
  end
  while i <= #lines and vim.trim(lines[i]) == "" do i = i + 1 end
  local body = {}
  for j = i, #lines do table.insert(body, lines[j]) end
  return ctrl, body, false
end

-- Extract YAML frontmatter lines (including both --- delimiters) from a line table.
-- Returns fm_lines (may be empty), body_start index.
local function split_frontmatter_lines(lines)
  if lines[1] ~= "---" then return {}, 1 end
  for i = 2, #lines do
    if lines[i] == "---" then
      local fm = {}
      for j = 1, i do fm[j] = lines[j] end
      return fm, i + 1
    end
  end
  return {}, 1
end

-- Strip the first leading control line matching `pattern` from the buffer.
local function strip_leading_control_line(buf, pattern)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local _, body_start = split_frontmatter_lines(lines)
  local marker_index = nil
  for i = body_start, #lines do
    if vim.trim(lines[i]) == ARTICLE_BOUNDARY then marker_index = i; break end
  end
  if marker_index then
    for i = body_start, marker_index - 1 do
      if vim.trim(lines[i]):match(pattern) then
        table.remove(lines, i)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        return
      end
    end
    return
  end
  for i, line in ipairs(lines) do
    local t = vim.trim(line)
    if t == "" then break end
    if t:match(pattern) then
      table.remove(lines, i)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      return
    end
  end
end

-- Verwijder alle genoemde besturingsregels boven de artikelgrens. Dit wordt
-- gebruikt nadat een koppel-/ontkoppelopdracht expliciet is afgehandeld;
-- andere metadata en de e:-regel blijven onaangeroerd.
local function strip_leading_control_keys(buf, keys)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local _, body_start = split_frontmatter_lines(lines)
  local marker_index = nil
  for i = body_start, #lines do
    if vim.trim(lines[i]) == ARTICLE_BOUNDARY then
      marker_index = i
      break
    end
  end
  local last = marker_index and (marker_index - 1) or (body_start - 1)
  if not marker_index then
    for i = body_start, #lines do
      if vim.trim(lines[i]) == "" then break end
      last = i
    end
  end
  local changed = false
  for i = last, body_start, -1 do
    local key = vim.trim(lines[i]):match("^([%a][%a%d_]*)%s*:")
    if key and keys[key:lower()] then
      table.remove(lines, i)
      changed = true
    end
  end
  if changed then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  return changed
end

-- DE canonieke splitser voor alle AI-leaders. Splitst bufferregels in vijf
-- structurele delen:
--   fm        YAML-frontmatter (--- ... ---)
--   ctrl      kopregels boven het artikel (e:, prio:, b:, c:, Fotograaf:, …)
--   body      de artikeltekst — het ENIGE dat ooit naar een AI mag
--   sections  technische staartsecties (Facebook, Kalender, Suggesties, …)
--   boundary  of de verplichte zichtbare artikelgrens aanwezig was
-- Elke AI-leader hoort dit te gebruiken (input = body, resultaat terug via
-- reassemble_article), zodat een AI-run frontmatter, kopcodes en eerder
-- gegenereerde secties per constructie nooit kan beschadigen of verwijderen.
local _TAIL_SECTION_TITLES = {
  ["Kalender"] = true,
  ["Facebook"] = true,
  ["LinkedIn"] = true,
  ["Suggesties"] = true,
  ["Editieversies"] = true,
  ["Korte versie"] = true,
  ["Dagreminder"] = true,
  ["Kranttijdsversies"] = true,
  ["Niet voor publicatie"] = true,
}

local function is_tail_section_heading(line)
  local title = vim.trim(line):match("^##%s+(.+)$")
  return title ~= nil and _TAIL_SECTION_TITLES[vim.trim(title)] == true
end

local function split_article_parts(lines)
  local fm, body_start = split_frontmatter_lines(lines)

  local rest = {}
  for i = body_start, #lines do table.insert(rest, lines[i]) end

  -- Kopregels (Fotograaf: etc.) kunnen zowel zonder als ná frontmatter staan.
  local ctrl, after_ctrl, has_boundary = extract_leading_control_lines(rest)

  local first_section = nil
  for i = 1, #after_ctrl do
    if is_tail_section_heading(after_ctrl[i]) then
      first_section = i
      break
    end
  end
  local body_end = (first_section or (#after_ctrl + 1)) - 1
  -- Neem de ---separator en lege regels vóór de eerste sectie niet mee.
  while body_end >= 1
    and (vim.trim(after_ctrl[body_end]) == "" or vim.trim(after_ctrl[body_end]) == "---") do
    body_end = body_end - 1
  end
  local body = {}
  for i = 1, body_end do table.insert(body, after_ctrl[i]) end
  local sections = {}
  if first_section then
    for i = first_section, #after_ctrl do table.insert(sections, after_ctrl[i]) end
  end
  return fm, ctrl, body, sections, has_boundary
end

-- Lees alleen het expliciete, zichtbare rubrieklabel. De client beslist niet
-- welk promptbeleid daarbij hoort; zij transporteert het label naar Python.
function M._rubric_from_controls(controls)
  for _, line in ipairs(controls or {}) do
    local key, value = vim.trim(line):match("^([%a][%a%d_]*)%s*:%s*(.-)%s*$")
    key = key and key:lower() or nil
    if (key == "rubriek" or key == "r") and value and vim.trim(value) ~= "" then
      return vim.trim(value):lower()
    end
  end
  return nil
end

-- Een import mag niet per ongeluk vrijwel onbewerkt naar Pubble. Vergelijk
-- uitsluitend de artikelbody: editiecodes, metadata, foto's, kalender- en
-- socialsecties zijn workflowdata en tellen niet als redactionele bewerking.
local SEND_SAFEGUARD_CHANGE_THRESHOLD = 0.15

local function editorial_body_text(lines)
  local _, _, body = split_article_parts(lines)
  return vim.trim(table.concat(body, "\n"))
end

local function normalized_editorial_tokens(text)
  local normalized = vim.fn.tolower(text or ""):gsub("[%c%s]+", " ")
  local tokens = {}
  for token in normalized:gmatch("%S+") do
    token = token:gsub("^%p+", ""):gsub("%p+$", "")
    if token ~= "" then table.insert(tokens, token) end
  end
  return tokens
end

local function editorial_shingles(text)
  local tokens = normalized_editorial_tokens(text)
  local width = math.min(3, #tokens)
  local shingles = {}
  if width == 0 then return shingles end
  for index = 1, #tokens - width + 1 do
    local key = table.concat(tokens, "\31", index, index + width - 1)
    shingles[key] = (shingles[key] or 0) + 1
  end
  return shingles
end

local function substantially_changed_since_import(original, current)
  local before = editorial_shingles(original)
  local after = editorial_shingles(current)
  local intersection = 0
  local union = 0
  local seen = {}
  for shingle, before_count in pairs(before) do
    local after_count = after[shingle] or 0
    intersection = intersection + math.min(before_count, after_count)
    union = union + math.max(before_count, after_count)
    seen[shingle] = true
  end
  for shingle, after_count in pairs(after) do
    if not seen[shingle] then union = union + after_count end
  end
  if union == 0 then return false end
  local changed = union - intersection
  local required = math.max(3, math.ceil(union * SEND_SAFEGUARD_CHANGE_THRESHOLD))
  return changed >= required
end

local function capture_import_baseline(buf)
  if not vim.api.nvim_buf_is_valid(buf)
      or type(vim.b[buf].send_import_body) == "string" then
    return
  end
  vim.b[buf].send_import_body = editorial_body_text(
    vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  )
  vim.b[buf].send_ai_rewrite_completed = false
  vim.b[buf].send_ai_neutrality_body_hash = nil
  vim.b[buf].send_safeguard_approved_body = nil
end

local function mark_ai_rewrite_completed(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].send_ai_rewrite_completed = true
  vim.b[buf].send_ai_neutrality_body_hash = nil
  vim.b[buf].send_safeguard_approved_body = nil
end

local function mark_ai_neutrality_completed(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  lines = lines or vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.b[buf].send_ai_neutrality_body_hash = vim.fn.sha256(editorial_body_text(lines))
  vim.b[buf].send_safeguard_approved_body = nil
end

local function send_safeguard_reason(buf, lines)
  -- Kopij uit een rubriektemplate is bewust aangeleverd: een raadspraat, een
  -- Kamper Kiek, een eregalerij. De waarborg vergelijkt de tekst met wat er bij
  -- import binnenkwam en klaagt als die nauwelijks afwijkt; bij templatekopij
  -- zegt dat niets, want de tekst hóórt te zijn wat de auteur aanleverde.
  local template = vim.b[buf].krant_template
  if type(template) == "string" and vim.trim(template) ~= "" then return nil end

  -- Een column is bewust auteurskopij en hoeft niet door AI of een
  -- verschilheuristiek te worden gelegitimeerd. De rubriekmarkering is het
  -- bestaande, expliciete contract dat alle columntemplates al zetten; zij
  -- werkt ook wanneer de rubriek met de hand is getypt.
  local _, controls = split_article_parts(lines)
  for _, line in ipairs(controls) do
    local key, value = vim.trim(line):match("^([%a][%a%d_]*)%s*:%s*(.-)%s*$")
    key = key and key:lower() or nil
    if (key == "rubriek" or key == "r")
        and value and value:lower() == "column" then
      return nil
    end
  end

  -- De gedeelde bron blijft bij varianten bewust ongeredigeerd. De echte
  -- publicatieteksten zijn expliciet gereviewd; Python valideert hun hashes
  -- opnieuw vóór publicatie, ook als deze afgeleide clientcache verouderd is.
  if vim.b[buf].edition_workspace_ready == true then
    for _, line in ipairs(lines) do
      if vim.trim(line) == "## Editieversies" then return nil end
    end
  end
  local imported = vim.b[buf].send_import_body
  if type(imported) ~= "string" then return nil end

  local current = editorial_body_text(lines)
  local current_hash = vim.fn.sha256(current)
  if vim.b[buf].send_safeguard_approved_body == current_hash then return nil end

  local neutrality_hash = vim.b[buf].send_ai_neutrality_body_hash
  if type(neutrality_hash) == "string" and neutrality_hash == current_hash then
    return nil
  end

  local rewritten = vim.b[buf].send_ai_rewrite_completed == true
  local changed = substantially_changed_since_import(imported, current)
  -- De safeguard beschermt tegen vrijwel ongeredigeerd doorplaatsen, niet
  -- tegen handmatig redigeren. Een aantoonbaar substantiële bodywijziging is
  -- daarom zelfstandig voldoende; AI is geen publicatievoorwaarde.
  if changed then return nil end
  if type(neutrality_hash) == "string" then
    return "De artikeltekst is na de journalistieke neutraliteitscontrole weer "
      .. "gewijzigd en wijkt nog nauwelijks af van de oorspronkelijke import."
  end
  if not rewritten and not changed then
    return "Deze geïmporteerde artikeltekst is niet volledig door AI herschreven "
      .. "en wijkt nog nauwelijks af van de import."
  end
  return "De AI-herschrijving is voltooid, maar de artikeltekst wijkt volgens "
    .. "de tekstvergelijking nog nauwelijks af van de import."
end

M._send_safeguard_confirm = function(reason)
  return require('user_dialog').confirm(
    "Extra verzendcontrole\n\n" .. reason .. "\n\nToch publiceren?",
    "&Ja\n&Nee",
    2
  )
end

local function confirm_send_safeguard(buf, lines)
  local reason = send_safeguard_reason(buf, lines)
  if not reason then return true end
  if M._send_safeguard_confirm(reason) ~= 1 then
    notify_workflow("Verzending geannuleerd; controleer of herschrijf de artikeltekst.")
    return false
  end
  vim.b[buf].send_safeguard_approved_body = vim.fn.sha256(editorial_body_text(lines))
  return true
end

-- Inspecteerbare testpunten; de productieflow gebruikt exact dezelfde logica.
M._editorial_body_text = editorial_body_text
M._substantially_changed_since_import = substantially_changed_since_import
M._capture_import_baseline = capture_import_baseline
M._mark_ai_rewrite_completed = mark_ai_rewrite_completed
M._mark_ai_neutrality_completed = mark_ai_neutrality_completed
M._send_safeguard_reason = send_safeguard_reason
M._confirm_send_safeguard = confirm_send_safeguard

-- Verwijder een eerder ## Suggesties-blok uit de staartsecties (t/m de
-- volgende ## kop of het einde) — tekstcheck levert verse suggesties.
local function drop_suggestions_block(sections)
  local result, i = {}, 1
  while i <= #sections do
    if sections[i]:match("^## Suggesties%s*$") then
      i = i + 1
      while i <= #sections and not sections[i]:match("^## ") do i = i + 1 end
    else
      table.insert(result, sections[i])
      i = i + 1
    end
  end
  while #result > 0 and (vim.trim(result[#result]) == "" or vim.trim(result[#result]) == "---") do
    table.remove(result)
  end
  return result
end

-- De Python-import citeert bronregels met >, dus bronkopjes zijn geen
-- werksecties. Houd deze beschermde UI-sectie achter alle gegenereerde blokken.
local function separate_note_lines(sections)
  local regular, notes, in_notes = {}, {}, false
  for _, line in ipairs(sections) do
    if line:match("^## Niet voor publicatie%s*$") then
      in_notes = true
    elseif line:match("^## %S") then
      in_notes = false
    end
    table.insert(in_notes and notes or regular, line)
  end
  return regular, notes
end

local function without_notes_text(lines)
  local regular = separate_note_lines(lines)
  return table.concat(regular, "\n")
end

local function notes_last(sections)
  local regular, notes = separate_note_lines(sections)
  if #notes > 0 then
    while #regular > 0 and (vim.trim(regular[#regular]) == ""
      or vim.trim(regular[#regular]) == "---") do table.remove(regular) end
    if #regular > 0 then table.insert(regular, "") end
    for _, line in ipairs(notes) do table.insert(regular, line) end
  end
  return regular
end

local function reassemble_article(fm, ctrl, body, sections, has_boundary)
  sections = notes_last(sections)
  local out = {}
  for _, l in ipairs(fm) do table.insert(out, l) end
  -- Presentatie: de bestaande guard blijft direct bij de verborgen gegevens,
  -- ook wanneer een editie- of fotoactie de zichtbare controleregels herordent.
  if #fm > 0 then
    for _, l in ipairs(ctrl) do if l == 'doublures: beoordeeld' then table.insert(out, l) end end
  end
  if #fm > 0 then table.insert(out, "") end
  local visible_ctrl = {}
  for _, l in ipairs(ctrl) do
    if #fm == 0 or l ~= 'doublures: beoordeeld' then table.insert(visible_ctrl, l) end
  end
  if has_boundary then visible_ctrl = require('article_notices').order_header(visible_ctrl) end
  for _, l in ipairs(visible_ctrl) do table.insert(out, l) end
  if #ctrl > 0 then table.insert(out, "") end
  if has_boundary then
    table.insert(out, ARTICLE_BOUNDARY)
    table.insert(out, "")
  end
  for _, l in ipairs(body) do table.insert(out, l) end
  if #sections > 0 then
    table.insert(out, "")
    table.insert(out, "---")
    table.insert(out, "")
    for _, l in ipairs(sections) do table.insert(out, l) end
  end
  return out
end

local function append_work_sections(lines, extra)
  local fm, ctrl, body, sections, boundary = split_article_parts(lines)
  local replacing = {}
  for _, line in ipairs(extra) do
    if line:match('^## ') then replacing[line] = true end
  end
  local retained, skip = {}, false
  for _, line in ipairs(sections) do
    if line:match('^## ') then skip = replacing[line] == true end
    if not skip then retained[#retained + 1] = line end
  end
  sections = retained
  table.insert(sections, "")
  for _, line in ipairs(extra) do table.insert(sections, line) end
  return reassemble_article(fm, ctrl, body, sections, boundary)
end

-- Losse globale fotometadata hoort bij de beschermde controleregels, nooit bij
-- de artikeltekst. De AI kan zowel credit als bijschrift uit de bron halen;
-- herken alleen volledige zelfstandige regels en normaliseer hun labels.
-- Labelvocabulaire gelijk aan photo_credit (Python). De Lua-matcher pakt
-- alleen losse woorden (`^([%a]+):`), dus meerwoord-/apostroflabels als
-- "beeld en tekst" en "foto's" vallen hier bewust buiten.
local _media_control_kinds = {
  b = "caption",
  bijschrift = "caption",
  fotobijschrift = "caption",
  onderschrift = "caption",
  c = "photographer",
  credit = "photographer",
  foto = "photographer",
  fotograaf = "photographer",
  fotografie = "photographer",
  fotocredit = "photographer",
  fotorechten = "photographer",
  beeld = "photographer",
}

local function extract_media_controls(body)
  local cleaned = {}
  local media = {}

  for _, line in ipairs(body) do
    local key, value = vim.trim(line):match("^([%a]+)%s*:%s*(.-)%s*$")
    local kind = key and _media_control_kinds[key:lower()] or nil
    if key and key:lower() == 'beeld' and value:match('^%[Archieffoto') then kind = nil end
    if kind and value ~= "" then
      if not media[kind] then
        if kind == "caption" then
          media[kind] = "Bijschrift: " .. value
        else
          value = value:gsub("^[Ff][Oo][Tt][Oo]%s*:%s*", "")
          media[kind] = "Foto: " .. value
        end
      end
    else
      table.insert(cleaned, line)
    end
  end

  while #cleaned > 0 and vim.trim(cleaned[1]) == "" do table.remove(cleaned, 1) end
  while #cleaned > 0 and vim.trim(cleaned[#cleaned]) == "" do table.remove(cleaned) end
  return cleaned, media
end

local function has_media_control(ctrl, wanted_kind)
  for _, line in ipairs(ctrl) do
    local key = vim.trim(line):match("^([%a]+)%s*:")
    local image_reference = line:match('^%s*beeld%s*:%s*%[Archieffoto')
    if key and not image_reference and _media_control_kinds[key:lower()] == wanted_kind then return true end
  end
  return false
end

local function add_media_controls(ctrl, media)
  local result = {}
  for _, line in ipairs(ctrl) do table.insert(result, line) end
  -- Houd dezelfde zichtbare volgorde aan als de rewriteprompt: foto, bijschrift.
  for _, kind in ipairs({ "photographer", "caption" }) do
    if media[kind] and not has_media_control(ctrl, kind) then
      table.insert(result, media[kind])
    end
  end
  return result
end

-- Kleine inspecteerbare testpunten voor regressietests van de grenslogica.
M._extract_media_controls = extract_media_controls
M._add_media_controls = add_media_controls

local _run_articlemeta_calendar  -- forward declaration
local calendar_results_waiting_for_duplicate = {}
local _apply_articlemeta_calendar_result -- forward declaration
local _112_signal_score          -- forward declaration
local _offer_112_template        -- forward declaration
local _112_THRESHOLD = article_recognition.EMERGENCY_THRESHOLD

-- Kalender-AI mag niet starten zolang de doublurecontrole nog geen besluit
-- heeft. Automatische en handmatige verzoeken worden eenmaal onthouden en na
-- een goedgekeurde controle hervat. Bij annuleren vervalt het verzoek: dan kan
-- de redacteur later bewust opnieuw <leader>ac gebruiken.
local function defer_calendar_for_duplicate(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return false end
  if vim.b[buf].pubble_duplicate_gate_pending ~= true
      and vim.b[buf].pubble_duplicate_check_running ~= true then
    return false
  end
  local first_wait = vim.b[buf].calendar_ai_waiting_for_duplicate ~= true
  vim.b[buf].calendar_ai_waiting_for_duplicate = true
  if first_wait then
    notify_workflow(
      "Kalenderanalyse wacht op afronding van de doublurecontrole.",
      vim.log.levels.INFO, { kind = 'progress' }
    )
  end
  return true
end

M._start_calendar_analysis = function(buf, explicit_request)
  _run_articlemeta_calendar(buf, explicit_request)
end

M._resume_deferred_calendar = function(buf)
  local explicit_request = vim.b[buf].calendar_explicit_request_waiting == true
  vim.b[buf].calendar_explicit_request_waiting = nil
  M._start_calendar_analysis(buf, explicit_request)
end

local function settle_duplicate_calendar_gate(buf, approved)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].pubble_duplicate_gate_pending = false
  local waiting = vim.b[buf].calendar_ai_waiting_for_duplicate == true
  vim.b[buf].calendar_ai_waiting_for_duplicate = false
  if approved ~= true then vim.b[buf].calendar_explicit_request_waiting = nil end
  if waiting and approved == true then
    notifications.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) then M._resume_deferred_calendar(buf) end
    end)
  end
end
M._defer_calendar_for_duplicate = defer_calendar_for_duplicate

local _112_DISCLAIMER = (function()
  for _, t in ipairs(require("krant").templates) do
    if t.name == "112 nieuws" then return t.text[#t.text] end
  end
  return ""
end)()

-- Detecteer 112-templatestructuur in een lijst regels.
-- Geeft terug: prefix/titel, body_lines en heeft_disclaimer.
-- Geeft nil terug als het geen 112-template is.
local function _parse_112_template(lines)
  local first_content = nil
  for _, l in ipairs(lines) do
    if vim.trim(l) ~= "" then first_content = l; break end
  end
  if not first_content then return nil end
  local prefix, titel = first_content:match("^(112:%s*)(.-)%s*$")
  if not titel then
    prefix, titel = first_content:match("^(112%s+[^:]+:%s*)(.-)%s*$")
  end
  if not titel then return nil end
  prefix = vim.trim(prefix)

  -- Zoek de disclaimer en extraheer de body daartussen.
  local body_lines = {}
  local heeft_disclaimer = false
  local past_title = false
  local skip_blank_after_title = true
  for _, l in ipairs(lines) do
    if not past_title then
      if l == first_content then past_title = true end
    elseif l:find(_112_DISCLAIMER:sub(1, 30), 1, true) then
      heeft_disclaimer = true
      break
    elseif skip_blank_after_title and vim.trim(l) == "" then
      -- lege regels direct na de titel overslaan
    else
      skip_blank_after_title = false
      table.insert(body_lines, l)
    end
  end
  -- Trim trailing lege regels van body
  while #body_lines > 0 and vim.trim(body_lines[#body_lines]) == "" do
    table.remove(body_lines)
  end
  return {
    prefix = prefix,
    titel = titel,
    body_lines = body_lines,
    heeft_disclaimer = heeft_disclaimer,
  }
end

-- Zoekintentie is alleen actief op basis van een al genomen redactionele
-- beslissing: een 112-template/rubriek of een expliciet geaccepteerde agenda.
-- Inhoudelijke heuristieken starten SEO nooit zelfstandig.
local function rewrite_seo_context(controls, sections, is_112_template)
  if is_112_template then return "112" end
  for _, line in ipairs(controls or {}) do
    local key, value = line:match("^(%a[%a%d_]*)%s*:%s*(.-)%s*$")
    if key and key:lower() == "rubriek" and value:lower() == "112" then
      return "112"
    end
  end
  local agenda = _agenda_mode_from_lines(controls or {})
  if agenda == "off" then return nil end
  if agenda == "on" then return "evenement" end
  for _, line in ipairs(sections or {}) do
    if line:match("^## Kalender%s*$") or line:match("^#### Kalender%s*$") then
      return "evenement"
    end
  end
  return nil
end

local function append_seo_context(command, context)
  if context then vim.list_extend(command, { "--seo-context", context }) end
  return command
end

local function shell_seo_context(context)
  return context and (" --seo-context " .. vim.fn.shellescape(context)) or ""
end

M._rewrite_seo_context = rewrite_seo_context

-- ---------------------------------------------------------------------------
-- Deterministische kalenderdetectie. De centrale herkenningsmodule bezit de
-- scorelogica; ai_text voert alleen de eventuele metadata-actie uit.
-- Importvragen gebruiken de native overlay, niet de fuzzy-pickerprovider.
-- Ze vereisen een expliciet antwoord; Escape is geen afwijzing.
-- Deze synchrone compatibiliteitshooks blijven injecteerbaar in tests.
M._calendar_date_confirm = function(date_count)
  return require('user_dialog').confirm(
    table.concat({
      string.format("Tekst bevat %d verschillende datums.", date_count),
      "",
      "Bevat deze tekst evenementen voor de online agenda?",
      "Ja: het systeem kiest één item, meerdere losse items of een hoofditem met aparte programmaonderdelen.",
      "Nee: niets uit deze tekst komt in de online agenda.",
    }, "\n"),
    "&Ja — één of meer agenda-items maken\n&Nee — niets naar de online agenda",
    2, true
  )
end

M._112_confirm = function(prompt)
  return require('user_dialog').confirm(prompt, "&Ja\n&Nee", 2, true)
end

M._rubric_confirm = function(decision)
  local top = (decision or {}).candidate or ((decision or {}).candidates or {})[1]
  local label = top and top.label or "deze rubriek"
  local choice = require('user_dialog').confirm(
    string.format("Herkende rubriek: %s.\n\nKlopt dat?", label),
    "&Ja\n&Nee",
    2, true
  )
  if choice == 1 then return top end
  return nil
end

-- Compatibiliteitswrapper voor bestaande rewrite-, Facebook- en
-- voorbereidingsflows. Ook deze paden gebruiken daardoor exact de centrale
-- deterministische 112-score.
_112_signal_score = function(text)
  return article_recognition.emergency_signal_score(text)
end
M._112_signal_score = _112_signal_score

-- Bouw de zichtbare editiehulp. De SUGGESTIE-marker blijft bewust op de
-- e:-regel: door alleen dat woord te verwijderen accepteert de redacteur alle
-- codes erachter. De aparte redenregel is uitsluitend uitleg.
local function edition_control_lines(resolved)
  if type(resolved) ~= "table" then return {} end
  local detection = type(resolved.detection) == "table" and resolved.detection or {}
  -- Alleen de expliciete onzeker-situatie (geen expliciete e: én een detectie
  -- met confidence "none") gaat de suggestie-only route in: niets kiezen, alle
  -- herkende plaatsen als suggestie. In alle andere gevallen worden de
  -- meegegeven editions als keuze gerenderd (met reden).
  local uncertain = (resolved.has_explicit_editions ~= true)
    and (detection.confidence == "none")
  local confident = not uncertain

  local seen = {}
  local chosen, suggested = {}, {}
  local reason_by_code = {}

  local function add(list, code, reason)
    if type(code) == "string" and not seen[code] then
      seen[code] = true
      table.insert(list, code)
    end
    if type(code) == "string" and reason and reason ~= "" and not reason_by_code[code] then
      reason_by_code[code] = reason
    end
  end

  if confident then
    local chosen_reason = type(resolved.source) == "string" and resolved.source or nil
    for _, code in ipairs(resolved.editions or {}) do add(chosen, code, chosen_reason) end
    local sug_reasons = {}
    for _, item in ipairs(resolved.suggestion_reasons or {}) do
      if type(item.edition) == "string" and type(item.reasons) == "table" then
        sug_reasons[item.edition] = table.concat(item.reasons, ", ")
      end
    end
    for _, suggestion in ipairs(resolved.suggestions or {}) do
      for _, code in ipairs(suggestion.editions or {}) do
        add(suggested, code, sug_reasons[code])
      end
    end
  else
    -- Onzeker: geen gekozen krant; alle herkende plaatsen als suggestie met reden.
    for _, place in ipairs(resolved.places or {}) do
      local label = type(place.place) == "string" and place.place or ""
      local kind = place.kind == "province" and "provincie" or "plaatsnaam"
      local reason = label ~= "" and (kind .. " ‘" .. label .. "’") or nil
      for _, code in ipairs(place.editions or {}) do
        add(suggested, code, reason)
      end
    end
  end

  local e_line
  if #chosen > 0 then
    e_line = "e: " .. table.concat(chosen, ", ")
    if #suggested > 0 then
      e_line = e_line .. ", SUGGESTIE, " .. table.concat(suggested, ", ")
    end
  elseif #suggested > 0 then
    e_line = "e: SUGGESTIE, " .. table.concat(suggested, ", ")
  else
    return { 'e:' } -- Zichtbaar keuzevak; nooit een stille De-Brug-keuze.
  end
  local result = { e_line }

  -- Redenregel: altijd, óók voor de gekozen kranten (REDEN per editie).
  local reason_parts = {}
  for _, code in ipairs(chosen) do
    if reason_by_code[code] then
      table.insert(reason_parts, code .. " — " .. reason_by_code[code])
    end
  end
  for _, code in ipairs(suggested) do
    if reason_by_code[code] then
      table.insert(reason_parts, code .. " — " .. reason_by_code[code])
    end
  end
  if #reason_parts > 0 then
    table.insert(result, "suggestiereden: " .. table.concat(reason_parts, "; "))
  end
  return result
end
M._edition_control_lines = edition_control_lines

-- Vul (of vervang) de e:-controleregel op basis van dateline, plaatsenscan en
-- eigen onderwerp-koppelingen.
-- Draait direct na het herschrijven (<leader>ar) — dan is er een dateline en
-- een redelijk complete tekst. De regel wordt: `e: <kranten>, SUGGESTIE,
-- <suggesties>`. pubble-send negeert bij het versturen alles vanaf SUGGESTIE,
-- dus een suggestie gaat pas mee als de gebruiker die vóór SUGGESTIE zet.
-- Puur een hulpje: bij een fout stil overslaan, nooit de herschrijving breken.
local function fill_editions_line(buf, content, done)
  local tmp = vim.fn.tempname() .. ".md"
  vim.fn.writefile(vim.split(content, "\n", { plain = true }), tmp)
  local job = start_buffer_job(buf, 'Artikel · Edities invullen')
  workflow_system(
    { pubble_send, tmp, "--resolve-editions", "--require-article-boundary" },
    { text = true },
    function(res)
    notifications.schedule(function()
      local function complete(ok)
        finish_buffer_job(job)
        if done then done(ok) end
      end
      vim.fn.delete(tmp)
      local ok, r = pcall(vim.fn.json_decode, res.stdout or "")
      if res.code ~= 0 or not ok or type(r) ~= "table" or type(r.editions) ~= "table" then
        complete(false)
        return
      end

      local edition_lines = edition_control_lines(r)
      if #edition_lines == 0 then
        complete(false)
        return
      end

      -- Geen betrouwbare editie herkend → niets automatisch gekozen; de e:-regel
      -- bevat alleen suggesties (achter SUGGESTIE). Waarschuw expliciet, want
      -- zonder een krant vóór SUGGESTIE gaat er niets de krant/site op.
      if type(r.source) == "string" and r.source:match("^standaard") then
        notify_workflow(
          "LET OP: geen editie herkend — niets automatisch gekozen. Zet een krant "
            .. "vóór SUGGESTIE (of pas e: aan) om te plaatsen.",
          vim.log.levels.WARN
        )
      end

      -- Bestaande e:/editie:-regel vervangen, anders bovenaan de controleregels.
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)

      local new_ctrl = {}
      for _, line in ipairs(edition_lines) do table.insert(new_ctrl, line) end
      for _, l in ipairs(ctrl) do
        local key = vim.trim(l):match("^([%a][%a%d_]*)%s*:")
        if not (key and (
          key:lower() == "e"
          or key:lower() == "editie"
          or key:lower() == "suggestiereden"
        )) then
          table.insert(new_ctrl, l)
        end
      end

      local out = reassemble_article(fm, new_ctrl, body, sections, has_boundary)

      -- Zet meteen het juiste redactie-mailadres voor de primaire editie
      -- (deterministisch, geen AI): net zo automatisch als de dateline zelf.
      -- Zo staat er onder een 112-/column-artikel voor Steenwijk direct
      -- redactiedekop@… i.p.v. de De Brug-default. De web-omzetting naar
      -- "via de knoppen hieronder" blijft een verzendstap.
      local primary = r.editions[1]
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
      if primary then
        apply_document_command(buf, { redactie_adres, '--editie', primary }, complete, 'Artikel · Redactieadres')
      else complete(true) end
    end)
    end,
    'Artikel · Edities bepalen',
    buf
  )
end

local function same_edition_codes(left, right)
  if type(left) ~= "table" or type(right) ~= "table" or #left ~= #right then
    return false
  end
  for index, code in ipairs(left) do
    if code ~= right[index] then return false end
  end
  return true
end

local function edition_names(codes, names)
  local labels = {}
  local fallback = {
    B = "De Brug",
    SW = "De Swollenaer",
    ST = "De Stadskoerier",
    Z = "Zeewolde Actueel",
    D = "De Drontenaar",
    K = "Nieuwsbode de Kop",
  }
  for index, code in ipairs(codes or {}) do
    table.insert(labels, (names and names[index]) or fallback[code] or code)
  end
  return table.concat(labels, " + ")
end

M._duplicate_stage_runner = function(command, callback, options)
  pubble_duplicates.check(command, callback, options)
end

-- Eén buffercontrole wordt zo vroeg mogelijk aangeboden na editieresolutie.
-- Alleen Python bepaalt of het branchbeleid een netwerkcontrole vereist.
-- Import, herschrijven en verzenden gebruiken
-- dezelfde runner en dezelfde bufferstate; alleen een werkelijk afgeronde
-- controle wordt onthouden. Python beperkt de zoeksites tot de gekozen en
-- zichtbaar voorgestelde kranten, los van publicatierechten.
-- De controle wordt onthouden voor de exact beoordeelde artikeltekst. Een door
-- Texttools zelf uitgevoerde volledige AI-herschrijving erft dat akkoord als
-- dezelfde edities gekozen blijven: het nieuwsfeit komt uit die gecontroleerde
-- bron en een tweede vraag zou steeds dezelfde redactionele beslissing vragen.
-- Een handmatige inhoudswijziging of nieuwe editieomvang erft niets en wordt
-- vóór publicatie opnieuw gecontroleerd.
function M._duplicate_scope_hint(lines)
  local _, controls = split_article_parts(lines)
  for _, line in ipairs(controls) do
    local key = vim.trim(line):match('^([%a]+)%s*:')
    if key and (key:lower() == 'e' or key:lower() == 'editie') then return vim.trim(line) end
  end
  return ''
end

function M._web_duplicate_review_status(buf)
  local checked = vim.b[buf].pubble_duplicate_checked_body
  if type(checked) ~= "string" then return 'no_completed_review' end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local scope = vim.b[buf].pubble_duplicate_checked_scope
  if checked ~= editorial_body_text(lines) then return 'article_changed' end
  if scope ~= nil and scope ~= M._duplicate_scope_hint(lines) then return 'edition_control_changed' end
  return 'current_review'
end

local function duplicate_check_is_current(buf)
  return M._web_duplicate_review_status(buf) == 'current_review'
end

M._duplicate_check_is_current = duplicate_check_is_current

-- Een afgeronde controle mag een door Texttools zelf herschreven versie volgen:
-- het nieuwsfeit en de gekozen doelgroep zijn al beoordeeld. Handmatige
-- inhoudswijzigingen erven niets, omdat de gecontroleerde bronbody dan niet
-- meer exact overeenkomt. De editiecodes voorkomen hergebruik voor nieuwe
-- publicatiedoelen; oudere buffers zonder die codes vallen veilig terug op de
-- zichtbare e:-scope.
local function duplicate_review_snapshot(buf, source_lines)
  if not vim.api.nvim_buf_is_valid(buf) then return nil end
  local checked = vim.b[buf].pubble_duplicate_checked_body
  if type(checked) ~= 'string' or checked ~= editorial_body_text(source_lines) then return nil end
  local scope = vim.b[buf].pubble_duplicate_checked_scope
  local source_scope = M._duplicate_scope_hint(source_lines)
  if scope ~= nil and scope ~= source_scope then return nil end
  local editions = vim.b[buf].pubble_duplicate_checked_editions
  return {
    body = checked,
    scope = source_scope,
    editions = type(editions) == 'table' and vim.deepcopy(editions) or nil,
  }
end
M._duplicate_review_snapshot = duplicate_review_snapshot

local function inherit_duplicate_review(buf, review, codes, rewritten_body)
  if type(review) ~= 'table' or not vim.api.nvim_buf_is_valid(buf) then return false, 'no_current_source_review' end
  if vim.b[buf].pubble_duplicate_checked_body ~= review.body then return false, 'source_review_changed' end
  if review.editions ~= nil and not vim.deep_equal(review.editions, codes) then return false, 'editions_changed' end
  local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local current_body = editorial_body_text(current_lines)
  if rewritten_body ~= nil and current_body ~= rewritten_body then return false, 'rewritten_body_changed' end
  if review.scope ~= M._duplicate_scope_hint(current_lines) then return false, 'edition_control_changed' end
  vim.b[buf].pubble_duplicate_checked_body = current_body
  vim.b[buf].pubble_duplicate_checked_scope = review.scope
  vim.b[buf].pubble_duplicate_checked_editions = vim.deepcopy(codes or {})
  return true, 'review_matches'
end
M._inherit_duplicate_review = inherit_duplicate_review

-- Markeer de huidige artikeltekst als gecontroleerd. Bedoeld voor tests die een
-- latere fase willen bereiken zonder de controle zelf na te spelen.
M._mark_duplicate_check_done = function(buf, codes)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].pubble_duplicate_checked_body =
    editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  vim.b[buf].pubble_duplicate_checked_scope = M._duplicate_scope_hint(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  vim.b[buf].pubble_duplicate_checked_editions = type(codes) == 'table' and vim.deepcopy(codes) or nil
end

local function ignored_duplicate_keys(buf)
  local stored = vim.b[buf].pubble_duplicate_ignored_keys
  if type(stored) ~= "table" then return {} end
  local keys, seen = {}, {}
  for _, value in ipairs(stored) do
    local key = vim.trim(tostring(value or ""))
    if key ~= "" and not seen[key] then
      seen[key] = true
      table.insert(keys, key)
    end
  end
  table.sort(keys)
  return keys
end
M._ignored_duplicate_keys = ignored_duplicate_keys

-- Vergelijk de scanmomentopname voor cache/publicatie, niet om een leesvenster
-- af te breken. Een parallelle social is geen wijziging van artikel/Kalender.
function M._duplicate_review_revision(lines)
  local fm, controls, body, sections = split_article_parts(require('article_notices').content_lines(lines))
  local calendar, inside = {}, false
  for _, line in ipairs(sections) do
    if line:match('^## %S') then inside = vim.trim(line) == '## Kalender' end
    if inside then calendar[#calendar + 1] = line end
  end
  while #calendar > 0 and (vim.trim(calendar[#calendar]) == '' or vim.trim(calendar[#calendar]) == '---') do
    table.remove(calendar)
  end
  return { fm, controls, body, calendar }
end

function M._duplicate_editing_revision(buf, codes)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return { editions = table.concat(codes, ','), body = editorial_body_text(lines),
    scope = M._duplicate_scope_hint(lines),
    calendar = M._duplicate_review_revision(lines)[4] }
end

local function remember_ignored_duplicates(buf, data)
  if type(data) ~= "table" or type(data.candidates) ~= "table" then return end
  local keys = ignored_duplicate_keys(buf)
  local seen = {}
  for _, key in ipairs(keys) do seen[key] = true end
  for _, candidate in ipairs(data.candidates) do
    local key = type(candidate) == "table" and candidate.kind ~= 'agenda'
      and vim.trim(tostring(candidate.key or "")) or ""
    if key ~= "" and not seen[key] then
      seen[key] = true
      table.insert(keys, key)
    end
  end
  table.sort(keys)
  vim.b[buf].pubble_duplicate_ignored_keys = keys
end
M._remember_ignored_duplicates = remember_ignored_duplicates

M._pending_duplicate_rewrites = {}
M._pending_duplicate_neutralizations = {}

local function check_duplicate_stage(buf, codes, stage, done, existing_file, review_agenda, without_calendar)
  if not vim.api.nvim_buf_is_valid(buf) then
    if done then done(false) end
    return
  end
  local no_editions = type(codes) ~= "table" or #codes == 0
  if no_editions
      or (stage ~= 'verzenden' and vim.deep_equal(vim.b[buf].pubble_duplicate_editing_review,
        M._duplicate_editing_revision(buf, codes)))
      or (duplicate_check_is_current(buf) and (not review_agenda or M._agenda_duplicate_is_current(buf, codes))) then
    workflow_log.diagnostic(buf, 'Doublurecontrole · Vervolg', {
      status = no_editions and 'skipped' or 'reused',
      reason = no_editions and 'no_editions' or 'current_review', request_mode = stage,
    })
    settle_duplicate_calendar_gate(buf, true)
    if done then done(true) end
    return
  end
  vim.b[buf].pubble_duplicate_gate_pending = true
  if vim.b[buf].pubble_duplicate_check_running == true then
    workflow_log.diagnostic(buf, 'Doublurecontrole · Vervolg', {
      status = 'skipped', reason = 'already_running', request_mode = stage,
    })
    if done then done(false) end
    return
  end

  local temporary = existing_file == nil
  local file = existing_file or (vim.fn.tempname() .. ".md")
  local snapshot = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local checked_body = editorial_body_text(snapshot)
  local accepted_snapshot = snapshot
  local selection_transition = false
  local function same_source()
    if not vim.api.nvim_buf_is_valid(buf) then return false end
    local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    return vim.deep_equal(M._duplicate_review_revision(accepted_snapshot), M._duplicate_review_revision(current))
  end
  -- Een scan is een leesactie op een momentopname, geen schrijfactie op de body.
  -- Laat de scan/beoordeling afronden terwijl de redacteur verder typt.
  local function is_current() return vim.api.nvim_buf_is_valid(buf) end
  if temporary then
    if vim.fn.writefile(snapshot, file) ~= 0 then
      notify_workflow("Doublurecontrole kon geen tijdelijk artikel maken.", vim.log.levels.WARN)
      settle_duplicate_calendar_gate(buf, false)
      if done then done(false) end
      return
    end
  end

  vim.b[buf].pubble_duplicate_check_running = true
  local job = start_buffer_job(buf, 'Artikel · Doublures controleren')
  local early = stage ~= "verzenden"
  local command = {
    pubble_duplicates_command,
    file,
    "--json",
    "--editions",
    table.concat(codes, ","),
    '--with-agenda',
  }
  if stage == 'hercontroleren' then table.insert(command, '--review-all') end
  local web_status = stage == 'hercontroleren' and 'manual_recheck' or M._web_duplicate_review_status(buf)
  local skip_web = web_status == 'current_review'
  if skip_web then table.insert(command, '--skip-web') end
  workflow_log.diagnostic(buf, 'Doublurecontrole · Web', {
    status = skip_web and 'reused' or 'checking', reason = web_status, request_mode = stage,
  })
  if existing_file or without_calendar then table.insert(command, '--skip-agenda') end
  for _, key in ipairs(stage ~= 'hercontroleren' and ignored_duplicate_keys(buf) or {}) do
    table.insert(command, "--ignore-key")
    table.insert(command, key)
  end
  local settled = false
  local function complete(approved, data)
      if settled then return end
      settled = true
      if temporary then vim.fn.delete(file) end
      local unchanged = same_source()
      if not is_current() then
        approved, data = false, nil
      end
      local continue_editing = early and is_current() and not (data and data.article_duplicate)
      local editing_only = early and type(data) == 'table' and data.editing_only == true
      if vim.api.nvim_buf_is_valid(buf) then
        vim.b[buf].pubble_duplicate_check_running = false
        if not unchanged then vim.b[buf].send_requested = false end
        if not approved and not continue_editing then vim.b[buf].send_requested = false end
        if type(data) == 'table' and data.combined then
          if data.agenda_decision == 'skip' and unchanged then
            vim.b[buf].agenda_duplicate_rejected = true
            M.reject_calendar(buf, 'Agenda overgeslagen voor dit artikel. Web en krant gaan door.')
          elseif not approved then
            if data.review_version == 1 then M._cancel_calendar_preparation(buf) end
            for _, candidate in ipairs(data.candidates or {}) do
              if candidate.kind == 'agenda' then M._cancel_calendar_preparation(buf); break end
            end
          end
          local agenda = data.checks and data.checks.agenda
          if approved and agenda and agenda.complete and agenda.requested and agenda.performed == true
              and (unchanged or data.selection_applied == true) then
            -- Python revalidates the event signature before reuse; applying
            -- review metadata itself must not discard the completed check.
            require('agenda_checkpoint').remember(buf, agenda)
          end
          if unchanged and approved and agenda and agenda.complete and agenda.requested and agenda.performed == true then
            vim.b[buf].agenda_duplicate_checked_fingerprint = M._agenda_duplicate_fingerprint(
              vim.api.nvim_buf_get_lines(buf, 0, -1, false), codes)
            vim.b[buf].agenda_duplicate_editions = codes
            vim.b[buf].agenda_duplicate_check_source = agenda.bron
            vim.b[buf].agenda_review_cancelled = false
          end
        end
        if (approved and editing_only) or (continue_editing and not unchanged) then
          -- Voorkom dezelfde vroege vraag opnieuw bij ar na import. Dit
          -- bewerkingsakkoord wordt nooit door de verzendpoort gebruikt.
          vim.b[buf].pubble_duplicate_editing_review = M._duplicate_editing_revision(buf, codes)
        end
        if unchanged and approved and not editing_only and not (data and data.selection_applied) then remember_ignored_duplicates(buf, data) end
        local web = type(data) == 'table' and data.checks and data.checks.web
        if approved and not editing_only and type(data) == "table" and ((web and web.complete and web.requested and web.performed ~= false)
            or (not data.combined and data.performed ~= false)) then
          -- Alleen de werkelijk doorzochte tekst krijgt deze markering.
          vim.b[buf].pubble_duplicate_checked_body = checked_body
          vim.b[buf].pubble_duplicate_checked_scope = M._duplicate_scope_hint(accepted_snapshot)
          vim.b[buf].pubble_duplicate_checked_editions = vim.deepcopy(codes)
        end
        settle_duplicate_calendar_gate(buf, approved == true or continue_editing)
      end
      finish_buffer_job(job)
      local neutralize = M._pending_duplicate_neutralizations[buf]
      M._pending_duplicate_neutralizations[buf] = nil
      if neutralize and approved and not (data and data.article_duplicate) then
        vim.schedule(neutralize)
      end
      if data and data.article_duplicate then
        workflow_log.decision(buf, 'Doublurecontrole · Beoordeling', 'wel_doublure', codes)
        workflow_log.diagnostic(buf, 'Doublurecontrole · Vervolg', {
          status = 'stopped', reason = 'article_marked_duplicate', request_mode = stage,
        })
        M._pending_duplicate_rewrites[buf] = nil
        notify_workflow('Artikelactie gestopt: als doublure beoordeeld.', vim.log.levels.INFO, { buf = buf })
        if done then done(false) end
        return
      end
      if not early and not unchanged and is_current() then
        -- Niet de controle afbreken, maar nooit een oud verzendsnapshot
        -- publiceren terwijl de gebruiker inmiddels een nieuw artikel heeft.
        vim.b[buf].send_requested = false
        notify_workflow('Doublurecontrole afgerond. Je wijzigingen zijn behouden; druk opnieuw <leader>aw om de actuele tekst te verzenden.',
          vim.log.levels.INFO, { buf = buf })
        workflow_log.diagnostic(buf, 'Doublurecontrole · Vervolg', {
          status = 'stopped', reason = 'source_changed', request_mode = stage,
        })
        if done then done(false) end
        return
      end
      -- aw already expresses publication intent. Only its own safely applied
      -- review metadata may advance the revision; real edits still stop it.
      local proceed = (approved == true or continue_editing)
        and not (not early and data and data.selection_applied and not selection_transition)
      if data and data.selection_applied then
        workflow_log.decision(buf, 'Doublurecontrole · Beoordeling', 'keuzes_opgeslagen', codes)
      end
      workflow_log.diagnostic(buf, 'Doublurecontrole · Vervolg', {
        status = proceed and (early and 'continue_editing' or 'continue_send') or 'stopped',
        reason = selection_transition and 'review_metadata_applied'
          or approved == true and 'check_approved' or data and 'review_closed' or 'no_result',
        request_mode = stage,
      })
      if done then done(proceed) end
      local waiting = M._pending_duplicate_rewrites[buf]
      M._pending_duplicate_rewrites[buf] = nil
      if waiting and vim.api.nvim_buf_is_valid(buf) then
        if approved == true then
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(buf)
                and vim.b[buf].editorial_rewrite_generation == waiting.generation then
              vim.api.nvim_buf_call(buf, function() M.rewrite_article_buffer(waiting.force_general) end)
            end
          end)
        else
          notify_workflow('Herschrijven niet gestart: de doublurecontrole is niet afgerond. Probeer opnieuw met <leader>ar.',
            vim.log.levels.WARN, { buf = buf })
        end
      end
  end
  local started = pcall(M._duplicate_stage_runner,
    command, complete,
    {
      is_current = is_current,
      selection_review = true,
      simple_review = stage ~= 'hercontroleren',
      continue_send = not early,
      show_saved = stage == 'hercontroleren',
      on_apply = function(report, selections, applied)
        if not is_current() then applied(false); return end
        require('duplicate_review').apply(buf, report, selections, function(ok, transition)
          if ok and transition and transition.review_current and transition.before and transition.after
              and (vim.deep_equal(M._duplicate_review_revision(accepted_snapshot),
                M._duplicate_review_revision(transition.before.lines))
                or (early and editorial_body_text(transition.before.lines) == checked_body
                  and M._duplicate_scope_hint(transition.before.lines) == M._duplicate_scope_hint(accepted_snapshot))) then
            accepted_snapshot = transition.after.lines
            checked_body = editorial_body_text(accepted_snapshot)
            selection_transition = true
            if M._duplicate_scope_hint(transition.before.lines) ~= M._duplicate_scope_hint(transition.after.lines) then
              -- Excluding/restoring an edition changes its planning targets.
              -- Resolve those afresh, while retaining the completed review.
              vim.b[buf].publication_review_state = nil
              vim.b[buf].event_review_state = nil
            end
          end
          if ok then vim.b[buf].send_requested = false end
          applied(ok)
        end, table.concat(snapshot, '\n'), true)
      end,
      on_mark = function(candidate, marked)
        if candidate.kind == 'agenda' then
          if not is_current() then marked(false); return end
          require('duplicate_review').mark_agenda(candidate.review_key, marked, buf)
          return
        end
        if same_source() then remember_ignored_duplicates(buf, { candidates = { candidate } }) end
        marked(is_current())
      end,
      automatic = early,
      approve_label = early and "doorgaan met bewerken" or "toch verzenden",
      reject_label = early and 'Verder bewerken zonder agendabericht'
        or 'Geen agenda publiceren; webtreffers blijven beoordelen',
      reject_finishes_review = early,
      cancel_label = early and 'Sluiten en doorgaan met bewerken' or 'Keuzes bewaren en doorgaan met verzenden',
      failure_continue_label = early
          and "Doorgaan; later opnieuw controleren"
        or "Toch verzenden",
      buf = buf,
    }
  )
  if not started and not settled then
    notify_workflow('Doublurecontrole kon niet starten; er wordt niets verzonden.', vim.log.levels.ERROR)
    complete(false, nil)
  end
end
M._check_duplicate_stage = check_duplicate_stage

-- De gecombineerde controle behandelt ook de agenda. Als het kalenderblok
-- nog ontbreekt, controleert write_calendar_section het uitgewerkte voorstel.
local function check_import_duplicates(buf, codes, complete)
  check_duplicate_stage(buf, codes, "importeren", function(approved)
    if approved and vim.api.nvim_buf_is_valid(buf) then
      vim.b[buf].agenda_duplicate_editions = codes
    end
    complete(approved == true)
  end)
end

local function buffer_has_edition_control(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local _, controls = split_article_parts(lines)
  for _, line in ipairs(controls) do
    local key, value = vim.trim(line):match("^([%a][%a%d_]*)%s*:%s*(.*)$")
    if key and value ~= '' and (key:lower() == "e" or key:lower() == "editie") then
      return true
    end
  end
  return false
end

local function replace_edition_control_lines(buf, edition_lines)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, controls, body, sections, has_boundary = split_article_parts(lines)
  local new_controls = {}
  local other_controls = {}
  local duplicate_suffix
  for _, line in ipairs(controls) do
    local control = vim.trim(line):lower()
    local key = control:match("^([%a][%a%d_]*)%s*:")
    if key == "fotocode" or control:match("^f[1-9][0-9]*f$") then
      table.insert(new_controls, line)
    elseif key == "e" or key == "editie" then
      if control:match("^e:") or control:match("^editie:") then
        duplicate_suffix = line:match('%f[%a]DOUBLURE%f[%A].*$') or duplicate_suffix
      end
    elseif key ~= "suggestiereden" then
      table.insert(other_controls, line)
    end
  end
  for _, line in ipairs(edition_lines or {}) do
    if duplicate_suffix and line:match('^e:') and not line:find('DOUBLURE', 1, true) then
      line = line:gsub('[, ]*$', '') .. ', ' .. duplicate_suffix
    end
    table.insert(new_controls, line)
  end
  vim.list_extend(new_controls, other_controls)
  vim.api.nvim_buf_set_lines(
    buf, 0, -1, false,
    reassemble_article(fm, new_controls, body, sections, has_boundary)
  )
  return true
end

local function set_edition_codes(buf, codes)
  if type(codes) ~= "table" or #codes == 0 then return false end
  return replace_edition_control_lines(buf, { "e: " .. table.concat(codes, ", ") })
end

local function set_priority_control(buf, priority)
  if not vim.api.nvim_buf_is_valid(buf) or not tonumber(priority) then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, controls, body, sections, has_boundary = split_article_parts(lines)
  local new_controls = { "prio: " .. tostring(priority) }
  for _, line in ipairs(controls) do
    local key = vim.trim(line):match("^([%a][%a%d_]*)%s*:")
    key = key and key:lower() or nil
    if key ~= "p" and key ~= "prio" then table.insert(new_controls, line) end
  end
  vim.api.nvim_buf_set_lines(
    buf, 0, -1, false,
    reassemble_article(fm, new_controls, body, sections, has_boundary)
  )
  return true
end
M._set_priority_control = set_priority_control

function M._review_working_title_period(buf, period, done)
  local revision = require('buffer_revision').capture(buf)
  local choices = {
    { key = "opening", label = "Vóór de opening (" .. period.start_date .. ")" },
    { key = "looptijd", label = "Tijdens de looptijd (t/m " .. period.end_date .. ")" },
  }
  require('user_dialog').select(choices, {
    prompt = "Welke datum bepaalt de uiterste krantweek?",
    source_buf = buf,
    format_item = function(choice) return choice.label end,
  }, function(choice)
    if not choice or not require('buffer_revision').matches(buf, revision) then
      done(false)
      return
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local fm, controls, body, sections, has_boundary = split_article_parts(lines)
    local new_controls = { "plaatsingsgrens: " .. choice.key }
    for _, line in ipairs(controls) do
      if not vim.trim(line):lower():match("^plaatsingsgrens%s*:") then table.insert(new_controls, line) end
    end
    vim.api.nvim_buf_set_lines(
      buf, 0, -1, false, reassemble_article(fm, new_controls, body, sections, has_boundary)
    )
    done(true)
  end)
end

--- Vat "B 22-09, SW 22-09, ST 22-09, Z 23-09" samen tot "B, SW, ST 22-09 · Z 23-09".
---
--- De datums stonden in de promptregel van de planningsdialoog, samen met de
--- titel en de krantprioriteit. Dat werd 146 tekens en een keuzevenster toont er
--- ongeveer 76: juist de datums vielen weg, terwijl de keuzeregels ze ook niet
--- noemden. Je koos dus blind. Ze horen in het label zelf, want dat overleeft
--- iedere weergave.
local function summarise_publication_dates(summary)
  local order, editions_by_date = {}, {}
  for _, entry in ipairs(summary or {}) do
    local code, date_label = entry:match("^(%S+)%s+(.+)$")
    if code and date_label then
      if not editions_by_date[date_label] then
        editions_by_date[date_label] = {}
        table.insert(order, date_label)
      end
      table.insert(editions_by_date[date_label], code)
    end
  end
  if #order == 0 then return nil end
  if #order == 1 then return order[1] end

  local parts = {}
  for _, date_label in ipairs(order) do
    table.insert(parts, table.concat(editions_by_date[date_label], ", ") .. " " .. date_label)
  end
  local joined = table.concat(parts, " · ")
  -- De ruimte die overblijft naast het langste keuzelabel ("Aanbevolen datums
  -- accepteren — ", 31 tekens) binnen een venster van ongeveer 76. Wordt het
  -- langer, dan alleen het bereik; de volledige uitsplitsing komt dan onder de
  -- titel te staan.
  if #joined > 44 then
    return order[1] .. " t/m " .. order[#order] .. ", per editie verschillend"
  end
  return joined
end
M._summarise_publication_dates = summarise_publication_dates

local function priority_message(resolved)
  local priority = type(resolved) == "table" and resolved.priority or nil
  if type(priority) ~= "table" or tonumber(priority.value) == nil then return nil end
  local reason = type(priority.reason) == "string" and priority.reason or "automatisch bepaald"
  return "Krantprioriteit " .. tostring(priority.value) .. " — " .. reason
end
M._priority_message = priority_message

-- Vul de e:-regel aan met plaats-suggesties voor edities die niet gekozen zijn,
-- zonder de gekozen kranten te wijzigen. Werkt óók bij een expliciete e:-regel:
-- een in de tekst genoemde plaats uit een ander verspreidingsgebied (bijv. Zalk
-- → De Brug) verschijnt dan als `SUGGESTIE, B` met een aparte redenregel. De
-- SUGGESTIE-marker zorgt dat pubble-send die codes negeert tot de redacteur ze
-- vóór SUGGESTIE zet. Zonder aanvullende suggestie blijft de bestaande e:-regel
-- ongemoeid, zodat een handmatig getypte regel niet zonder reden verandert.
local function apply_edition_suggestions(buf, chosen, resolved)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if type(chosen) ~= "table" or #chosen == 0 then return end
  if type(resolved) ~= "table" or type(resolved.suggestions) ~= "table" then return end
  local lines = edition_control_lines({
    editions = chosen,
    suggestions = resolved.suggestions,
    suggestion_reasons = resolved.suggestion_reasons,
  })
  local has_suggestion = false
  for _, line in ipairs(lines) do
    if line:find("SUGGESTIE", 1, true) then
      has_suggestion = true
      break
    end
  end
  if not has_suggestion then return end
  replace_edition_control_lines(buf, lines)
end
M._apply_edition_suggestions = apply_edition_suggestions

--- Alleen echte verspreidingsplaatsen; een provincie telt niet mee.
---
--- Dezelfde scheiding als in rewrite_strategy: "Overijssel" onderscheidt wel
--- regio's maar niet de kranten daarbinnen, en zou anders bij elk landelijk
--- bericht alle kranten voorstellen. Een ouder antwoord zonder `kind` wordt als
--- plaats gelezen, zodat een mismatch tussen de twee repo's niets stilzet.
local function physical_places(resolved)
  if type(resolved) ~= "table" or type(resolved.places) ~= "table" then return nil end
  local found = {}
  for _, item in ipairs(resolved.places) do
    if item.kind ~= "province" then table.insert(found, item) end
  end
  return found
end

--- Welke kranten wijzen de plaatsen in de tekst aan, als één vergelijkbare sleutel?
---
--- Bewust op editiecodes en niet op plaatsnamen: dezelfde plaats komt als
--- dateline in kapitalen en in de lopende tekst gewoon voor, en een tweede
--- vindplaats van een al bekende krant verandert de bestemming niet.
local function edition_places_signature(resolved)
  local places = physical_places(resolved)
  if not places then return nil end
  local seen, codes = {}, {}
  for _, item in ipairs(places) do
    for _, code in ipairs(item.editions or {}) do
      if type(code) == "string" and not seen[code] then
        seen[code] = true
        table.insert(codes, code)
      end
    end
  end
  table.sort(codes)
  return table.concat(codes, ",")
end
M._edition_places_signature = edition_places_signature

--- Onthoud welke kranten de plaatsen aanwezen, zodat een latere controle weet
--- of er iets is veranderd.
local function remember_edition_places(buf, resolved)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local signature = edition_places_signature(resolved)
  if signature then vim.b[buf].edition_places_signature = signature end
end
M._remember_edition_places = remember_edition_places

--- De kranten die de tekst aanwijst maar die nog niet gekozen zijn, met de
--- plaats waaraan ze te danken zijn.
local function unchosen_edition_places(resolved, codes)
  local chosen = {}
  for _, code in ipairs(codes or {}) do chosen[code] = true end
  local order, by_code = {}, {}
  for _, item in ipairs(physical_places(resolved) or {}) do
    for index, code in ipairs(item.editions or {}) do
      if not chosen[code] then
        if not by_code[code] then
          by_code[code] = { name = (item.names or {})[index] or code, places = {} }
          table.insert(order, code)
        end
        table.insert(by_code[code].places, item.place)
      end
    end
  end
  return order, by_code
end
M._unchosen_edition_places = unchosen_edition_places

--- Vraag of de gevonden kranten mee moeten. Bewust vim.fn.confirm: dat toont
--- de hele vraag over meerdere regels, waar een fuzzy-picker alleen een
--- afgekapte titelregel laat zien.
--- Moet <leader>ar de vraag stellen?
---
--- Alleen wanneer de eerste controle bij import niet heeft plaatsgevonden, of
--- wanneer de tekst sindsdien naar andere kranten is gaan wijzen. Is er niets
--- veranderd, dan is er al een keer over beslist en zwijgt hij.
local function edition_places_need_question(known, resolved, codes)
  -- Een zelf getypte e:-regel is een genomen beslissing; die trekken we niet in
  -- twijfel. De vraag hoort alleen bij een bestemming die het programma zelf uit
  -- een plaatsnaam afleidde — precies het geval waarin anders stil één krant
  -- wordt gekozen. Dit houdt ook weekendberichten met rust: die hebben een
  -- vaste editieregel maar noemen soms een plaats uit een ander gebied.
  if type(resolved) == "table" and resolved.has_explicit_editions == true then
    return false
  end
  local signature = edition_places_signature(resolved)
  if signature == nil then return false end
  if known == signature then return false end
  return #(unchosen_edition_places(resolved, codes)) > 0
end
M._edition_places_need_question = edition_places_need_question

M._edition_places_confirm = function(resolved, codes, names)
  local order, by_code = unchosen_edition_places(resolved, codes)
  local lines = {}
  for _, code in ipairs(order) do
    table.insert(
      lines,
      "  " .. by_code[code].name .. " — " .. table.concat(by_code[code].places, ", ")
    )
  end
  return require('user_dialog').confirm(
    "Plaatsen in de tekst wijzen ook naar andere kranten:\n\n"
      .. table.concat(lines, "\n")
      .. "\n\nHuidige bestemming: "
      .. edition_names(codes, names)
      .. "\n\nDeze kranten meenemen in de herschrijving?",
    "&Ja, toevoegen\n&Nee, alleen de huidige\n&Annuleren",
    1
  )
end

-- De Python-kern bepaalt óf en welke dateline inhoudelijk gerechtvaardigd is;
-- Lua past alleen het geretourneerde document op de zichtbare buffer toe.
local function ensure_detected_dateline(buf, detection, done)
  local place = type(detection) == "table" and detection.suggested_dateline or nil
  if type(place) ~= "string" or vim.trim(place) == ""
      or not vim.api.nvim_buf_is_valid(buf) then
    if done then done(true) end
    return
  end
  apply_document_command(buf, { article_dateline, '--place', place }, done, 'Artikel · Dateline')
end

local function high_confidence_detection(resolved)
  local detection = type(resolved) == "table" and resolved.detection or nil
  if type(detection) ~= "table"
    or detection.confidence ~= "high"
    or type(detection.editions) ~= "table"
    or #detection.editions == 0
  then
    return nil
  end
  return detection
end

-- Toon bij een mislukte resolver de concrete validatiefout uit de Python-kern.
-- Alleen wanneer een oudere/afwijkende core geen stderr teruggeeft, blijft de
-- algemene clienttekst als fallback bruikbaar. Zo wordt bijvoorbeeld een lege
-- fotocredit of ongeldige kalenderdatum nooit als editie-/locatieprobleem gemeld.
function M._edition_resolution_failure_message(err, fallback)
  local detail = type(err) == "string" and vim.trim(err) or ""
  return detail ~= "" and detail or fallback
end

-- Eén asynchrone toegang tot de Python-resolver. De editor dupliceert de
-- verspreidingsgebiedentabel dus niet en de hoofdthread blijft ook op oudere
-- Macs vrij.
local function resolve_editions_for_content(buf, content, done, review_only, without_calendar)
  local tmp = vim.fn.tempname() .. ".md"
  vim.fn.writefile(vim.split(content, "\n", { plain = true }), tmp)
  local job = start_buffer_job(buf, 'Artikel · Edities bepalen')
  local command = review_only
    and { pubble_duplicates_command, tmp, '--resolve-editions', '--json', '--require-article-boundary' }
    or { pubble_send, tmp, '--resolve-editions', '--require-article-boundary' }
  if without_calendar and not review_only then table.insert(command, '--without-calendar') end
  workflow_system(
    command,
    { text = true },
    function(res)
    notifications.schedule(function()
      -- De foutmelding reist mee als tweede argument. Bestaande aanroepers die
      -- alleen `function(resolved)` verwachten, negeren dat gewoon.
      local function complete(resolved, err)
        finish_buffer_job(job)
        if done then done(resolved, err) end
      end
      vim.fn.delete(tmp)
      local ok, resolved = pcall(vim.fn.json_decode, res.stdout or "")
      if res.code ~= 0
        or not ok
        or type(resolved) ~= "table"
        or type(resolved.editions) ~= "table"
      then
        complete(nil, vim.trim(res.stderr or ""))
        return
      end
      complete(resolved)
    end)
    end,
    'Artikel · Edities bepalen',
    buf
  )
end

-- Testbare naad; productie gebruikt dezelfde asynchrone Python-resolver.
M._calendar_edition_resolver = resolve_editions_for_content

-- Losse reviewbuffers zijn uitsluitend een NeoVim-weergave van het
-- UI-onafhankelijke Python-contract. Hashes, status, migratie en serialisatie
-- worden niet in Lua gedupliceerd.
local edition_review = require("edition_review").setup {
  python = texttools_python,
  notify = notify_workflow,
  start_job = start_buffer_job,
  finish_job = finish_buffer_job,
  resolve_editions = resolve_editions_for_content,
  send = function(source_buf) M.pubble_send(source_buf) end,
}

local function article_context_help(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return nil end

  local name = vim.api.nvim_buf_get_name(buf)
  local archive_path = vim.b[buf].published_archive_path
  local conflict = vim.b[buf].failed_send_conflict
  if type(conflict) == 'table' and conflict.completed and vim.bo[buf].buftype ~= 'nofile' then
    return {
      title = 'Gepubliceerd, nieuwere wijzigingen behouden',
      status = 'Je nieuwere werk is bewerkbaar gebleven, maar niet meegepubliceerd.',
      sections = { { heading = 'Nu doen', lines = {
        '<leader>aw  Open de gepubliceerde versie alleen-lezen om te vergelijken; geen nieuwe verzending.',
        'Bewaar je nieuwere werk en verwerk gewenste correcties bewust in Pubble.',
        'Archief: ' .. (conflict.archive_path or archive_path or 'Gebruik het Pubble-archief.'),
      } } },
    }
  end
  if type(archive_path) == "string" and archive_path ~= ""
      or name:match("^pubble%-nacontrole://") then
    local lines = {
      "Deze buffer is bewust alleen-lezen; het verwijderde werkbestand kan niet opnieuw worden opgeslagen.",
      "Sluit de buffer of tab wanneer de nacontrole klaar is.",
    }
    if type(archive_path) == "string" and archive_path ~= "" then
      table.insert(lines, "Archief: " .. archive_path)
    end
    return {
      title = "Gepubliceerd artikel",
      status = "Publicatie en archivering zijn afgerond.",
      sections = { { heading = "Nu doen", lines = lines } },
    }
  end

  if vim.b[buf].publication_in_progress == true then
    return {
      title = "Publicatie wordt afgerond",
      status = "De publicatierun loopt. Er kunnen nog media, vervolgen, vormgeving of archivering volgen.",
      sections = {
        {
          heading = "Nu doen",
          lines = { "Wacht tot de eindmelding verschijnt; start geen tweede verzending." },
        },
        {
          heading = "Let op",
          lines = { "<leader>aq stopt geen Pubble-writes of andere externe vervolgstappen." },
        },
      },
    }
  end

  if type(vim.b[buf].failed_send_conflict) == 'table' then
    return {
      title = 'Nieuwere wijzigingen en herstelstatus vergelijken',
      status = 'Je werkbuffer is behouden; de Pubble-ID’s staan in een apart herstelbestand.',
      sections = {
        { heading = 'Nu doen', lines = {
          '<leader>aw  Open het herstelbestand naast je huidige werk; er wordt nog niets verzonden.',
          'Neem gewenste nieuwere tekst, agenda of fotokeuze over in het herstelbestand.',
          'Behoud de Pubble-ID’s bovenaan en hervat met <leader>aw vanuit het herstelbestand.',
        } },
        { heading = 'Let op', lines = {
          'Annuleren houdt beide versies intact. Begin niet opnieuw met een verse import.',
          'Het programma voegt verschillende versies niet automatisch samen.',
        } },
      },
    }
  end

  local failed_send_file = vim.b[buf].failed_send_file
  if type(failed_send_file) == "string" and failed_send_file ~= ""
      and vim.fn.filereadable(failed_send_file) == 1 then
    return {
      title = "Publicatie veilig hervatten",
      status = "Een eerdere publicatierun is niet volledig afgerond; reeds gemaakte Pubble-ID's zijn bewaard.",
      sections = {
        {
          heading = "Nu doen",
          lines = { "<leader>aw  Probeer alleen de ontbrekende publicatiestappen opnieuw." },
        },
        {
          heading = "Let op",
          lines = {
            "Verwijder of vervang het herstelbestand niet.",
            "Begin niet opnieuw in een andere buffer; dat kan dubbele artikelen veroorzaken.",
          },
        },
      },
    }
  end

  local review_state = vim.b[buf].publication_review_state
      or vim.b[buf].event_review_state
  if type(review_state) == "table" then
    return {
      title = "Publicatieteksten controleren",
      status = "Kranttijdversies of evenementvervolgen zijn voorbereid, maar nog niet gepubliceerd.",
      sections = {
        {
          heading = "Nu doen",
          lines = {
            "Controleer of bewerk de zichtbare kranttijd- en vervolgsecties.",
            "<leader>aw  Publiceer daarna alles samen.",
          },
        },
        {
          heading = "Daarna",
          lines = { "Hoofdartikel, agenda en gekozen vervolgen worden als één hervatbare run verwerkt." },
        },
        {
          heading = "Let op",
          lines = { "Een wijziging van bron of planning kan eerst een vernieuwde reviewtekst opleveren." },
        },
      },
    }
  end

  local pending = buffer_jobs.count(buf)
  if pending > 0 then
    local waiting_send = vim.b[buf].send_requested == true
    return {
      title = "Artikelbewerking loopt",
      status = string.format("%d achtergrondta%s nog actief.%s", pending,
        pending == 1 and "ak" or "ken", waiting_send and " Verzending staat klaar." or ""),
      sections = {
        {
          heading = "Nu doen",
          lines = {
            waiting_send
                and "Wacht: na de laatste bufferwijziging start de verzending automatisch."
              or "Wacht tot de artikelbewerking is afgerond.",
          },
        },
        {
          heading = "Andere hoofdopties",
          lines = { "<leader>aq  Annuleer alleen de lokale editor-AI van deze buffer." },
        },
        {
          heading = "Let op",
          lines = { "Annuleren wist ook een eventueel wachtend verzendverzoek." },
        },
      },
    }
  end

  if vim.b[buf].pubble_duplicate_check_running == true
      or vim.b[buf].pubble_duplicate_gate_pending == true then
    return {
      title = "Doublurecontrole loopt",
      status = "Het artikel wordt eerst tegen bestaande Pubble-berichten gecontroleerd.",
      sections = {
        {
          heading = "Nu doen",
          lines = { "Wacht op het overzicht of de afrondingsmelding en beoordeel een gevonden overeenkomst bewust." },
        },
        {
          heading = "Daarna",
          lines = { "Een uitgestelde kalenderanalyse wordt alleen na doorgaan hervat." },
        },
      },
    }
  end

  local edition_help = edition_review._source_help_entry(buf)
  if edition_help then return edition_help end

  local ok_agenda, agenda_page = pcall(require, "agenda_page")
  if ok_agenda and agenda_page.is_prepared(buf) and agenda_page._help_entry then
    return agenda_page._help_entry(buf)
  end

  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local plan = layout_export.pending(buf)
  local is_article = text:find(ARTICLE_BOUNDARY, 1, true) ~= nil
      or type(vim.b[buf].send_import_body) == "string"
      or type(plan) == "table"
  if not is_article then return nil end

  local entry = {
    title = "Artikelworkflow",
    status = "Artikel is in bewerking en nog niet gepubliceerd.",
    sections = {},
  }
  if type(plan) == "table" then
    local placeholders = layout_export.placeholders(buf)
    local label = plan.label or "Rubriektemplate"
    if #placeholders > 0 then
      entry.status = label .. " is voorbereid, maar heeft nog openstaande templatevelden."
      table.insert(entry.sections, {
        heading = "Nu doen",
        lines = { "Vul eerst in: " .. table.concat(placeholders, ", ") .. "." },
      })
    else
      entry.status = label .. " en de vormgevingsexport zijn voorbereid."
      table.insert(entry.sections, {
        heading = "Nu doen",
        lines = {
          "Controleer de definitieve tekst en publiceer normaal met <leader>aw.",
        },
      })
    end
    table.insert(entry.sections, {
      heading = "Daarna",
      lines = {
        "De actuele vormgevingstekst wordt pas na succesvolle publicatie geschreven.",
        "Bij een fout blijft het exportplan staan voor veilig hervatten.",
      },
    })
    return entry
  end


  local calendar_missing = text:match("<!%-%- Ontbreekt:%s*(.-)%s*%-%->")
  local has_calendar = text:match("\n## Kalender%s*\n")
      or text:match("^## Kalender%s*\n")
  if has_calendar then
    entry.title = "Artikel met agenda-item"
    entry.status = calendar_missing
        and ("Agenda-item is zichtbaar maar nog onvolledig: " .. calendar_missing .. ".")
      or "Agenda-item staat zichtbaar in de buffer en kan worden gecontroleerd."
    entry.sections = {
      {
        heading = "Nu doen",
        lines = {
          calendar_missing
              and "Vul de genoemde gegevens in onder ## Kalender."
            or "Controleer titel, datum, tijd, locatie en korte omschrijving.",
        },
      },
      {
        heading = "Daarna",
        lines = {
          "<leader>aw  Publiceer artikel en agenda-item via de gewone stroom.",
          "<leader>kA  Plaats uitsluitend het agenda-item; geen krant, web, social of Teams.",
        },
      },
      {
        heading = "Andere hoofdopties",
        lines = { "Geen agenda-item gewenst? Verwijder het volledige blok vanaf ## Kalender." },
      },
    }
    return entry
  end

  table.insert(entry.sections, {
    heading = "Hoofdroutes",
    lines = {
      "<leader>ar  Herschrijven: kies algemeen of gerichte krantversies, met advies.",
      "<leader>aA  Handmatig één algemene tekst voor alle gekozen kranten.",
      "<leader>an / <leader>ao  Behoudend publicatieklaar maken / alleen taal controleren.",
      "<leader>av  Zelf geschreven artikel voorbereiden zonder rewrite.",
    },
  })
  table.insert(entry.sections, {
    heading = "Publiceren",
    lines = {
      "<leader>aw  Start de veilige publicatiestroom.",
      "Afhankelijk van het artikel kan eerst nog een controle- of reviewstap verschijnen.",
    },
  })
  return entry
end

M._article_context_help = article_context_help
context_help.set_fallback(article_context_help)

local function adapt_editorial_address(buf, primary, done)
  if not primary or not vim.api.nvim_buf_is_valid(buf) then if done then done(false) end; return end
  apply_document_command(buf, { redactie_adres, '--editie', primary }, done, 'Artikel · Redactieadres')
end

local function apply_detected_context(buf, detection, done)
  ensure_detected_dateline(buf, detection, function(ok)
    if not ok then if done then done(false) end; return end
    adapt_editorial_address(buf, detection.editions[1], done)
  end)
end

-- De veilige variant voor import en <leader>av: bestaande keuzes blijven
-- staan en een stille De-Brug-default wordt niet als e:-regel vastgelegd.
local function fill_detected_editions_line(buf, content, done)
  resolve_editions_for_content(buf, content, function(resolved, err)
    if not resolved then
      if done then done(false, err) end
      return
    end
    remember_edition_places(buf, resolved)
    if resolved.has_explicit_editions == true then
      if not buffer_has_edition_control(buf) then set_edition_codes(buf, resolved.editions) end
      adapt_editorial_address(buf, resolved.editions[1], function(ok)
        if ok then apply_edition_suggestions(buf, resolved.editions, resolved) end
        if done then done(ok) end
      end)
      return
    end
    local detection = high_confidence_detection(resolved)
    if detection then
      set_edition_codes(buf, detection.editions)
      apply_detected_context(buf, detection, function(ok)
        if ok then apply_edition_suggestions(buf, detection.editions, resolved) end
        if done then done(ok) end
      end)
      return
    end
    if not buffer_has_edition_control(buf) then
      replace_edition_control_lines(buf, edition_control_lines(resolved))
    end
    if done then done(true) end
  end)
end

M._edition_rewrite_confirm = function(current_label, detected_label, source)
  return require('user_dialog').confirm(
    "Bestemming na herschrijven — welke klopt?\n\n"
      .. "Huidig: " .. current_label .. "\n"
      .. "Nieuwe detectie: " .. detected_label .. " (" .. source .. ")",
    "&Huidige behouden\n&Nieuwe gebruiken",
    1
  )
end

local function reconcile_editions_after_rewrite(buf, content, original_content, done)
  local original_done = done
  resolve_editions_for_content(buf, content, function(resolved)
    -- Elk done-pad krijgt automatisch de plaats-suggesties op de e:-regel:
    -- schaduw done zodat de bestaande beslislogica hieronder ongewijzigd blijft.
    local function done(ok, editions, names)
      if ok and type(editions) == "table" and #editions > 0 then
        apply_edition_suggestions(buf, editions, resolved)
      end
      if original_done then original_done(ok, editions, names) end
    end
    if not resolved then
      done(false)
      return
    end
    local detection = high_confidence_detection(resolved)
    if not detection then
      if done then done(true, resolved.editions, resolved.names) end
      return
    end
    if resolved.has_explicit_editions ~= true then
      set_edition_codes(buf, detection.editions)
      apply_detected_context(buf, detection, function(ok)
      notify_workflow(
        "Bestemming herkend na herschrijven: "
          .. edition_names(detection.editions, detection.names) .. "."
      )
      if done then done(ok, detection.editions, detection.names) end
      end)
      return
    end
    if same_edition_codes(resolved.editions, detection.editions) then
      if done then done(true, resolved.editions, resolved.names) end
      return
    end

    -- Een bestaande e:-regel is een bewuste redactiekeuze en mag best ruimer
    -- zijn dan de dateline. Vraag alleen wanneer de rewrite zélf de betrouwbare
    -- plaats-/regiodetectie veranderde. Zonder betrouwbare brondetectie is er
    -- niets te vergelijken en blijft de zichtbare keuze stil leidend.
    if type(original_content) ~= "string" or vim.trim(original_content) == "" then
      if done then done(true, resolved.editions, resolved.names) end
      return
    end
    resolve_editions_for_content(buf, original_content, function(original_resolved)
      local original_detection = high_confidence_detection(original_resolved)
      if not original_detection
        or same_edition_codes(original_detection.editions, detection.editions)
      then
        if done then done(true, resolved.editions, resolved.names) end
        return
      end

      local choice = M._edition_rewrite_confirm(
        edition_names(resolved.editions, resolved.names),
        edition_names(detection.editions, detection.names),
        detection.source or "inhoudelijke detectie"
      )
      if choice == 2 then
        set_edition_codes(buf, detection.editions)
        apply_detected_context(buf, detection, function(ok)
          if done then done(ok, detection.editions, detection.names) end
        end)
        return
      end
      if done then done(true, resolved.editions, resolved.names) end
    end)
  end)
end

local function edition_autodetect(buf, content, done)
  local function complete(ok, edition_codes)
    if done then done(ok ~= false, ok ~= false and edition_codes or nil) end
  end
  if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].edition_recognition_done then
    complete(false)
    return
  end
  if editorial_body_text(vim.split(content, "\n", { plain = true })) == "" then
    complete(true)
    return
  end
  vim.b[buf].edition_recognition_done = true
  if content:find("=== AGENDAPAGINA ===", 1, true) then
    complete(true)
    return
  end

  local function resolve_current(source, retry)
    resolve_editions_for_content(buf, source, function(resolved)
      if not resolved or not vim.api.nvim_buf_is_valid(buf) then
        complete(false)
        return
      end
      local current = without_notes_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      if current ~= source then
        -- Onder meer vaste rubrieken kunnen tijdens de resolver hun e:-regel
        -- toevoegen. Gebruik alleen een resultaat voor de actuele invoer.
        if retry then resolve_current(current, false) else complete(false) end
        return
      end
      -- De plaatsencontrole hoort hier thuis: dit is het moment waarop de
      -- redacteur de bestemming te zien krijgt. Wat hier is gevonden, is later
      -- bij <leader>ar het vergelijkingspunt.
      remember_edition_places(buf, resolved)
      local has_visible_choice = buffer_has_edition_control(buf)
      if resolved.has_explicit_editions == true or has_visible_choice then
        if not has_visible_choice then set_edition_codes(buf, resolved.editions) end
        adapt_editorial_address(buf, resolved.editions[1], function(accepted)
        if not accepted then complete(false); return end
        apply_edition_suggestions(buf, resolved.editions, resolved)
        check_import_duplicates(buf, resolved.editions, function(ok)
          complete(ok, resolved.editions)
        end)
        end)
        return
      end
      local detection = high_confidence_detection(resolved)
      if not detection then
        -- Onzekere import: niets automatisch kiezen, maar wél de herkende
        -- kranten als suggestie tonen (`e: SUGGESTIE, …` + redenen), zodat de
        -- redacteur meteen ziet welke kranten in beeld zijn en zelf promoot.
        local suggestion_lines = edition_control_lines(resolved)
        if #suggestion_lines > 0 then
          replace_edition_control_lines(buf, suggestion_lines)
        end
        check_import_duplicates(buf, resolved.editions, function(ok)
          -- Suggesties zijn nog geen gekozen bestemming en mogen daarom geen
          -- editiegebonden fotocreditkeuze activeren.
          complete(ok, nil)
        end)
        return
      end
      set_edition_codes(buf, detection.editions)
      apply_detected_context(buf, detection, function(accepted)
      if not accepted then complete(false); return end
      apply_edition_suggestions(buf, detection.editions, resolved)
      notify_workflow(
        "Bestemming herkend bij import: "
          .. edition_names(detection.editions, detection.names)
          .. " ("
          .. (detection.source or "deterministische detectie")
          .. ")."
      )
      check_import_duplicates(buf, detection.editions, function(ok)
        complete(ok, detection.editions)
      end)
      end)
    end)
  end
  resolve_current(without_notes_text(vim.split(content, "\n", { plain = true })), true)
end

local function drop_edition_versions_block(sections)
  local result = {}
  local skipping = false
  for _, line in ipairs(sections or {}) do
    if line:match("^## Editieversies%s*$") then
      skipping = true
    elseif skipping and line:match("^## %S") then
      skipping = false
      table.insert(result, line)
    elseif not skipping then
      table.insert(result, line)
    end
  end
  while #result > 0 and vim.trim(result[1]) == "" do table.remove(result, 1) end
  return result
end

local function has_edition_versions_block(sections)
  for _, line in ipairs(sections or {}) do
    if line:match("^## Editieversies%s*$") then return true end
  end
  return false
end

local function normalized_edition_variant(output)
  local text = vim.trim(output or "")
  if text == "" or text:find("=== ARTIKEL ===", 1, true)
    or text:find("## Editieversies", 1, true)
  then
    return nil
  end
  local lines = vim.split(text, "\n", { plain = true })
  while #lines > 0 and vim.trim(lines[1]) == "" do table.remove(lines, 1) end
  while #lines > 0 and vim.trim(lines[#lines]) == "" do table.remove(lines) end
  if #lines < 3 then return nil end
  lines[1] = lines[1]:gsub("^#+%s*", "")
  for _, line in ipairs(lines) do
    if line:match("^##+ %S") then return nil end
  end
  local rendered = table.concat(lines, "\n")
  if not rendered:find("**", 1, true) then return nil end
  return rendered
end

local function apply_edition_versions(buf, codes, names, variants, source, done, shared_groups)
  if not vim.api.nvim_buf_is_valid(buf) or #codes < 2 then
    if done then done(false) end
    return false
  end
  for _, code in ipairs(codes) do
    if type(variants[code]) ~= "string" or vim.trim(variants[code]) == "" then
      if done then done(false) end
      return false
    end
  end
  edition_review.create_workspace(buf, source, codes, names, variants, done, shared_groups)
  return true
end

-- Python adviseert en motiveert; de redacteur kiest vóór de AI-aanroepen.
-- Zonder alternatief of bij de handmatige algemeen-override is er geen menu.
M._edition_mode_choice_async = function(_, names, strategy, done, force_general)
  local selected = force_general and "general"
      or (strategy and (strategy.recommended_option_id or strategy.automatic_option_id))
      or "general"
  local options = (strategy and strategy.options) or {}
  local recommended_index = 1
  for index, option in ipairs(options) do
    if option.id == selected then
      recommended_index = index
      break
    end
  end
  if force_general or #options <= 1 or (strategy and strategy.requires_choice == false) then
    done(recommended_index)
    return
  end
  -- Het advies staat bovenaan. De oorspronkelijke
  -- index blijft behouden voor de strategie-/taakselectie van de caller.
  local items = {}
  local function add(index)
    local option = options[index]
    local short_labels = { general = 'Eén algemene versie', targeted = 'Gerichte varianten' }
    table.insert(items, {
      index = index,
      label = (short_labels[option.id] or option.label or option.id)
        .. (index == recommended_index and ' (advies)' or ''),
    })
  end
  add(recommended_index)
  for index in ipairs(options) do
    if index ~= recommended_index then add(index) end
  end
  local prompt = 'Welke krantversies?'
  if strategy and type(strategy.recommendation_reason) == 'string' then
    local reason_lines = vim.split(strategy.recommendation_reason, '\n', { plain = true })
    for _, line in ipairs(reason_lines) do
      local heading, reason
      for _, name in ipairs(names or {}) do
        local prefix = name .. ': '
        if line:sub(1, #prefix) == prefix then
          heading, reason = name, line:sub(#prefix + 1)
          break
        end
      end
      if heading then
        prompt = prompt .. '\n\n' .. heading .. '\n' .. reason
      else
        prompt = prompt .. '\n' .. line
      end
    end
  end
  require('user_dialog').select(items, {
    prompt = prompt,
    log_action = 'Herschrijven · Krantversiekeuze',
    -- Telescope toont een prompt op één regel en kapt deze motivatie af.
    -- Alleen dit menu gebruikt de bestaande ombrekende, annuleerbare overlay.
    native = true,
    format_item = function(item) return item.label end,
  }, function(item)
    done(item and item.index or 0)
  end)
end

-- Alleen AR vraagt een inhoudelijke beoordeling; import/send-resolvers blijven AI-vrij.
M._edition_advice_async = function(buf, source, codes, strategy, done, force_general)
  if force_general or type(strategy) ~= 'table' or strategy.requires_choice ~= true then
    done(strategy)
    return
  end
  ai_system({ texttools_commands.bin('python'), '-m', 'texttools.edition_versions_cli', 'advise' },
    { text = true, stdin = vim.json.encode({ markdown = source, editions = codes }) },
    function(result)
      notifications.schedule(function()
        local ok, data = pcall(vim.json.decode, result.stdout or '')
        if result.code == 0 and ok and type(data) == 'table'
            and data.contract_version == 1 and type(data.strategy) == 'table'
            and type(data.strategy.options) == 'table' and #data.strategy.options >= 1 then
          done(data.strategy)
        else
          local fallback = vim.deepcopy(strategy)
          fallback.recommendation_reason = 'Inhoudelijk advies niet beschikbaar; kies zelf.\n'
            .. (fallback.recommendation_reason or '')
          done(fallback)
        end
      end)
    end, 'AI · Invalshoeken beoordelen', buf)
end

M._edition_versions_regenerate_confirm = function()
  return require('user_dialog').confirm(
    "Dit artikel bevat al aparte krantversies. <leader>ar vervangt deze allemaal. Doorgaan?",
    "&Vervangen\n&Annuleren",
    2
  )
end

M._edition_variant_runner = function(buf, code, source, done, task)
  local review_body = editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local review_generation = vim.b[buf].editorial_rewrite_generation
  -- JSON null wordt vim.NIL en is truthy in Lua. Alleen een echte marker
  -- activeert de lokale afwijsoptie; algemene/provinciale taken hebben null.
  local local_angle_marker = task and type(task.no_local_angle_marker) == 'string'
      and task.no_local_angle_marker ~= '' and task.no_local_angle_marker or nil
  local command = { aitext, "krantversie", "--edition", code }
  if task and task.prompt == "krantversie_algemeen" then
    command = { aitext, task.prompt, "--editions", table.concat(task.editions, ",") }
    -- Waaróm deze kranten samen één tekst krijgen: zij delen alleen een
    -- provincie. Zonder die reden moet de AI haar uit de bron afleiden, en dat
    -- mislukt wanneer de provincie daar maar terloops in staat.
    if type(task.areas) == "table" and #task.areas > 0 then
      vim.list_extend(command, { "--shared-area", table.concat(task.areas, ",") })
    end
  end
  if local_angle_marker then
    table.insert(command, "--optional-local-angle")
  end
  if task and type(task.local_angle_advice) == 'table' then
    vim.list_extend(command, { '--local-angle-advice', vim.json.encode(task.local_angle_advice) })
  end
  append_seo_context(command, task and task.seo_context)
  append_reference_date(command, buf, task and task.editions or { code })
  if task and (task.edit_mode == 'preserve' or task.edit_mode == 'auto') then
    vim.list_extend(command, { '--edit-mode', task.edit_mode })
  end
  vim.list_extend(command, { '--quote-review-json', '--editorial-notice' })
  local notice
  local function receive(result)
    notifications.schedule(function()
      notice = require('editorial_notice').read(result.stderr) or notice
      if require('quote_review').handle(result, { buf = buf, source = source, label = 'Krant ' .. code,
        is_current = function() return vim.api.nvim_buf_is_valid(buf)
          and vim.b[buf].editorial_rewrite_generation == review_generation
          and editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == review_body end,
        ready = function(text) receive({ code = 0, stdout = text }) end,
        fail = function(err) done(false, nil, err) end,
      }) then return end
      if result.code ~= 0 then
        done(false, nil, vim.trim(result.stderr or ""))
        return
      end
      if local_angle_marker
          and vim.trim(result.stdout or "") == local_angle_marker then
        done(true, nil, nil, true)
        return
      end
      local variant = normalized_edition_variant(result.stdout)
      if not variant then
        done(false, nil, "AI-uitvoer heeft geen geldige kop, intro en body")
        return
      end
      done(true, variant, nil, false, notice)
    end)
  end
  ai_system(
    command,
    { text = true, stdin = source },
    receive,
    "AI · Krantversie " .. code,
    buf,
    function() notifications.schedule(function() done(false, nil, "krantversie geannuleerd") end) end
  )
end

-- `source` is de zichtbare bufferbody (dient als expected_source/gedeelde bron);
-- `origin` is het oorspronkelijke bericht dat de AI per krant herschrijft. Ze
-- zijn bewust gescheiden: elke krantversie wordt uit het origineel gedestilleerd,
-- zodat een editie-onbewuste voor-herschrijving geen lokaal vitale info wist.
local function generate_edition_versions(buf, source, origin, codes, names, tasks, seo_context, edit_mode)
  if type(codes) ~= "table" or #codes < 2 then return end

  if not tasks then
    tasks = {}
    for _, code in ipairs(codes) do table.insert(tasks, { code = code, editions = { code }, prompt = "krantversie" }) end
  end
  -- Kranten die precies dezelfde tekst krijgen, delen één reviewbuffer en één
  -- goedkeuring. Een aparte buffer per krant zou alleen zin hebben voor een
  -- afwijkende Facebook-, LinkedIn- of Kalendertekst, en juist die wijkt binnen
  -- zo'n groep niet af: het is immers hetzelfde verhaal voor hetzelfde gebied.
  local results, errors, notices = {}, {}, {}
  local remaining = #tasks
  local function format_variant(variant, done)
    if not vim.api.nvim_buf_is_valid(buf)
        or editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) ~= vim.trim(source) then
      done(variant)
      return
    end
    M.tussenkopjes_streamer({
      buf = buf, automatic = true, body = vim.split(variant, "\n", { plain = true }),
      done = function(ok, formatted)
        done(ok and formatted and table.concat(formatted, "\n") or variant)
      end,
    })
  end
  local function apply_results(general_content)
    edition_review.create_rewrite_workspace(buf, source, codes, names, tasks, results,
      general_content, function(applied, _, fallback_task)
      if applied then
        mark_ai_rewrite_completed(buf)
        for _, target in ipairs(edition_review.review_targets(buf)) do
          local variant = vim.b[target.buf].edition_variant
          local message = notices[target.code]
          for _, code in ipairs(variant.editions or {}) do
            message = message or notices[code]
          end
          require('editorial_notice').show(target.buf, message, split_article_parts)
        end
      elseif fallback_task and general_content == nil then
        -- De kern heeft de aanvullende taak bepaald; de client voert haar uit.
        fallback_task.seo_context = seo_context
        fallback_task.edit_mode = edit_mode
        M._edition_variant_runner(buf, fallback_task.code, origin, function(ok, general, err, _, notice)
          for _, code in ipairs(fallback_task.editions or { fallback_task.code }) do notices[code] = notice end
          if not ok or not general then
            notify_workflow(
              "Algemene krantversie na afgewezen lokale invalshoek mislukt: "
                .. (err or "ongeldige AI-uitvoer") .. ". De bron blijft behouden.",
              vim.log.levels.ERROR
            )
            return
          end
          format_variant(general, apply_results)
        end, fallback_task)
      else
        notify_workflow(
          "Aparte krantversies konden niet veilig worden ingevoegd.",
          vim.log.levels.ERROR
        )
      end
    end)
  end
  local function finish_all()
    if #errors > 0 then
      notify_workflow(
        "Aparte krantversies niet toegepast; mislukt voor "
          .. table.concat(errors, "; ") .. ". De gezamenlijke versie blijft staan.",
        vim.log.levels.ERROR
      )
      return
    end
    apply_results(nil)
  end
  for _, task in ipairs(tasks) do
    local code = task.code
    local function finish_variant(ok, variant, err, declined)
      if declined then
        results[code] = { status = "declined" }
      elseif ok then
        results[code] = { status = "ready", content = variant }
      else
        table.insert(errors, code .. (err and (": " .. err) or ""))
      end
      remaining = remaining - 1
      if remaining ~= 0 then return end
      finish_all()
    end
    local variant_task = vim.tbl_extend("force", {}, task)
    variant_task.seo_context = seo_context
    variant_task.edit_mode = edit_mode
    M._edition_variant_runner(buf, code, origin, function(ok, variant, err, declined, notice)
      for _, edition in ipairs(task.editions or { code }) do notices[edition] = notice end
      if not ok then finish_variant(false, nil, err); return end
      if declined then finish_variant(true, nil, nil, true); return end
      format_variant(variant, function(formatted) finish_variant(true, formatted) end)
    end, variant_task)
  end
end

-- Lokaliseren (geen AI): zelfde tekst, per krant alleen naam/mail/domein via het
-- deterministische edition-localize. Reüseert het editieversie-reviewblok en de
-- verzendroute; er is geen moduskeuze en geen AI-call.
local edition_localize_bin = texttools_commands.bin("edition-localize")

local function localize_edition_versions(buf, source, codes, names)
  if type(codes) ~= "table" or #codes < 2 then return end
  local variants, errors = {}, {}
  local remaining = #codes
  for _, code in ipairs(codes) do
    notifications.system(
      { edition_localize_bin, "--edition", code },
      { text = true, stdin = source },
      function(result)
        notifications.schedule(function()
          local out = type(result.stdout) == "string" and vim.trim(result.stdout) or ""
          if result.code == 0 and out ~= "" then
            variants[code] = out
          else
            table.insert(errors, code .. ": " .. vim.trim(result.stderr or "onbekende fout"))
          end
          remaining = remaining - 1
          if remaining ~= 0 then return end
          if #errors > 0 then
            notify_workflow(
              "Lokaliseren mislukt voor " .. table.concat(errors, "; ") .. ".",
              vim.log.levels.ERROR
            )
            return
          end
          -- Via de M-export zodat de headless-test de apply-stap kan vervangen
          -- (create_workspace draait anders een Python-actie en opent UI).
          if not M._apply_edition_versions(buf, codes, names, variants, source, function(applied)
            if applied then
              mark_ai_rewrite_completed(buf)
              notify_workflow(
                "Gelokaliseerd: per krant alleen naam, mailadres en domein aangepast.",
                vim.log.levels.INFO, { ttl = 8 }
              )
            else
              notify_workflow(
                "Gelokaliseerde krantversies konden niet veilig worden ingevoegd.",
                vim.log.levels.ERROR
              )
            end
          end) then
            notify_workflow(
              "Gelokaliseerde krantversies konden niet veilig worden ingevoegd.",
              vim.log.levels.ERROR
            )
          end
        end)
      end
    )
  end
end

-- <leader>ak: filler-berichten die naar elke krant gaan met alleen een andere
-- krant-NAW. Geen AI, geen moduskeuze — één deterministische lokalisatie per
-- editie, daarna hetzelfde reviewblok als de splitroute.
function M.localize_article_buffer()
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local saved_fm, saved_ctrl, body_lines, saved_sections, saved_boundary =
    split_article_parts(lines)
  local source_body = table.concat(body_lines, "\n")
  if vim.trim(source_body) == "" then
    notify_workflow("Geen artikeltekst om te lokaliseren.", vim.log.levels.WARN)
    return
  end
  if has_edition_versions_block(saved_sections) then
    if M._edition_versions_regenerate_confirm() ~= 1 then
      notify_workflow(
        "Lokaliseren geannuleerd; bestaande krantversies zijn behouden.",
        vim.log.levels.INFO
      )
      return
    end
    saved_sections = drop_edition_versions_block(saved_sections)
  end
  local original = table.concat(
    reassemble_article(saved_fm, saved_ctrl, body_lines, {}, saved_boundary), "\n"
  )
  local resolve_tick = vim.api.nvim_buf_get_changedtick(buf)
  resolve_editions_for_content(buf, original, function(resolved, err)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if type(resolved) ~= "table" or type(resolved.editions) ~= "table" then
      local detail = (type(err) == "string" and err ~= "") and (" " .. err) or ""
      notify_workflow(
        "Kon de bestemming niet bepalen; lokaliseren afgebroken." .. detail,
        vim.log.levels.ERROR
      )
      return
    end
    local codes = resolved.editions
    if #codes < 2 then
      notify_workflow(
        "Lokaliseren is voor meerdere kranten; dit artikel heeft er één. Gebruik gewoon <leader>aw.",
        vim.log.levels.INFO
      )
      return
    end
    if vim.api.nvim_buf_get_changedtick(buf) ~= resolve_tick then
      notify_workflow(
        "Lokaliseren geannuleerd: de buffer is tijdens het bepalen gewijzigd. Start opnieuw.",
        vim.log.levels.WARN
      )
      return
    end
    localize_edition_versions(buf, source_body, codes, resolved.names or {})
  end)
end

M._localize_edition_versions = localize_edition_versions

M._same_edition_codes = same_edition_codes
M._set_edition_codes = set_edition_codes
M._reconcile_editions_after_rewrite = reconcile_editions_after_rewrite
M._edition_autodetect = edition_autodetect
M._drop_edition_versions_block = drop_edition_versions_block
M._normalized_edition_variant = normalized_edition_variant
M._apply_edition_versions = apply_edition_versions
M._generate_edition_versions = generate_edition_versions
M._edition_review = edition_review

-- Eén gedeelde nacontrole voor iedere actie die de volledige artikelbody
-- vervangt. Deelbewerkingen (kop, streamer, selectie, social of chatantwoord)
-- gebruiken dit bewust niet. Zo krijgen <leader>ar, <leader>an en <leader>ap
-- dezelfde editie-, doublure-, metadata-, agenda- en 112-controles zonder dat
-- journalistieke regels per clientactie uiteenlopen.
local function post_full_article_rewrite(options)
  options = options or {}
  local buf = options.buf
  if not vim.api.nvim_buf_is_valid(buf) then return end
  edition_review.mark_rewritten(buf)

  local rewritten_str = options.document or table.concat(
    vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"
  )
  local rewritten_body_str = options.body or editorial_body_text(
    vim.split(rewritten_str, "\n", { plain = true })
  )
  local checked_rewrite_body = options.duplicate_review and editorial_body_text(
    vim.split(rewritten_str, "\n", { plain = true })
  )
  local controls = options.controls or {}
  local edition_mode = options.edition_mode or "single"

  -- Een eerdere reviewworkspace hoort bij een oudere bronversie. Scratchbuffers
  -- mogen na geen enkele volledige herschrijving nog terugschrijven.
  edition_review.close(buf, true)
  vim.b[buf].edition_workspace_ready = false
  vim.b[buf].cached_metadata = nil
  vim.b[buf].cached_calendar_metadata = nil
  vim.b[buf].cached_facebook_text = nil

  local agenda = _agenda_mode_from_lines(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local needs_calendar = agenda == "on"
  local agenda_denied = agenda == "off"
  local needs_facebook = false
  for _, line in ipairs(controls) do
    local key, value = line:match("^(%a[%a%d_]*)%s*:%s*(.-)%s*$")
    if key and value and key:lower() == "facebook" and value:lower() == "x" then
      needs_facebook = true
    end
  end

  local already_has_calendar_section = rewritten_str:find("\n## Kalender", 1, true) ~= nil
    or rewritten_str:match("^## Kalender") ~= nil
  local function start_calendar_after_duplicate(codes)
    if not vim.api.nvim_buf_is_valid(buf) or already_has_calendar_section or agenda_denied then return end
    if vim.b[buf].calendar_autodetect_suppressed then return end
    local calendar_body = vim.trim(rewritten_body_str)
    if calendar_body == "" then return end
    local generation = vim.b[buf].calendar_request_generation
    local function still_current()
      if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].calendar_request_generation ~= generation
          or vim.b[buf].calendar_autodetect_suppressed then return false end
      local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      return editorial_body_text(current) == calendar_body
        and not M._has_calendar_section(current) and _agenda_mode_from_lines(current) ~= 'off'
    end
    local function compare_agenda()
      if not still_current() then return end
      M._check_agenda_duplicates(buf, codes or {}, function(approved)
        if approved and still_current() and vim.b[buf].agenda_review_cancelled ~= true then
          M._start_calendar_analysis(buf)
        end
      end)
    end
    if needs_calendar then compare_agenda(); return end
    if not still_current() then return end
    calendar_recognition.inspect(buf, calendar_body, function(signals)
      if signals and signals.candidate then compare_agenda() end
    end)
  end

  local function start_metadata_and_facebook_after_duplicate()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if not needs_calendar or already_has_calendar_section then
      ai_system({ articlemeta }, { text = true, stdin = rewritten_str }, function(result)
        notifications.schedule(function()
          if not vim.api.nvim_buf_is_valid(buf) then return end
          if result.code ~= 0 then
            notifications.notify("Metadata ophalen mislukt: " .. (result.stderr or ""), vim.log.levels.WARN)
            return
          end
          local meta_lines = vim.split(result.stdout, "\n", { plain = true })
          local new_fm, _ = split_frontmatter_lines(meta_lines)
          if #new_fm > 0 then
            vim.b[buf].cached_metadata = new_fm
            vim.b[buf].cached_metadata_source = rewritten_str
            notify_workflow('Planningsmetadata opgehaald en bewaard.', vim.log.levels.INFO, { buf = buf, kind = 'success', detail = true })
          end
        end)
      end, "AI · Metadata", buf)
    end

    if needs_facebook then
      local prompt = _112_signal_score(rewritten_body_str) >= _112_THRESHOLD
          and "facebook_bericht_112" or "facebook_bericht"
      ai_system({ aitext, prompt }, { text = true, stdin = rewritten_body_str }, function(result)
        notifications.schedule(function()
          if result.code ~= 0 then
            notifications.notify("Facebook-bericht ophalen mislukt: " .. (result.stderr or ""), vim.log.levels.WARN)
            return
          end
          local facebook = vim.trim(result.stdout or "")
          if facebook ~= "" then
            vim.b[buf].cached_facebook_text = facebook
            notify_workflow('Facebooktekst voorbereid en bewaard.', vim.log.levels.INFO, { buf = buf, kind = 'success', detail = true })
          end
          strip_leading_control_line(buf, "^[Ff]acebook%s*:%s*x%s*$")
        end)
      end, "AI · Facebook", buf)
    end
  end

  if options.after_start then options.after_start() end

  vim.b[buf].pubble_duplicate_gate_pending = true
  reconcile_editions_after_rewrite(
    buf,
    rewritten_str,
    options.original_content,
    function(ok, codes, names)
      if not ok then
        settle_duplicate_calendar_gate(buf, false)
        return
      end
      local inherited, reason = inherit_duplicate_review(buf, options.duplicate_review, codes, checked_rewrite_body)
      workflow_log.diagnostic(buf, 'Doublurecontrole · Eerder akkoord na herschrijven', {
        status = inherited and 'reused' or 'unavailable', reason = reason, request_mode = 'na_herschrijven',
      })
      check_duplicate_stage(buf, codes, "na_herschrijven", function(checked)
        if not checked or not vim.api.nvim_buf_is_valid(buf) then return end
        if options.format_article and edition_mode ~= "splitsen" then
          local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
          if editorial_body_text(current) == vim.trim(rewritten_body_str) then
            local review = duplicate_review_snapshot(buf, current)
            M.tussenkopjes_streamer({
              buf = buf, automatic = true,
              done = function(formatted)
                if not vim.api.nvim_buf_is_valid(buf) then return end
                if formatted then
                  local updated = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
                  rewritten_body_str = editorial_body_text(updated)
                  rewritten_str = table.concat(updated, "\n")
                  already_has_calendar_section = M._has_calendar_section(updated)
                  inherit_duplicate_review(buf, review, codes, rewritten_body_str)
                end
                start_metadata_and_facebook_after_duplicate()
                start_calendar_after_duplicate(codes)
              end,
            })
            return
          end
        end
        start_metadata_and_facebook_after_duplicate()
        if edition_mode == "splitsen" then
          generate_edition_versions(
            buf,
            rewritten_body_str,
            options.variant_origin,
            codes,
            names,
            options.edition_tasks,
            options.seo_context,
            options.edit_mode
          )
        end
        start_calendar_after_duplicate(codes)
      end)
    end
  )

  if not options.is_112_template then
    local already_112 = false
    for _, line in ipairs(controls) do
      local key, value = line:match("^(%a[%a%d_]*)%s*:%s*(.-)%s*$")
      if key and value and key:lower() == "rubriek" and value:lower() == "112" then
        already_112 = true
        break
      end
    end
    local score = _112_signal_score(rewritten_body_str)
    if not already_112 and score >= _112_THRESHOLD then
      _offer_112_template(buf, score, "na herschrijven")
    end
  end
end
M._post_full_article_rewrite = post_full_article_rewrite

function M.rewrite_article_buffer(force_general, calendar_reconciled)
  force_general = force_general == true
  local buf = vim.api.nvim_get_current_buf()
  if vim.b[buf].texttools_proposal_review or vim.b[buf].texttools_pending_quote_review then
    notify_workflow('Beoordeel eerst het citaatvoorstel: herstel rechts en gebruik <leader>aY, of behoud de bron met q.', vim.log.levels.WARN)
    return
  end
  if not calendar_reconciled and M._calendar_transition_needed(buf) then
    M._calendar_transition(buf, 'reconcile', { seen = vim.b[buf].calendar_section_seen == true }, function(data)
      if data then vim.api.nvim_buf_call(buf, function() M.rewrite_article_buffer(force_general, true) end) end
    end)
    return
  end
  require('article_activity').clear_instruction(buf)
  local generation = (vim.b[buf].editorial_rewrite_generation or 0) + 1
  vim.b[buf].editorial_rewrite_generation = generation
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- Eén canonieke split: frontmatter, tagblok, grens en staartsecties blijven
  -- buiten de AI-input en worden na de rewrite deterministisch teruggezet.
  local saved_fm, saved_ctrl, body_lines, saved_sections, saved_boundary =
    split_article_parts(lines)
  local source_body = table.concat(body_lines, "\n")
  local resolve_body = editorial_body_text(lines)
  if has_edition_versions_block(saved_sections) then
    if M._edition_versions_regenerate_confirm() ~= 1 then
      notify_workflow("Herschrijven geannuleerd; bestaande krantversies zijn behouden.", vim.log.levels.INFO)
      return
    end
    saved_sections = drop_edition_versions_block(saved_sections)
  end
  local original_for_edition_detection = table.concat(
    reassemble_article(saved_fm, saved_ctrl, body_lines, {}, saved_boundary),
    "\n"
  )

  -- Expliciete foto-/bijschriftregels uit de bron hoeven niet door AI verplaatst
  -- te worden. Haal ze vóór de call uit de body; mediaregels die de AI uit
  -- lopende tekst afleidt worden na de call via dezelfde helper afgevangen.
  local source_media
  body_lines, source_media = extract_media_controls(body_lines)

  -- Detecteer 112-templatestructuur: stuur alleen titel + body naar AI,
  -- niet de plaatsafhankelijke `112 <PLAATS>:` prefix en disclaimer.
  local is_112_template = _parse_112_template(body_lines)
  local seo_context = rewrite_seo_context(saved_ctrl, saved_sections, is_112_template)
  local input
  if is_112_template then
    input = "# " .. is_112_template.titel .. "\n\n" .. table.concat(is_112_template.body_lines, "\n")
  else
    input = table.concat(body_lines, "\n")
  end

  -- De Python-kern kiest het omkeerbare schrijfprofiel. `auto` blijft het
  -- compatibele clientverzoek: eenvoudig-20261021 levert gewone artikeltekst,
  -- behoudplan-20261021 het oude interne plan. Geen aparte classifier-call.
  local rewrite_prompt, rewrite_args = 'journalistiek_schrijven', {}
  local edit_mode = 'auto'
  local edition_mode = "single"
  local edition_tasks
  local function source_body_unchanged()
    if not vim.api.nvim_buf_is_valid(buf) then return false end
    local _, _, current_body = split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    if table.concat(current_body, "\n") == source_body
        and vim.b[buf].editorial_rewrite_generation == generation then return true end
    notify_workflow("Herschrijven niet toegepast: de brontekst is intussen gewijzigd. Start opnieuw.", vim.log.levels.WARN,
      { buf = buf, task_outcome = 'not_applied' })
    return false
  end
  local function run_rewrite()
  if not source_body_unchanged() then return end
  local notice
  local function receive_rewrite(result)
    notifications.schedule(function()
      -- De importbuffer kan tijdens de AI-call door een templatekeuze, vensteractie
      -- of handmatig sluiten verdwijnen. Een laat resultaat heeft dan geen doel.
      if not vim.api.nvim_buf_is_valid(buf) then return end
      if not source_body_unchanged() then return end
      notice = require('editorial_notice').read(result.stderr) or notice
      if require('quote_review').handle(result, { buf = buf, source = input,
        is_current = function() return vim.api.nvim_buf_is_valid(buf)
          and vim.b[buf].editorial_rewrite_generation == generation
          and editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == vim.trim(source_body) end,
        ready = function(text) receive_rewrite({ code = 0, stdout = text }) end,
        fail = function(err) notify_workflow(err, vim.log.levels.WARN, { buf = buf, task_outcome = 'not_applied' }) end,
      }) then return end
      if result.code ~= 0 then
        notify_workflow("Herschrijven kon niet worden afgerond. " .. vim.trim(result.stderr or "")
          .. ' Je tekst is behouden. Bekijk de fout met <leader>kl of :TexttoolsLog; probeer daarna <leader>ar opnieuw.',
          vim.log.levels.ERROR, { buf = buf, task_outcome = 'failed' })
        return
      end
      if vim.trim(result.stdout or '') == '' then
        notifications.notify('Herschrijven gaf geen tekst terug. Je tekst is behouden; probeer opnieuw met <leader>ar.',
          vim.log.levels.ERROR, { buf = buf })
        return
      end

      local new_lines = vim.split(result.stdout, "\n", { plain = true })
      local output_media
      new_lines, output_media = extract_media_controls(new_lines)
      local media_controls = {
        photographer = source_media.photographer or output_media.photographer,
        caption = source_media.caption or output_media.caption,
      }

      -- Bij 112-template: herschreven output terugzetten in de templatestructuur.
      if is_112_template then
        -- Eerste niet-lege regel = nieuwe titel (strip eventuele `# ` prefix van AI).
        local new_titel = ""
        local new_body_lines = {}
        local found_titel = false
        local skip_blank = true
        for _, l in ipairs(new_lines) do
          if not found_titel then
            local t = vim.trim(l):gsub("^#+%s*", "")
            t = t:gsub("^112:%s*", ""):gsub("^112%s+[^:]+:%s*", "")
            if t ~= "" then new_titel = t; found_titel = true end
          elseif skip_blank and vim.trim(l) == "" then
            -- lege regels direct na titel overslaan
          else
            skip_blank = false
            table.insert(new_body_lines, l)
          end
        end
        -- Trim trailing lege regels van body
        while #new_body_lines > 0 and vim.trim(new_body_lines[#new_body_lines]) == "" do
          table.remove(new_body_lines)
        end
        new_lines = {
          is_112_template.prefix .. " " .. new_titel,
          "",
        }
        for _, l in ipairs(new_body_lines) do table.insert(new_lines, l) end
        if is_112_template.heeft_disclaimer then
          table.insert(new_lines, "")
          table.insert(new_lines, _112_DISCLAIMER)
        end
      end

      -- Lees de huidige bufferinhoud opnieuw: de gebruiker kan tijdens het wachten
      -- controleregels bovenaan hebben getypt, of via <leader>ac/<leader>af al een
      -- ## Kalender-/## Facebook-sectie hebben laten toevoegen. Beide blijven behouden
      -- in plaats van overschreven door de volledige buffer-vervanging hieronder.
      local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local duplicate_review = duplicate_review_snapshot(buf, current_lines)
      local current_fm, current_ctrl, _, current_sections, current_boundary =
        split_article_parts(current_lines)
      local final_fm = current_fm
      local final_ctrl = current_ctrl
      final_ctrl = add_media_controls(final_ctrl, media_controls)
      local final_sections = current_sections
      final_sections = drop_edition_versions_block(final_sections)
      local rewritten_body_str = table.concat(new_lines, "\n")
      new_lines = reassemble_article(
        final_fm,
        final_ctrl,
        new_lines,
        final_sections,
        current_boundary or saved_boundary
      )

      local rewritten_str = table.concat(new_lines, "\n")
      require('article_notices').replace_content(buf, new_lines)
      notify_workflow(edition_mode == 'splitsen'
          and 'Aparte krantversies aangevraagd met Persberichten bewerken (<leader>ar). Controleer de krantversies.'
          or 'Herschreven met Persberichten bewerken (<leader>ar), met automatische redactie. Controleer de tekst.',
        vim.log.levels.INFO, { buf = buf, kind = 'success', inline = true, notice_key = 'rewrite-method',
          resolved = true, task_outcome = edition_mode ~= 'splitsen' and 'applied' or nil })
      if edition_mode ~= "splitsen" then
        mark_ai_rewrite_completed(buf)
      else
        vim.b[buf].send_ai_rewrite_completed = false
      end
      require('editorial_notice').show(buf, notice, split_article_parts)
      M._post_full_article_rewrite({
        buf = buf,
        document = rewritten_str,
        body = rewritten_body_str,
        controls = final_ctrl,
        original_content = original_for_edition_detection,
        edition_mode = edition_mode,
        edition_tasks = edition_tasks,
        variant_origin = input,
        seo_context = seo_context,
        edit_mode = edit_mode,
        is_112_template = is_112_template ~= nil,
        duplicate_review = duplicate_review,
        format_article = true,
      })
    end)
  end
  if edition_mode == "splitsen" then
    -- Alleen de duurzame gedeelde bron klaarzetten. Geen tussenherschrijf-AI:
    -- alle definitieve teksten komen rechtstreeks uit het origineel.
    receive_rewrite({ code = 0, stdout = input, stderr = "" })
  else
    -- Geen aansluitende Kampen-AI die een gekopieerde body alsnog redigeert;
    -- de gedeelde huisstijl zit in de schrijfprompt en kopcorrectie in Python.
    local rewrite_cmd = { aitext, rewrite_prompt }
    vim.list_extend(rewrite_cmd, rewrite_args)
    append_seo_context(rewrite_cmd, seo_context)
    vim.list_extend(rewrite_cmd, { '--edit-mode', edit_mode })
    vim.list_extend(rewrite_cmd, { '--quote-review-json', '--editorial-notice' })
    append_reference_date(rewrite_cmd, buf)
    ai_system(rewrite_cmd, { text = true, stdin = input }, receive_rewrite, "AI · Herschrijven", buf)
  end
  end

  -- Ook na import eerst de bestemming bepalen: de moduskeuze moet vóór de
  -- AI-call vallen, zodat de algemene versie rechtstreeks het origineel krijgt.
  local function with_resolved(resolved)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if vim.b[buf].editorial_rewrite_generation ~= generation then return end
    if editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) ~= resolve_body then
      notify_workflow("Herschrijven geannuleerd: de buffer is tijdens de editiecheck gewijzigd. Start opnieuw.", vim.log.levels.WARN)
      return
    end
    local codes = resolved and type(resolved.editions) == "table" and resolved.editions or {}
    local names = resolved and resolved.names or nil
    local strategy = resolved and resolved.rewrite_strategies
    local advice_controls
    local function controls_for_advice(lines)
      -- Het schrijfadvies kan zelf een logregel boven de artikelgrens zetten.
      local _, controls = split_article_parts(require('article_notices').content_lines(lines))
      return controls
    end
    local function continue_after_mode_choice(choice)
      if not vim.api.nvim_buf_is_valid(buf) then return end
      if vim.b[buf].editorial_rewrite_generation ~= generation then return end
      local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      if editorial_body_text(current_lines) ~= resolve_body then
        notify_workflow("Herschrijven geannuleerd: de buffer is tijdens de keuze gewijzigd. Start opnieuw.", vim.log.levels.WARN)
        return
      end
      if advice_controls and not vim.deep_equal(controls_for_advice(current_lines), advice_controls) then
        notify_workflow('Herschrijven geannuleerd: de artikelinstellingen zijn tijdens de keuze gewijzigd. Start opnieuw.',
          vim.log.levels.WARN)
        return
      end
      if #codes >= 2 then
        workflow_log.decision(buf, 'Herschrijven · Strategie',
          choice == 0 and 'annuleren' or choice == 1 and 'algemeen' or 'gericht', codes)
        if choice == 0 then
          notify_workflow("Herschrijven geannuleerd.", vim.log.levels.INFO)
          return
        elseif choice == 1 then
          edition_mode = "algemeen"
          rewrite_prompt = 'krantversie_algemeen'
          rewrite_args = { '--editions', table.concat(codes, ',') }
        else
          edition_mode = "splitsen"
          edition_tasks = strategy and strategy.options[choice] and strategy.options[choice].tasks
        end
      elseif #codes == 1 and (
          resolved.has_explicit_editions == true
          or high_confidence_detection(resolved) ~= nil
        )
      then
        -- Ook de gewone eenkrant-route krijgt de centrale editiecontext. Zo
        -- gebruikt een expliciete of betrouwbaar herkende bestemming dezelfde
        -- verspreidingsgebiedkennis als een gesplitste krantversie. De stille
        -- De-Brug-default zonder inhoudelijk signaal blijft bewust de algemene
        -- journalistieke rewrite gebruiken.
        rewrite_prompt = 'krantversie'
        rewrite_args = { '--edition', codes[1] }
      end
      if vim.b[buf].pubble_duplicate_check_running == true then
        M._pending_duplicate_rewrites[buf] = { generation = generation, force_general = force_general }
        notify_workflow('Herschrijven wacht op de doublurecontrole.', vim.log.levels.INFO,
          { buf = buf, kind = 'progress' })
        return
      end
      if duplicate_check_is_current(buf) or #codes == 0 then
        run_rewrite()
        return
      end
      check_duplicate_stage(buf, codes, "voor_herschrijven", function(approved)
        if not approved or not vim.api.nvim_buf_is_valid(buf) then return end
        if editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) ~= resolve_body then
          -- Tijdens de leescontrole mag worden geredigeerd. Start de echte
          -- rewrite op de nieuwste bron, zonder deze scan opnieuw te draaien.
          vim.api.nvim_buf_call(buf, function() M.rewrite_article_buffer(force_general, true) end)
        else run_rewrite() end
      end)
    end
    if #codes >= 2 then
      advice_controls = controls_for_advice(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      M._edition_advice_async(buf, input, codes, strategy, function(advised)
        if not vim.api.nvim_buf_is_valid(buf)
            or vim.b[buf].editorial_rewrite_generation ~= generation then return end
        local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        if editorial_body_text(current_lines) ~= resolve_body
            or not vim.deep_equal(controls_for_advice(current_lines), advice_controls) then
          notify_workflow('Herschrijven geannuleerd: de tekst is tijdens het advies gewijzigd. Start opnieuw.',
            vim.log.levels.WARN)
          return
        end
        strategy = advised
        if strategy and strategy.assessment_status == 'assessed' then
          notify_workflow(strategy.recommendation_reason, vim.log.levels.INFO,
            { buf = buf, inline = true, kind = 'info', notice_key = 'rewrite-angle-advice', resolved = true })
        end
        M._edition_mode_choice_async(codes, names, strategy, continue_after_mode_choice, force_general)
      end, force_general)
      return
    end
    continue_after_mode_choice(1)
  end

  -- De plaatsencontrole hoort bij de import; daar ziet de redacteur de
  -- bestemming en de SUGGESTIE-regel. Hier wordt alleen nog gevraagd wanneer
  -- die eerste controle er niet is geweest (een zelf getypte of geplakte
  -- buffer komt nooit langs de importroute) of wanneer de tekst sindsdien naar
  -- andere kranten is gaan wijzen. Anders zou één stil herkende plaats de hele
  -- herschrijving bepalen zonder dat iemand het ziet.
  local function check_places_then(resolved)
    if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].editorial_rewrite_generation ~= generation then return end
    local codes = resolved and type(resolved.editions) == "table" and resolved.editions or {}
    if not edition_places_need_question(vim.b[buf].edition_places_signature, resolved, codes) then
      remember_edition_places(buf, resolved)
      with_resolved(resolved)
      return
    end
    local extra = unchosen_edition_places(resolved, codes)

    local choice = M._edition_places_confirm(resolved, codes, resolved and resolved.names)
    remember_edition_places(buf, resolved)
    if choice ~= 1 and choice ~= 2 then
      notify_workflow("Herschrijven geannuleerd.", vim.log.levels.INFO)
      return
    end
    if choice == 2 then
      -- Niet meenemen, maar wel zichtbaar laten staan wat er gevonden is.
      apply_edition_suggestions(buf, codes, resolved)
      local _, fresh_ctrl = split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      saved_ctrl = fresh_ctrl
      resolve_body = editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      with_resolved(resolved)
      return
    end

    -- Toevoegen verandert de bestemming, dus strategie en editiecontext moeten
    -- opnieuw worden bepaald; het resultaat van zojuist klopt dan niet meer.
    local merged = vim.list_extend(vim.deepcopy(codes), extra)
    set_edition_codes(buf, merged)
    local fresh_fm, fresh_ctrl, fresh_body, _, fresh_boundary =
      split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    saved_ctrl = fresh_ctrl
    resolve_body = editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    notify_workflow(
      "Bestemming aangevuld: " .. edition_names(merged) .. ".",
      vim.log.levels.INFO
    )
    resolve_editions_for_content(
      buf,
      table.concat(reassemble_article(fresh_fm, fresh_ctrl, fresh_body, {}, fresh_boundary), "\n"),
      function(again) with_resolved(again or resolved) end
    )
  end

  resolve_editions_for_content(buf, original_for_edition_detection, check_places_then)
end

function M.visual_rewrite()
  run_on_visual_selection("journalistiek_schrijven", false)
end

-- Agenda-doublurecontrole: staat dit evenement al in de eigen online agenda?
-- Bewust zo vroeg mogelijk, nog vóór de kalender-AI: texttools haalt de datums
-- desnoods AI-vrij uit de ruwe tekst, zodat er niets verwerkt is als blijkt dat
-- het item al bestaat. Weigeren stopt alleen het agenda-item; web en print gaan
-- gewoon door, precies zoals reject_calendar() al regelt.
local function agenda_duplicate_candidates(buf, codes, done, prepared_lines)
  local file = vim.fn.tempname() .. ".md"
  local reviewed_lines = prepared_lines or vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if vim.fn.writefile(reviewed_lines, file) ~= 0 then
    done(nil)
    return
  end
  local cmd = {
    texttools_python, "-m", "texttools.agenda_cli", "--json",
    "artikel-doublures", file, "--editie", table.concat(codes, ","),
  }
  local trace = workflow_log.start(buf, 'Agenda · Doublurecontrole', { command = 'artikel-doublures' })
  local function handle(result)
    notifications.schedule(function()
      vim.fn.delete(file)
      local ok, data = pcall(vim.fn.json_decode, result.stdout or "")
      if result.code ~= 0 or not ok or type(data) ~= "table" or data.version ~= 1 then
        workflow_log.finish(trace, 'failed', { exit_code = result.code })
        -- Een mislukte controle mag de import niet blokkeren; melden volstaat.
        notify_workflow(
          "Agenda-doublurecontrole overgeslagen (controle mislukt).",
          vim.log.levels.WARN, { buf = buf, action = 'Agenda · Doublurecontrole', notice_key = 'agenda-review' }
        )
        done(nil)
        return
      end
      workflow_log.finish(trace, 'succeeded', { exit_code = result.code })
      data.reviewed_markdown = table.concat(reviewed_lines, '\n')
      done(data)
    end)
  end
  handle = notifications.bind(buf, handle)
  local started, err = pcall(notifications.system, cmd, workflow_log.with_environment({ text = true }, trace), handle)
  if not started then handle({ code = 1, stderr = tostring(err) }) end
end

local function agenda_comparison_text(buf)
  local revision = M._duplicate_review_revision(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  return vim.json.encode({ revision[3], revision[4] })
end

function M._agenda_duplicate_fingerprint(lines, codes)
  local revision = M._duplicate_review_revision(lines)
  return vim.fn.sha256(vim.json.encode({ codes or {}, M._duplicate_scope_hint(lines), revision[1], revision[3], revision[4] }))
end

local function agenda_duplicate_prompt(buf, data, done, publication)
  local snapshot = data.reviewed_markdown or table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  if type(data.selection_report) == 'table' and data.selection_report.review_version == 1 then
    pubble_duplicates.show(data.selection_report, function(accepted)
      -- nil preserves the existing safe cancellation path, including aw.
      done(accepted and true or nil, accepted and data.selection_report.selection_applied)
    end, {
      selection_review = true,
      is_current = function() return vim.api.nvim_buf_is_valid(buf) end,
      on_apply = function(report, selections, applied)
        if not vim.api.nvim_buf_is_valid(buf) then applied(false); return end
        require('duplicate_review').apply(buf, report, selections, applied, snapshot, true)
      end,
    })
    return
  end
  local candidates = {}
  for _, item in ipairs(data.candidates or {}) do
    -- Alleen presentatie: vergelijking en kandidaatselectie blijven in Python.
    candidates[#candidates + 1] = {
      headline = item.bestaand_titel,
      review_key = item.review_key,
      kind = item.kind or 'agenda',
      publications = { item.publication or item.editie },
      comparison = { headline = item.artikel_titel or 'Huidig artikel', date = item.artikel_datum },
      variants = { {
        publication = item.publication or item.editie, headline = item.bestaand_titel,
        kind = item.kind or 'agenda',
        display_date_label = item.bestaand_datum,
        text = item.bestaand_tekst or '', location = item.bestaand_locatie,
        city = item.bestaand_stad, editor_url = item.url,
      } },
    }
  end
  pubble_duplicates.show({ candidates = candidates }, function(choice)
    if choice == 'reject' then done(false)
    elseif choice == true then done(true)
    else done(nil) end
  end, {
    title = 'Mogelijke doublures',
    kind = 'agenda',
    comparison_heading = 'Nieuw agenda-item ter vergelijking',
    approve_label = publication and 'de agenda toch publiceren' or 'toch een agendabericht voorbereiden',
    reject_label = publication and 'Zonder agenda verder met verzenden'
      or 'Doorgaan met bewerken, zonder agendabericht te maken',
    cancel_label = publication and 'Verzending afbreken' or 'Sluiten; agenda-keuze uitstellen, bewerken kan verder',
    on_mark = function(candidate, marked)
      require('duplicate_review').mark_agenda(candidate.review_key, marked, buf)
    end,
    is_current = function()
      return vim.api.nvim_buf_is_valid(buf)
    end,
  })
end

M._agenda_duplicate_candidates = agenda_duplicate_candidates
M._agenda_duplicate_confirm = agenda_duplicate_prompt

function M._agenda_duplicate_is_current(buf, codes)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if _agenda_mode_from_lines(lines) == 'off' then return true end
  local fingerprint = M._agenda_duplicate_fingerprint(lines, codes)
  return vim.b[buf].agenda_duplicate_checked_fingerprint == fingerprint
    or vim.b[buf].agenda_duplicate_accepted_fingerprint == fingerprint
end

-- De controle mag twee keer: eerst op de ruwe tekst, nog vóór de kalender-AI,
-- en daarna nog eens zodra het kalenderblok bestaat en titel en locatie
-- opgeschoond zijn. Niet vaker: is er al met het kalenderblok vergeleken, of
-- heeft de redacteur al besloten het item tóch aan te maken, dan is de vraag
-- beantwoord. Zo kost een gemiste treffer op ruwe tekst geen dubbel agenda-item.
function M._check_agenda_duplicates(buf, codes, done, prepared_lines, publication)
  if publication and vim.api.nvim_buf_is_valid(buf) then
    -- q stopt één verzendpoging, niet alle volgende. Oud AI-werk blijft door
    -- het verhoogde generatienummer ongeldig.
    vim.b[buf].agenda_review_cancelled = false
  elseif vim.api.nvim_buf_is_valid(buf) and vim.b[buf].agenda_review_cancelled == true then
    done(false)
    return
  end
  if publication and not prepared_lines and not duplicate_check_is_current(buf) then
    -- Vóór staging: web en agenda samen, zodat n de actuele bron kan aanpassen
    -- voordat er een tijdelijke publicatiekopie wordt vastgezet.
    check_duplicate_stage(buf, codes, 'verzenden', done)
    return
  end
  local source_snapshot = vim.api.nvim_buf_is_valid(buf) and agenda_comparison_text(buf) or nil
  local publication_revision = publication and vim.api.nvim_buf_is_valid(buf) and require('buffer_revision').capture(buf) or nil
  local review_generation = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].manual_calendar_generation or nil
  local fingerprint = nil
  if vim.api.nvim_buf_is_valid(buf) and type(codes) == "table" and #codes > 0 then
    local current_lines = prepared_lines or vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if _agenda_mode_from_lines(current_lines) == "off" then
      done(true) -- Een geweigerd agenda-item hoeft niet op doublures te worden gecontroleerd.
      return
    end
    fingerprint = M._agenda_duplicate_fingerprint(current_lines, codes)
  end
  if not vim.api.nvim_buf_is_valid(buf)
      or type(codes) ~= "table" or #codes == 0
      or vim.b[buf].agenda_duplicate_checked_fingerprint == fingerprint
      or vim.b[buf].agenda_duplicate_accepted_fingerprint == fingerprint then
    done(true)
    return
  end
  vim.b[buf].agenda_duplicate_editions = codes
  M._agenda_duplicate_candidates(buf, codes, function(data)
    if not vim.api.nvim_buf_is_valid(buf) then
      done(false)
      return
    end
    if vim.b[buf].manual_calendar_generation ~= review_generation then done(false); return end
    local source_changed = agenda_comparison_text(buf) ~= source_snapshot
      or (publication_revision and not require('buffer_revision').matches(buf, publication_revision))
    if source_changed then vim.b[buf].send_requested = false end
    local errors = type(data) == "table" and (data.errors or {}) or {}
    local check_complete = #errors == 0
    if type(data) == 'table' and data.pending == true then
      notify_workflow(data.message or 'Agenda nog niet compleet. Vul aan bij ## Kalender.',
        vim.log.levels.INFO, { buf = buf, action = 'Agenda · Doublurecontrole', notice_key = 'agenda-review' })
      done(not publication and not source_changed)
      return
    end
    if type(data) == "table" and data.performed == true then
      vim.b[buf].agenda_duplicate_check_source = data.bron or "ruwe tekst"
      if check_complete and not source_changed and #(data.candidates or {}) == 0 then
        require('agenda_checkpoint').remember(buf, data)
        vim.b[buf].agenda_duplicate_checked_fingerprint = M._agenda_duplicate_fingerprint(
          vim.api.nvim_buf_get_lines(buf, 0, -1, false), codes)
      end
    end
    if #errors > 0 then
      notify_workflow(
        "Agenda-doublurecontrole was niet volledig: " .. table.concat(errors, "; "),
        vim.log.levels.WARN, { buf = buf, action = 'Agenda · Doublurecontrole', notice_key = 'agenda-review' }
      )
    end
    if type(data) == 'table' and data.performed == true and check_complete then
      local count = #(data.candidates or {})
      notify_workflow(count == 0 and 'Agenda-doublurecontrole afgerond: geen mogelijke doublures gevonden.'
        or ('Agenda-doublurecontrole afgerond: %d mogelijke doublure(s) gevonden.'):format(count),
        vim.log.levels.INFO, { buf = buf, action = 'Agenda · Doublurecontrole', kind = count == 0 and 'success' or nil,
          resolved = true, notice_key = 'agenda-review',
          status = count > 0 and 'Mogelijke agenda-doublures gevonden' or nil })
    elseif type(data) == 'table' and data.performed == false and check_complete then
      notify_workflow('Agenda-doublurecontrole niet uitgevoerd: geen vergelijking nodig of controle uitgeschakeld.',
        vim.log.levels.INFO, { buf = buf })
    end
    if not data or data.performed ~= true or #(data.candidates or {}) == 0 then
      if publication and (not data or #errors > 0 or data.performed == nil) then
        notify_workflow('Agenda-doublurecontrole kon niet worden afgerond. Er is niets verzonden; probeer opnieuw met <leader>aw.',
          vim.log.levels.WARN, { buf = buf, notice_key = 'agenda-review' })
        done(false)
        return
      end
      done(not publication or not source_changed)
      return
    end
    M._agenda_duplicate_confirm(buf, data, function(keuze, selection_applied)
      if not vim.api.nvim_buf_is_valid(buf) then done(false); return end
      if vim.b[buf].manual_calendar_generation ~= review_generation then done(false); return end
      source_changed = source_changed or agenda_comparison_text(buf) ~= source_snapshot
        or (publication_revision and not require('buffer_revision').matches(buf, publication_revision))
      if source_changed then vim.b[buf].send_requested = false end
      if keuze == nil then
        M._cancel_calendar_preparation(buf)
        notify_workflow(
          publication and 'Verzending afgebroken bij de agenda-beoordeling. Start opnieuw met <leader>aw.'
            or 'Agenda-keuze uitgesteld. Bewerken kan verder; <leader>ac maakt alsnog een kalenderwerkblok.',
          vim.log.levels.WARN, { buf = buf, action = 'Agenda · Beoordeling', notice_key = 'agenda-review' }
        )
        done(not publication)
        return
      elseif selection_applied then
        if check_complete then require('agenda_checkpoint').remember(buf, data) end
        if check_complete and not source_changed then
          vim.b[buf].agenda_duplicate_accepted_fingerprint = M._agenda_duplicate_fingerprint(
            vim.api.nvim_buf_get_lines(buf, 0, -1, false), codes)
        end
        vim.b[buf].send_requested = false
        done(not publication)
        return
      elseif keuze then
        if check_complete and not source_changed then
          require('agenda_checkpoint').remember(buf, data)
          vim.b[buf].agenda_duplicate_accepted_fingerprint = M._agenda_duplicate_fingerprint(
            vim.api.nvim_buf_get_lines(buf, 0, -1, false), codes)
        end
        notify_workflow(
          publication and 'Agenda-publicatie bewust bevestigd ondanks een gelijkend item.'
            or 'Agendabericht wordt voorbereid ondanks een gelijkend item.',
          vim.log.levels.INFO, { buf = buf, action = 'Agenda · Beoordeling', notice_key = 'agenda-review', resolved = true }
        )
      else
        vim.b[buf].agenda_duplicate_rejected = true
        M.reject_calendar(
          buf,
          "Agenda overgeslagen voor dit artikel. Web en krant gaan door."
        )
      end
      done(not publication or not source_changed)
    end, publication)
  end, prepared_lines)
end

-- Volledige handmatige hercontrole: herlees ook eerder uitgesloten kanalen en
-- afgewezen treffers, zonder de opgeslagen keuzes vooraf te wissen. q bewaart
-- expliciete aanpassingen, sluiten zonder bewaren verandert geen besluiten.
function M.recheck_duplicates(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf].pubble_duplicate_check_running == true then
    notify_workflow("De doublurecontrole loopt al.", vim.log.levels.INFO, { kind = 'progress' })
    return
  end
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  M._calendar_edition_resolver(buf, text, function(resolved, err)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if type(resolved) ~= 'table' or type(resolved.editions) ~= 'table' then
      local reason = type(err) == 'string' and vim.trim(err) or ''
      notify_workflow('Doublurecontrole niet gestart: '
        .. (reason ~= '' and reason or 'editiebepaling gaf geen geldig resultaat.')
        .. ' Controleer de invoer en probeer opnieuw met <leader>ad.', vim.log.levels.WARN, { buf = buf })
      return
    end
    local codes = resolved and type(resolved.editions) == "table" and resolved.editions or {}
    if #codes == 0 then
      notify_workflow(
        "Geen editie bekend; doublurecontrole niet gedraaid.",
        vim.log.levels.WARN
      )
      return
    end
    vim.b[buf].pubble_duplicate_checked_body = nil
    vim.b[buf].pubble_duplicate_checked_editions = nil
    vim.b[buf].pubble_duplicate_editing_review = nil
    -- De gedeelde runner toont de echte kanaaluitkomst; geen tweede generieke
    -- 'opnieuw gedraaid'-melding die succes suggereert na uitstel/deelfout.
    M._check_duplicate_stage(buf, codes, "hercontroleren", function() end, nil, true)
  end, true)
end

require("user_dialog").keymap("n", "<leader>ad", function() M.recheck_duplicates() end, {
  desc = "Volledige doublurecontrole, inclusief eerdere keuzes",
})

require("user_dialog").keymap("n", "<leader>ar", M.rewrite_article_buffer, {
  desc = "Herschrijven: volledig naar krantenstijl, ook de body (ruwe tekst)",
})

require("user_dialog").keymap("n", "<leader>aA", function()
  M.rewrite_article_buffer(true)
end, {
  desc = "Herschrijven: één algemene tekst voor alle gekozen kranten",
})

require("user_dialog").keymap("n", "<leader>ak", M.localize_article_buffer, {
  desc = "Lo[k]aliseren: zelfde tekst, per krant alleen naam/mail/domein (geen AI)",
})

require("user_dialog").keymap("v", "<leader>ai", M.visual_rewrite, {
  desc = "Selectie direct herschrijven naar krantenstijl",
})

-- Begrensde adapter voor de éénregelige scalars die Python/PyYAML afgeeft.
-- Quotes verwijderen is niet genoeg: YAML single quotes escapet ' als ''.
local function yaml_scalar(val)
  if not val or val == "" or val == "null" or val == "~" then return nil end
  if val:sub(1, 1) == "'" and val:sub(-1) == "'" then
    return (val:sub(2, -2):gsub("''", "'"))
  end
  if val:sub(1, 1) == '"' and val:sub(-1) == '"' then
    local ok, decoded = pcall(vim.json.decode, val)
    if ok and type(decoded) == "string" then return decoded end
    -- YAML heeft naast JSON enkele eigen escapes (PyYAML kan deze gebruiken).
    local escapes = {
      ["0"] = "\0", a = "\7", b = "\8", t = "\t", n = "\n", v = "\11",
      f = "\12", r = "\r", e = "\27", [" "] = " ", ['"'] = '"',
      ["/"] = "/", ["\\"] = "\\", N = "\194\133", _ = "\194\160",
      L = "\226\128\168", P = "\226\128\169",
    }
    local parts, inner, index = {}, val:sub(2, -2), 1
    while index <= #inner do
      local char = inner:sub(index, index)
      if char == "\\" then
        local code = inner:sub(index + 1, index + 1)
        local size = ({ x = 2, u = 4, U = 8 })[code]
        local hex = size and inner:sub(index + 2, index + 1 + size)
        if hex and #hex == size and hex:match("^%x+$") then
          local point = tonumber(hex, 16)
          if point <= 0x10ffff and not (point >= 0xd800 and point <= 0xdfff) then
            table.insert(parts, vim.fn.nr2char(point))
            index = index + size + 2
          else
            return val -- Geen corrupte waarde stil als geldige scalar behandelen.
          end
        elseif escapes[code] then
          table.insert(parts, escapes[code])
          index = index + 2
        else
          return val
        end
      else
        table.insert(parts, char)
        index = index + 1
      end
    end
    return table.concat(parts)
  end
  return val -- Ongequote apostrofs zijn gewone tekst, geen YAML-escapes.
end

-- Read calendar fields from YAML frontmatter lines.
local function extract_calendar_frontmatter(lines)
  local fields = {}
  local in_fm = false
  local in_calendar = false
  local dash_count = 0
  local list_key = nil

  for _, line in ipairs(lines) do
    if line == "---" then
      dash_count = dash_count + 1
      if dash_count == 1 then
        in_fm = true
      elseif dash_count == 2 then
        break
      end
    elseif in_fm then
      if line:match("^calendar:") then
        in_calendar = true
      elseif in_calendar then
        if not line:match("^  ") then
          in_calendar = false
        else
          local key, val = line:match("^  ([%w_]+):%s*(.*)$")
          if key then
            list_key = nil
            if (key == "recurrence_days" or key == "recurrence_excluded_dates" or key == "web_notes" or key == "missing_event_fields")
                and (val == "" or val == "[]") then
              fields[key] = {}
              if val == "" then list_key = key end
            elseif val ~= "" and val ~= "null" and val ~= "~" then
              fields[key] = yaml_scalar(val)
            end
          else
            local list_val = line:match("^  %- (.+)%s*$")
            if list_val and list_key and type(fields[list_key]) == "table" then
              local clean = yaml_scalar(list_val)
              if clean then table.insert(fields[list_key], clean) end
            end
          end
        end
      end
    end
  end
  return fields
end

-- Meervoudige kalenderdata gebruikt calendar.items. We lezen alleen de
-- redactierelevante scalars; Pubble-ID's blijven uitsluitend in frontmatter.
local function extract_calendar_items(lines)
  local items = {}
  local in_fm = false
  local in_calendar = false
  local in_items = false
  local dash_count = 0
  local current = nil
  local list_key = nil

  for _, line in ipairs(lines) do
    if line == "---" then
      dash_count = dash_count + 1
      if dash_count == 1 then
        in_fm = true
      elseif dash_count == 2 then
        break
      end
    elseif in_fm then
      if line:match("^calendar:") then
        in_calendar = true
      elseif in_calendar then
        if not line:match("^  ") then
          in_calendar = false
        elseif line:match("^  items:%s*$") then
          in_items = true
        elseif in_items then
          local item_key = line:match("^  %- item_key:%s*(.+)%s*$")
          if item_key then
            current = { item_key = yaml_scalar(item_key) }
            table.insert(items, current)
            list_key = nil
          elseif current then
            local key, val = line:match("^    ([%w_]+):%s*(.*)$")
            if key then
              list_key = nil
              if (key == "recurrence_days" or key == "recurrence_excluded_dates" or key == "web_notes" or key == "missing_event_fields" or key == "editions")
                  and (val == "" or val == "[]") then
                current[key] = {}
                if val == "" then list_key = key end
              elseif key == "editions" and (val == "null" or val == "~") then
                current.editions = "kiezen"
              else
                local scalar = yaml_scalar(val)
                if scalar then current[key] = scalar end
              end
            else
              local list_val = line:match("^    %- (.+)%s*$")
              if list_val and list_key and type(current[list_key]) == "table" then
                local scalar = yaml_scalar(list_val)
                if scalar then table.insert(current[list_key], scalar) end
              end
            end
          end
        end
      end
    end
  end
  return items
end

-- Build lines for the ## Kalender review section from frontmatter fields.
local function build_calendar_section_lines(lines)
  local f = extract_calendar_frontmatter(lines)
  local items = extract_calendar_items(lines)
  local is_multiple = f.mode == "multiple" or #items > 0
  -- Een incomplete maar echte kandidaat moet juist zichtbaar zijn zodat de
  -- redacteur alleen de ontbrekende velden kan aanvullen. Voorheen verdween
  -- ieder enkelvoudig item met calendar_ready=false volledig en leek de
  -- herkenning ten onrechte mislukt. Een echte niet-kandidaat blijft verborgen.
  if not is_multiple
      and f.calendar_ready ~= "true"
      and f.event_candidate ~= "true" then
    return nil
  end
  if is_multiple and #items == 0 then return nil end

  local section = { "", "---", "", "## Kalender", "" }
  if f.needs_manual_check == "true" and f.manual_check_reason then
    table.insert(section, "<!-- Controle nodig: " .. f.manual_check_reason .. " -->")
    table.insert(section, "")
  end
  local function add(target, label, val, editable_empty)
    if val and val ~= "" then
      table.insert(target, label .. ": " .. val)
    elseif editable_empty then
      table.insert(target, label .. ":")
    end
  end

  local missing_hints = {
    calendar_title = "Titel (`Titel: ...`)",
    date = "Datum (`Datum: YYYY-MM-DD`, bijvoorbeeld `Datum: 2026-09-03`)",
    event_date = "Datum (`Datum: YYYY-MM-DD`, bijvoorbeeld `Datum: 2026-09-03`)",
    start_time = "Tijd (`Tijd: HH:MM`, bijvoorbeeld `Tijd: 10:00`)",
    location_name = "Locatie (`Locatie: ...`)",
    city = "Stad (`Stad: ...`)",
    calendar_body = "agendatekst (na een lege regel onder de velden)",
    recurrence_until = "Herhaal tot (`Herhaal tot: YYYY-MM-DD`)",
    schedule_mode = "Openingsschema (gebruik Herhaling bij gelijke tijden en losse items bij wisselende tijden)",
    recurrence_exclusions_note = "Uitsluitingen (vul Uitgesloten datums in en verwijder Uitsluitingen controleren)",
  }

  local function add_missing_hint(target, missing)
    if type(missing) == "string" then missing = { missing } end
    if type(missing) ~= "table" or #missing == 0 then return end
    local rendered = {}
    for _, field in ipairs(missing) do
      table.insert(rendered, missing_hints[field] or field)
    end
    table.insert(target, "")
    table.insert(target, "<!-- Ontbreekt: " .. table.concat(rendered, "; ") .. " -->")
  end

  local function add_item(target, item)
    if type(item.editions) == "table" then
      add(target, "Editie", #item.editions > 0 and table.concat(item.editions, ", ") or "geen")
    elseif item.editions then
      add(target, "Editie", item.editions)
    end
    add(target, "Titel",       item.calendar_title or item.event_title, true)
    add(target, "Datum",       item.event_date, true)
    add(target, "Einddatum",   item.event_end_date)
    add(target, "Herhaling",   item.recurrence)
    if type(item.recurrence_days) == "table" and #item.recurrence_days > 0 then
      add(target, "Dagen", table.concat(item.recurrence_days, ", "))
    end
    add(target, "Herhaal tot", item.recurrence_until, item.recurrence ~= nil and item.recurrence ~= "")
    if type(item.recurrence_excluded_dates) == "table" and #item.recurrence_excluded_dates > 0 then
      add(target, "Uitgesloten datums", table.concat(item.recurrence_excluded_dates, ", "))
    end
    add(target, "Agendavorm", item.schedule_mode)
    add(target, "Uitsluitingen controleren", item.recurrence_exclusions_note)
    add(target, "Tijd",        item.start_time, true)
    add(target, "Eindtijd",    item.end_time)
    add(target, "Locatie",     item.location_name, true)
    add(target, "Adres",       item.location_address)
    add(target, "Stad",        item.city, true)

    if item.calendar_ready ~= "true" and item.missing_event_fields then
      add_missing_hint(target, item.missing_event_fields)
    end
    if item.calendar_body and item.calendar_body ~= "" then
      table.insert(target, "")
      table.insert(target, item.calendar_body)
    end
    if type(item.web_notes) == "table" then
      for _, note in ipairs(item.web_notes) do
        table.insert(target, "<!-- " .. note .. " · o = openen -->")
      end
    end
  end

  if is_multiple then
    for index, item in ipairs(items) do
      local title = item.calendar_title or item.event_title or ("Agenda-item " .. index)
      table.insert(section, "### " .. index .. ". " .. title)
      table.insert(section, "<!-- calendar-key: " .. (item.item_key or ("event-" .. index)) .. " -->")
      table.insert(section, "")
      add_item(section, item)
      if index < #items then table.insert(section, "") end
    end
    return section
  end

  add_item(section, f)

  -- Section is only useful if we got at least one real field beyond the header
  if #section <= 5 then return nil end
  return section
end

M._build_calendar_section_lines = build_calendar_section_lines

-- Strip an existing ## Kalender section (and preceding --- separator).
local function strip_calendar_section(lines)
  local found = false
  for _, line in ipairs(lines or {}) do
    if vim.trim(line):match("^## Kalender%s*$") then
      found = true
      break
    end
  end
  if not found then return lines end

  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  local kept, skipping = {}, false
  for _, line in ipairs(sections) do
    if vim.trim(line):match("^## Kalender%s*$") then
      skipping = true
    elseif skipping and line:match("^## %S") then
      skipping = false
      table.insert(kept, line)
    elseif not skipping then
      table.insert(kept, line)
    end
  end
  while #kept > 0 and (vim.trim(kept[1]) == "" or vim.trim(kept[1]) == "---") do
    table.remove(kept, 1)
  end
  while #kept > 0 and (vim.trim(kept[#kept]) == "" or vim.trim(kept[#kept]) == "---") do
    table.remove(kept)
  end
  return reassemble_article(fm, ctrl, body, kept, has_boundary)
end

local function has_calendar_section(lines)
  for _, line in ipairs(lines or {}) do
    local heading = vim.trim(line)
    if heading:match("^## Kalender%s*$") or heading:match("^#### Kalender%s*$") then return true end
  end
  return false
end
M._has_calendar_section = has_calendar_section

-- Alleen Nederlandse presentatie van de ontbreekt-/reviewvelden uit Python;
-- geen tweede validatie van kalendergegevens in de client.
local function calendar_notice(meta_lines)
  local fields = extract_calendar_frontmatter(meta_lines)
  if fields.skip_reason == 'outside_coverage' and fields.skip_message then
    return fields.skip_message, vim.log.levels.WARN
  end
  local items = extract_calendar_items(meta_lines)
  if #items == 0 then items = { fields } end
  local labels = {
    date = 'Datum', event_date = 'Datum', calendar_title = 'Titel',
    start_time = 'Tijd', location_name = 'Locatie', city = 'Plaats',
    calendar_body = 'Agendatekst',
    recurrence_until = 'Herhaal tot', schedule_mode = 'Openingsschema',
    recurrence_exclusions_note = 'Uitgesloten datums controleren',
  }
  local details = {}
  local needs_opening_schedule = false
  local needs_schedule_choice = false
  for index, item in ipairs(items) do
    local missing, seen = {}, {}
    local raw = item.missing_event_fields
    if type(raw) == 'string' then raw = { raw } end
    for _, field in ipairs(type(raw) == 'table' and raw or {}) do
      if field == 'schedule_mode' or field == 'recurrence_until' then needs_opening_schedule = true end
      if field == 'schedule_mode' then needs_schedule_choice = true end
      local label = labels[field] or field
      if not seen[label] then missing[#missing + 1] = label; seen[label] = true end
    end
    if #missing > 0 then
      local prefix = #items > 1 and ('Agenda-item %d: '):format(index) or ''
      details[#details + 1] = prefix .. table.concat(missing, ', ')
        .. (#missing == 1 and ' ontbreekt.' or ' ontbreken.')
    end
  end
  local missing_fields = #details > 0
  if #details == 0 and fields.needs_manual_check == 'true' then
    details[1] = fields.manual_check_reason or 'Controle nodig.'
  end
  local message = 'Kalendergegevens toegevoegd.'
  if #details > 0 then
    local hint = missing_fields and ' Vul aan bij ## Kalender.' or ' Controleer ## Kalender.'
    if needs_schedule_choice then
      hint = hint .. ' Gebruik bij wisselende tijden een afzonderlijk item per openingsdag.'
    end
    if needs_opening_schedule then
      hint = hint .. ' Regel je een herhaling in de browser, vul dan het tabblad Herhaling in Pubble aan.'
    end
    return message .. ' LET OP: ' .. table.concat(details, ' ') .. hint, vim.log.levels.WARN
  end
  return message, vim.log.levels.INFO
end
M._calendar_notice = calendar_notice

-- Annuleren is alleen deze clientpoging stoppen, niet de blijvende keuze
-- `agenda: nee`. Een generatienummer maakt ook reeds lopende/late callbacks
-- ongeldig na een bewuste nieuwe poging; andere AI-taken blijven ongemoeid.
function M._cancel_calendar_preparation(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].calendar_request_generation = (vim.b[buf].calendar_request_generation or 0) + 1
  vim.b[buf].manual_calendar_generation = (vim.b[buf].manual_calendar_generation or 0) + 1
  vim.b[buf].agenda_review_cancelled = true
  vim.b[buf].calendar_autodetect_suppressed = true
  vim.b[buf].calendar_ai_running = false
  vim.b[buf].manual_calendar_duplicate_pending = false
  vim.b[buf].send_requested = false
  local waiting = calendar_results_waiting_for_duplicate[buf]
  calendar_results_waiting_for_duplicate[buf] = nil
  if waiting and waiting.scope then notifications.task_result('cancelled', waiting.scope) end
  if vim.b[buf].pending_calendar_task_scope then
    notifications.task_result('cancelled', vim.b[buf].pending_calendar_task_scope)
  end
  vim.b[buf].pending_calendar_meta_lines = nil
  vim.b[buf].pending_calendar_explicit_request = nil
  vim.b[buf].pending_calendar_task_scope = nil
  vim.b[buf].pending_calendar_generation = nil
end

function M._calendar_result_current(buf, generation)
  return vim.api.nvim_buf_is_valid(buf) and vim.b[buf].agenda_review_cancelled ~= true
    and (generation == nil or generation == vim.b[buf].calendar_request_generation)
end

-- Alleen transport en veilige toepassing van de gedeelde, AI-vrije actie.
-- Python bezit blijvende kalenderkeuzes; bufferflags zijn uitsluitend adapters.
function M._calendar_transition_needed(buf)
  local revisions = require('buffer_revision')
  local previous = vim.b[buf].calendar_transition_revision
  if previous and revisions.matches(buf, previous) then return false end
  if vim.b[buf].calendar_transition_tick == vim.api.nvim_buf_get_changedtick(buf) then
    vim.b[buf].calendar_transition_revision = revisions.capture(buf)
    return false
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return vim.b[buf].calendar_section_seen == true or has_calendar_section(lines)
    or table.concat(lines, '\n'):find('\ncalendar_preparation:', 1, true) ~= nil
end

function M._calendar_transition(buf, action, values, done, guard, attempt)
  if not vim.api.nvim_buf_is_valid(buf) then done(nil); return end
  local snapshot = require('buffer_revision').capture(buf)
  local payload = vim.tbl_extend('force', {}, values or {}, {
    action = action, markdown = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'),
  })
  local job = start_buffer_job(buf, 'Kalenderkeuze bewaren')
  workflow_system({ texttools_python, '-m', 'texttools.calendar_preparation' },
    { text = true, stdin = vim.json.encode(payload) }, function(result)
      notifications.schedule(function()
        local ok, data = pcall(vim.json.decode, result.stdout or '')
        buffer_jobs.finish(job)
        if not vim.api.nvim_buf_is_valid(buf) or (guard and not guard()) then
          done(nil)
        elseif result.code ~= 0 or not ok or type(data) ~= 'table' or data.version ~= 1
            or type(data.markdown) ~= 'string' then
          vim.b[buf].send_requested = false
          notifications.notify('Kalenderkeuze kon niet worden verwerkt: ' .. vim.trim(result.stderr or '')
            .. ' Je tekst is behouden. Probeer opnieuw met <leader>ac.', vim.log.levels.ERROR, { buf = buf })
          done(nil)
        elseif not require('buffer_revision').matches(buf, snapshot) then
          local before = M._duplicate_review_revision(snapshot.lines)
          local after = M._duplicate_review_revision(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
          if vim.deep_equal(before[3], after[3]) and vim.deep_equal(before[4], after[4]) and (attempt or 0) < 2 then
            -- De kleine lokale mutatie opnieuw op de huidige header/socials
            -- uitvoeren; nooit een volledig oud werkdocument terugschrijven.
            M._calendar_transition(buf, action, values, done, guard, (attempt or 0) + 1)
            return
          end
          vim.b[buf].send_requested = false
          notifications.notify('Tekst gewijzigd tijdens kalenderverwerking. Je wijzigingen zijn behouden; probeer opnieuw met <leader>ac.',
            vim.log.levels.WARN, { buf = buf })
          done(nil)
        else
          require('article_notices').replace_content(buf, vim.split(data.markdown, '\n', { plain = true }))
          vim.b[buf].calendar_transition_tick = vim.api.nvim_buf_get_changedtick(buf)
          vim.b[buf].calendar_transition_revision = require('buffer_revision').capture(buf)
          require('agenda_duplicate_display').show(buf, data.agenda_skipped)
          if data.status == 'removed' or data.status == 'declined' or data.status == 'skipped' or data.status == 'allowed' then
            vim.b[buf].cached_calendar_metadata = nil
            vim.b[buf].cached_calendar_metadata_source = nil
          end
          done(data)
        end
        M._on_buffer_jobs_idle(buf)
      end)
    end, 'Agenda · Kalenderkeuze bewaren', buf)
end

-- Schrijf een reeds geaccepteerd kalenderresultaat in de buffer. Alleen de
-- ## Kalender-staartsectie wordt vervangen of aangehecht; de artikelbody en
-- kopregels blijven ongemoeid. Daardoor kan dit nooit een tussentijdse
-- tekstbewerking of herschrijving overschrijven — het voegt enkel de sectie toe.
local function write_calendar_section(buf, meta_lines, explicit_request, task_scope, generation)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end

  local fields = extract_calendar_frontmatter(meta_lines)
  if fields.skip_reason == 'outside_coverage' then
    local function skip()
      M._calendar_transition(buf, 'apply', {
        metadata_yaml = table.concat(meta_lines, '\n'),
        original = generation and vim.b[buf].calendar_request_source or nil,
      }, function(data)
        if data and data.status == 'skipped' then
          vim.b[buf].calendar_section_seen = false
          notify_workflow(type(data.message) == 'string' and data.message or fields.skip_message, vim.log.levels.WARN, {
            buf = buf, inline = true, notice_key = 'calendar', resolved = true,
            action = 'AI · Kalender', run_id = task_scope and task_scope.id,
          })
        elseif data and data.status == 'conflict' then
          notify_workflow((type(data.message) == 'string' and data.message or fields.skip_message or 'Kalender niet toegepast.')
            .. ' Het bestaande kalenderblok is behouden.', vim.log.levels.WARN,
            { buf = buf, inline = true, notice_key = 'calendar', resolved = true,
              action = 'AI · Kalender', run_id = task_scope and task_scope.id })
        end
        if task_scope then notifications.task_result('attention', task_scope) end
      end, function() return M._calendar_result_current(buf, generation) end)
    end
    if explicit_request then
      local snapshot = require('buffer_revision').capture(buf)
      local keep = 'Geen agenda-item maken'
      local allow = 'Toch maken buiten verspreidingsgebied'
      require('user_dialog').select({ keep, allow }, {
        prompt = fields.skip_message .. '\nWat wil je doen?', native = true,
      }, function(choice)
        if not M._calendar_result_current(buf, generation) then return end
        if not require('buffer_revision').matches(buf, snapshot) then
          notify_workflow('Artikel gewijzigd tijdens de gebiedskeuze; vraag de kalender opnieuw aan met <leader>ac.',
            vim.log.levels.WARN, { buf = buf })
          if task_scope then notifications.task_result('not_applied', task_scope) end
          return
        end
        if choice == allow then
          M._calendar_transition(buf, 'allow_outside', {
            metadata_yaml = table.concat(meta_lines, '\n'),
            original = table.concat(snapshot.lines, '\n'),
          }, function(data)
            if task_scope then notifications.task_result(data and data.status == 'allowed' and 'applied' or 'not_applied', task_scope) end
            if data and data.status == 'allowed' then
              vim.b[buf].calendar_section_seen = true
              M._start_calendar_analysis(buf, true)
            end
          end, function() return M._calendar_result_current(buf, generation) end)
        elseif choice == keep then
          skip()
        elseif task_scope then
          notifications.task_result('cancelled', task_scope)
        end
      end)
    else
      skip()
    end
    return
  end
  local section = build_calendar_section_lines(meta_lines)
  if not section then
    -- Geen evenement is een normale uitkomst van automatische herkenning.
    -- Alleen een expliciet gevraagde kalenderactie heeft hier feedback nodig.
    if explicit_request then
      local message, level = calendar_notice(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      notify_workflow(message, level, { buf = buf, action = 'AI · Kalender',
        run_id = task_scope and task_scope.id, inline = true, notice_key = 'calendar' })
    end
    if task_scope then notifications.task_result(explicit_request and 'attention' or 'silent', task_scope) end
    return
  end

  local base = strip_calendar_section(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  base = append_work_sections(base, section)
  notifications.defer_result(task_scope, 'Kalendergegevens wachten op de doublurebeoordeling…')
  -- Controleer het voorstel vóór het toevoegen, met dezelfde Python-actie.
  -- Zo laat q geen al ingevoegd kalenderblok of nieuwe metadata achter.
  local function commit(approved)
    if not M._calendar_result_current(buf, generation) or approved ~= true then
      if task_scope then notifications.task_result('cancelled', task_scope) end
      return
    end
    if vim.b[buf].agenda_duplicate_rejected == true then
      if task_scope then notifications.task_result('not_applied', task_scope) end
      return
    end
    M._calendar_transition(buf, 'apply', {
      section = table.concat(section, '\n'), metadata_yaml = table.concat(meta_lines, '\n'),
      original = generation and vim.b[buf].calendar_request_source or nil,
    }, function(data)
    if not data or data.status ~= 'applied' then
      if data and data.status == 'conflict' then
        notifications.notify(data.message or 'Kalenderblok is intussen bewerkt. Je wijzigingen zijn behouden; gebruik <leader>ac alleen als je opnieuw wilt genereren.',
          vim.log.levels.WARN, { buf = buf })
      end
      if task_scope then notifications.task_result('not_applied', task_scope) end
      return
    end
    local new_fm = (split_frontmatter_lines(meta_lines))
    if #new_fm > 0 then
      vim.b[buf].cached_calendar_metadata = new_fm
      vim.b[buf].cached_calendar_metadata_source = table.concat(meta_lines, '\n')
    end
    -- Een beoordelingsmelding kan intussen zijn bijgewerkt. Houd die kopregels.
    vim.b[buf].calendar_section_seen = true
    -- Een eventuele handmatige "cal: x"/"calendar: x" controleregel is nu
    -- overbodig (de kalenderdata staat al in de buffer) — anders blijft hij
    -- staan en laat pubble-send de kalender-AI bij <leader>aw ten onrechte
    -- opnieuw draaien.
    strip_leading_control_line(buf, "^[Cc]al[^:]*:%s*x%s*$")
    local message, level = calendar_notice(meta_lines)
    local options = { buf = buf, inline = level >= vim.log.levels.WARN,
      detail = level < vim.log.levels.WARN, notice_key = 'calendar', resolved = true, action = 'AI · Kalender' }
    if task_scope then options.action, options.run_id = task_scope.action, task_scope.id end
    if level == vim.log.levels.INFO then options.kind = 'success' end
    notify_workflow(message, level, options)
    if task_scope then notifications.task_result(level < vim.log.levels.WARN and 'applied' or 'attention', task_scope) end
    end, function() return M._calendar_result_current(buf, generation) end)
  end
  if explicit_request then commit(true)
  else M._check_agenda_duplicates(buf, vim.b[buf].agenda_duplicate_editions or {}, commit, base) end
end

-- Hecht een kalenderresultaat aan dat tijdens een gelijktijdige bewerking niet
-- direct kon worden toegepast. Wordt aangeroepen zodra alle AI-taken klaar zijn
-- (finish_buffer_job), zodat de sectie ná een eventuele herschrijving als
-- laatste wordt toegevoegd en dus behouden blijft.
local function apply_pending_calendar_section(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  local meta_lines = vim.b[buf].pending_calendar_meta_lines
  if not meta_lines then return end
  local explicit_request = vim.b[buf].pending_calendar_explicit_request == true
  local task_scope = vim.b[buf].pending_calendar_task_scope
  local generation = vim.b[buf].pending_calendar_generation
  vim.b[buf].pending_calendar_meta_lines = nil
  vim.b[buf].pending_calendar_explicit_request = nil
  vim.b[buf].pending_calendar_task_scope = nil
  vim.b[buf].pending_calendar_generation = nil
  if not M._calendar_result_current(buf, generation) then
    if task_scope then notifications.task_result('cancelled', task_scope) end
    return
  end
  if vim.b[buf].agenda_duplicate_rejected == true then
    notify_workflow(
      "Kalenderanalyse niet toegepast: het agenda-item is als doublure geweigerd.",
      vim.log.levels.INFO, { buf = buf, action = 'AI · Kalender', run_id = task_scope and task_scope.id }
    )
    if task_scope then notifications.task_result('not_applied', task_scope) end
    return
  end
  write_calendar_section(buf, meta_lines, explicit_request, task_scope, generation)
end
M._apply_pending_calendar_section = apply_pending_calendar_section

_apply_articlemeta_calendar_result = function(buf, result, calendar_tick, explicit_request, task_scope, generation)
  task_scope = task_scope or notifications.task_scope()
  if not M._calendar_result_current(buf, generation) then
    if task_scope then notifications.task_result('cancelled', task_scope) end
    return
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].calendar_ai_running = false
  end
  if vim.api.nvim_buf_is_valid(buf)
      and vim.b[buf].agenda_duplicate_rejected == true then
    notify_workflow(
      "Kalenderanalyse niet toegepast: het agenda-item is als doublure geweigerd.",
      vim.log.levels.INFO, { buf = buf, action = 'AI · Kalender', run_id = task_scope and task_scope.id }
    )
    if task_scope then notifications.task_result('not_applied', task_scope) end
    return
  end
  if result.code ~= 0 then
    notifications.notify("articlemeta mislukt: " .. (result.stderr or ""), vim.log.levels.ERROR)
    if task_scope then notifications.task_result('failed', task_scope) end
    return
  end
  if not vim.api.nvim_buf_is_valid(buf) then return end

  local meta_lines = vim.split(result.stdout, "\n", { plain = true })

  -- Veranderde de tekst tijdens de analyse (typisch een gelijktijdige
  -- herschrijving)? Gooi het geaccepteerde resultaat niet weg. De
  -- ## Kalender-sectie is een beschermde staartsectie die herschrijvingen
  -- bewaren, en aanhechten raakt de body niet. Bewaar het en hecht het aan
  -- zodra alle lopende AI-taken klaar zijn, zodat het als laatste wordt
  -- toegevoegd en geen recentere bewerking overschrijft (ARCHITECTUUR §9).
  local same_article = type(calendar_tick) == 'table'
    and editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == calendar_tick.article_body
    or (type(calendar_tick) == 'number' and vim.api.nvim_buf_get_changedtick(buf) == calendar_tick)
  if not same_article then
    vim.b[buf].pending_calendar_meta_lines = meta_lines
    vim.b[buf].pending_calendar_explicit_request = explicit_request == true
    vim.b[buf].pending_calendar_task_scope = task_scope
    vim.b[buf].pending_calendar_generation = generation
    notifications.defer_result(task_scope, 'Kalendergegevens toevoegen na de lopende bewerking…')
    if buffer_jobs.count(buf) == 0 then
      apply_pending_calendar_section(buf)
    else
      notify_workflow(
        "Kalender wordt toegevoegd zodra de lopende bewerking klaar is.",
        vim.log.levels.INFO,
        { ttl = 6 }
      )
    end
    return
  end

  write_calendar_section(buf, meta_lines, explicit_request, task_scope, generation)
end
M._apply_articlemeta_calendar_result = _apply_articlemeta_calendar_result

local function finish_manual_calendar_duplicate_check(buf, approved)
  if not vim.api.nvim_buf_is_valid(buf) then
    calendar_results_waiting_for_duplicate[buf] = nil
    return
  end
  vim.b[buf].manual_calendar_duplicate_pending = false
  if approved ~= true then
    if vim.b[buf].agenda_review_cancelled ~= true then M._cancel_calendar_preparation(buf) end
    return
  end
  local waiting = calendar_results_waiting_for_duplicate[buf]
  calendar_results_waiting_for_duplicate[buf] = nil
  if vim.b[buf].agenda_duplicate_rejected == true then
    if waiting then
      vim.b[buf].calendar_ai_running = false
      notify_workflow(
        "Kalenderanalyse niet toegepast: het agenda-item is als doublure geweigerd.",
        vim.log.levels.INFO
      )
      if waiting.scope then notifications.task_result('not_applied', waiting.scope) end
    end
    return
  end
  if waiting then
    _apply_articlemeta_calendar_result(buf, waiting.result, waiting.tick, waiting.explicit_request, waiting.scope, waiting.generation)
  end
end

-- Interne implementatie: werkt op een specifieke buf zodat autocmds en
-- leaders altijd de juiste buffer raken, ook als de focus elders is.
function _run_articlemeta_calendar(buf, explicit_request)
  if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].agenda_review_cancelled == true and not explicit_request then return end
  if not explicit_request and defer_calendar_for_duplicate(buf) then
    if explicit_request then vim.b[buf].calendar_explicit_request_waiting = true end
    return
  end
  if buf and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].calendar_ai_running then
    notify_workflow("Kalenderanalyse loopt al voor dit artikel.", vim.log.levels.INFO, { kind = 'progress' })
    return
  end

  -- Markeer dat de kalender-AI voor deze buffer is gestart, zodat de
  -- automatische detectie (import én rewrite) hem niet twee keer draait.
  -- calendar_ai_running voorkomt tegelijk een tweede handmatige start; na
  -- voltooiing mag <leader>ac bewust opnieuw genereren.
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].agenda_review_cancelled = false
    vim.b[buf].calendar_request_generation = (vim.b[buf].calendar_request_generation or 0) + 1
    vim.b[buf].calendar_ai_started = true
    vim.b[buf].calendar_ai_running = true
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local input = table.concat(lines, "\n")

  local calendar_tick = { article_body = editorial_body_text(lines) }
  local generation = vim.b[buf].calendar_request_generation
  vim.b[buf].calendar_request_source = input
  local command = { articlemeta, '--calendar', '--calendar-web-search' }
  if explicit_request then command[#command + 1] = '--calendar-explicit' end
  ai_system(command, { text = true, stdin = input }, function(result)
    notifications.schedule(function()
      if not M._calendar_result_current(buf, generation) then
        notifications.task_result('cancelled')
        return
      end
      if vim.api.nvim_buf_is_valid(buf)
          and vim.b[buf].manual_calendar_duplicate_pending == true then
        local scope = notifications.task_scope()
        notifications.defer_result(scope, 'Kalendergegevens wachten op de doublurebeoordeling…')
        calendar_results_waiting_for_duplicate[buf] = {
          result = result,
          tick = calendar_tick,
          explicit_request = explicit_request == true,
          scope = scope,
          generation = generation,
        }
        return
      end
      _apply_articlemeta_calendar_result(buf, result, calendar_tick, explicit_request, nil, generation)
    end)
  end, "AI · Kalender", buf)
end

function M.articlemeta_calendar_buffer()
  local buf = vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf].calendar_preparation_pending then
    notify_workflow('Kalenderwerkblok wordt voorbereid.', vim.log.levels.INFO, { kind = 'progress' })
    return
  end
  -- Expliciete werkopdracht: geen automatische detector-/doublurekeuze mag
  -- haar tegenhouden. Publicatie blijft een aparte, gevalideerde actie.
  M._cancel_calendar_preparation(buf)
  vim.b[buf].calendar_preparation_pending = true
  vim.b[buf].agenda_duplicate_rejected = false
  vim.b[buf].agenda_review_cancelled = false
  vim.b[buf].calendar_autodetect_suppressed = false
  M._calendar_transition(buf, 'force', {}, function(data)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.b[buf].calendar_preparation_pending = false
    if not data then return end
    vim.b[buf].calendar_section_seen = true
    M._start_calendar_analysis(buf, true)
  end)
end

-- Weiger het voorgestelde agenda-item: verwijder de ## Kalender-sectie, wis de
-- gecachte kalenderdata en zet 'agenda: nee' als controleregel. Die persisteert
-- via articlemeta → calendar_disabled → de send-backstop, dus ook als je het
-- vergeet plaatst <leader>aw geen agenda-item. Web en print lopen door.
function M.reject_calendar(buf, message)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end

  local original_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local had_visible_section = has_calendar_section(original_lines)
  local lines = strip_calendar_section(original_lines)
  -- Wie het zichtbare blok handmatig verwijdert, laat soms alleen de ervoor
  -- geplaatste `---` onderaan staan. Ruim uitsluitend in die bekende toestand
  -- zo'n lege staartseparator op; een gewone artikel-HR blijft ongemoeid.
  if not had_visible_section and vim.b[buf].calendar_section_seen then
    local last = #lines
    while last > 0 and vim.trim(lines[last]) == "" do last = last - 1 end
    if last > 0 and vim.trim(lines[last]) == "---" then
      for i = #lines, last, -1 do table.remove(lines, i) end
      while #lines > 0 and vim.trim(lines[#lines]) == "" do table.remove(lines) end
    end
  end
  local body_start, control_end, has_boundary = M._agenda_control_bounds(lines)

  -- Verwijder bestaande agenda-/cal-controleregels in het leidende controleblok
  -- (voorkomt tegenstrijdigheid met een eerdere 'agenda: ja'/'cal: x').
  local out = {}
  for i, line in ipairs(lines) do
    local keep = true
    if i >= body_start and i <= control_end then
      local t = vim.trim(line)
      local k = t:match("^(%a[%a%d_]*)%s*:")
      if k then
        k = k:lower()
        if k == "agenda" or k == "cal" or k == "calendar" then keep = false end
      elseif t ~= "" and not has_boundary then
        control_end = i - 1 -- legacy zonder grens: artikeltekst niet aanraken
      end
    end
    if keep then table.insert(out, line) end
  end

  table.insert(out, body_start, "agenda: nee")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
  vim.b[buf].cached_calendar_metadata = nil
  vim.b[buf].calendar_ai_started = true
  vim.b[buf].calendar_section_seen = false
  notify_workflow(
    message or "Agenda-item geweigerd (agenda: nee). Web en print gaan gewoon door.",
    vim.log.levels.INFO
  )
end

M._calendar_send_confirm = function(score)
  return require('user_dialog').confirm(
    string.format(
      "Dit artikel lijkt alsnog een agenda-item (score %d). Agenda-item maken en eerst tonen?",
      score
    ),
    "&Ja — agenda-item maken\n&Nee — alleen web en print",
    2
  )
end

-- De zichtbare ## Kalender-sectie is in NeoVim de redactionele bron van
-- waarheid. Was zij eerder zichtbaar en heeft de gebruiker haar verwijderd,
-- dan leggen we dat bij verzenden vast als `agenda: nee`. Bestond zij nog
-- nooit, dan krijgt een laat herkend evenement vóór die verzendpoging één
-- expliciete vraag.
local function calendar_decision_before_send(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local agenda_mode = _agenda_mode_from_lines(lines)
  local visible = has_calendar_section(lines)

  if agenda_mode == "off" then
    local first, last, has_boundary = M._agenda_control_bounds(lines)
    local agenda_controls = 0
    for i = first, last do
      local t = vim.trim(lines[i])
      local k = t:match("^(%a[%a%d_]*)%s*:")
      if k then
        k = k:lower()
        if k == "agenda" or k == "cal" or k == "calendar" then
          agenda_controls = agenda_controls + 1
        end
      elseif t ~= "" and not has_boundary then
        break
      end
    end
    if visible or agenda_controls > 1 then
      M.reject_calendar(buf)
    else
      vim.b[buf].cached_calendar_metadata = nil
    end
    return "continue"
  end
  if visible then
    vim.b[buf].calendar_section_seen = true
    return "continue"
  end
  if agenda_mode == "on" then return "generate" end
  if vim.b[buf].calendar_section_seen then
    M.reject_calendar(
      buf,
      "Verwijderd Kalenderblok geldt als weigering; web en print gaan gewoon door."
    )
    return "continue"
  end

  local text = table.concat(lines, "\n")
  if text:find("=== AGENDAPAGINA ===", 1, true) then return "continue" end
  local body = editorial_body_text(lines)
  if body == "" then return "continue" end
  local signals = calendar_recognition.cached(buf, body)
  if not signals then return "inspect", body end
  if not signals.candidate then return "continue" end

  local choice = M._calendar_send_confirm(signals.score)
  if choice == 1 then return "generate" end
  if choice == 2 then
    M.reject_calendar(buf)
    return "continue"
  end
  return "cancel"
end
M._calendar_decision_before_send = calendar_decision_before_send

-- Bereid een zelf getikt artikel voor op verzending ZONDER het te herschrijven:
-- plaats de === ARTIKEL ===-grens, vul de editie-regel (dateline → e:) + het
-- redactie-adres, en genereer de metadata (werktitel etc.) via articlemeta.
-- Daarna is <leader>aw op de gewone manier te draaien. Voor een agenda-item:
-- gebruik daarnaast <leader>ac.
function M.prepare_article(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf]._rubric_dateline_pending or buffer_jobs.count(buf) > 0 then
    notify_workflow("Er lopen nog achtergrondtaken; even wachten.", vim.log.levels.INFO, { kind = 'progress' })
    return
  end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if vim.trim(table.concat(lines, "\n")) == "" then
    notifications.notify("Buffer is leeg.", vim.log.levels.WARN)
    return
  end

  -- 1. Grens plaatsen als die ontbreekt.
  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  if not has_boundary then
    vim.api.nvim_buf_set_lines(
      buf, 0, -1, false, reassemble_article(fm, ctrl, body, sections, true)
    )
  end

  -- 2. Editie-regel (dateline → e:) + redactie-adres.
  local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  fill_detected_editions_line(buf, content, function(ok, err)
    if not ok then
      notify_workflow(
        M._edition_resolution_failure_message(
          err,
          "Editie bepalen mislukt — controleer de dateline (PLAATS - …) en de "
            .. "=== ARTIKEL ===-grens."
        ),
        vim.log.levels.WARN
      )
    end

    -- 3. Metadata (werktitel etc.) via articlemeta — geen rewrite van de tekst.
    local input = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    ai_system({ articlemeta }, { text = true, stdin = input }, function(res)
      notifications.schedule(function()
        if res.code ~= 0 then
          notifications.notify("Metadata ophalen mislukt: " .. (res.stderr or ""), vim.log.levels.ERROR)
          return
        end
        local meta_lines = vim.split(res.stdout, "\n", { plain = true })
        local new_fm = split_frontmatter_lines(meta_lines)
        if #new_fm > 0 then
          vim.b[buf].cached_metadata = new_fm
          vim.b[buf].cached_metadata_source = input
        end
        notify_workflow(
          "Artikel voorbereid — verzend met <leader>aw. (Agenda nodig? <leader>ac)"
        )
      end)
    end, "AI · Metadata", buf)
  end)
end

-- Eén centrale importherkenning leest de buffer eenmaal en verdeelt daarna
-- alleen de acties. De scoremodule zelf doet geen I/O, subprocess of AI.
local function _calendar_autodetect(buf, reconciled)
  if not reconciled and M._calendar_transition_needed(buf) then
    M._calendar_transition(buf, 'reconcile', { seen = vim.b[buf].calendar_section_seen == true }, function(data)
      if data then _calendar_autodetect(buf, true) end
    end)
    return
  end
  if vim.b[buf].calendar_autodetect_done then return end
  vim.b[buf].calendar_autodetect_done = true
  if vim.b[buf].calendar_ai_running then return end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local text = without_notes_text(lines)

  -- Een reeds voorbereide papieren agendapagina is per definitie geen
  -- website-agenda-item. Dit beschermt ook opnieuw geopende concepten.
  if text:find("=== AGENDAPAGINA ===", 1, true) then return end
  if has_calendar_section(lines) then
    vim.b[buf].calendar_section_seen = true
    return
  end
  if text:find("calendar_article_id:") and not text:find("calendar_article_id:%s*null") then return end
  local agenda_mode = _agenda_mode_from_lines(lines)
  if agenda_mode == "off" then return end

  local body = editorial_body_text(lines)
  if body == "" then return end
  local generation = vim.b[buf].calendar_request_generation
  calendar_recognition.inspect(buf, body, function(signals)
    if not signals or not signals.candidate or not vim.api.nvim_buf_is_valid(buf)
        or vim.b[buf].calendar_autodetect_suppressed or vim.b[buf].calendar_ai_running
        or vim.b[buf].calendar_request_generation ~= generation then return end
    local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if has_calendar_section(current) or editorial_body_text(current) ~= body then return end
    agenda_mode = _agenda_mode_from_lines(current)
    if agenda_mode == "off" then return end
    local score, date_count = signals.score, signals.date_count
    if agenda_mode == "auto" and date_count > 3 then
      vim.b[buf].calendar_autodetect_prompt_pending = true
      local choice = M._calendar_date_confirm(date_count)
      if not vim.api.nvim_buf_is_valid(buf) then return end
      vim.b[buf].calendar_autodetect_prompt_pending = false
      if choice == 1 then
        notify_workflow(
          string.format("Kalenderdetectie bevestigd (score %d).", score),
          vim.log.levels.INFO, { buf = buf, detail = true }
        )
        M._start_calendar_analysis(buf)
      elseif choice == 2 then
        M.reject_calendar(buf)
      else
        -- Escape sluit alleen automatische detectie voor deze buffer uit.
        -- Handmatig <leader>ac blijft beschikbaar.
        vim.b[buf].calendar_autodetect_suppressed = true
        notify_workflow(
          "Kalenderdetectie overgeslagen. Handmatig starten kan met <leader>ac.",
          vim.log.levels.INFO
        )
      end
      return
    end
    notify_workflow(
      string.format("Kalenderdetectie (score %d) — kalendermetadata wordt opgehaald.", score),
      vim.log.levels.INFO, { buf = buf, detail = true }
    )
    M._start_calendar_analysis(buf)
  end)
end

-- Een afwijzing is een expliciete bufferbeslissing en mag later in dezelfde
-- workflow niet door een tweede detector worden genegeerd.
_offer_112_template = function(buf, score, context)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf]._112_rejected or vim.b[buf]._112_prompt_pending then return end

  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  if text:find("rubriek:%s*112") then return end
  if text:find("^112:") or text:find("^112%s+[^:]+:") then return end

  vim.b[buf]._112_prompt_pending = true
  local confidence = article_recognition.evaluate(text).by_id["112"].confidence
  local suffix = context and (" — " .. context) or ""
  local choice = M._112_confirm(
    string.format("112-bericht behandelen? (score %d)%s", score, suffix)
  )
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf]._112_prompt_pending = false
  if choice == 2 then
    vim.b[buf]._112_rejected = true
    notify_workflow("112-detectie afgewezen voor dit artikel.", vim.log.levels.INFO)
    return
  end
  if choice == 1 then
    vim.b[buf]._112_rejected = false
    if require("krant").apply_template_by_name("112 nieuws", {}, buf) then
      vim.b[buf].recognized_rubric = "112"
      vim.b[buf].recognized_rubric_score = confidence
    end
  end
end

local function apply_recognized_rubric(buf, candidate, done)
  local settled = false
  local function finish(ok)
    if settled then return end
    settled = true
    if done then done(ok == true) end
  end
  if candidate.id == "112" then
    vim.b[buf]._112_rejected = false
    local ok = require("krant").apply_template_by_name("112 nieuws", { source_body = candidate.normalized_body }, buf)
    if ok then
      vim.b[buf].recognized_rubric = candidate.id
      vim.b[buf].recognized_rubric_score = candidate.confidence
    end
    finish(ok)
    return ok
  end
  local function applied(success)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if success == false then
      vim.b[buf].rubric_recognition_pending = candidate.id .. ":dateline"
      finish(false)
      return
    end
    vim.b[buf].recognized_rubric = candidate.id
    vim.b[buf].recognized_rubric_score = candidate.confidence
    vim.b[buf].rubric_recognition_pending = nil
    notify_workflow('Herkend als ' .. (candidate.label or candidate.id)
      .. '; bijbehorende rubriekvorm toegepast.', vim.log.levels.INFO,
      { buf = buf, kind = 'success', inline = true, notice_key = 'rubric-form', resolved = true })
    finish(true)
  end
  local ok, reason = require("krant").apply_detected_rubric(candidate.id, buf, candidate, applied)
  if reason == "pending" then
    vim.b[buf].rubric_recognition_pending = candidate.id .. ":template"
    return true
  end
  if ok then
    vim.b[buf].recognized_rubric = candidate.id
    vim.b[buf].recognized_rubric_score = candidate.confidence
    vim.b[buf].rubric_recognition_pending = nil
  else
    vim.b[buf].rubric_recognition_pending = candidate.id .. ":" .. tostring(reason)
  end
  if reason ~= "pending" then finish(ok) end
  return ok
end

local function offer_rubric_candidates(buf, decision, done)
  if #decision.candidates == 1 and decision.candidate.id == "112" and not decision.candidate.explicit then
    _offer_112_template(buf, decision.candidate.points, "bij import")
    if done then done(vim.b[buf].recognized_rubric == "112") end
    return
  end
  if vim.b[buf].rubric_recognition_prompt_pending then
    if done then done(false) end
    return
  end

  vim.b[buf].rubric_recognition_prompt_pending = true
  local prompt_tick = vim.api.nvim_buf_get_changedtick(buf)
  local choice = M._rubric_confirm(decision)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].rubric_recognition_prompt_pending = false
  if vim.api.nvim_buf_get_changedtick(buf) ~= prompt_tick then
    notify_workflow("Artikel gewijzigd tijdens rubriekkeuze; template niet toegepast. Kies het template opnieuw via <leader>kt.", vim.log.levels.WARN)
    if done then done(false) end
    return
  end
  if not choice then
    for _, candidate in ipairs(decision.candidates) do
      if candidate.id == "112" then vim.b[buf]._112_rejected = true end
    end
    notify_workflow("Automatische rubriekherkenning niet toegepast.", vim.log.levels.INFO)
    if done then done(false) end
    return
  end
  apply_recognized_rubric(buf, choice, done)
end

local function rubric_autodetect(buf, text, evaluation, done)
  if vim.b[buf].rubric_recognition_done then
    if done then done(false) end
    return
  end
  vim.b[buf].rubric_recognition_done = true
  vim.b[buf]._112_autodetect_done = true
  if text:find("rubriek:%s*[%w_-]+") then
    if done then done(false) end
    return
  end

  local decision = article_recognition.rubric_decision(evaluation)
  if decision.action == "auto" then
    apply_recognized_rubric(buf, decision.candidate, done)
  elseif decision.action == "confirm" then
    offer_rubric_candidates(buf, decision, done)
  elseif done then
    done(false)
  end
end

local function insert_import_control_line(buf, key, line)
  if not vim.api.nvim_buf_is_valid(buf) or type(line) ~= "string"
      or vim.trim(line) == "" then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local boundary_index
  for index, current in ipairs(lines) do
    if vim.trim(current) == ARTICLE_BOUNDARY then
      boundary_index = index
      break
    end
  end
  if not boundary_index then return false end
  local pattern = "^%s*" .. vim.pesc(key) .. "%s*:"
  for index = 1, boundary_index - 1 do
    if lines[index]:lower():match(pattern) then return false end
  end
  local insert_at = 0
  if lines[1] == "---" then
    for index = 2, boundary_index - 1 do
      if lines[index] == "---" then
        insert_at = index
        break
      end
    end
  end
  vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, { line })
  return true
end
M._insert_import_control_line = insert_import_control_line

local function apply_import_embargo(buf, embargo)
  if type(embargo) ~= "table" or embargo.detected ~= true
      or type(embargo.control_line) ~= "string" then
    return false, nil
  end
  local inserted = false
  if type(embargo.source_text) == "string" and vim.trim(embargo.source_text) ~= "" then
    inserted = insert_import_control_line(
      buf, "embargobron", "embargobron: " .. vim.trim(embargo.source_text)
    ) or inserted
  end
  if type(embargo.suggested_publication_at) == "string"
      and vim.trim(embargo.suggested_publication_at) ~= "" then
    inserted = insert_import_control_line(
      buf,
      "publicatiedatum",
      "publicatiedatum: " .. vim.trim(embargo.suggested_publication_at)
    ) or inserted
  end
  inserted = insert_import_control_line(buf, "embargo", embargo.control_line) or inserted
  if inserted then vim.b[buf].embargo_import_detected = true end
  return inserted, embargo.message
end
M._apply_import_embargo = apply_import_embargo

local function embargo_publication_suggestion(lines)
  for _, line in ipairs(lines or {}) do
    if vim.trim(line) == ARTICLE_BOUNDARY then break end
    local value = line:match("^%s*[Pp]ublicatiedatum%s*:%s*(.-)%s*$")
    if value then
      local day, hour, minute = value:match("^(%d%d%d%d%-%d%d%-%d%d)%s+(%d%d):(%d%d)$")
      if day then return day .. "T" .. hour .. ":" .. minute end
      day = value:match("^(%d%d%d%d%-%d%d%-%d%d)$")
      if day then return day end
      return nil
    end
  end
  return nil
end
M._embargo_publication_suggestion = embargo_publication_suggestion

-- Eén asynchrone lokale Python-call; auteurs-/contactregels en veiligheids-
-- signalen blijven in de core en kunnen zo ook door een andere client worden
-- gebruikt zonder een tweede importproces.
M._column_recognition_runner = function(buf, body, done)
  local job = start_buffer_job(buf, 'Artikel · Importinspectie')
  local started = pcall(notifications.system,
    { texttools_commands.bin("python"), "-m", "texttools.import_inspection",
      "--photo-root", require("krant").config.photo_root },
    { text = true, stdin = body, timeout = 5000 },
    function(result)
      notifications.schedule(function()
        finish_buffer_job(job)
        local ok, payload = pcall(vim.json.decode, result.stdout or "", { luanil = { object = true, array = true } })
        if result.code ~= 0 or not ok or type(payload) ~= "table"
            or payload.schema_version ~= 1 or type(payload.candidates) ~= "table" then
          notify_workflow("Importinspectie mislukt; controleer embargo en kies zo nodig het template via <leader>kt.", vim.log.levels.WARN)
          done({}, nil)
          return
        end
        done(payload.candidates, payload.embargo, payload.warnings, payload.calendar)
      end)
    end
  )
  if not started then
    finish_buffer_job(job)
    notify_workflow("Importinspectie kon niet starten; controleer embargo en kies zo nodig via <leader>kt.", vim.log.levels.WARN)
    done({}, nil)
  end
end

-- Heeft de buffer al een rubriek-controlecode (`rubriek:`/`r:`) boven de grens?
local function buffer_has_rubriek_control(buf)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, 40, false)) do
    if vim.trim(line) == ARTICLE_BOUNDARY then break end
    if line:match("^%s*[Rr]ubriek%s*:%s*%S") or line:match("^%s*[Rr]%s*:%s*%S") then
      return true
    end
  end
  return false
end

-- Voeg `rubriek: <waarde>` toe in het controleblok bovenaan (na eventuele
-- frontmatter, vóór de ARTIKEL-grens). Geen dubbele rubriekregel.
local function insert_rubriek_control(buf, value)
  if buffer_has_rubriek_control(buf) then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local insert_at = 0
  if lines[1] == "---" then
    for index = 2, #lines do
      if lines[index] == "---" then insert_at = index; break end
    end
  end
  vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, { "rubriek: " .. value })
  return true
end

-- Injecteerbaar testpunt: draait de deterministische rubriek-check (Python) en
-- geeft de voorgestelde rubriek + score terug (of nil).
M._rubriek_check_runner = function(body, callback)
  local started = pcall(notifications.system, { rubriek_check }, { text = true, stdin = body, timeout = 5000 },
    function(result)
      notifications.schedule(function()
        -- luanil: JSON-null wordt Lua-nil i.p.v. vim.NIL (dat is 'truthy').
        local ok, payload = pcall(vim.json.decode, result.stdout or "",
          { luanil = { object = true, array = true } })
        if result.code ~= 0 or not ok or type(payload) ~= "table" then
          callback(nil); return
        end
        local suggested = payload.suggested
        if suggested == nil or suggested == vim.NIL or suggested == "" then
          callback(nil); return
        end
        local top = type(payload.candidates) == "table" and payload.candidates[1] or nil
        callback(suggested, top)
      end)
    end)
  if not started then callback(nil) end
end

-- Stel bij import een rubriek voor als de tekst er duidelijk onder valt
-- (nu: sport). Akkoord zet de controlecode; die werkt bij het verzenden door
-- naar elke editie + web/print. Eén keer per buffer; niet als er al een
-- rubriek(template) is of de redacteur eerder weigerde.
local function offer_sport_rubriek(buf, text)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf].rubriek_signal_done or vim.b[buf].rubriek_signal_rejected then return end
  if vim.b[buf].recognized_rubric or buffer_has_rubriek_control(buf) then return end
  vim.b[buf].rubriek_signal_done = true

  local tick = vim.api.nvim_buf_get_changedtick(buf)
  M._rubriek_check_runner(text, function(suggested, top)
    if not suggested or suggested == vim.NIL or not vim.api.nvim_buf_is_valid(buf) then return end
    -- 112 houdt z'n eigen, rijkere importflow (template, disclaimer, prio 2).
    if suggested == "112" then return end
    if vim.api.nvim_buf_get_changedtick(buf) ~= tick then return end
    if vim.b[buf].recognized_rubric or buffer_has_rubriek_control(buf) then return end
    local score = type(top) == "table" and top.score or "?"
    local choice = M._rubriek_confirm_simple(
      string.format("Lijkt een %s-bericht (score %s). rubriek: %s toepassen?", suggested, tostring(score), suggested))
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if choice == 1 then
      if insert_rubriek_control(buf, suggested) then
        notify_workflow("Rubriek toegepast: " .. suggested .. ".", vim.log.levels.INFO)
      end
    else
      vim.b[buf].rubriek_signal_rejected = true
    end
  end)
end

M._rubriek_confirm_simple = function(prompt)
  return require('user_dialog').confirm(prompt, "&Ja\n&Nee", 2, true)
end
M._offer_sport_rubriek = offer_sport_rubriek

local function article_autodetect(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].article_recognition_done then return end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if editorial_body_text(lines) == "" then return end
  local text = without_notes_text(lines)
  -- Een (voorbereide) papieren agendapagina is print-only en hoort niet in de
  -- artikel-, editie-, online-agenda- of doublurecontrole. De agendapaginaflow
  -- (<leader>ka) zet `agenda_page_flow` zelf; een opnieuw geopend concept herken
  -- je aan de marker. Een nog niet voorbereide, geplakte agendapagina heeft die
  -- marker nog niet — maar wel meerdere losse dagkopregels ("donderdag 2
  -- oktober"), wat een normaal los artikel nooit heeft. BufReadPost (en dus
  -- deze herkenning) kan al afgaan vóórdat de redacteur <leader>ka indrukt,
  -- dus die tweede, puur lokale check voorkomt dat tientallen agenda-
  -- activiteiten tegelijk als 112/sport/rubriek geclassificeerd worden.
  if vim.b[buf].agenda_page_flow
      or text:find("=== AGENDAPAGINA ===", 1, true)
      or article_recognition.agenda_page_day_header_count(text) >= 2 then
    require('agenda_page').measure(buf, { automatic = true })
    return
  end
  vim.b[buf].article_recognition_done = true
  vim.b[buf].pubble_duplicate_gate_pending = true
  local recognition_tick = vim.api.nvim_buf_get_changedtick(buf)
  local inspected_body = editorial_body_text(lines)
  M._column_recognition_runner(buf, inspected_body, function(column_candidates, embargo, import_warnings, signals)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local changed_while_inspecting = vim.api.nvim_buf_get_changedtick(buf) ~= recognition_tick
    -- Het embargosignaal hoort bij de oorspronkelijke importbody en blijft
    -- daarom geldig wanneer de gebruiker tijdens deze lokale inspectie al is
    -- gaan typen. Alleen de overige herkenning wordt dan wegens de race gestopt.
    local embargo_inserted, embargo_message = apply_import_embargo(buf, embargo)
    if embargo_inserted then
      notify_workflow(
        type(embargo_message) == "string" and embargo_message
          or "Embargo gevonden; verzending is geblokkeerd.",
        vim.log.levels.WARN
      )
    end
    if changed_while_inspecting then
      vim.b[buf].article_recognition_done = nil
      settle_duplicate_calendar_gate(buf, false)
      notify_workflow("Artikel gewijzigd tijdens columnherkenning; herkenning overgeslagen. Kies zo nodig via <leader>kt.", vim.log.levels.INFO)
      return
    end
    calendar_recognition.remember(buf, inspected_body, signals)
    -- De kern bepaalt inhoud en agenda-uitzonderingen. Alleen actuele,
    -- brongebonden adviezen tonen; oudere cores hebben dit optionele veld niet.
    if type(import_warnings) == 'table' then
      for _, warning in ipairs(import_warnings) do
        if type(warning) == 'table' and type(warning.message) == 'string'
            and vim.trim(warning.message) ~= '' then
          notify_workflow(warning.message, vim.log.levels.WARN,
            { buf = buf, action = 'Artikel · Importcontrole' })
        end
      end
    end
    local evaluation = article_recognition.evaluate(text, column_candidates)
    local existing_rubric = article_recognition.rubric_decision(evaluation).existing
    if existing_rubric then
      require("krant").ensure_detected_rubric_state(existing_rubric.id, buf)
      vim.b[buf].recognized_rubric = existing_rubric.id
      vim.b[buf].recognized_rubric_score = existing_rubric.confidence
    end

    -- Rubriekkeuze en templatebewerking vormen de eerste importfase. Alle
    -- volgende controles lezen daardoor de definitief opgemaakte artikeltekst.
    rubric_autodetect(buf, text, evaluation, function()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      text = without_notes_text(lines)
      local formatted_evaluation = article_recognition.evaluate(text)
      local selected = formatted_evaluation.by_id[vim.b[buf].recognized_rubric or ""]

      edition_autodetect(buf, text, function(approved, edition_codes)
        if not vim.api.nvim_buf_is_valid(buf) then return end
        settle_duplicate_calendar_gate(buf, approved == true)
        if not approved then return end
        -- De rubriektemplate ruimt een eventuele oude dateline asynchroon op.
        -- Wijzig de buffer niet zolang die stap nog loopt: eindigt hij eerst,
        -- dan voegt deze route de keuzes toe; eindigt de editiecheck eerst,
        -- dan doet de callback in krant.lua dat na de datelinecontrole.
        if not vim.b[buf]._rubric_dateline_pending then
          require('krant').ensure_112_photo_credit_candidates(buf, edition_codes)
        end
        if selected and selected.suppress_calendar then return end
        lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        text = without_notes_text(lines)
        _calendar_autodetect(buf)
        offer_sport_rubriek(buf, text)
      end)
    end)
  end)
end

-- Inspecteerbare testpunten; productie gebruikt dezelfde lokale functies.
M._offer_112_template = _offer_112_template
M._article_autodetect = article_autodetect
M._calendar_autodetect = _calendar_autodetect

-- Een vers gestart Neovim 0.12-proces laadt de eerste buffer in de embedded
-- server voordat de TUI-client is gekoppeld. Een interactieve bevestiging in
-- dat korte venster kan de server laten vastlopen. Wacht daarom op UIEnter; bij een al
-- zichtbare Neovim-sessie (zoals een pv --remote) volstaat een korte defer.
local function schedule_article_autodetect(buf)
  capture_import_baseline(buf)
  local function run()
    notifications.defer_fn(function()
      if vim.api.nvim_buf_is_valid(buf) then article_autodetect(buf) end
    end, 50)
  end

  if #vim.api.nvim_list_uis() > 0 then
    run()
    return "scheduled"
  end

  vim.api.nvim_create_autocmd("UIEnter", {
    once = true,
    desc = "Texttools importherkenning na TUI-koppeling",
    callback = run,
  })
  return "waiting_for_ui"
end

M._schedule_article_autodetect = schedule_article_autodetect

vim.api.nvim_create_autocmd("BufReadPost", {
  pattern = import_patterns,
  callback = function(ev) schedule_article_autodetect(ev.buf) end,
})
-- Ook oudere meldingen zonder toetshint blijven bruikbaar. Lokale
-- menutoetsen hebben voorrang en gewone tekst behoudt de ingebouwde o.
vim.keymap.set("n", "o", function()
  local line = vim.api.nvim_get_current_line()
  local url = line:match("^%s*<!%-%- Online aangevuld .- · Bron: (https?://[^%s<>]+) %-%->%s*$")
    or line:match("^%s*<!%-%- Online aangevuld .- · Bron: (https?://[^%s<>]+) · o = openen %-%->%s*$")
  if not url then return "o" end
  vim.schedule(function() require("ordered_browser").open_urls({ url }) end)
  return ""
end, { expr = true, desc = "Kalenderbron openen op de meldregel, elders een regel invoegen" })

require("user_dialog").keymap("n", "<leader>ac", M.articlemeta_calendar_buffer, {
  desc = "Kalendergegevens maken en ter controle tonen",
})

require("user_dialog").keymap("n", "<leader>av", M.prepare_article, {
  desc = "Zelf getikt artikel voorbereiden voor verzending (geen rewrite)",
})

-- Documentexport: de gedeelde Python-actie maakt de DOCX én kiest de
-- gezaghebbende fotobron. Een expliciete <leader>pf-keuze wordt als origineel
-- uit Pubble gedownload; anders blijven de losse Pubble-foto-bestanden leidend.
function M.export_designer_text(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  if vim.trim(content) == "" then
    notifications.notify("Buffer is leeg.", vim.log.levels.WARN)
    return
  end
  vim.ui.input({ prompt = "Bestandsnaam DOCX (Bureaublad): " }, function(input)
    if not input or vim.trim(input) == "" then
      notify_workflow("Documentexport geannuleerd.", vim.log.levels.INFO)
      return
    end
    local name = vim.trim(input)
    local desktop = vim.fn.expand("~/Desktop")
    if vim.fn.isdirectory(desktop) ~= 1 then
      notifications.notify("Bureaublad niet gevonden: " .. desktop, vim.log.levels.ERROR)
      return
    end
    local command = {
      texttools_python,
      "-m",
      "texttools.layout_designer_bundle_cli",
      desktop,
      name,
      "--inbox",
      texttools_paths.photos(),
    }
    notifications.system(command, { stdin = content, text = true }, function(result)
      notifications.schedule(function()
        if result.code ~= 0 then
          local message = vim.trim(result.stderr or "")
          notifications.notify(
            "Documentexport mislukt: " .. (message ~= "" and message or "onbekende fout"),
            vim.log.levels.ERROR
          )
          return
        end
        local ok, payload = pcall(vim.json.decode, result.stdout or "")
        if not ok
            or type(payload) ~= "table"
            or payload.schema_version ~= 1
            or type(payload.document_path or payload.text_path) ~= "string"
            or type(payload.image_paths) ~= "table"
        then
          notifications.notify("Documentexport gaf geen geldig resultaat terug.", vim.log.levels.ERROR)
          return
        end
        local photos = #payload.image_paths
        local document_path = payload.document_path or payload.text_path
        local message = "Document opgeslagen: " .. vim.fn.fnamemodify(document_path, ":t")
        if photos == 1 then
          message = message .. " + foto"
        elseif photos > 1 then
          message = message .. " + " .. photos .. " foto's"
        end
        notify_workflow(message .. " (Bureaublad).", vim.log.levels.INFO)
      end)
    end)
  end)
end

require("user_dialog").keymap("n", "<leader>ax", M.export_designer_text, {
  desc = "Schone artikeltekst als DOCX (+foto's) naar Bureaublad",
})

-- Lokale upvalue voor de eventvoorbereiding. De verzendflow gebruikt bewust
-- niet M._event_prepare: bij het opnieuw sourcen van deze module kan een oude
-- moduletabel nog in een callback leven. De lokale closure blijft na volledige
-- moduleload aan precies de bijbehorende implementatie gekoppeld.
local event_prepare
local temporal_print_prepare

local function drop_timing_versions_block(sections)
  local result = {}
  local skipping = false
  for _, line in ipairs(sections or {}) do
    if line:match("^## Kranttijdsversies%s*$") then
      skipping = true
    elseif skipping and line:match("^## %S") then
      skipping = false
      table.insert(result, line)
    elseif not skipping then
      table.insert(result, line)
    end
  end
  while #result > 0 and vim.trim(result[1]) == "" do table.remove(result, 1) end
  return result
end

local function apply_timing_versions_section(buf, section)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  sections = drop_timing_versions_block(sections)
  if type(section) == "string" and vim.trim(section) ~= "" then
    if #sections > 0 and vim.trim(sections[#sections]) ~= "" then
      table.insert(sections, "")
    end
    for _, line in ipairs(vim.split(vim.trim(section), "\n", { plain = true })) do
      table.insert(sections, line)
    end
  end
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    reassemble_article(fm, ctrl, body, sections, has_boundary)
  )
  return true
end

M._edition_send_confirm = function(resolved)
  local destination = edition_names(resolved.editions, resolved.names)
  local source = type(resolved.source) == "string"
      and resolved.source
    or "automatische detectie"
  local prompt
  if source:match("^standaard") then
    prompt = "Geen betrouwbare editie gevonden. Toch naar " .. destination .. "?"
  else
    prompt = "Bestemming automatisch bepaald: " .. destination
      .. " (" .. source .. "). Klopt dit?"
  end
  return require('user_dialog').confirm(
    prompt,
    "&Ja, vastleggen en doorgaan\n&Zelf e: invullen\n&Annuleren",
    1
  )
end

-- Een dateline of betrouwbare regiodetectie is gezaghebbend; die hoort niet
-- opnieuw bevestigd te worden maar stil als e:-regel te worden vastgelegd.
-- Geeft de detectie terug die daarvoor gebruikt mag worden.
local function edition_send_autorecord(resolved)
  if type(resolved) ~= "table" or resolved.has_explicit_editions == true then
    return nil
  end
  return high_confidence_detection(resolved)
end

M._edition_send_autorecord = edition_send_autorecord

-- Blokkerend bevestigen blijft verplicht wanneer niets het artikel ergens
-- plaatst: de stille De-Brug-default mag nooit ongevraagd naar Pubble.
local function needs_edition_send_confirmation(resolved)
  return type(resolved) == "table"
    and resolved.has_explicit_editions ~= true
    and edition_send_autorecord(resolved) == nil
end

M._needs_edition_send_confirmation = needs_edition_send_confirmation

local function merged_edition_codes(...)
  local result = {}
  local seen = {}
  -- select('#') in plaats van ipairs({ ... }): ipairs stopt bij de eerste nil,
  -- waardoor een nooit gezette eerste lijst (bijvoorbeeld
  -- skip_newspaper_editions) alle volgende lijsten, zoals een "alleen website"-
  -- beslissing voor een te late krant, stilzwijgend wegliet.
  local lists = { ... }
  for index = 1, select('#', ...) do
    local values = lists[index]
    if type(values) == "table" then
      for _, code in ipairs(values) do
        if type(code) == "string" and code ~= "" and not seen[code] then
          seen[code] = true
          table.insert(result, code)
        end
      end
    end
  end
  return result
end

local function late_newspaper_codes(buf, mode)
  local decision = vim.b[buf].late_newspaper_decision
  if type(decision) ~= "table" or decision.mode ~= mode then return {} end
  return type(decision.editions) == "table" and decision.editions or {}
end

-- Een gecontroleerde systeemwijziging (uitsluiting of aparte reviewsectie)
-- maakt een geldig besluit niet oud. Eerdere echte bronedits blijven ongeldig.
function M._advance_newspaper_decision(buf, before)
  local decision = vim.b[buf].late_newspaper_decision
  if type(decision) ~= 'table' then return end
  local revisions = require('buffer_revision')
  local transition = { before = before, after = revisions.capture(buf) }
  for _, field in ipairs({ 'revision', 'use_web_revision' }) do
    if type(decision[field]) == 'table' then
      decision[field] = revisions.advance(decision[field], transition)
    elseif decision[field] == before.tick then decision[field] = transition.after end
  end
  vim.b[buf].late_newspaper_decision = decision
end

-- Maak een per-editie-webkeuze zichtbaar én herstelbaar. De Python-parser
-- vertaalt deze controleregels naar newspaper.skip_editions/skip_reasons; de
-- Neovim-buffer en het reeds voorbereide tijdelijke verzendbestand krijgen
-- dezelfde regel, zodat een retry niet van een verborgen b:-status afhangt.
function M._record_newspaper_exclusions(buf, file, codes, reason)
  if not vim.api.nvim_buf_is_valid(buf) or type(codes) ~= "table" or #codes == 0 then
    return false
  end
  local explanation = vim.trim(tostring(reason or "alleen website gekozen")):gsub("[\r\n|]", " ")
  local function add(lines)
    local boundary
    local existing = {}
    for i, line in ipairs(lines) do
      if vim.trim(line) == ARTICLE_BOUNDARY then boundary = i; break end
      local code = vim.trim(line):match("^krantuitzondering:%s*([%w]+)%s*|")
      if code then existing[code:upper()] = true end
    end
    if not boundary then return nil end
    local changed = false
    for _, code in ipairs(codes) do
      code = tostring(code):upper()
      if not existing[code] then
        table.insert(lines, boundary, "krantuitzondering: " .. code .. " | " .. explanation)
        boundary = boundary + 1
        existing[code] = true
        changed = true
      end
    end
    return changed
  end
  local buffer_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local changed = add(buffer_lines)
  if changed == nil then return false end
  if changed then
    local before = require('buffer_revision').capture(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, buffer_lines)
    M._advance_newspaper_decision(buf, before)
  end
  if type(file) == "string" and file ~= "" and vim.fn.filereadable(file) == 1 then
    local file_lines = vim.fn.readfile(file)
    if add(file_lines) then vim.fn.writefile(file_lines, file) end
  end
  return true
end

local function effective_skipped_newspapers(buf)
  return merged_edition_codes(
    vim.b[buf].skip_newspaper_editions,
    late_newspaper_codes(buf, "website")
  )
end

local function late_newspaper_message(review)
  local lines = { "De eerstvolgende krant valt buiten de berekende plaatsingsperiode:" }
  if type(review.reason) == "string" and review.reason ~= "" then
    table.insert(lines, "Reden: " .. review.reason)
  end
  for _, item in ipairs(type(review.items) == "table" and review.items or {}) do
    if item.too_late == true then
      local name = type(item.name) == "string" and item.name or tostring(item.edition or "krant")
      local issue = type(item.next_publication_date) == "string"
          and item.next_publication_date:gsub("^(%d%d%d%d)%-(%d%d)%-(%d%d)$", "%3-%2-%1")
        or "onbekend"
      local next_week = type(item.next_publication_week) == "string"
          and item.next_publication_week
        or nil
      local issue_label = next_week and (issue .. " (week " .. next_week .. ")") or issue
      table.insert(
        lines,
        "• " .. name .. " verschijnt pas op " .. issue_label
          .. "; dit artikel is uiterlijk week "
          .. tostring(item.content_deadline_week or "?") .. " plaatsbaar."
      )
    end
  end
  table.insert(lines, "Wat wil je doen?")
  return table.concat(lines, "\n")
end

M._late_newspaper_message = late_newspaper_message
M._late_newspaper_confirm = function(review, done)
  local rewrite = review.publication_timing == 'date_bound'
  local newspaper_choice = rewrite and 'Herschrijven voor krant [h]'
    or 'Toch ook naar de krant [t]'
  local shortcuts = { w = 1, W = 1, t = 2, T = 2, a = 3, A = 3 }
  local items = { 'Alleen website voor deze krant(en) [w]', newspaper_choice }
  if rewrite then
    items[3] = 'Webtekst naar krant, zonder herschrijven [b]'
    shortcuts.h, shortcuts.H, shortcuts.b, shortcuts.B = 2, 2, 3, 3
    shortcuts.a, shortcuts.A = 4, 4
  end
  items[#items + 1] = 'Annuleren [a]'
  require('user_dialog').select(items, {
    prompt = late_newspaper_message(review), native = true,
    shortcuts = shortcuts,
  }, function(_, index)
    -- Bestaand callbackcontract: 1 web, 2 herschrijven, 3 annuleren;
    -- nieuwe expliciete keuze 4 behoudt de webtekst.
    if rewrite and index == 3 then done(4)
    elseif rewrite and index == 4 then done(3)
    else done(index) end
  end)
end

local function review_late_newspapers(buf, review, done)
  local late = type(review) == "table" and review.late_editions or nil
  if type(late) ~= "table" or #late == 0 then
    vim.b[buf].late_newspaper_decision = nil
    done(true)
    return
  end

  -- Een eerder gekozen web-only-editie mag niet opnieuw als te laat worden
  -- voorgelegd. Houd de melding ook beperkt tot de overgebleven printedities.
  local skipped = {}
  for _, code in ipairs(effective_skipped_newspapers(buf)) do skipped[code] = true end
  -- De Python-kern herkent een bestaande, geldige kranttijdkeuze voor precies
  -- deze aankondigingsdeadline. Die expliciete keuze hoeft niet opnieuw.
  for _, code in ipairs(review.timing_deadline_approved_editions or {}) do skipped[code] = true end
  local pending = {}
  for _, code in ipairs(late) do
    if not skipped[code] then table.insert(pending, code) end
  end
  if #pending == 0 then
    done(true)
    return
  end
  local filtered_review = vim.deepcopy(review)
  filtered_review.late_editions = pending
  filtered_review.items = {}
  for _, item in ipairs(type(review.items) == "table" and review.items or {}) do
    if not skipped[item.edition] then table.insert(filtered_review.items, item) end
  end

  local signature = (type(review.signature) == "string" and review.signature or "")
    .. ":" .. table.concat(pending, ",")
  local remembered = vim.b[buf].late_newspaper_decision
  local same_plan = type(remembered) == 'table' and remembered.review_signature ~= nil
    and remembered.review_signature == review.signature
  if same_plan then
    for _, code in ipairs(pending) do
      if not vim.tbl_contains(remembered.editions or {}, code) then same_plan = false; break end
    end
  end
  if type(remembered) == "table" and (remembered.signature == signature or same_plan)
      and (not remembered.revision or require('buffer_revision').matches(buf, remembered.revision)) then
    done(remembered.mode == "website" or remembered.mode == "force")
    return
  end

  if vim.b[buf].late_newspaper_review_pending then
    done(false)
    return
  end
  local revision = require('buffer_revision').capture(buf)
  vim.b[buf].late_newspaper_review_pending = true
  local function complete(choices, err)
    if not vim.api.nvim_buf_is_valid(buf) then done(false); return end
    vim.b[buf].late_newspaper_review_pending = nil
    if err or not require('buffer_revision').matches(buf, revision) then
      notify_workflow(err or "Artikel gewijzigd tijdens de keuze; start de verzending opnieuw.", vim.log.levels.WARN)
      done(false)
      return
    end
    if choices then
      local website, allowed, keep = {}, {}, {}
      for _, code in ipairs(pending) do
        local choice = choices[code]
        if choice == 'website' then table.insert(website, code)
        elseif choice == 'rewrite' or choice == 'use_web' then
          table.insert(allowed, code)
          if choice == 'use_web' then table.insert(keep, code) end
        else done(false); return end
      end
      if #website > 0 then
        if not M._record_newspaper_exclusions(
            buf, nil, website, "inhoudelijke krantdeadline verstreken"
          ) then
          done(false)
          return
        end
        vim.b[buf].skip_newspaper_editions = merged_edition_codes(
          effective_skipped_newspapers(buf), website
        )
      end
      local final_revision = require('buffer_revision').capture(buf)
      vim.b[buf].late_newspaper_decision = {
        signature = signature,
        review_signature = review.signature,
        mode = #allowed == 0 and 'website' or 'force',
        editions = #allowed == 0 and website or allowed,
        use_web_editions = keep,
        use_web_revision = #keep > 0 and final_revision or nil,
        revision = final_revision,
      }
      for _, code in ipairs(pending) do
        local choice = choices[code]
        require('workflow_log').decision(buf, 'Krantdeadline', choice == 'use_web' and 'use_web_text'
          or (choice == 'rewrite' and 'force' or 'website'), { code })
      end
      done(true)
    else
      require('workflow_log').decision(buf, 'Krantdeadline', 'cancel', pending)
      done(false)
    end
  end
  if type(review.choice_plan) == 'table' then
    local plan, needed = vim.deepcopy(review.choice_plan), {}
    for _, code in ipairs(pending) do needed[code] = true end
    plan.items = vim.tbl_filter(function(item) return needed[item.edition] end, plan.items or {})
    if #plan.items ~= #pending then complete(nil, 'Onvolledig krantkeuzeplan'); return end
    require('newspaper_review').collect(plan, {
      buf = buf, valid = function() return require('buffer_revision').matches(buf, revision) end,
    }, complete)
  else
    -- Oudere kern zonder keuzeplan: behoud het bestaande callbackcontract.
    M._late_newspaper_confirm(filtered_review, function(choice)
      local action = ({ [1] = 'website', [2] = 'rewrite', [4] = 'use_web' })[choice or 0]
      local choices = action and {} or nil
      if choices then for _, code in ipairs(pending) do choices[code] = action end end
      complete(choices)
    end)
  end
end

M._review_late_newspapers = review_late_newspapers

-- Een deadline die pas door de metadata bekend wordt, hoort dezelfde keuze
-- te krijgen als bij de eerste voorbereiding. Bewaar de gekozen webdatums en
-- reeds gemaakte tijdsversies; alleen de nog ontbrekende krantkeuze komt erbij.
function M._resume_newspaper_deadline_review(buf, status, planning, done)
  local review = type(status) == 'table' and status.newspaper_deadline_review or nil
  if type(review) == 'table' and review.period_choice then
    M._review_working_title_period(buf, review.period_choice, function(ready)
      if ready then vim.b[buf].publication_review_state = vim.deepcopy(planning) end
      done(ready)
    end)
    return
  end
  if type(review) ~= 'table' or type(review.late_editions) ~= 'table'
      or #review.late_editions == 0 then
    done(false, 'De krantdeadlinecontrole gaf geen geldig beslisplan terug.')
    return
  end
  local previously_allowed = late_newspaper_codes(buf, 'force')
  local previous_decision = vim.b[buf].late_newspaper_decision or {}
  local previous_web = require('buffer_revision').matches(buf, previous_decision.use_web_revision)
    and previous_decision.use_web_editions or {}
  review_late_newspapers(buf, review, function(ready)
    if ready and vim.api.nvim_buf_is_valid(buf) then
      local state = vim.deepcopy(planning)
      state.skip_newspaper_editions = effective_skipped_newspapers(buf)
      -- Een later ontdekte deadline mag eerdere toestemming voor een andere
      -- krant niet vervangen. Web-only blijft via de zichtbare uitsluitingen
      -- en skiplijst apart vastgelegd.
      if #previously_allowed > 0 then
        local allowed = merged_edition_codes(previously_allowed, late_newspaper_codes(buf, 'force'))
        local skipped = {}
        for _, code in ipairs(state.skip_newspaper_editions) do skipped[code] = true end
        local remaining = {}
        for _, code in ipairs(allowed) do
          if not skipped[code] then table.insert(remaining, code) end
        end
        if #remaining > 0 then
          local current = vim.b[buf].late_newspaper_decision or {}
          local kept_web = merged_edition_codes(previous_web, current.use_web_editions)
          vim.b[buf].late_newspaper_decision = {
            mode = 'force', editions = remaining, signature = current.signature,
            review_signature = current.review_signature,
            use_web_editions = kept_web,
            -- De eigen, gecontroleerde web-only-kopregel mag een bestaande
            -- behoudkeuze voor andere edities niet ongeldig maken.
            use_web_revision = #kept_web > 0 and require('buffer_revision').capture(buf) or nil,
            revision = require('buffer_revision').capture(buf),
          }
        end
      end
      state.late_newspaper_decision = vim.b[buf].late_newspaper_decision
      vim.b[buf].publication_review_state = state
    end
    done(ready)
  end)
end

local function path_is_in_directory(path, directory, recursive)
  local candidate = normalized_path(path)
  local parent = normalized_path(directory):gsub("/+$", "")
  if candidate == "" or parent == "" then return false end
  if recursive then return vim.startswith(candidate, parent .. "/") end
  return normalized_path(vim.fn.fnamemodify(candidate, ":h")):gsub("/+$", "") == parent
end

-- Alleen door pv beheerde werkbestanden worden na publicatie verwijderd.
-- Een willekeurig elders geopend Markdownbestand blijft altijd eigendom van de
-- gebruiker. Desktop geldt alleen nog als directe legacy-importmap; een
-- direct Inboxbestand is een expliciet geopend transactioneel herstelbestand.
local function is_managed_import_path(path)
  return path_is_in_directory(path, texttools_paths.work(), true)
      or path_is_in_directory(path, vim.fn.expand("~/Desktop"), false)
      or path_is_in_directory(path, texttools_paths.inbox(), false)
end
M._is_managed_import_path = is_managed_import_path

M._delete_source_file = function(path) return vim.fn.delete(path) end

local function add_sent_marker(buf, marker_block)
  local buf_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if buf_lines[1] and buf_lines[1]:match("^%*%*Verstuurd naar Pubble op ") then
    local replace_to = 1
    if buf_lines[2] and buf_lines[2]:match("^https?://") then replace_to = 2 end
    vim.api.nvim_buf_set_lines(buf, 0, replace_to, false, marker_block)
    return
  end

  local prepend = {}
  for _, line in ipairs(marker_block) do table.insert(prepend, line) end
  table.insert(prepend, "")
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, prepend)
end

function M._published_conflict_marker(marker_block)
  local result = vim.deepcopy(marker_block)
  local sent_at = type(result[1]) == 'string'
    and result[1]:match('^%*%*Verstuurd naar Pubble op (.-)%*%*$')
  result[1] = sent_at
    and ('**Pubble-versie gepubliceerd op ' .. sent_at
      .. '; onderstaande buffer bevat nieuwere niet-gepubliceerde wijzigingen**')
    or '**Pubble-versie gepubliceerd; onderstaande buffer bevat nieuwere niet-gepubliceerde wijzigingen**'
  return result
end

-- Verwijder een beheerde pv-bron en verander de zichtbare tekst daarna in een
-- niet-opslagbare nacontrolebuffer. Daardoor kan :w of :wq het verwijderde
-- werkbestand niet opnieuw aanmaken. Niet-beheerde bestanden krijgen alleen de
-- verzendmarker en blijven gewone bestanden.
local function finalize_published_buffer(buf, file_path, marker_block, archive_path, expected_tick)
  if expected_tick and not require('buffer_revision').matches(buf, expected_tick) then
    -- De actuele tekst mag niet als gepubliceerd worden gemarkeerd, maar de
    -- bewezen publicatie en directe Pubble-link horen wel zichtbaar boven het
    -- technische vouwblok te blijven. De afwijkende tekst maakt expliciet dat
    -- de open buffer niet volledig de gepubliceerde versie vertegenwoordigt.
    add_sent_marker(buf, M._published_conflict_marker(marker_block))
    publication_recovery.preserve_published_edits(buf, archive_path)
    return true, nil, false, true
  end
  add_sent_marker(buf, marker_block)

  if not is_managed_import_path(file_path) then return true, nil, false end

  local cleanup_ok = true
  local cleanup_error
  if vim.fn.filereadable(file_path) == 1 and M._delete_source_file(file_path) ~= 0 then
    cleanup_ok = false
    cleanup_error = "Werkbestand kon niet worden verwijderd: " .. file_path
  end

  vim.b[buf].published_archive_path = archive_path
  local display_name = vim.fn.fnamemodify(file_path, ":t")
  pcall(
    vim.api.nvim_buf_set_name,
    buf,
    ("pubble-nacontrole://%s/%d"):format(display_name ~= "" and display_name or "artikel.md", buf)
  )
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modified = false
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].readonly = true
  vim.bo[buf].modifiable = false

  return cleanup_ok, cleanup_error, true
end
M._finalize_published_buffer = finalize_published_buffer

-- De datumkiezer is asynchrone clientstate: zolang hij openstaat mag een
-- tweede <leader>aw geen nieuwe voorbereiding en geen tweede menu starten.
-- Een generatie-token voorkomt dat een late callback van een oude keuze een
-- inmiddels nieuwere planningsvraag vrijgeeft.
function M._begin_publication_planning(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return nil end
  if vim.b[buf].publication_planning_pending ~= nil then return nil end
  local generation = (tonumber(vim.b[buf].publication_planning_generation) or 0) + 1
  vim.b[buf].publication_planning_generation = generation
  vim.b[buf].publication_planning_pending = generation
  return generation
end

function M._finish_publication_planning(buf, generation)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  if vim.b[buf].publication_planning_pending ~= generation then return false end
  vim.b[buf].publication_planning_pending = nil
  return true
end

function M._notify_publication_preflight_failure(buf, reason)
  local detail = vim.trim(reason or '')
  local guidance = 'Pas dit aan en druk opnieuw op <leader>aw.'
  if detail == '' or detail:find('Traceback (most recent call last):', 1, true)
      or detail == 'Proces kon niet starten.' then
    detail = 'De verzendcontrole kon niet worden afgerond. Bekijk :TexttoolsLog.'
    guidance = 'Start de verzending daarna opnieuw met <leader>aw.'
  end
  notify_workflow('Verzending gestopt. ' .. detail .. '\n' .. guidance, vim.log.levels.ERROR,
    { buf = buf, immediate = true, notice_key = 'publication-preflight' })
end

local function calendar_skip_source(buf)
  local revision = M._duplicate_review_revision(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  return { body = revision[3], calendar = revision[4] }
end

function M.pubble_send(target_buf, calendar_reconciled, agenda_reviewed)
  local buf = target_buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  if vim.b[buf].texttools_pending_quote_review then
    notify_workflow('Beoordeel eerst het citaatvoorstel. Herstel rechts en gebruik <leader>aY, of behoud het origineel met q.',
      vim.log.levels.WARN, { buf = buf })
    return
  end
  if vim.b[buf].texttools_proposal_review then
    notifications.notify('Dit is een vergelijkingsvoorstel, geen verzendartikel. '
      .. 'Neem de bewerking eerst over met <leader>aY, of behoud het origineel met q.', vim.log.levels.WARN)
    return
  end
  if publication_recovery.review_conflict(buf) then return end
  -- Deze review bezit de voortzetting. Ook een automatisch hervat
  -- verzendverzoek mag haar niet inhalen wanneer haar laatste taak afmeldt.
  if vim.b[buf].calendar_send_review_pending or vim.b[buf].calendar_send_inspection_pending then return end
  if not calendar_reconciled and vim.bo[buf].modifiable and not vim.bo[buf].readonly
      and M._calendar_transition_needed(buf) and not vim.b[buf].publication_in_progress then
    M._calendar_transition(buf, 'reconcile', { seen = vim.b[buf].calendar_section_seen == true }, function(data)
      if data then M.pubble_send(buf, true) end
    end)
    return
  end
  require('article_activity').clear_instruction(buf)
  if vim.b[buf].metadata_merge_pending then return end
  local cache_key = vim.b[buf].cached_calendar_metadata and 'cached_calendar_metadata' or 'cached_metadata'
  local cache, source = vim.b[buf][cache_key], vim.b[buf][cache_key .. '_source']
  if cache and source and not vim.b[buf].publication_in_progress
      and not vim.b[buf].publication_planning_pending and not vim.b[buf].publication_date_review_pending
      and not vim.b[buf].late_newspaper_review_pending then
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local current = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    vim.b[buf].metadata_merge_pending = true
    ai_system({ articlemeta, '--merge-cached-metadata' }, { text = true, stdin = vim.json.encode({
      markdown = current, cached_frontmatter = table.concat(cache, '\n'), source = source,
    }) }, function(result)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        vim.b[buf].metadata_merge_pending = nil
        if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
          notify_workflow('Tekst gewijzigd tijdens metadatacontrole; druk opnieuw <leader>aw.', vim.log.levels.WARN)
          return
        end
        if result.code ~= 0 then
          notify_workflow('Metadata samenvoegen mislukt: ' .. (result.stderr or '')
            .. ' Probeer opnieuw met <leader>aw; bekijk bij herhaling :TexttoolsLog.', vim.log.levels.ERROR)
          return
        end
        vim.b[buf].cached_metadata, vim.b[buf].cached_calendar_metadata = nil, nil
        vim.b[buf].cached_metadata_source, vim.b[buf].cached_calendar_metadata_source = nil, nil
        if result.stdout ~= current then
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(result.stdout, '\n', { plain = true }))
        end
        notify_workflow(result.stdout ~= current and 'Metadata samengevoegd.' or 'Metadatacontrole afgerond; huidige tekst behouden.',
          vim.log.levels.INFO, { buf = buf, kind = 'success' })
        M.pubble_send(buf)
      end)
    end, 'Publicatie · Metadata samenvoegen', buf, function()
      notifications.schedule(function()
        if vim.api.nvim_buf_is_valid(buf) then vim.b[buf].metadata_merge_pending = nil end
      end)
    end)
    return
  end
  if vim.b[buf].publication_date_review_pending then
    if not require('user_dialog').focus(buf) then
      notify_workflow('Beantwoord eerst de openstaande tekst-/datumcontrole.', vim.log.levels.INFO)
    end
    return
  end
  if vim.b[buf]._rubric_dateline_pending then
    notify_workflow("Rubriektemplate wordt nog gecontroleerd; probeer zo opnieuw.", vim.log.levels.INFO, { buf = buf, attention = true })
    return
  end
  if vim.b[buf].late_newspaper_review_pending then
    notify_workflow("Beantwoord eerst de openstaande krantkeuze.", vim.log.levels.INFO)
    return
  end
  -- Eerst controleren, dan pas routeren. De weekendbatch neemt een eigen
  -- afslag en zou deze blokkade anders overslaan; dat kan vandaag geen kwaad
  -- omdat een weekendbuffer bij één krant hoort en dus nooit krantversies
  -- heeft, maar die aanname hoort niet stilzwijgend te zijn.
  local review_block = edition_review.send_block_reason(buf)
  if review_block then
    notifications.notify(review_block, vim.log.levels.ERROR)
    return
  end
  if type(vim.b[buf].weekend_batch_id) == "string" then
    local ok, agenda_menu = pcall(require, "agenda_menu")
    if ok and agenda_menu.prepare_weekend_batch_send
        and agenda_menu.prepare_weekend_batch_send(buf, function(controller)
          M.pubble_send(controller)
        end) then
      return
    end
  end
  local agenda_page = require("agenda_page")
  if agenda_page.is_prepared(buf) then
    agenda_page.send(buf)
    return
  end
  if vim.b[buf].publication_in_progress then
    notify_workflow("Deze publicatierun is al bezig.", vim.log.levels.INFO, { kind = 'progress' })
    return
  end
  if vim.b[buf].publication_planning_pending ~= nil then
    if not require('user_dialog').focus(buf) then
      notify_workflow(
        "Beantwoord of annuleer eerst de openstaande publicatieplanning.",
        vim.log.levels.INFO
      )
    end
    return
  end

  -- AI-opmaak draait NIET automatisch — ook niet voor columns/raadspraat/
  -- ondernemen. Wie wil: <leader>ao (tekstcheck) en/of <leader>at
  -- (tussenkopjes + streamer) handmatig vóór <leader>aw.

  -- Eén verzendverzoek blijft staan tot álle bufferwijzigende AI-taken klaar
  -- zijn. De laatste taak start de verzending exact één keer; geen polling.
  if buffer_jobs.count(buf) > 0 then
    if not vim.b[buf].send_requested then
      vim.b[buf].send_requested = true
      notify_workflow(
        "Verzenden start automatisch zodra de achtergrondtaken klaar zijn.",
        vim.log.levels.INFO
      )
    end
    return
  end

  -- Een gekozen rubriek mag pas naar externe systemen wanneer alle zichtbare
  -- templatevelden zijn ingevuld. Dit is een lokale preflight, dus vóór iedere
  -- Pubble-, media- of archiefwrite.
  local layout_valid, layout_error = layout_export.validate(buf)
  if not layout_valid then
    notifications.notify(layout_error, vim.log.levels.ERROR)
    return
  end

  -- Vaste rubrieken (Kamper Kiek, Hondenhoek, …) hebben in hun definitie een
  -- eigen editie. Leg die stil vast als de zichtbare e:-regel ontbreekt, zodat
  -- een herkende rubriek niet onnodig om een editiebevestiging vraagt — ook als
  -- die e: bij import of na bewerken verdwenen is. De bestemming komt uit de
  -- rubriekdefinitie zelf (De Brug of anders), niet uit een aanname hier; een
  -- bestaande handmatige e:-keuze blijft altijd leidend.
  do
    local recog = article_recognition.evaluate(
      table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    )
    local existing_rubric = article_recognition.rubric_decision(recog).existing
    if existing_rubric then
      require("krant").ensure_detected_rubric_state(existing_rubric.id, buf)
    end
  end

  local chosen_skip = vim.b[buf].publication_calendar_skip
  local without_calendar = vim.b[buf].recovery_without_calendar == true
    or (chosen_skip ~= nil and vim.deep_equal(chosen_skip, calendar_skip_source(buf)))
    or _agenda_mode_from_lines(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == 'off'
  if not without_calendar then vim.b[buf].publication_calendar_skip = nil end
  local calendar_action, calendar_body
  if not without_calendar then calendar_action, calendar_body = calendar_decision_before_send(buf) end
  if calendar_action == "inspect" then
    local revisions = require('buffer_revision')
    local source = revisions.capture(buf)
    if not confirm_send_safeguard(buf, source.lines) then return end
    vim.b[buf].calendar_send_inspection_pending = true
    calendar_recognition.inspect(buf, calendar_body, function(signals)
      if not vim.api.nvim_buf_is_valid(buf) then return end
      vim.b[buf].calendar_send_inspection_pending = false
      if not revisions.matches(buf, source) then
        notify_workflow('Artikel gewijzigd tijdens kalenderherkenning. Druk opnieuw <leader>aw.', vim.log.levels.WARN, { buf = buf })
      elseif not signals then
        notify_workflow('Kalenderherkenning kon niet worden afgerond. Druk opnieuw <leader>aw.', vim.log.levels.ERROR, { buf = buf })
      else
        M.pubble_send(buf, calendar_reconciled, agenda_reviewed)
      end
    end)
    return
  elseif calendar_action == "generate" then
    notify_workflow(
      "Agenda-item wordt eerst zichtbaar voorbereid; controleer het blok en druk daarna opnieuw <leader>aw.",
      vim.log.levels.INFO
    )
    _run_articlemeta_calendar(buf)
    return
  elseif calendar_action == "cancel" then
    notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
    return
  end

  -- Review before staging, so saved exclusions and q/n are included in this
  -- same send. aw already supplied publication intent; import/ad did not.
  local review_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local review_calendar = not without_calendar and has_calendar_section(review_lines)
  if not agenda_reviewed and (review_calendar or not duplicate_check_is_current(buf)) then
    if vim.trim(table.concat(review_lines, '\n')) == '' then
      notifications.notify('Huidig buffer is leeg', vim.log.levels.ERROR)
      return
    end
    -- Keep the explicit confirmation for unedited imports before any reader.
    if not confirm_send_safeguard(buf, review_lines) then return end
    vim.b[buf].calendar_send_review_pending = true
    local review_revision = require('buffer_revision').capture(buf)
    M._calendar_edition_resolver(buf, table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'), function(resolved, resolve_error)
      if not vim.api.nvim_buf_is_valid(buf) then return end
      if not require('buffer_revision').matches(buf, review_revision) then
        vim.b[buf].calendar_send_review_pending = false
        vim.b[buf].send_requested = false
        notify_workflow('Artikel gewijzigd tijdens het bepalen van de doublurebestemming. Controleer e: en probeer opnieuw met <leader>aw.',
          vim.log.levels.WARN, { buf = buf })
        return
      end
      if not resolved then
        vim.b[buf].calendar_send_review_pending = false
        vim.b[buf].send_requested = false
        M._notify_publication_preflight_failure(buf, resolve_error)
        return
      end
      if type(resolved.editions) ~= 'table' then
        vim.b[buf].calendar_send_review_pending = false
        vim.b[buf].send_requested = false
        M._notify_publication_preflight_failure(buf, resolve_error)
        return
      end
      local agenda_only_editions = type(resolved.agenda_only_editions) == 'table'
          and resolved.agenda_only_editions or {}
      if #resolved.editions == 0 and #agenda_only_editions == 0 then
        vim.b[buf].calendar_send_review_pending = false
        vim.b[buf].send_requested = false
        M._notify_publication_preflight_failure(buf, 'Geen editie gekozen. Vul e: in boven het log.')
        return
      end
      local review_editions = vim.deepcopy(resolved.editions)
      for _, code in ipairs(agenda_only_editions) do
        if not vim.tbl_contains(review_editions, code) then table.insert(review_editions, code) end
      end
      check_duplicate_stage(buf, review_editions, 'verzenden', function(approved)
        if not vim.api.nvim_buf_is_valid(buf) then return end
        if not approved then
          vim.b[buf].calendar_send_review_pending = false
          return
        end
        local approved_revision = require('buffer_revision').capture(buf)
        -- Resolver en doublurecontrole melden hun taak via de eventqueue af.
        -- Hervat pas daarachter, anders wacht aw op zijn eigen afgeronde taak
        -- en gaat het reviewakkoord bij de algemene idle-herstart verloren.
        -- Houd de reviewpoort dicht tot deze voortzetting hem overneemt; n
        -- kan het Kalenderblok inmiddels bewust hebben verwijderd.
        notifications.schedule(function()
          if not vim.api.nvim_buf_is_valid(buf) then return end
          vim.b[buf].calendar_send_review_pending = false
          if not require('buffer_revision').matches(buf, approved_revision) then
            vim.b[buf].send_requested = false
            notify_workflow('Artikel gewijzigd na de doublurecontrole. Controleer de tekst en probeer opnieuw met <leader>aw.',
              vim.log.levels.WARN, { buf = buf })
            return
          end
          M.pubble_send(buf, true, true)
        end)
      end, nil, review_calendar, without_calendar)
    end, false, without_calendar)
    return
  end

  -- De tijdelijke keuze volgt de verzending, inclusief herstel. Een
  -- duurzame `agenda: nee` blijft de afzonderlijke artikelkeuze.
  local skip_calendar = without_calendar
    or _agenda_mode_from_lines(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == 'off'

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- Bewaak vanaf de revisie waaruit het tijdelijke verzendbestand ontstaat,
  -- zodat ook wijzigingen tijdens de voorbereidende menu's behouden blijven.
  local staged_input_tick = require('buffer_revision').capture(buf)
  if vim.trim(table.concat(lines, "\n")) == "" then
    notifications.notify("Huidig buffer is leeg", vim.log.levels.ERROR)
    return
  end
  if not confirm_send_safeguard(buf, lines) then return end
  local embargo_publication_at = embargo_publication_suggestion(lines)

  -- Inject cached metadata (from background rewrite chain) if the buffer
  -- has no frontmatter yet. Calendar-metadata heeft voorrang: het is een
  -- superset van de gewone metadata (bevat ook kalender-velden).
  local cached_fm = vim.b[buf].cached_calendar_metadata or vim.b[buf].cached_metadata
  if cached_fm and #cached_fm > 0 then
    local _, body_start = split_frontmatter_lines(lines)
    if body_start == 1 then  -- no existing frontmatter in buffer
      local injected = {}
      for _, l in ipairs(cached_fm) do table.insert(injected, l) end
      table.insert(injected, "")
      for i = 1, #lines do table.insert(injected, lines[i]) end
      lines = injected
    end
  end

  -- Remember the file path so we can delete it from disk after sending.
  local file_path = vim.api.nvim_buf_get_name(buf)

  -- Detect what will be sent, so we can build the summary header afterwards.
  -- De editie zelf wordt NIET hier bepaald maar door
  -- `pubble-send --resolve-editions` (zie verderop): pubble-send is de enige
  -- bron van waarheid voor waar het artikel heengaat, zodat de datumdialoog
  -- gegarandeerd over dezelfde edities loopt als de daadwerkelijke verzending.
  local editie = nil
  local resolved_editions = {}
  -- Fallback code→naam uit één bron (Python's PUBLICATIONS); resolved.names
  -- overschrijft dit later per editie waar Python een naam teruggeeft.
  local editie_namen = {}
  for _, edition in ipairs(require("editions").list()) do
    editie_namen[edition.code] = edition.name
  end
  local has_calendar = false
  local has_facebook = false
  local has_linkedin = false
  for _, line in ipairs(lines) do
    if line:match("^## Kalender") or line:match("^#### Kalender%s*$") then has_calendar = true end
    if line:match("^## Facebook") then has_facebook = true end
    if line:match("^## LinkedIn") then has_linkedin = true end
  end
  if skip_calendar then has_calendar = false end

  -- Write the temp file inside Pubble Inbox so pubble-media can find photos
  -- in the same dropzone folder when --write-ids triggers the media upload.
  -- Use the original file's stem so photos get renamed to match in used/.
  local inbox = require('texttools_paths').inbox()
  local stem = (file_path ~= "") and vim.fn.fnamemodify(file_path, ":t:r") or ("verzenden-" .. os.time())
  local resume_file = vim.b[buf].failed_send_file
  local temp_file
  if resume_file and vim.fn.filereadable(resume_file) == 1 then
    temp_file = resume_file
  else
    resume_file = nil
    vim.b[buf].failed_send_file = nil
    temp_file = inbox .. "/" .. stem .. ".md"
    -- Vermijd alleen bestanden die niet bij deze hervatflow horen.
    local tc = 1
    while vim.fn.filereadable(temp_file) == 1 do
      temp_file = inbox .. "/" .. stem .. "-" .. tc .. ".md"
      tc = tc + 1
    end
  end
  local function discard_unpublished_temp()
    -- Een herstelbestand kan al Pubble-ID's bevatten en mag ook bij annuleren
    -- of een lokale validatiefout nooit worden weggegooid.
    if not resume_file and vim.b[buf].failed_send_file ~= temp_file then
      if publication_recovery.release_unpublished(buf, temp_file) then vim.fn.delete(temp_file) end
    end
  end
  local function file_has_event_sections()
    if vim.fn.filereadable(temp_file) ~= 1 then return false end
    for _, line in ipairs(vim.fn.readfile(temp_file)) do
      if line:match("^## Korte versie") or line:match("^## Dagreminder") then
        return true
      end
    end
    return false
  end
  local function has_unreviewed_reminder()
    if vim.fn.filereadable(temp_file) ~= 1 then return false end
    local text = table.concat(vim.fn.readfile(temp_file), '\n')
    return text:find('## Dagreminder', 1, true) ~= nil
      and text:find('texttools-reminder-review:1', 1, true) == nil
  end
  local using_cached_calendar = vim.b[buf].cached_calendar_metadata ~= nil
  local cached_fb = vim.b[buf].cached_facebook_text

  -- Strip Streamer: en Eindredactie: uit wat naar Pubble gaat (opmaken-artefacten
  -- voor de printontwerper, niet bedoeld als artikeltekst).
  -- Strip ook calendar:/cal: en facebook: control lines als hun cached resultaat
  -- al geïnjecteerd wordt — pubble-send hoeft ze dan niet opnieuw te draaien.
  local pubble_lines = {}
  for _, line in ipairs(lines) do
    local t = vim.trim(line)
    if t:match("^[Ss]treamer:%s*") or t:match("^Eindredactie:%s*") then
      -- altijd strippen
    elseif using_cached_calendar and t:match("^[Cc]al[^:]*:%s*x%s*$") then
      -- strip calendar: x / cal: x omdat frontmatter al klaar is
    elseif cached_fb and cached_fb ~= "" and t:match("^[Ff]acebook%s*:%s*x%s*$") then
      -- strip facebook: x omdat ## Facebook al geïnjecteerd wordt
    else
      table.insert(pubble_lines, line)
    end
  end
  -- Verwijder eventuele overtollige lege regels aan het einde.
  while #pubble_lines > 0 and vim.trim(pubble_lines[#pubble_lines]) == "" do
    table.remove(pubble_lines)
  end

  -- Injecteer gecachede Facebook-tekst als die al klaar is en er nog geen
  -- ## Facebook-sectie in de buffer staat.
  if cached_fb and cached_fb ~= "" then
    local has_fb_section = false
    for _, line in ipairs(pubble_lines) do
      if line:match("^## Facebook") then has_fb_section = true; break end
    end
    if not has_fb_section then
      pubble_lines = append_work_sections(pubble_lines,
        vim.split("## Facebook\n\n" .. cached_fb, "\n", { plain = true }))
    end
  end

  vim.fn.writefile(pubble_lines, temp_file)

  local _do_pubble_send
  local resolved_publication

  local function same_edition_codes(left, right)
    if type(left) ~= "table" or type(right) ~= "table" or #left ~= #right then
      return false
    end
    for i, code in ipairs(left) do
      if code ~= right[i] then return false end
    end
    return true
  end

  -- Handel redactionele koppelopdrachten één voor één af. Geen enkele mutatie
  -- gebeurt zonder Ja-keuze; na afhandeling worden alleen de opdrachtregels
  -- verwijderd en start dezelfde publicatieflow opnieuw met verse regels.
  local function process_publication_link_actions(actions)
    if type(actions) ~= "table" or #actions == 0 then return false end

    local index = 1
    local removed_link = false
    local function finish_and_restart()
      strip_leading_control_keys(buf, {
        koppel = true,
        ontkoppel = true,
        suggestiereden = true,
      })
      discard_unpublished_temp()
      if removed_link then
        local refreshed_content = table.concat(
          vim.api.nvim_buf_get_lines(buf, 0, -1, false),
          "\n"
        )
        fill_editions_line(buf, refreshed_content, function(ok)
          if ok then
            notifications.schedule(function() M.pubble_send(buf) end)
          else
            notifications.notify(
              "Koppeling is verwijderd, maar de suggestieregel kon niet worden vernieuwd. "
                .. "Controleer e: en druk opnieuw <leader>aw.",
              vim.log.levels.WARN
            )
          end
        end)
      else
        notifications.schedule(function() M.pubble_send(buf) end)
      end
    end

    local function run_next()
      local action = actions[index]
      if type(action) ~= "table" then
        index = index + 1
        if index > #actions then finish_and_restart() else run_next() end
        return
      end

      local keyword = tostring(action.keyword or "")
      local names = type(action.names) == "table" and action.names or {}
      local target = table.concat(names, " + ")

      if action.action == "set"
          and same_edition_codes(action.current_editions, action.editions) then
        notify_workflow(
          "Koppeling ‘" .. keyword .. "’ bestond al voor " .. target .. ".",
          vim.log.levels.INFO
        )
        index = index + 1
        if index > #actions then finish_and_restart() else run_next() end
        return
      end
      if action.action == "remove" and action.exists ~= true then
        notify_workflow(
          "Geen koppeling gevonden voor ‘" .. keyword .. "’.",
          vim.log.levels.INFO
        )
        index = index + 1
        if index > #actions then finish_and_restart() else run_next() end
        return
      end

      local prompt
      if action.action == "set" then
        local current_names = type(action.current_names) == "table" and action.current_names or {}
        if #current_names > 0 then
          prompt = "Koppeling wijzigen: ‘" .. keyword .. "’ van "
            .. table.concat(current_names, " + ") .. " naar " .. target .. "?"
        else
          prompt = "Koppeling opslaan: ‘" .. keyword .. "’ → " .. target .. "?"
        end
      else
        prompt = "Koppeling verwijderen: ‘" .. keyword .. "’ → " .. target .. "?"
      end

      vim.ui.select({ "Ja", "Nee" }, { prompt = prompt }, function(choice)
        if choice == nil then
          discard_unpublished_temp()
          notify_workflow(
            "Verzending geannuleerd; koppelopdracht is blijven staan.",
            vim.log.levels.INFO
          )
          return
        end
        if choice == "Nee" then
          index = index + 1
          if index > #actions then finish_and_restart() else run_next() end
          return
        end

        local command = {
          texttools_python,
          "-m",
          publication_links_module,
          "--json",
        }
        if action.action == "set" then
          vim.list_extend(command, {
            "set",
            keyword,
            "--editions",
            table.concat(action.editions or {}, ", "),
            "--replace",
          })
        else
          vim.list_extend(command, { "remove", keyword })
        end

        notifications.system(command, { text = true }, function(result)
          notifications.schedule(function()
            if result.code ~= 0 then
              discard_unpublished_temp()
              local err = vim.trim(result.stderr or result.stdout or "")
              notifications.notify(
                "Koppeling wijzigen mislukt" .. (err ~= "" and (": " .. err) or "")
                  .. ". Verzending is afgebroken; de opdracht is blijven staan.",
                vim.log.levels.ERROR
              )
              return
            end
            if action.action == "set" then
              notify_workflow("Koppeling opgeslagen: ‘" .. keyword .. "’ → " .. target .. ".")
            else
              removed_link = true
              notify_workflow("Koppeling verwijderd: ‘" .. keyword .. "’.")
            end
            index = index + 1
            if index > #actions then finish_and_restart() else run_next() end
          end)
        end)
      end)
    end

    run_next()
    return true
  end

  -- Zet het webartikel expliciet als ongepubliceerd concept klaar. De control
  -- line staat boven de vaste artikelgrens, zodat pubble-send hem valideert,
  -- naar web.draft omzet en nooit als artikeltekst publiceert.
  local function mark_web_unpublished()
    local current = vim.fn.readfile(temp_file)
    local boundary_index = nil
    for i, line in ipairs(current) do
      local trimmed = vim.trim(line)
      if trimmed:lower():match("^web:%s*draft%s*$") then
        return true
      end
      if trimmed == ARTICLE_BOUNDARY then
        boundary_index = i
        break
      end
    end
    if not boundary_index then
      return false
    end
    table.insert(current, boundary_index, "web: draft")
    vim.fn.writefile(current, temp_file)
    return true
  end

  -- Alleen expliciet gekozen vrije plekken krijgen de extra bezettingscontrole.
  local today_gaps = {}
  local function review_plan(dates, skipped)
    return {
      display_dates = dates, editions = resolved_editions,
      today_gaps = next(today_gaps) and today_gaps or nil,
      skip_newspaper_editions = skipped,
      late_newspaper_decision = vim.b[buf].late_newspaper_decision,
    }
  end

  local function send_unpublished()
    today_gaps = {}
    if not mark_web_unpublished() then
      discard_unpublished_temp()
      notifications.notify("Ongepubliceerd plaatsen mislukt: artikelgrens ontbreekt.", vim.log.levels.ERROR)
      return
    end
    -- Een concept heeft geen publicatiedatum en mag geen toekomstige
    -- vervolgpublicaties voorbereiden. Het hoofdartikel en de agenda-items
    -- worden door pubble-send wel als inactieve concepten aangemaakt.
    _do_pubble_send({}, true, true)
  end

  -- Geef na een publicatiekeuze direct begrijpelijke feedback. Dezelfde regel
  -- wordt daarnaast in pubble-send afgedwongen, zodat geen andere client of
  -- rechtstreekse opdracht hem kan omzeilen.
  local function send_published(display_dates)
    local allowed, message = active_publication_photo_guard(resolved_publication)
    if not allowed then
      discard_unpublished_temp()
      notifications.notify(message, vim.log.levels.ERROR)
      return
    end
    local late_website = late_newspaper_codes(buf, "website")
    if #late_website > 0 and not M._record_newspaper_exclusions(
        buf, temp_file, late_website, "inhoudelijke krantdeadline verstreken"
      ) then
      discard_unpublished_temp()
      notifications.notify("Krantuitzondering kon niet in het artikel worden vastgelegd.", vim.log.levels.ERROR)
      return
    end
    _do_pubble_send(display_dates or {})
  end

  local function choose_review_web_date(code, name, web_day, current, done)
    workflow_system({ pubble_schedule, code, '--article', temp_file }, { text = true }, function(result)
      notifications.schedule(function()
        if not current() then done(nil); return end
        local ok, data = pcall(vim.json.decode, result.stdout or '')
        local info = result.code == 0 and ok and type(data) == 'table' and data[code] or nil
        local counts = type(info) == 'table' and type(info.counts) == 'table' and info.counts or nil
        local suggested = type(info) == 'table' and type(info.suggested) == 'string' and info.suggested or nil
        local latest = type(info) == 'table' and type(info.latest_date) == 'string' and info.latest_date or nil
        local newspaper_days = type(info) == 'table' and type(info.publication_dates) == 'table' and info.publication_dates or {}
        local extra = { { value = 'direct', label = 'Direct plaatsen' } }
        if embargo_publication_at then
          table.insert(extra, 1, { value = embargo_publication_at,
            label = 'Na embargo plaatsen · ' .. embargo_publication_at:gsub('T', ' ') })
        end
        require('date_picker').choose({
          prompt = 'Webpublicatiedatum aanpassen · ' .. name,
          source_buf = buf, suggested = suggested, extra_choices = extra,
          format_day = function(day)
            local count = counts and tostring(counts[day.date] or 0) or '?'
            return day.date .. '  ' .. day.weekday .. '  (' .. count .. ')'
              .. (vim.tbl_contains(newspaper_days, day.date) and ' 🗞' or '')
              .. (latest and day.date > latest and '  (na adviesdatum)' or '')
              .. (day.date == web_day and ' · huidige keuze' or '')
          end,
        }, function(value)
          if value and value:match('^%d%d%d%d%-%d%d%-%d%d$') then
            value = value .. ':' .. tostring(counts and counts[value] or 0)
          end
          done(value)
        end)
      end)
    end, 'Publicatieplanning · Ophalen', buf)
  end

  -- Bouw pubble-send-aanroep en voer hem uit (na eventuele planningsdialoog).
  _do_pubble_send = function(
    display_dates,
    event_preparation_complete,
    suppress_event_followups,
    dates_checked
  )
    if not dates_checked and (not resolved_publication or resolved_publication.text_date_check_required == true) then
      require('publication_dates').review(buf, temp_file, resolved_editions, display_dates or {}, function(action, transition, reviewed_dates)
        if reviewed_dates and not vim.deep_equal(reviewed_dates, display_dates or {}) then
          for code in pairs(today_gaps) do
            if reviewed_dates[code] ~= display_dates[code] then today_gaps[code] = nil end
          end
          event_preparation_complete = false
        end
        display_dates = reviewed_dates or display_dates
        if action == 'ready' then
          if transition then M._advance_newspaper_decision(buf, transition.before) end
          staged_input_tick = require('buffer_revision').advance(staged_input_tick, transition)
          _do_pubble_send(display_dates, event_preparation_complete, suppress_event_followups, true)
          return
        end
        if action == 'edit' then
          vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
          notify_workflow('Pas de genoemde passage aan, sla een krantvariant op met :w en druk daarna opnieuw <leader>aw op de bron. De gekozen planning blijft bewaard.', vim.log.levels.INFO,
            { buf = buf, attention = true })
        elseif action == 'dates' then
          vim.b[buf].publication_review_state = nil
          vim.b[buf].event_review_state = nil
        elseif action == 'cancel' then
          vim.b[buf].publication_calendar_skip = nil
        end
        discard_unpublished_temp()
        if action == 'dates' then notifications.schedule(function() M.pubble_send(buf) end) end
      end, choose_review_web_date)
      return
    end
    vim.b[buf].publication_in_progress = true
    local send_input_tick = staged_input_tick
    local send_attempt
    local committed_archive
    local transaction_file = temp_file
    local function finish_attempt() publication_recovery.end_attempt(send_attempt) end
    local function publication_failed(message)
      finish_attempt()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      vim.b[buf].publication_in_progress = false
      if committed_archive then
        vim.b[buf].failed_send_file = nil
        publication_recovery.preserve_published_edits(buf, committed_archive)
        notifications.notify(message .. ' Publicatie en archivering zijn afgerond; je werk is behouden. <leader>aw opent alleen de archiefversie.', vim.log.levels.ERROR)
        return
      end
      publication_recovery.restore(buf, transaction_file, send_input_tick, true)
      notifications.notify(message .. ' De Pubble-status is bewaard; hervat met <leader>aw.', vim.log.levels.ERROR)
    end
    local function publication_schedule(callback)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then finish_attempt(); return end
        local ok = pcall(callback)
        if not ok then publication_failed('Publicatie kon lokaal niet worden afgerond.') end
      end)
    end
    local cmd = {
      pubble_send,
      temp_file,
      "--create",
      "--no-open",
      "--write-ids",
      "--require-article-boundary",
      "--result-json",
    }
    if layout_export.pending(buf) then table.insert(cmd, "--layout-export-pending") end
    if skip_calendar then table.insert(cmd, "--without-calendar") end
    if next(display_dates) ~= nil then
      table.insert(cmd, "--display-dates")
      table.insert(cmd, vim.fn.json_encode(display_dates))
    end
    if next(today_gaps) then
      vim.list_extend(cmd, { '--today-gaps', vim.json.encode(today_gaps) })
    end
    local web_status_reported = false
    local execute_send
    local standard_photo_processing = false
    local function handle_send_result(result, event_checked, event_report)
      publication_schedule(function()
        local publication_status = publication_status_from_output(
          result.stdout,
          result.stderr
        )
        if not web_status_reported then web_status_reported = M._notify_web_publication_result(buf, publication_status) end
        local first_phase = publication_status and publication_status.phases[1]
        if type(first_phase) == 'table' and first_phase.name == 'planning' and first_phase.status == 'failed' then
          finish_attempt()
          vim.b[buf].publication_in_progress = false
          vim.b[buf].publication_review_state = nil
          vim.b[buf].event_review_state = nil
          if not publication_recovery.restore(buf, temp_file, send_input_tick, false) then return end
          discard_unpublished_temp()
          notifications.notify((first_phase.detail or 'Kies de planning opnieuw.') .. ' Druk opnieuw op <leader>aw.', vim.log.levels.WARN)
          return
        end
        if publication_status and publication_status.mode == 'needs_newspaper_deadline' then
          finish_attempt()
          vim.b[buf].publication_in_progress = false
          if vim.fn.filereadable(temp_file) == 1 then
            if not publication_recovery.restore(buf, temp_file, send_input_tick, false) then return end
          end
          local planning = review_plan(display_dates)
          discard_unpublished_temp()
          M._resume_newspaper_deadline_review(buf, publication_status, planning, function(ready, err)
            if ready then
              notifications.schedule(function() M.pubble_send(buf) end)
            else
              vim.b[buf].publication_calendar_skip = nil
              notify_workflow(err or 'Verzending geannuleerd bij de krantdeadlinecontrole.', vim.log.levels.WARN)
            end
          end)
          return
        end
        if publication_status and publication_status.mode == 'needs_date_review' then
          finish_attempt()
          vim.b[buf].publication_in_progress = false
          if vim.fn.filereadable(temp_file) == 1 then
            -- Toon eventuele nieuw gegenereerde socialtekst ter controle,
            -- maar overschrijf nooit een bewerking tijdens de voorbereiding.
            if not publication_recovery.restore(buf, temp_file, send_input_tick, false) then return end
          end
          vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
          discard_unpublished_temp()
          notifications.notify('Tekst of publicatiedatum vereist opnieuw controle; er is niets verzonden. Start opnieuw met <leader>aw.', vim.log.levels.WARN)
          return
        end
        -- De verzending kan melden dat de krant een andere tijdsvorm nodig heeft
        -- (een datum die in de latere krant anders leest). De kranttijd-voorcheck
        -- draaide op de ruwe tekst en zag dat nog niet; de verzending merkte het
        -- pas ná het genereren van de metadata en schreef die verrijkte versie
        -- naar temp_file. Laad die in de buffer en herstart de flow één keer: de
        -- voorcheck detecteert de aanleiding nu wél en biedt de keuze
        -- (kranttijdsversie maken / alleen website / annuleren). Er is nog niets
        -- naar Pubble geschreven.
        if publication_status and publication_status.mode == "needs_print_timing" then
          finish_attempt()
          vim.b[buf].publication_in_progress = false
          if vim.b[buf].print_timing_reentry then
            -- Al één keer verrijkt en tóch weer hier: niet blijven herstarten.
            vim.b[buf].print_timing_reentry = nil
            if vim.fn.filereadable(temp_file) == 1 then
              if not publication_recovery.restore(buf, temp_file, send_input_tick, false) then return end
            end
            notifications.notify(
              "Voor de krant is een andere tijdsvorm nodig. Maak de "
                .. "kranttijdsversie handmatig, of zet 'krant: nee' voor alleen "
                .. "de website.",
              vim.log.levels.ERROR
            )
            return
          end
          vim.b[buf].print_timing_reentry = true
          -- Zonder dit zou de herstart een verse M.pubble_send() zijn: de
          -- redacteur moest dan een al gemaakte publicatieplanning (datums,
          -- prioriteit) én een al genomen "krant te laat"-beslissing opnieuw
          -- doorlopen, terwijl er niets aan die keuzes veranderde — alleen de
          -- tekst is nu verrijkt met de metadata die de kranttijdcontrole
          -- nodig had. Dezelfde publication_review_state die de event- en
          -- kranttijdvoorbereiding hierboven al gebruiken laat de herstart die
          -- keuzes herkennen en direct doorgaan naar _do_pubble_send.
          vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
          if vim.fn.filereadable(temp_file) == 1 then
            if not publication_recovery.restore(buf, temp_file, send_input_tick, false) then return end
          end
          discard_unpublished_temp()
          notifications.schedule(function() M.pubble_send(buf) end)
          return
        end
        -- Bij een fout bevat dit bestand mogelijk al nieuwe Pubble-ID's. Laad
        -- die duurzame herstelstate terug in de buffer en hergebruik exact dit
        -- bestand bij de volgende <leader>aw; verwijderen zou duplicaten riskeren.
        if result.code ~= 0 then
          finish_attempt()
          publication_recovery.restore(buf, temp_file, send_input_tick, true)
        end

        -- A crop failure is optional; upload, rights and photo-set errors are not.
        local crop_recovery = require('photo_processing_review').offer(publication_status)
        if result.code ~= 0 and crop_recovery and not standard_photo_processing
            and not vim.b[buf].failed_send_conflict then
          send_input_tick = require('buffer_revision').capture(buf)
          require('photo_processing_review').review(buf, crop_recovery, function(accepted)
            publication_schedule(function()
              if not accepted then
                vim.b[buf].publication_in_progress = false
                notify_workflow('Verzending gestopt. De foto en Pubble-status zijn bewaard; '
                  .. '<leader>aw probeert het opnieuw.', vim.log.levels.WARN, { buf = buf })
                return
              end
              if not require('buffer_revision').matches(buf, send_input_tick) then
                vim.b[buf].publication_in_progress = false
                notify_workflow('Het artikel is gewijzigd tijdens de keuze. Druk opnieuw <leader>aw; '
                  .. 'je wijzigingen zijn behouden.', vim.log.levels.WARN, { buf = buf })
                return
              end
              standard_photo_processing = true
              table.insert(cmd, '--standard-photo-processing')
              web_status_reported = false
              notify_workflow('Automatische uitsnede overgeslagen voor deze verzending. '
                .. 'Pubble bepaalt de uitsnede; controleer de foto daarna in Pubble.',
                vim.log.levels.WARN, { buf = buf })
              execute_send()
            end)
          end)
          return
        end

        -- Vervolgplaatsingen worden pas na de volledig geslaagde hoofdflow
        -- aangemaakt: dan bestaan articleJoinId, web-URL en media-ID. Pubble
        -- opent en het archief verhuist pas nadat ook deze stap klaar is.
        if result.code == 0 and not event_checked then
          if skip_calendar or suppress_event_followups or not file_has_event_sections() then
            handle_send_result(result, true, nil)
            return
          end
          local event_cmd = { pubble_event, "plaats", temp_file, "--json" }
          if standard_photo_processing then table.insert(event_cmd, '--standard-photo-processing') end
          ai_system(
            event_cmd,
            { text = true },
            function(event_result)
              publication_schedule(function()
                local event_ok, event_data = pcall(
                  vim.fn.json_decode, event_result.stdout or ""
                )
                local offer = event_ok and require('photo_processing_review').offer(event_data)
                if event_result.code ~= 0 and offer and not standard_photo_processing then
                  if not require('buffer_revision').matches(buf, send_input_tick) then
                    publication_failed('Artikel gewijzigd tijdens de verzending; eerst vergelijken.')
                    return
                  end
                  require('photo_processing_review').review(buf, offer, function(accepted)
                    publication_schedule(function()
                      if not accepted then
                        publication_failed('Verzending gestopt bij de foto-uitsnede.')
                        return
                      end
                      if not require('buffer_revision').matches(buf, send_input_tick) then
                        publication_failed('Artikel gewijzigd tijdens de keuze; eerst vergelijken.')
                        return
                      end
                      standard_photo_processing = true
                      notify_workflow('Automatische uitsnede overgeslagen voor de vervolgplaatsingen '
                        .. 'van deze verzending. Controleer de foto daarna in Pubble.',
                        vim.log.levels.WARN, { buf = buf })
                      handle_send_result(result, false, nil)
                    end)
                  end)
                  return
                end
                if event_result.code ~= 0 or not event_ok or type(event_data) ~= "table" then
                  finish_attempt()
                  vim.b[buf].publication_in_progress = false
                  vim.b[buf].failed_send_file = temp_file
                  if vim.fn.filereadable(temp_file) == 1 then
                    publication_recovery.restore(buf, temp_file, send_input_tick, true)
                  end
                  local err = vim.trim(event_result.stderr or event_result.stdout or "")
                  notifications.notify(
                    "Hoofdartikel is geplaatst, maar vervolgplaatsingen zijn niet compleet"
                      .. (err ~= "" and (": " .. err) or "")
                      .. ". <leader>aw hervat zonder dubbele artikelen.",
                    vim.log.levels.ERROR
                  )
                  return
                end
                handle_send_result(result, true, event_data)
              end)
            end,
            "Pubble · Evenementvervolgen"
          )
          return
        end

        if result.code == 0 then
          -- Strip eventueel achtergebleven control lines uit de originele buffer.
          local unchanged = require('buffer_revision').matches(buf, send_input_tick)
          if unchanged then
            strip_leading_control_line(buf, "^[Cc]al[^:]*:%s*x%s*$")
            strip_leading_control_line(buf, "^[Ff]acebook%s*:%s*x%s*$")
            send_input_tick = require('buffer_revision').capture(buf)
          end

          local output = vim.trim(result.stdout or "")
          local article_url = output:match("Pubble article: (https://[^\n]+)")

          local verzonden = {}
          for token in (editie or "B"):gmatch("[^,]+") do
            local code = vim.trim(token)
            table.insert(verzonden, editie_namen[code] or code)
          end
          local skipped_newspapers = effective_skipped_newspapers(buf)
          local all_web_only = type(skipped_newspapers) == "table"
              and #skipped_newspapers == #resolved_editions
          local some_web_only = type(skipped_newspapers) == "table"
              and #skipped_newspapers > 0
          local channel_summary
          if all_web_only then
            channel_summary = "website; krant overgeslagen"
          elseif some_web_only then
            channel_summary = "website voor alle; krant voor overige edities"
          else
            channel_summary = "krant + website"
          end
          local msg = "Verzonden naar: " .. table.concat(verzonden, " + ")
              .. " (" .. channel_summary .. ")"
          if has_calendar then msg = msg .. " | kalender" end
          if has_facebook then msg = msg .. " | Facebook" end
          if has_linkedin then msg = msg .. " | LinkedIn" end
          if event_report then
            local event_count = #(event_report.geplaatst or {})
            local existing_count = #(event_report.overgeslagen or {})
            msg = msg .. " | " .. event_count .. " vervolgplaatsing(en)"
            if existing_count > 0 then msg = msg .. " (" .. existing_count .. " hervat)" end
          end
          local failed_labels = failed_publication_labels(publication_status)
          local skipped_agenda = skipped_calendar_items(publication_status)
          if #skipped_agenda > 0 then
            notify_workflow(
              "Agenda overgeslagen buiten het gezamenlijke verspreidingsgebied: "
                .. table.concat(skipped_agenda, ", ") .. ".",
              vim.log.levels.WARN, { ttl = 12 }
            )
          end
          local message_level
          if publication_status and publication_status.outcome == "partial" and #failed_labels > 0 then
            msg = msg .. " | LET OP: " .. table.concat(failed_labels, " + ") .. " mislukt"
            message_level = vim.log.levels.WARN
          end

          -- Schrijf voor iedere rubriek precies één actuele vormgevingstekst.
          -- Bij een fout blijft het plan staan en hervat <leader>aw via het
          -- Pubble-tempbestand zonder dubbele artikelen.
          layout_export.finalize_with_media(buf, temp_file, function(export_path, export_error)
            publication_schedule(function()
            if export_error then
              finish_attempt()
              vim.b[buf].publication_in_progress = false
              vim.b[buf].failed_send_file = temp_file
              publication_recovery.restore(buf, temp_file, send_input_tick, true)
              notifications.notify(
                "Artikel is gepubliceerd, maar de vormgevingsexport mislukte: "
                  .. export_error
                  .. ". <leader>aw probeert alleen de ontbrekende stappen opnieuw.",
                vim.log.levels.ERROR
              )
              return
            end
            if export_path then msg = msg .. " | vormgeving" end
            -- Verplaats pas na hoofd- én vervolgpublicatie het volledige
            -- statusbestand naar het operationele publicatiearchief.
            local archive_started = pcall(notifications.system,
              { texttools_python, "-m", "texttools.pubble_archive", temp_file, "--json", "--keep-source" },
              { text = true, timeout = 60000 }, function(archive_result)
              publication_schedule(function()
            local archive_ok, archive_data = pcall(vim.fn.json_decode, archive_result.stdout or "")
            if archive_result.code ~= 0 or not archive_ok or type(archive_data) ~= "table"
                or type(archive_data.path) ~= "string" or archive_data.path == ''
                or vim.fn.filereadable(archive_data.path) ~= 1 then
              finish_attempt()
              vim.b[buf].publication_in_progress = false
              vim.b[buf].failed_send_file = temp_file
              if vim.fn.filereadable(temp_file) == 1 then
                publication_recovery.restore(buf, temp_file, send_input_tick, true)
              end
              local archive_err = vim.trim(archive_result.stderr or archive_result.stdout or "")
              notifications.notify(
                "Artikel is gepubliceerd, maar archiveren mislukte"
                  .. (archive_err ~= "" and (": " .. archive_err) or "")
                  .. ". Bron en tempbestand zijn behouden.",
                vim.log.levels.ERROR
              )
              return
            end
            -- Bewaar de voltooiing vóór cleanup. Bij time-out/ongeldige uitvoer
            -- blijft de oude binding blokkeren: nooit een verse create gokken.
            archive_data.path = vim.fn.fnamemodify(archive_data.path, ':p')
            if not publication_recovery.complete(buf, archive_data.path) then
              publication_failed('Artikel gepubliceerd; de archiefverwijzing kon niet veilig worden opgeslagen.')
              return
            end
            committed_archive = archive_data.path
            if temp_file ~= file_path and vim.fn.filereadable(temp_file) == 1 then
              if vim.fn.delete(temp_file) ~= 0 then
                message_level = vim.log.levels.WARN
                msg = msg .. ' | LET OP: gepubliceerd statusbestand bleef staan'
              end
            end
            temp_file = archive_data.path
            vim.b[buf].failed_send_file = nil
            vim.b[buf].publication_review_state = nil
            vim.b[buf].event_review_state = nil
            vim.b[buf].publication_calendar_skip = nil
            vim.b[buf].recovery_without_calendar = nil
            vim.b[buf].skip_newspaper_editions = nil
            vim.b[buf].late_newspaper_decision = nil

            local sent_marker = "**Verstuurd naar Pubble op " .. os.date("%d-%m-%Y %H:%M") .. "**"
            local marker_block = { sent_marker }
            if article_url then table.insert(marker_block, article_url) end
            local cleanup_ok, cleanup_error, _, edits_preserved = finalize_published_buffer(
              buf,
              file_path,
              marker_block,
              archive_data.path,
              send_input_tick
            )
            if edits_preserved then
              message_level = vim.log.levels.WARN
              msg = msg .. ' | LET OP: nieuwere wijzigingen zijn NIET meegepubliceerd'
              notifications.notify(
                'Het artikel is gepubliceerd en gearchiveerd. Je nieuwere tekst, agenda of fotokeuze is behouden en blijft bewerkbaar. '
                  .. '<leader>aw opent alleen de gepubliceerde versie ter vergelijking; verwerk correcties bewust in Pubble.',
                vim.log.levels.WARN
              )
            end
            if not cleanup_ok then
              message_level = vim.log.levels.WARN
              msg = msg .. " | LET OP: werkbestand bleef staan"
              notifications.notify(
                cleanup_error .. ". Het artikel is wel gepubliceerd en gearchiveerd; verwijder dit bestand handmatig.",
                vim.log.levels.WARN
              )
            end

            -- Open op macOS pas na archivering, met behoud van appfocus.
            if article_url and vim.fn.has('mac') == 1 then
              require('ordered_browser').open_urls({ article_url })
            end

            notify_workflow('Publicatie afgerond. ' .. msg, message_level,
              { buf = buf, kind = message_level == nil and 'success' or nil, status = 'Publicatie verwerkt en gearchiveerd' })

            run_publication_success_hook(buf, {
              article_url = article_url,
              archive_path = archive_data.path,
            })

            finish_attempt()
            vim.b[buf].publication_in_progress = false
              end)
            end)
            if not archive_started then publication_failed('Artikel gepubliceerd, maar archiveren kon niet starten.') end
            end)
          end)

        else
          vim.b[buf].publication_in_progress = false
          local failed_labels = failed_publication_labels(publication_status)
          if publication_status and #failed_labels > 0 then
            local newspaper_ok = false
            local web_ok = false
            for _, phase in ipairs(publication_status.phases) do
              if phase.name == "newspaper"
                  and (phase.status == "succeeded" or phase.status == "skipped") then
                newspaper_ok = true
              elseif phase.name == "web" and phase.status == "succeeded" then
                web_ok = true
              end
            end
            local prefix = newspaper_ok and web_ok
                and "Hoofdartikel is geplaatst, maar "
              or "Pubble-publicatie onvolledig: "
            notifications.notify(
              prefix
                .. table.concat(failed_labels, " + ")
                .. (vim.b[buf].failed_send_conflict
                  and " mislukt. Je nieuwere werk is behouden; <leader>aw opent eerst het aparte herstelbestand."
                  or " mislukt. <leader>aw hervat met de opgeslagen IDs."),
              vim.log.levels.ERROR
            )
          else
            local stderr = vim.trim(result.stderr or "")
            local stdout = vim.trim(result.stdout or "")
            local output = stderr ~= "" and stderr or stdout
            notifications.notify(output ~= "" and output or "Pubble send mislukt", vim.log.levels.ERROR)
          end
        end
      end)
    end

    execute_send = function()
      send_attempt = publication_recovery.begin_attempt(buf, temp_file, skip_calendar)
      if not send_attempt then vim.b[buf].publication_in_progress = false; return end
      ai_system(cmd, { text = true }, function(result)
        handle_send_result(result, false, nil)
      end, "Pubble · Verzenden")
    end

    local function run_main_send()
      local skipped = effective_skipped_newspapers(buf)
      if type(skipped) == "table" and #skipped > 0 then
        table.insert(cmd, "--skip-newspaper-editions")
        table.insert(cmd, vim.fn.json_encode(skipped))
      end
      local allowed_late = late_newspaper_codes(buf, "force")
      if #allowed_late > 0 then
        table.insert(cmd, "--allow-late-newspaper-editions")
        table.insert(cmd, vim.fn.json_encode(allowed_late))
      end
      if type(vim.b[buf].weekend_batch_controller) == "string" then
        if not require("agenda_menu").mark_weekend_batch_send_started(buf, temp_file) then
          finish_attempt()
          vim.b[buf].publication_in_progress = false
          discard_unpublished_temp()
          return
        end
      end
      execute_send()
    end

    local function after_duplicate_check(next_step)
      if duplicate_check_is_current(buf) or agenda_reviewed then
        next_step()
        return
      end
      check_duplicate_stage(
        buf,
        resolved_editions,
        "verzenden",
        function(approved)
          if approved then
            next_step()
            return
          end
          if vim.api.nvim_buf_is_valid(buf) then
            vim.b[buf].publication_in_progress = false
          end
          discard_unpublished_temp()
          notify_workflow("Verzending geannuleerd na de doublurecontrole.", vim.log.levels.INFO)
        end,
        temp_file
      )
    end

    -- Web-only (krant: nee, of alle edities overgeslagen): er gaat niets naar de
    -- krant, dus is er geen kranttijdsversie nodig. Sla de hele timingcontrole
    -- over en publiceer meteen alleen op de website.
    do
      local skipped = effective_skipped_newspapers(buf)
      if type(skipped) == "table" and #resolved_editions > 0
          and #skipped >= #resolved_editions then
        after_duplicate_check(run_main_send)
        return
      end
    end

    -- De kranttijdscontrole draait vóór de hoofdpublicatie — óók zónder een
    -- ## Kalender-sectie. Een datum in de lopende tekst ("zondag 4 oktober") kan
    -- in de latere krant anders lezen, en dan eist de verzending een
    -- kranttijdsversie; sla je die stap over, dan blokkeert Python alsnog. Kost
    -- één deterministische, snelle pubble-print-timing-subprocess per verzending
    -- (zonder datum in de tekst is er niets te doen). Bij een benodigde versie
    -- biedt temporal_print_prepare zelf de keuze "alleen website".
    local function prepare_timing_then_continue()
      after_duplicate_check(function()
        temporal_print_prepare(
          buf,
          temp_file,
          display_dates,
          resolved_editions,
          function(ok, err, timing_prepared, skipped_newspapers, timing_problem, transition, review_message)
            staged_input_tick = require('buffer_revision').advance(staged_input_tick, transition)
            send_input_tick = require('buffer_revision').advance(send_input_tick, transition)
            if not ok then
              vim.b[buf].publication_in_progress = false
              discard_unpublished_temp()
              if err == AI_CANCELLED then
                vim.b[buf].publication_calendar_skip = nil
                notify_workflow(
                  "Controleren van kranttijdversies geannuleerd.",
                  vim.log.levels.INFO
                )
              else
                notifications.notify(err or "Kranttijdcontrole mislukt", vim.log.levels.ERROR)
              end
              return
            end
            if timing_prepared then
              vim.b[buf].publication_in_progress = false
              vim.b[buf].publication_review_state = review_plan(display_dates)
              discard_unpublished_temp()
              notify_workflow(
                timing_problem or review_message or ("Controleer de aparte kranttekst bij ## Kranttijdsversies; "
                  .. "druk daarna <leader>aw. Nog niets verzonden."),
                timing_problem and vim.log.levels.WARN or vim.log.levels.INFO, { buf = buf, attention = true }
              )
              return
            end
            if type(skipped_newspapers) == "table" and #skipped_newspapers > 0 then
              vim.b[buf].skip_newspaper_editions = skipped_newspapers
            end
            run_main_send()
          end
        )
      end)
    end

    if not skip_calendar and not suppress_event_followups and has_unreviewed_reminder() then
      after_duplicate_check(function()
        event_prepare(buf, temp_file, display_dates, resolved_editions, function(ok, err, prepared)
          vim.b[buf].publication_in_progress = false
          if ok and prepared then
            vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
            notify_workflow('De volledige dagreminder staat klaar, inclusief uit-tips en afsluiting. Controleer de tekst en druk daarna opnieuw <leader>aw.',
              vim.log.levels.INFO, { buf = buf, attention = true })
          else
            notifications.notify(err or 'De volledige dagreminder kon niet worden voorbereid; er is niets verzonden.', vim.log.levels.ERROR)
          end
          discard_unpublished_temp()
        end)
      end)
      return
    end

    -- Na de expliciete review staan alle voorbereidende teksten al klaar; de
    -- lichte timingcontrole draait nog één keer tegen een tussentijdse edit.
    if event_preparation_complete then
      prepare_timing_then_continue()
      return
    end
    -- Zonder ## Kalender geen evenementvervolgen (pubble-event), maar de
    -- kranttijdscontrole draait wel — anders blokkeert de verzending een
    -- datum-artikel zonder dat de redacteur de keuze krijgt.
    if not has_calendar then
      prepare_timing_then_continue()
      return
    end
    -- Ook de AI voor kranttijd- en kalendervervolgteksten mag pas starten
    -- nadat een mogelijke doublure is beoordeeld. Er is dan nog geen
    -- Pubble-write. De kranttijdselectie zelf is deterministisch; AI wijzigt
    -- alleen de grammaticale tijdsvorm van de geselecteerde edities.
    after_duplicate_check(function()
      temporal_print_prepare(
        buf,
        temp_file,
        display_dates,
        resolved_editions,
        function(ok, err, timing_prepared, skipped_newspapers, timing_problem, transition, review_message)
          staged_input_tick = require('buffer_revision').advance(staged_input_tick, transition)
          send_input_tick = require('buffer_revision').advance(send_input_tick, transition)
          if not ok then
            vim.b[buf].publication_in_progress = false
            discard_unpublished_temp()
            if err == AI_CANCELLED then
              notify_workflow(
                "Genereren van kranttijdversies geannuleerd.",
                vim.log.levels.INFO
              )
            else
              notifications.notify(err or "Kranttijdvoorbereiding mislukt", vim.log.levels.ERROR)
            end
            return
          end
          if type(skipped_newspapers) == "table" and #skipped_newspapers > 0 then
            vim.b[buf].skip_newspaper_editions = skipped_newspapers
          end
          if timing_problem then
            vim.b[buf].publication_in_progress = false
            vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
            discard_unpublished_temp()
            notify_workflow(timing_problem, vim.log.levels.WARN, { buf = buf, attention = true })
            return
          end

          local function finish_preparation(event_prepared)
            if timing_prepared or event_prepared then
              vim.b[buf].publication_in_progress = false
              vim.b[buf].publication_review_state = review_plan(display_dates, vim.b[buf].skip_newspaper_editions)
              discard_unpublished_temp()
              local what
              if timing_prepared and event_prepared then
                what = "de kranttijdversies en vervolgteksten"
              elseif timing_prepared then
                what = "de kranttijdversies"
              else
                what = "de vervolgteksten"
              end
              notify_workflow(
                (timing_prepared and not event_prepared and review_message)
                  or ("Controleer of bewerk " .. what
                    .. "; druk daarna opnieuw <leader>aw om alles samen te publiceren."),
                vim.log.levels.INFO, { buf = buf, attention = true }
              )
              return
            end
            run_main_send()
          end

          -- Zonder krantplaatsing zijn gekoppelde krantvervolgen niet aan de
          -- orde. De hoofdwebsite en agenda kunnen direct worden geplaatst.
          if type(skipped_newspapers) == "table"
              and #skipped_newspapers == #resolved_editions then
            finish_preparation(false)
            return
          end

          -- Een hervatbestand met reeds beoordeelde eventsecties stelt de
          -- oude vragen niet opnieuw. Een eventueel nieuw gemaakte
          -- kranttijdversie krijgt wel eerst haar eigen reviewmoment.
          if file_has_event_sections() then
            finish_preparation(false)
            return
          end

          event_prepare(
            buf,
            temp_file,
            display_dates,
            resolved_editions,
            function(event_ok, event_err, event_prepared)
              if not event_ok then
                vim.b[buf].publication_in_progress = false
                discard_unpublished_temp()
                if event_err == AI_CANCELLED then
                  notify_workflow(
                    "Genereren van evenementvervolgteksten geannuleerd.",
                    vim.log.levels.INFO
                  )
                else
                  notifications.notify(
                    event_err or "Evenementvoorbereiding mislukt",
                    vim.log.levels.ERROR
                  )
                end
                return
              end
              finish_preparation(event_prepared)
            end
          )
        end
      )
    end)
  end

  -- Na de eerste eventvoorbereiding is de zichtbare buffer de reviewbron.
  -- De tweede <leader>aw maakt daar een vers tempbestand van en hergebruikt de
  -- eerder gekozen datums; alle Pubble-writes gebeuren pas vanaf dit punt.
  local review_state = vim.b[buf].publication_review_state
      or vim.b[buf].event_review_state
  if type(review_state) == "table" then
    resolved_editions = review_state.editions or {}
    editie = table.concat(resolved_editions, ", ")
    vim.b[buf].skip_newspaper_editions = review_state.skip_newspaper_editions
    vim.b[buf].late_newspaper_decision = review_state.late_newspaper_decision
    today_gaps = review_state.today_gaps or {}
    _do_pubble_send(review_state.display_dates or {}, true)
    return
  end

  -- 112-berichten altijd direct plaatsen — geen planningsdialoog nodig.
  local is_112 = false
  for _, line in ipairs(pubble_lines) do
    if line:match("^112:") or line:match("^112%s+[^:]+:") then
      is_112 = true
      break
    end
  end

  -- Vraag pubble-send waar dit artikel heengaat (expliciete e:/editions →
  -- dateline → default De Brug). Dit is dezelfde logica als de echte
  -- verzending, dus dialoog en verzending kunnen nooit meer uiteenlopen.
  local resolve_cmd = {
    pubble_send,
    temp_file,
    "--resolve-editions",
    "--require-article-boundary",
  }
  if skip_calendar then table.insert(resolve_cmd, "--without-calendar") end
  local preflight_issues = require('article_activity').issue_ids(buf, { 'publication-preflight' })
  workflow_system(
    resolve_cmd,
    { text = true },
    function(resolve_result)
    notifications.schedule(function()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      local rok, resolved = pcall(vim.fn.json_decode, resolve_result.stdout or "")
      if resolve_result.code ~= 0 or not rok or type(resolved) ~= "table" or type(resolved.editions) ~= "table" then
        discard_unpublished_temp()
        M._notify_publication_preflight_failure(buf, resolve_result.stderr)
        return
      end
      resolved_publication = resolved
      if #resolved.editions == 0 then
        discard_unpublished_temp()
        if #(resolved.agenda_only_editions or {}) > 0 then
          require('agenda_menu').artikel_plaatsen(buf)
          return
        end
        M._notify_publication_preflight_failure(buf, 'Geen editie gekozen. Vul e: in boven het log.')
        return
      end
      if next(preflight_issues) then
        notify_workflow('Verzendcontrole afgerond.', vim.log.levels.INFO,
          { buf = buf, resolved = true, resolved_issues = preflight_issues, detail = true })
      end
      -- Ook de vroege conceptroute zonder foto gebruikt de datumcontrole.
      -- Leg daarom de centraal opgeloste edities vast vóór die route kan
      -- starten; anders kreeg publication_dates ten onrechte --editions "".
      resolved_editions = resolved.editions
      editie = table.concat(resolved_editions, ", ")
      local layout_spec = resolved.layout_export
      if type(layout_spec) == 'table' then
        layout_spec = vim.deepcopy(layout_spec)
        layout_spec.has_photo = resolved.has_photo == true
      end
      local export_ok, export_error = require('krant').ensure_category_export(buf, layout_spec)
      if not export_ok then
        discard_unpublished_temp()
        notifications.notify(export_error or 'Rubriekexport kon niet worden voorbereid.', vim.log.levels.ERROR)
        return
      end
      -- Vang ook een later handmatig of fuzzy ingevulde e:-keuze op. De
      -- centrale resolver levert hier canonieke codes; voeg de configureerbare
      -- 112-creditkeuzes zichtbaar toe en laat de redacteur eerst één regel
      -- verwijderen. Er is op dit punt nog geen enkele externe write gedaan.
      if require('krant').ensure_112_photo_credit_candidates(buf, resolved.editions) then
        discard_unpublished_temp()
        notify_workflow(
          "Kies de fotograaf: verwijder met dd één van de twee c:-regels en druk daarna opnieuw <leader>aw.",
          vim.log.levels.INFO
        )
        return
      end
      -- De Swollenaer heeft één expliciete wijkkeuze per webartikel. De Python-
      -- actie zoekt lokaal/PDOK en het zichtbare wijk:-veld wordt vóór iedere
      -- Pubble-write vastgelegd. Ook webconcepten zonder foto volgen dit pad.
      local wijk = require('swollenaer_wijk')
      if wijk.needs_choice(resolved) then
        wijk.ensure(buf, temp_file, resolved, function(outcome)
          discard_unpublished_temp()
          if outcome == 'restart' then
            notifications.schedule(function() M.pubble_send(buf) end)
          elseif outcome == 'continue' then
            notifications.schedule(function() M.pubble_send(buf) end)
          else
            notify_workflow(outcome, vim.log.levels.ERROR)
          end
        end)
        return
      end
      -- Meteen na de resolve, vóór de doublurecontrole en de AI-calls: zonder
      -- foto kan dit artikel alleen als concept weg, dus dat hoeft niet eerst
      -- een hele verzendvoorbereiding te kosten. De waarborg in send_published
      -- en in pubble-send blijft staan als vangnet.
      if resolved.has_photo == false then
        local photo_choice = M._missing_photo_choice()
        if photo_choice == 1 then
          send_unpublished()
        elseif photo_choice == 3 then
          discard_unpublished_temp()
          require('pubble_photos').open(buf)
        else
          discard_unpublished_temp()
          notify_workflow(
            "Verzending geannuleerd; er is geen foto gekoppeld.",
            vim.log.levels.INFO
          )
        end
        return
      end
      if type(resolved.skip_newspaper_editions) == "table" then
        vim.b[buf].skip_newspaper_editions = resolved.skip_newspaper_editions
      end

      -- Ontbreekt de zichtbare e:-regel, dan legt een betrouwbare dateline- of
      -- regiodetectie zichzelf alsnog vast: die is gezaghebbend en hoort niet
      -- bevestigd te worden. Zo blijft e: de bron van waarheid, ook wanneer de
      -- invulling bij import of na herschrijven niet is gebeurd.
      local autorecord = edition_send_autorecord(resolved)
      if autorecord then
        if not set_edition_codes(buf, autorecord.editions) then
          discard_unpublished_temp()
          notify_workflow("Editiebestemming kon niet worden vastgelegd.", vim.log.levels.ERROR)
          return
        end
        apply_detected_context(buf, autorecord, function(ok)
        discard_unpublished_temp()
        notify_workflow(
          "Bestemming vastgelegd: "
            .. edition_names(autorecord.editions, autorecord.names)
            .. " (" .. (autorecord.source or "automatische detectie") .. ")."
        )
        if ok then notifications.schedule(function() M.pubble_send(buf) end) end
        end)
        return
      end

      -- Zonder zichtbare e:-keuze én zonder betrouwbare detectie mag de stille
      -- De-Brug-default nooit naar Pubble. Na Ja leggen we de keuze in de
      -- buffer vast en starten we dezelfde flow opnieuw; daardoor wordt dit
      -- niet nogmaals gevraagd en blijft e: de bron van waarheid.
      if needs_edition_send_confirmation(resolved) then
        local choice = M._edition_send_confirm(resolved)
        if choice == 1 then
          if not set_edition_codes(buf, resolved.editions) then
            discard_unpublished_temp()
            notify_workflow("Editiebestemming kon niet worden vastgelegd.", vim.log.levels.ERROR)
            return
          end
          discard_unpublished_temp()
          notifications.schedule(function() M.pubble_send(buf) end)
        elseif choice == 2 then
          discard_unpublished_temp()
          notify_workflow(
            "Vul boven === ARTIKEL === een e:-regel in en druk daarna opnieuw <leader>aw.",
            vim.log.levels.INFO
          )
        else
          discard_unpublished_temp()
          notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
        end
        return
      end

      if process_publication_link_actions(resolved.link_actions) then
        return
      end

      local resolved_web_only = type(vim.b[buf].skip_newspaper_editions) == "table"
          and #vim.b[buf].skip_newspaper_editions == #resolved.editions
      local function after_deadline_review(accepted)
      if not accepted then
        vim.b[buf].publication_calendar_skip = nil
        discard_unpublished_temp()
        notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
        return
      end

      local calendar_missing = {}
      if type(resolved.calendar_missing) == "table" then
        for _, field in ipairs(resolved.calendar_missing) do
          if type(field) == "string" then table.insert(calendar_missing, field) end
        end
      end
      if #calendar_missing > 0 and not skip_calendar then
        discard_unpublished_temp()
        local missing_label = table.concat(calendar_missing, ", ")
        local publish_without = "Web en print toch plaatsen"
        local complete_article = "Bericht aanvullen"
        local disable_agenda = "Agenda uitzetten (agenda: nee)"
        local hint = type(resolved.calendar_completion_hint) == "string" and resolved.calendar_completion_hint
          or "Vul de ontbrekende gegevens aan onder ## Kalender."
        vim.b[buf].calendar_send_review_pending = true
        vim.ui.select({ publish_without, complete_article, disable_agenda }, {
          prompt = "Agenda-item wacht op " .. missing_label .. ".\n" .. hint,
          source_buf = buf,
        }, function(choice)
          if not vim.api.nvim_buf_is_valid(buf) then return end
          vim.b[buf].calendar_send_review_pending = false
          if not require('buffer_revision').matches(buf, staged_input_tick) then
            notify_workflow("Artikel gewijzigd tijdens de agendakeuze. Druk opnieuw <leader>aw.", vim.log.levels.WARN, { buf = buf })
            return
          end
          if choice == publish_without then
            vim.b[buf].publication_calendar_skip = calendar_skip_source(buf)
            M.pubble_send(buf, true, agenda_reviewed)
          elseif choice == complete_article then
            notifications.notify(hint .. " Druk daarna opnieuw <leader>aw.", vim.log.levels.INFO)
          elseif choice == disable_agenda then
            M._cancel_calendar_preparation(buf)
            vim.b[buf].calendar_send_review_pending = true
            M._calendar_transition(buf, 'disable', {}, function(data)
              if not vim.api.nvim_buf_is_valid(buf) then return end
              vim.b[buf].calendar_send_review_pending = false
              if data then
                notify_workflow('Agenda uitgezet boven het artikel (agenda: nee). Druk op <leader>aw voor web en print.',
                  vim.log.levels.INFO, { buf = buf, inline = true, notice_key = 'calendar', resolved = true })
              end
            end)
          else
            notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
          end
        end)
        return
      end

      editie = table.concat(resolved.editions, ", ")
      resolved_editions = resolved.editions
      local bestemming = {}
      for i, code in ipairs(resolved.editions) do
        if resolved.names and resolved.names[i] then editie_namen[code] = resolved.names[i] end
        table.insert(bestemming, editie_namen[code] or code)
      end
      -- Bij meerdere edities toont het aansluitende planningsmenu alle kranten
      -- en datums al; een extra melding onderaan is dan alleen een tussenstap.
      -- Voor één editie blijft de korte bestemmingsbevestiging wel nuttig.
      if #resolved.editions == 1 then
        local msg = "Artikel gaat naar: " .. table.concat(bestemming, " + ")
        if resolved.source then
          msg = msg .. "  (" .. resolved.source .. ")"
        end
        -- Eén bewaarde mijlpaal in het artikel-logboek, zonder commandoregel-echo.
        notify_workflow(msg)
      end

      if type(resolved.photo) == 'table' and resolved.photo.source == 'dropzone' and #(resolved.photo.files or {}) > 0 then
        notify_workflow('Inboxfoto’s bij dit artikel: ' .. table.concat(resolved.photo.files, ', '))
      end

      local resolved_priority_message = priority_message(resolved)
      if resolved_priority_message then
        notify_workflow(
          resolved_priority_message .. ". Pas zo nodig aan met prio: 1, 2, 3 of 4."
        )
      end

      if is_112 then
        send_published({})
        return
      end

      -- Weekendoverzichten hebben een vaste plaatsingstijd (vrijdag 15:00, of
      -- direct als dat al geweest is). Die komt kant-en-klaar uit Texttools en
      -- geldt voor álle edities in de batch; sla de planningsdialoog dus over.
      local weekend_display_date = vim.b[buf].weekend_display_date
      if type(weekend_display_date) == "string" and weekend_display_date ~= "" then
        local weekend_dates = {}
        for _, code in ipairs(resolved.editions) do
          weekend_dates[code] = weekend_display_date
        end
        local when = weekend_display_date == "direct"
            and "direct"
            or (weekend_display_date:gsub("T", " "))
        notify_workflow("Weekendoverzicht wordt geplaatst: " .. when .. ".")
        send_published(weekend_dates)
        return
      end

      -- Haal planningsuggesties op en toon per editie een keuze.
      -- Bij fout in pubble-schedule: toon alsnog een minimale dialog per editie.
      -- Geef het tijdelijke artikel mee: pubble-schedule gebruikt
      -- calendar.event_date als uiterste aanbevelingsdatum voor events.
      local planning_generation = M._begin_publication_planning(buf)
      if not planning_generation then
        discard_unpublished_temp()
        notify_workflow(
          "Beantwoord of annuleer eerst de openstaande publicatieplanning.",
          vim.log.levels.INFO
        )
        return
      end
      workflow_log.diagnostic(buf, "Publicatieplanning", { status = "opened" })

      local function finish_planning(choice)
        if M._finish_publication_planning(buf, planning_generation) then
          if choice == "cancelled" or choice == "priority_failed" then
            vim.b[buf].publication_calendar_skip = nil
          end
          workflow_log.decision(
            buf,
            "Publicatieplanning",
            choice,
            resolved.editions
          )
        end
      end

      workflow_system({ pubble_schedule, editie, "--article", temp_file }, { text = true }, function(sched_result)
    notifications.schedule(function()
      local display_dates = {}
      local ok, sched_data = pcall(vim.fn.json_decode, sched_result.stdout or "")
      local has_data = sched_result.code == 0 and ok and type(sched_data) == "table"

      if not has_data then
        local err = vim.trim(sched_result.stderr or "")
        notify_workflow(
          "Planning ophalen mislukt" .. (err ~= "" and (": " .. err) or "") .. " — kies alsnog een optie.",
          vim.log.levels.WARN
        )
      end

      -- Edities in de volgorde van resolve: primaire krant eerst.
      local edition_codes = {}
      for _, code in ipairs(resolved.editions) do table.insert(edition_codes, code) end

      -- Voeg N dagen toe aan een YYYY-MM-DD datum string.
      local function date_add_days(date_str, n)
        local y, m, d = date_str:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
        if not y then return date_str end
        local t = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d) })
        local t2 = t + n * 86400
        return os.date("%Y-%m-%d", t2)
      end

      -- vim.fn.json_decode zet JSON-null om in de truthy userdata vim.NIL.
      -- Normaliseer optionele planningsvelden vóór vergelijkingen/indexering.
      local function optional_string(value)
        return type(value) == "string" and value or nil
      end

      local function optional_table(value)
        return type(value) == "table" and value or {}
      end

      local function schedule_info(code)
        local value = has_data and sched_data[code] or nil
        return type(value) == "table" and value or nil
      end

      -- Bouw een lijst van 7 opeenvolgende dagen (als items + values),
      -- markeer de aanbevolen dag en krantendata.
      local function build_week_items(info, week_offset)
        local items = {}
        local item_values = {}
        local counts = optional_table(info and info.counts)
        local suggested = optional_string(info and info.suggested)
        local latest_date = optional_string(info and info.latest_date)
        local pub_dates = optional_table(info and info.publication_dates)
        -- Sla krantendatums op in een set voor snelle lookup.
        local krant_set = {}
        for _, pd in ipairs(pub_dates) do
          if type(pd) == "string" then krant_set[pd] = true end
        end

        if embargo_publication_at then
          local label = embargo_publication_at:gsub("T", " ")
          table.insert(items, "Na embargo plaatsen: " .. label .. " ← voorgesteld")
          table.insert(item_values, embargo_publication_at)
        end

        -- Startdag: vandaag + week_offset * 7 dagen, afgerond naar middernacht.
        local days = require('date_picker').days(week_offset)
        local base = days[1].stamp

        for _, day in ipairs(days) do
          local d, dow = day.date, day.weekday
          local c = counts[d] or 0
          -- Zonder geldige telling is nul geen feit. De datum blijft bewust
          -- handmatig kiesbaar; er wordt dan geen aanbeveling gemarkeerd.
          local count_label = info and tostring(c) or '?'
          local label = d .. "  " .. dow .. "  (" .. count_label .. ")"
          -- Python bepaalt met editie + datum of dit een krantendag is. Geef
          -- altijd de bezetting door, zodat de tijd ook op krantendagen kan
          -- roteren naar vroegmiddag, namiddag of avond.
          local val = d .. ":" .. tostring(c)
          if krant_set[d] then
            label = label .. " 🗞"
          end
          if d == suggested then
            label = label .. " ← aanbevolen"
          end
          if latest_date and d > latest_date then
            label = label .. "  (na adviesdatum)"
          end
          table.insert(items, label)
          table.insert(item_values, val)
        end
        return items, item_values, base
      end

      local function choose_priority_and_restart()
        vim.ui.select({ 1, 2, 3, 4 }, {
          prompt = "Krantprioriteit kiezen:",
          source_buf = buf,
          format_item = function(value)
            local labels = {
              [1] = "moet mee",
              [2] = "graag",
              [3] = "mag",
              [4] = "rest",
            }
            return tostring(value) .. " — " .. labels[value]
          end,
        }, function(priority)
          if priority == nil then
            finish_planning("cancelled")
            discard_unpublished_temp()
            notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
          elseif set_priority_control(buf, priority) then
            finish_planning("priority")
            discard_unpublished_temp()
            notifications.schedule(function() M.pubble_send(buf) end)
          else
            finish_planning("priority_failed")
            discard_unpublished_temp()
            notify_workflow("Prioriteit kon niet worden aangepast.", vim.log.levels.ERROR)
          end
        end)
      end

      local slots = require('publication_slots')
      local function current_slot_choice()
        if not vim.api.nvim_buf_is_valid(buf)
            or vim.b[buf].publication_planning_pending ~= planning_generation then return false end
        if require('buffer_revision').matches(buf, staged_input_tick) then return true end
        finish_planning('cancelled')
        discard_unpublished_temp()
        notify_workflow('Artikel gewijzigd tijdens de tijdkeuze. Druk opnieuw op <leader>aw.', vim.log.levels.WARN)
        return false
      end

      local function choose_slots(offer, accept, back)
        if not current_slot_choice() then return end
        offer.choose(buf, function(dates, gaps)
          if not current_slot_choice() then return end
          if not dates then
            finish_planning('cancelled')
            discard_unpublished_temp()
            notify_workflow('Verzending geannuleerd.', vim.log.levels.INFO)
            return
          end
          accept(dates, gaps)
        end, function() if current_slot_choice() then back() end end)
      end

      local function ask_edition(idx)
        if idx > #edition_codes then
          send_published(display_dates)
          return
        end

        local code = edition_codes[idx]
        local info = schedule_info(code)

        local function show_week(week_offset)
          local items, item_values, base = build_week_items(info, week_offset)
          local offer = week_offset == 0 and has_data and slots.offer({ code }, sched_data, editie_namen, true)
          if offer then
            table.insert(items, 1, offer.label)
            table.insert(item_values, 1, '__today__')
          end
          if week_offset > 0 then
            table.insert(items, "← Vorige week")
            table.insert(item_values, "__prev__")
          end
          table.insert(items, "→ Volgende week")
          table.insert(item_values, "__next__")
          table.insert(items, "Direct plaatsen")
          table.insert(item_values, "direct")
          table.insert(items, "Prioriteit aanpassen")
          table.insert(item_values, "__priority__")
          table.insert(items, "Ongepubliceerd plaatsen")
          table.insert(item_values, "__unpublished__")

          local week_nr = tonumber(os.date("%V", base + 3 * 86400))  -- donderdag bepaalt ISO-weeknummer
          local krant_naam = editie_namen[code] or code
          local volgnr = #edition_codes > 1 and ("  [" .. idx .. "/" .. #edition_codes .. "]") or ""
          vim.ui.select(items, {
            prompt = krant_naam .. volgnr .. "  —  week " .. week_nr .. ":",
            source_buf = buf,
          }, function(choice, choice_idx)
            if choice == nil then
              finish_planning("cancelled")
              discard_unpublished_temp()
              notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
              return
            end
            if next(today_gaps) and not current_slot_choice() then return end
            local value = item_values[choice_idx or (vim.fn.index(items, choice) + 1)]
            if not value then
              finish_planning('cancelled')
              discard_unpublished_temp()
              return
            elseif value == '__today__' then
              choose_slots(offer, function(dates, gaps)
                display_dates[code], today_gaps[code] = dates[code], gaps[code]
                if idx == #edition_codes then finish_planning('adjusted_dates') end
                ask_edition(idx + 1)
              end, function() show_week(0) end)
            elseif value == "__next__" then
              show_week(week_offset + 1)
            elseif value == "__prev__" then
              show_week(week_offset - 1)
            elseif value == "__unpublished__" then
              finish_planning("unpublished")
              send_unpublished()
            elseif value == "__priority__" then
              choose_priority_and_restart()
            else
              display_dates[code] = value
              if idx == #edition_codes then finish_planning("adjusted_dates") end
              ask_edition(idx + 1)
            end
          end)
        end

        show_week(0)
      end

      -- De gewone route hoeft niet langer één verplicht menu per editie te
      -- tonen. Bouw eerst alle aanbevelingen en laat ze in één handeling
      -- accepteren; alleen "Datums aanpassen" opent de bestaande detailmenu's.
      local recommended = {}
      local summary = {}
      local embargo_day = embargo_publication_at and embargo_publication_at:sub(1, 10) or nil
      local all_recommended = embargo_publication_at ~= nil or has_data
      for _, code in ipairs(edition_codes) do
        local info = schedule_info(code)
        local suggested = embargo_day or optional_string(info and info.suggested)
        local latest_date = optional_string(info and info.latest_date)
        if not suggested then
          all_recommended = false
          if latest_date then
            notify_workflow(
              string.format(
                "Geen aanbevolen datum voor %s uiterlijk %s; kies handmatig.",
                code,
                latest_date
              ),
              vim.log.levels.WARN
            )
          end
        else
          local count = optional_table(info and info.counts)[suggested] or 0
          recommended[code] = embargo_publication_at
              or (suggested .. ":" .. tostring(count))
          local date_label
          if embargo_publication_at then
            date_label = embargo_publication_at:sub(9, 10)
                .. "-" .. embargo_publication_at:sub(6, 7)
            local time_label = embargo_publication_at:match("T(%d%d:%d%d)$")
            if time_label then date_label = date_label .. " " .. time_label end
            date_label = date_label .. " (embargo)"
          else
            date_label = suggested == os.date("%Y-%m-%d")
                and "vandaag"
                or (suggested:sub(9, 10) .. "-" .. suggested:sub(6, 7))
          end
          table.insert(summary, code .. " " .. date_label)
        end
      end

      if not all_recommended then
        ask_edition(1)
        return
      end

      local accept_label
      if embargo_publication_at then
        accept_label = #edition_codes == 1
            and "Voorgestelde embargodatum accepteren"
            or "Voorgestelde embargodatum voor alle edities accepteren"
      else
        accept_label = #edition_codes == 1 and "Aanbevolen datum accepteren" or "Aanbevolen datums accepteren"
      end
      -- De datum hoort in de keuzeregel: daar zie je waar je ja tegen zegt.
      local dates_label = summarise_publication_dates(summary)
      if dates_label then accept_label = accept_label .. " — " .. dates_label end
      local adjust_label = #edition_codes == 1 and "Datum aanpassen" or "Datums per editie aanpassen"
      local priority_value = type(resolved) == "table"
          and type(resolved.priority) == "table"
          and tonumber(resolved.priority.value)
        or nil
      local priority_label = "Prioriteit aanpassen"
        .. (priority_value and (" (nu " .. priority_value .. ")") or "")
      local unpublished_label = "Ongepubliceerd plaatsen"
      -- De prioriteit met haar reden is hierboven al als losse melding getoond;
      -- hem hier herhalen maakte de regel onleesbaar. Bij uiteenlopende datums
      -- komt de volledige uitsplitsing op eigen regels onder de titel.
      local prompt_lines = { "Publicatieplanning:" }
      if dates_label and #summary > 1 and dates_label:find("verschillend", 1, true) then
        table.insert(prompt_lines, "")
        for _, entry in ipairs(summary) do
          table.insert(prompt_lines, "  " .. entry)
        end
      end
      local offer = has_data and slots.offer(edition_codes, sched_data, editie_namen)
      local items = { accept_label, adjust_label, "Direct plaatsen", priority_label, unpublished_label }
      if offer then table.insert(items, 2, offer.label) end
      local function show_summary()
        vim.ui.select(items, {
          prompt = table.concat(prompt_lines, "\n"),
          source_buf = buf,
        }, function(choice)
          if choice == nil then
            finish_planning("cancelled")
            discard_unpublished_temp()
            notify_workflow("Verzending geannuleerd.", vim.log.levels.INFO)
          elseif choice == accept_label then
            finish_planning("recommended_dates")
            send_published(recommended)
          elseif offer and choice == offer.label then
            choose_slots(offer, function(dates, gaps)
              today_gaps = gaps
              finish_planning('today_slots')
              send_published(dates)
            end, show_summary)
          elseif choice == adjust_label then
            ask_edition(1)
          elseif choice == priority_label then
            choose_priority_and_restart()
          elseif choice == unpublished_label then
            finish_planning("unpublished")
            send_unpublished()
          elseif choice == "Direct plaatsen" then
            finish_planning("direct")
            send_published({})
          end
        end)
      end
      show_summary()
    end)
      end, 'Publicatieplanning · Ophalen', buf)
      end
      local deadline_review = resolved.newspaper_deadline_review
      if resolved_web_only then
        after_deadline_review(true)
      elseif deadline_review and deadline_review.period_choice then
        M._review_working_title_period(buf, deadline_review.period_choice, function(confirmed)
          discard_unpublished_temp()
          if confirmed then notifications.schedule(function() M.pubble_send(buf) end) end
        end)
      else
        review_late_newspapers(buf, deadline_review, after_deadline_review)
      end
    end)
    end,
    'Publicatie · Voorbereiden',
    buf
  )
end



require("user_dialog").command("PubbleSend", function() M.pubble_send() end, {
  desc = "Artikel naar Pubble verzenden",
  force = true,
})

require("user_dialog").keymap("n", "<leader>aw", M.pubble_send, {
  desc = "Artikel naar Pubble verzenden",
})

-- ---------------------------------------------------------------------------
-- Kranttijdsversies: alleen wanneer kalenderdatums aantonen dat website en
-- eerstvolgende krant in een andere evenementfase vallen. Het Python-contract
-- kiest de edities en bewaakt bron-/planhashes; deze functie toont uitsluitend
-- de gegenereerde reviewsectie in de bestaande buffer.
-- ---------------------------------------------------------------------------

local function temporal_print_command(
  file, display_dates, edition_codes, allow_past_rewrite, skip_past_newspaper, dry_run, use_web_editions
)
  local display_dates_json = "{}"
  if type(display_dates) == "table" and next(display_dates) ~= nil then
    display_dates_json = vim.fn.json_encode(display_dates)
  end
  local command = {
    pubble_print_timing,
    file,
    "--display-dates",
    display_dates_json,
    "--editions",
    vim.fn.json_encode(edition_codes or {}),
    "--json",
  }
  if allow_past_rewrite then table.insert(command, "--allow-past-rewrite") end
  if skip_past_newspaper then table.insert(command, "--skip-past-newspaper") end
  -- Meld alleen dát er een kranttijdsversie nodig is, zonder die te genereren:
  -- zo valt de keuze (maken / alleen website / annuleren) vóór de AI-kosten,
  -- niet erna.
  if dry_run then table.insert(command, "--dry-run") end
  if type(use_web_editions) == 'table' and #use_web_editions > 0 then
    table.insert(command, '--use-web-editions')
    table.insert(command, vim.fn.json_encode(use_web_editions))
  end
  return command
end

local function timing_overview(targets)
  local lines = {}
  local labels = { future = 'nog te komen', opening = 'begint die dag', ongoing = 'loopt nog', past = 'afgelopen',
    unknown_end = 'begonnen; einde onbekend' }
  for _, target in ipairs(targets or {}) do
    local parts = {}
    for _, transition in ipairs(target.transitions or {}) do
      local finish = type(transition['end']) == 'string' and transition['end'] or nil
      local period = finish and (tostring(transition.start or '?') .. ' t/m ' .. finish)
        or ('vanaf ' .. tostring(transition.start or '?'))
      local state = labels[transition.newspaper_state] or '?'
      if not finish and transition.newspaper_state ~= 'unknown_end' then state = state .. '; einde onbekend' end
      table.insert(parts, period .. ': ' .. state)
    end
    table.insert(lines, tostring(target.edition or '?') .. ' · krant ' .. tostring(target.newspaper_date or '?')
      .. (#parts > 0 and (' · ' .. table.concat(parts, '; ')) or ''))
  end
  return #lines > 0 and ('\n\n' .. table.concat(lines, '\n')) or ''
end

M._newspaper_time_version_choice = function(targets)
  local editions = {}
  for _, target in ipairs(targets or {}) do
    if type(target.edition) == "string" then table.insert(editions, target.edition) end
  end
  local label = #editions > 0 and (" voor " .. table.concat(editions, ", ")) or ""
  local choice = require('user_dialog').confirm(
    "De datumcontext verschilt voor de krant" .. label
      .. " (de tekst verwijst naar een datum die in de latere krant anders leest). Wat wil je?"
      .. timing_overview(targets),
    "&Kranttijdsversie maken en gebruiken\nAlleen &website voor deze editie(s)\n"
      .. "Webtekst &behouden voor krant\n&Annuleren",
    1
  )
  return choice == 3 and 4 or (choice == 4 and 3 or choice)
end

M._past_timing_confirm = function(targets)
  local editions = {}
  for _, target in ipairs(targets or {}) do
    local label = target.publication_name or target.edition
    if type(label) == "string" and label ~= "" then table.insert(editions, label) end
  end
  local suffix = #editions > 0 and (" (" .. table.concat(editions, ", ") .. ")") or ""
  local choice = require('user_dialog').confirm(
    "De publicatiedatum van de krant ligt na minstens één evenement"
      .. suffix .. ". Kies voor alle getoonde edities."
      .. timing_overview(targets),
    "&Herschrijven voor alle getoonde kranten\nAlleen &website voor alle getoonde kranten\n"
      .. "Alleen &afgelopen edities web; overige herschrijven\n"
      .. "Webtekst &behouden voor alle getoonde kranten\n&Annuleren",
    2
  )
  return choice == 4 and 5 or (choice == 5 and 4 or choice)
end

temporal_print_prepare = function(buf, file, display_dates, edition_codes, done)
  local original_done = done
  local revisions = require('buffer_revision')
  local initial_revision = revisions.capture(buf)
  done = function(ok, err, prepared, skipped, problem, review_message)
    local transition = ok and vim.api.nvim_buf_is_valid(buf)
      and { before = initial_revision, after = require('buffer_revision').capture(buf) } or nil
    original_done(ok, err, prepared, skipped, problem, transition, review_message)
  end
  local input_revision = initial_revision
  -- Een web-only editie (krant: nee, of "alleen website" bij een te late
  -- krant) heeft nooit een kranttijdsversie nodig: er gaat niets naar de krant.
  -- Zonder dit filter kreeg zo'n editie toch een versie (en de vraag
  -- "Kranttijdsversie maken?"), en faalde de verzending daarna omdat
  -- pubble-send alleen de printedities controleert. `all_edition_codes`
  -- blijft beschikbaar voor de overige krantversies.
  local all_edition_codes = edition_codes or {}
  do
    local web_only = {}
    for _, code in ipairs(effective_skipped_newspapers(buf)) do web_only[code] = true end
    edition_codes = {}
    for _, code in ipairs(all_edition_codes) do
      if not web_only[code] then table.insert(edition_codes, code) end
    end
  end

  -- Editiecodes van de kranttijd-targets, optioneel beperkt tot targets met
  -- een "past"-transitie (het evenement ligt al vóór de latere krantdatum).
  -- Werkt rechtstreeks op de JSON-payload van pubble-print-timing, dus zonder
  -- een aparte Python-aanroep te kosten.
  local function timing_target_editions(targets, past_only)
    local seen, editions = {}, {}
    for _, target in ipairs(type(targets) == "table" and targets or {}) do
      local edition = type(target) == "table" and target.edition or nil
      if type(edition) == "string" and edition ~= "" and not seen[edition] then
        local include = true
        if past_only then
          include = false
          for _, transition in ipairs(type(target.transitions) == "table" and target.transitions or {}) do
            if type(transition) == "table" and transition.newspaper_state == "past" then
              include = true
              break
            end
          end
        end
        if include then
          seen[edition] = true
          table.insert(editions, edition)
        end
      end
    end
    return editions
  end

  local function editions_fully_covered(editions, allowed)
    if #editions == 0 then return false end
    local allowed_set = {}
    for _, code in ipairs(allowed or {}) do allowed_set[code] = true end
    for _, code in ipairs(editions) do
      if not allowed_set[code] then return false end
    end
    return true
  end

  -- De redacteur koos bij de krantdeadline-melding al expliciet "Toch ook
  -- naar de krant" voor precies deze editie(s); dat is zelf al toestemming
  -- om de tekst voor de latere verschijningsdatum te herschrijven. Als élke
  -- editie die hier om een beslissing of herziening vraagt in die al
  -- goedgekeurde set zit, hoeft er niet nogmaals gevraagd te worden — "alleen
  -- website" en "annuleren" zijn dan al verworpen bij die eerdere keuze. Zit
  -- er ook een andere editie bij, dan verschijnt alleen die nog onbeantwoorde
  -- editie in het overzicht; de eerdere toestemming blijft behouden.
  local forced_late_editions = late_newspaper_codes(buf, "force")
  local decision = vim.b[buf].late_newspaper_decision or {}
  local use_web_editions = {}
  local valid_web_choice = require('buffer_revision').matches(buf, decision.use_web_revision)
  local copied = {}
  for _, code in ipairs(decision.use_web_editions or {}) do
    copied[code] = true
    if valid_web_choice and vim.tbl_contains(edition_codes, code) then table.insert(use_web_editions, code) end
  end
  if not valid_web_choice and next(copied) then
    -- Een oud behoudbesluit is geen toestemming om nieuwere tekst stil te
    -- kopiëren óf alsnog automatisch te laten herschrijven. Vraag opnieuw.
    local remaining = {}
    for _, code in ipairs(forced_late_editions) do
      if not copied[code] then table.insert(remaining, code) end
    end
    forced_late_editions = remaining
  end
  local function unapproved_targets(targets)
    local approved, pending = {}, {}
    for _, code in ipairs(forced_late_editions) do approved[code] = true end
    for _, target in ipairs(targets or {}) do
      if not approved[target.edition] then table.insert(pending, target) end
    end
    return pending
  end

  -- `confirmed` = de redacteur koos al expliciet "Kranttijdsversie maken": nu
  -- pas echt genereren. Zonder `confirmed` draait dit eerst als dry-run (geen
  -- AI-kosten) om te weten óf de keuze nodig is, vóórdat hij wordt gevraagd.
  local function run(allow_past_rewrite, skip_past_newspaper, confirmed)
    local command = temporal_print_command(
      file,
      display_dates,
      edition_codes,
      allow_past_rewrite,
      skip_past_newspaper,
      not confirmed,
      use_web_editions
    )
    table.insert(command, '--buffer-stdin')
    local buffer_input = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    ai_system(command, { text = true, stdin = buffer_input }, function(result)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
          done(false, "Artikelbuffer bestaat niet meer")
          return
        end
        if not revisions.matches(buf, input_revision) then
          done(false, 'Tekst gewijzigd tijdens kranttijdcontrole; start opnieuw met <leader>aw.')
          return
        end
        local ok, payload = pcall(vim.fn.json_decode, result.stdout or "")
        if result.code ~= 0 or not ok or type(payload) ~= "table" then
          local err = vim.trim(result.stderr or result.stdout or "")
          done(false, "Kranttijdvoorbereiding mislukt" .. (err ~= "" and (": " .. err) or ""))
          return
        end
        if type(payload.markdown) ~= "string" then
          done(false, "Kranttijdvoorbereiding gaf geen geldig werkdocument terug")
          return
        end

        -- Een inhoudelijk afgekeurd voorstel is geen verloren AI-poging. Bewaar
        -- uitsluitend de aparte krantsectie; de webbody blijft onaangeroerd.
        -- Python blijft dezelfde inhoud bij iedere verzendpoging strikt toetsen.
        if type(payload.validation_issues) == 'table' and #payload.validation_issues > 0 then
          if payload.changed == true then
            local before = require('buffer_revision').capture(buf)
            if type(payload.buffer_markdown) == 'string' then
              require('article_notices').replace_content(buf, vim.split(payload.buffer_markdown:gsub('\n$', ''), '\n', { plain = true }))
            elseif type(payload.section) ~= 'string' or not apply_timing_versions_section(buf, payload.section) then
              done(false, 'Krantvoorstel kon niet veilig in de buffer worden gezet.')
              return
            end
            M._advance_newspaper_decision(buf, before)
            vim.fn.writefile(vim.split(payload.markdown:gsub('\n$', ''), '\n', { plain = true }), file)
          end
          local messages = { 'Krantvoorstel controleren bij ## Kranttijdsversies; daarna <leader>aw. Nog niets verzonden.' }
          for _, issue in ipairs(payload.validation_issues) do
            table.insert(messages, tostring(issue.message or 'Kranttekst vereist correctie.'))
            for _, difference in ipairs(issue.differences or {}) do
              table.insert(messages, tostring(difference))
            end
          end
          done(true, nil, true, effective_skipped_newspapers(buf), table.concat(messages, '\n'))
          return
        end

        -- Nieuwe kern: dezelfde asynchrone, per-krant-keuzeronde voor deadline
        -- én datumcontext. Geen generatie, uitsluiting of opslag halverwege.
        if not confirmed and type(payload.choice_plan) == 'table'
            and (payload.decision_required == true or payload.requires_review == true) then
          vim.b[buf].print_timing_reentry = nil
          local pending = timing_target_editions(unapproved_targets(payload.targets), false)
          if #pending == 0 then run(true, false, true); return end
          local plan, needed = vim.deepcopy(payload.choice_plan), {}
          for _, code in ipairs(pending) do needed[code] = true end
          plan.items = vim.tbl_filter(function(item) return needed[item.edition] end, plan.items or {})
          if #plan.items ~= #pending then
            done(false, 'Onvolledig krantkeuzeplan; start opnieuw.')
            return
          end
          require('newspaper_review').collect(plan, {
            buf = buf, valid = function()
              return revisions.matches(buf, input_revision)
            end,
          }, function(choices, err)
            if not choices then
              require('workflow_log').decision(buf, 'Kranttijdsversie', 'cancel', pending)
              done(false, err or AI_CANCELLED)
              return
            end
            local excluded, keep = {}, {}
            for _, code in ipairs(pending) do
              if choices[code] == 'website' then table.insert(excluded, code)
              elseif choices[code] == 'use_web' then table.insert(keep, code)
              elseif choices[code] ~= 'rewrite' then done(false, 'Onvolledige krantkeuzes.'); return end
            end
            if #excluded > 0 then
              if not M._record_newspaper_exclusions(buf, file, excluded, 'alleen website gekozen bij kranttijdcontrole') then
                done(false, 'Krantuitzondering kon niet worden vastgelegd')
                return
              end
              vim.b[buf].skip_newspaper_editions = merged_edition_codes(effective_skipped_newspapers(buf), excluded)
              input_revision = revisions.capture(buf)
            end
            use_web_editions = merged_edition_codes(use_web_editions, keep)
            for _, code in ipairs(pending) do
              require('workflow_log').decision(buf, 'Kranttijdsversie',
                choices[code] == 'use_web' and 'use_web_text' or choices[code], { code })
            end
            local remaining = {}
            for _, code in ipairs(edition_codes) do
              if not vim.tbl_contains(excluded, code) then table.insert(remaining, code) end
            end
            edition_codes = remaining
            local targets_remain = false
            for _, target in ipairs(payload.targets or {}) do
              if vim.tbl_contains(remaining, target.edition) then targets_remain = true end
            end
            if targets_remain then run(true, false, true)
            else done(true, nil, false, effective_skipped_newspapers(buf)) end
          end)
          return
        end

        -- Compatibiliteit met oudere cores zonder per-krant-keuzeplan.
        if payload.decision_required == true then
          local pending_targets = unapproved_targets(payload.targets)
          local past_target_editions = timing_target_editions(pending_targets, true)
          if editions_fully_covered(timing_target_editions(payload.targets, false), forced_late_editions) then
            run(true, false, true)
            return
          end
          local choice
          if #past_target_editions == 0 and #timing_target_editions(pending_targets, false) > 0 then
            choice = M._newspaper_time_version_choice(pending_targets)
            -- Het gewone menu gebruikt 3 voor annuleren; het gemengde menu 4.
            if choice == 3 then choice = 4 elseif choice == 4 then choice = 5 end
          else
            choice = M._past_timing_confirm(pending_targets)
          end
          if not revisions.matches(buf, input_revision) then
            done(false, 'Tekst gewijzigd tijdens krantkeuze; start opnieuw met <leader>aw.')
            return
          end
          if choice == 5 then
            local keep = timing_target_editions(pending_targets, false)
            use_web_editions = merged_edition_codes(use_web_editions, keep)
            require('workflow_log').decision(buf, 'Kranttijd overzicht', 'use_web_text', keep)
            run(true, false, true)
          elseif choice == 1 then
            require('workflow_log').decision(buf, 'Kranttijd verlopen evenement', 'rewrite', past_target_editions)
            -- Met allow_past_rewrite=true blijft requires_review voor deze
            -- targets altijd waar (zie prepare_timing_workspace): een tweede
            -- dry-run zou hier dus gegarandeerd meteen de kranttijdskeuze
            -- opnieuw tonen. "Herschrijven voor krant" is zelf al die keuze,
            -- dus confirmed=true gaat direct door naar de echte generatie.
            run(true, false, true)
          elseif choice == 2 or choice == 3 then
            local excluded = choice == 2 and timing_target_editions(pending_targets, false) or past_target_editions
            if #excluded == 0 then excluded = edition_codes end
            require('workflow_log').decision(buf, 'Kranttijd overzicht', 'website', excluded)
            if not M._record_newspaper_exclusions(
                buf, file, excluded, "alleen website gekozen bij kranttijdcontrole"
              ) then
              done(false, "Krantuitzondering kon niet worden vastgelegd")
              return
            end
            vim.b[buf].skip_newspaper_editions = merged_edition_codes(
              effective_skipped_newspapers(buf), excluded
            )
            input_revision = revisions.capture(buf)
            local skip_set = {}
            for _, code in ipairs(excluded) do skip_set[code] = true end
            local remaining = {}
            for _, code in ipairs(edition_codes) do
              if not skip_set[code] then table.insert(remaining, code) end
            end
            edition_codes = remaining
            if #edition_codes == 0 then
              done(true, nil, false, effective_skipped_newspapers(buf))
            else
              -- Dezelfde keuze gaf expliciet toestemming voor de overige
              -- versies: geen tweede vrijwel gelijke vraag.
              require('workflow_log').decision(buf, 'Kranttijd overzicht', 'rewrite', remaining)
              run(true, false, true)
            end
          else
            require('workflow_log').decision(buf, 'Kranttijd verlopen evenement', 'cancel', past_target_editions)
            done(false, AI_CANCELLED)
          end
          return
        end

        -- Er is een aparte kranttijdsversie nodig (de tekst verwijst naar een
        -- datum die in de latere krant anders leest). Bied de keuze: die versie
        -- maken/gebruiken, óf het hele artikel alleen op de website zetten.
        -- Bij een dry-run (nog niet `confirmed`) is er nog niets gegenereerd —
        -- de keuze valt dus vóórdat er AI-kosten zijn gemaakt. Koos de
        -- redacteur al "Kranttijdsversie maken" (`confirmed`), dan is dít de
        -- echte, al gegenereerde versie: de vraag is dan al beantwoord.
        if payload.requires_review == true and not confirmed then
          -- De voorcheck ziet de datum-aanleiding nu wél en biedt de keuze; de
          -- eenmalige herstart-vlag heeft z'n werk gedaan.
          vim.b[buf].print_timing_reentry = nil
          local pending_targets = unapproved_targets(payload.targets)
          local review_target_editions = timing_target_editions(pending_targets, false)
          if editions_fully_covered(timing_target_editions(payload.targets, false), forced_late_editions) then
            run(allow_past_rewrite, skip_past_newspaper, true)
            return
          end
          local choice = M._newspaper_time_version_choice(pending_targets)
          if not revisions.matches(buf, input_revision) then
            done(false, 'Tekst gewijzigd tijdens krantkeuze; start opnieuw met <leader>aw.')
            return
          end
          if choice == 4 then
            use_web_editions = merged_edition_codes(use_web_editions, review_target_editions)
            require('workflow_log').decision(buf, 'Kranttijdsversie', 'use_web_text', review_target_editions)
            run(true, false, true)
          elseif choice == 1 then
            require('workflow_log').decision(buf, 'Kranttijdsversie', 'rewrite', review_target_editions)
            run(allow_past_rewrite, skip_past_newspaper, true)
          elseif choice == 2 then
            -- Alleen de edities met een kranttijdprobleem worden web-only;
            -- onveranderde krantversies blijven beschikbaar voor print.
            local target_editions = timing_target_editions(pending_targets, false)
            if #target_editions == 0 then target_editions = edition_codes end
            require('workflow_log').decision(buf, 'Kranttijdsversie', 'website', target_editions)
            if not M._record_newspaper_exclusions(
                buf, file, target_editions, "geen aangepaste kranttijdversie gekozen"
              ) then
              done(false, "Krantuitzondering kon niet worden vastgelegd")
              return
            end
            vim.b[buf].skip_newspaper_editions = merged_edition_codes(
              effective_skipped_newspapers(buf), target_editions
            )
            input_revision = revisions.capture(buf)
            local excluded, remaining = {}, {}
            for _, code in ipairs(target_editions) do excluded[code] = true end
            for _, code in ipairs(edition_codes) do
              if not excluded[code] then table.insert(remaining, code) end
            end
            -- Alleen al goedgekeurde targets hoeven nog gegenereerd te worden.
            local approved_targets_remain = false
            for _, target in ipairs(payload.targets or {}) do
              if target.edition and not excluded[target.edition] then approved_targets_remain = true end
            end
            if approved_targets_remain then
              edition_codes = remaining
              run(allow_past_rewrite, skip_past_newspaper, true)
            else
              done(true, nil, false, effective_skipped_newspapers(buf))
            end
          else
            require('workflow_log').decision(buf, 'Kranttijdsversie', 'cancel', review_target_editions)
            done(false, AI_CANCELLED)
          end
          return
        end

        if payload.changed == true then
          local before = require('buffer_revision').capture(buf)
          vim.fn.writefile(
            vim.split(payload.markdown:gsub("\n$", ""), "\n", { plain = true }),
            file
          )
          local section = type(payload.section) == "string" and payload.section or nil
          if type(payload.buffer_markdown) == 'string' then
            require('article_notices').replace_content(buf, vim.split(payload.buffer_markdown:gsub('\n$', ''), '\n', { plain = true }))
          elseif not apply_timing_versions_section(buf, section) then
            done(false, "Kranttijdversie kon niet veilig in de buffer worden gezet")
            return
          end
          M._advance_newspaper_decision(buf, before)
        end
        local skipped = type(payload.skipped_newspaper_editions) == "table"
            and payload.skipped_newspaper_editions or {}
        skipped = merged_edition_codes(
          skipped,
          effective_skipped_newspapers(buf)
        )
        done(true, nil, payload.requires_review == true, skipped, nil,
          type(payload.review_message) == 'string' and payload.review_message or nil)
      end)
    end, "Krant · Tijdsvorm controleren", buf, function()
      notifications.schedule(function() done(false, AI_CANCELLED) end)
    end)
  end
  -- Alleen de aparte evenementkeuze mag alle kranttijdversies overslaan.
  -- Een te-late-editie die web-only wordt, blijft editie-specifiek en mag
  -- daarom niet via deze globale boolean ook andere kranten uitschakelen.
  run(false, false, false)
end

M._temporal_print_prepare = temporal_print_prepare
M._temporal_print_command = temporal_print_command
M._apply_timing_versions_section = apply_timing_versions_section

-- ---------------------------------------------------------------------------
-- Evenement-vervolgplaatsingen: korte versie op T-10 en dagreminder(s).
-- Na planning maar vóór de eerste Pubble-write worden de vragen gesteld en
-- de teksten in de buffer gezet. De tweede <leader>aw gebruikt de beoordeelde
-- buffer: pubble-send maakt hoofdartikel + media en pubble-event de gekoppelde
-- vervolgen. Pas daarna opent Pubble.
-- ---------------------------------------------------------------------------

-- "2026-08-28" → "28-08" (alleen weergave in prompts).
local function korte_datum(iso)
  local m, d = tostring(iso):match("^%d+%-(%d+)%-(%d+)$")
  if not m then return tostring(iso) end
  return d .. "-" .. m
end

event_prepare = function(buf, file, display_dates, edition_codes, done)
  local source_revision = require('buffer_revision').capture(buf)
  local source_text = table.concat(vim.fn.readfile(file), '\n')
  local reuse_reminder = source_text:find('## Dagreminder', 1, true) ~= nil
    and source_text:find('texttools-reminder-review:1', 1, true) == nil
  local function current()
    return require('buffer_revision').matches(buf, source_revision)
  end
  -- Een lege Lua-tabel krijgt bij json_encode standaard de vorm `[]`, maar
  -- pubble-event verwacht voor datums altijd een JSON-object. Dit komt onder
  -- meer voor bij de keuze Direct plaatsen.
  local display_dates_json = "{}"
  if type(display_dates) == "table" and next(display_dates) ~= nil then
    display_dates_json = vim.fn.json_encode(display_dates)
  end
  local prepare_cmd = {
    pubble_event,
    "voorbereiden",
    file,
    "--display-dates",
    display_dates_json,
    "--editions",
    vim.fn.json_encode(edition_codes or {}),
    "--json",
  }
  notifications.system(prepare_cmd, { text = true }, function(result)
    notifications.schedule(function()
      if not current() then done(false, 'Artikel gewijzigd tijdens het voorbereiden; start opnieuw.'); return end
      local ok, opties = pcall(vim.fn.json_decode, result.stdout or "")
      if result.code ~= 0 or not ok or type(opties) ~= "table" then
        local err = vim.trim(result.stderr or result.stdout or "")
        done(false, "Evenementvoorbereiding mislukt" .. (err ~= "" and (": " .. err) or ""))
        return
      end
      if not opties.beschikbaar then
        if reuse_reminder then done(false, 'Er zijn geen plaatsbare dagreminders meer. Controleer de datum.'); return end
        -- Geen evenement of geen toepasselijke vervolgdatum: gewone send.
        done(true, nil, false)
        return
      end

      -- Twee nee/ja-vragen na elkaar (vim.ui.select kent geen multi-select).
      -- Nee staat bewust vooraan en is de veilige startkeuze; Esc telt ook
      -- als nee.
      local keuzes = { kort = false, reminder = false }

      local function klaar()
        if not keuzes.kort and not keuzes.reminder then
          done(true, nil, false)
          return
        end
        if not current() then done(false, 'Artikel gewijzigd tijdens de vervolgkeuze; start opnieuw.'); return end
        local cmd = { pubble_event, "teksten", file, '--full-preview' }
        if reuse_reminder then table.insert(cmd, '--reuse-reminder') end
        if keuzes.kort then table.insert(cmd, "--kort") end
        if keuzes.reminder then table.insert(cmd, "--reminder") end
        table.insert(cmd, "--opties-json")
        table.insert(cmd, result.stdout)
        ai_system(cmd, { text = true }, function(tekst_result)
          notifications.schedule(function()
            if not current() then done(false, 'Artikel gewijzigd tijdens het maken van de volledige reminder; start opnieuw.'); return end
            if tekst_result.code ~= 0 then
              local err = vim.trim(tekst_result.stderr or "")
              done(false, "Vervolgteksten genereren mislukt" .. (err ~= "" and (": " .. err) or ""))
              return
            end
            local generated = vim.trim(tekst_result.stdout or "")
            if generated == "" then
              done(false, "Vervolgteksten genereren gaf geen tekst terug")
              return
            end

            if vim.trim(tekst_result.stderr or '') ~= '' then
              notify_workflow('De uit-tips konden niet volledig worden opgehaald. Controleer de zichtbare reminder; ontbrekende tips worden bij het plaatsen niet alsnog toegevoegd.', vim.log.levels.WARN)
            end
            -- Zet de secties in het voorbereidende tempbestand én in de
            -- zichtbare buffer. Het tempbestand wordt hierna verwijderd; bij
            -- de tweede <leader>aw wordt het opnieuw opgebouwd uit de mogelijk
            -- door de gebruiker bewerkte buffer.
            local file_lines = vim.fn.readfile(file)
            while #file_lines > 0 and vim.trim(file_lines[#file_lines]) == "" do
              table.remove(file_lines)
            end
            file_lines = append_work_sections(file_lines,
              vim.split(generated, "\n", { plain = true }))
            vim.fn.writefile(file_lines, file)

            if vim.api.nvim_buf_is_valid(buf) then
              local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
              vim.api.nvim_buf_set_lines(buf, 0, -1, false,
                append_work_sections(current, vim.split(generated, "\n", { plain = true })))
            end
            done(true, nil, true)
          end)
        end, "Evenement · Vervolgteksten", buf, function()
          notifications.schedule(function() done(false, AI_CANCELLED) end)
        end)
      end

      local function vraag_reminder()
        if not (type(opties.reminder) == "table" and opties.reminder.mogelijk) then
          return klaar()
        end
        local dagen = opties.reminder.dagen or {}
        local omschrijving
        if #dagen <= 1 then
          omschrijving = korte_datum(dagen[1])
        else
          omschrijving = korte_datum(dagen[1]) .. " t/m " .. korte_datum(dagen[#dagen])
            .. " (" .. #dagen .. " dagen)"
        end
        vim.ui.select({ "Nee", "Ja" }, {
          prompt = "Dagreminder(s) op " .. omschrijving .. "?",
          default = 1,
        }, function(choice)
          keuzes.reminder = (choice == "Ja")
          klaar()
        end)
      end

      local function vraag_kort()
        if not (type(opties.kort) == "table" and opties.kort.mogelijk) then
          return vraag_reminder()
        end
        vim.ui.select({ "Nee", "Ja" }, {
          prompt = "Korte versie op " .. korte_datum(opties.kort.datum)
            .. " (10 dagen vooraf)?",
          default = 1,
        }, function(choice)
          keuzes.kort = (choice == "Ja")
          vraag_reminder()
        end)
      end

      if reuse_reminder then
        keuzes.reminder = true
        klaar()
      else vraag_kort() end
    end)
  end)
end

-- Alleen als inspecteerbaar/testbaar modulepunt exporteren; de productieflow
-- hierboven gebruikt de stabiele lokale upvalue.
M._event_prepare = event_prepare

-- ---------------------------------------------------------------------------
-- :TeamsRedactie gebruikt dezelfde gedeelde Python-acties als andere clients.
function M.teams_redactie()
  require("teams_redactie").open()
end

require("user_dialog").command("TeamsRedactie", M.teams_redactie, {
  desc = "Teams-meldingen en tijdelijke/onbepaalde waarneming beheren",
  force = true,
})


local function tail_section_blocks(sections)
  local blocks, current = {}, nil
  local function finish_current()
    if not current then return end
    while #current > 1
      and (vim.trim(current[#current]) == "" or vim.trim(current[#current]) == "---") do
      table.remove(current)
    end
    table.insert(blocks, current)
    current = nil
  end

  for _, line in ipairs(sections) do
    if line:match("^## %S") then
      finish_current()
      current = { line }
    elseif current then
      table.insert(current, line)
    end
  end
  finish_current()
  return blocks
end

-- Vervang uitsluitend de gevraagde staartsectie. Facebook en LinkedIn kunnen
-- daardoor gelijktijdig terugkomen: iedere callback leest de actuele buffer
-- opnieuw, behoudt alle andere blokken en schrijft op de Neovim-mainthread.
local function upsert_tail_section(lines, title, content)
  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  local heading = "## " .. title
  local blocks = tail_section_blocks(sections)

  for index = #blocks, 1, -1 do
    if vim.trim(blocks[index][1] or "") == heading then
      table.remove(blocks, index)
    end
  end

  local new_block = { heading, "" }
  local trimmed_content = vim.trim(content)
  if trimmed_content ~= "" then
    for _, line in ipairs(vim.split(trimmed_content, "\n", { plain = true })) do
      table.insert(new_block, line)
    end
  end

  local insert_at = #blocks + 1
  if title == "Facebook" then
    for index, block in ipairs(blocks) do
      if vim.trim(block[1] or "") == "## LinkedIn" then
        insert_at = index
        break
      end
    end
  elseif title == "LinkedIn" then
    for index, block in ipairs(blocks) do
      if vim.trim(block[1] or "") == "## Facebook" then
        insert_at = index + 1
        break
      end
    end
  end
  table.insert(blocks, insert_at, new_block)

  local rebuilt_sections = {}
  for block_index, block in ipairs(blocks) do
    if block_index > 1 then table.insert(rebuilt_sections, "") end
    for _, line in ipairs(block) do table.insert(rebuilt_sections, line) end
  end
  return reassemble_article(fm, ctrl, body, rebuilt_sections, has_boundary)
end

-- Klein headless testpunt voor het samenvoegen van gelijktijdige socialtaken.
M._upsert_tail_section = upsert_tail_section

local function social_command(prompt, buf)
  local command = { aitext, prompt }
  local variant = vim.b[buf].edition_variant
  local shared = type(variant) == "table"
    and type(variant.editions) == "table"
    and #variant.editions > 1
  -- Een gedeelde buffer krijgt bewust géén krantcontext mee. De socialprompt
  -- kent maar één --edition, en die zou de plaats van één krant centraal zetten
  -- in een tekst die ook bij de andere kranten van de groep verschijnt.
  local edition_code = vim.b[buf].edition_code
  if not shared and type(edition_code) == "string" and edition_code ~= "" then
    table.insert(command, "--edition")
    table.insert(command, edition_code)
  end
  return command
end

M._social_command = social_command

local function generate_social_section(opts, target_buf)
  local buf = target_buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  -- Alleen de kale artikelbody als AI-input — geen frontmatter, kopcodes of
  -- eerder gegenereerde secties (voorkomt dat bijv. "Fotograaf:" in de post lekt).
  local _, _, body = split_article_parts(lines)
  local article_text = table.concat(body, "\n")
  local prompt = opts.prompt
  if opts.prompt_112 and _112_signal_score(article_text) >= _112_THRESHOLD then
    prompt = opts.prompt_112
  end

  local command = social_command(prompt, buf)

  ai_system(
    command,
    { text = true, stdin = article_text },
    function(result)
      notifications.schedule(function()
        if result.code ~= 0 then
          local err = vim.trim(result.stderr or result.stdout or "")
          notifications.notify(opts.title .. " AI mislukt: " .. (err ~= "" and err or "onbekende fout"), vim.log.levels.ERROR)
          return
        end

        local ai_output = vim.trim(result.stdout or "")
        if ai_output == "" then
          notifications.notify(opts.title .. " AI gaf geen tekst terug. Probeer de socialactie opnieuw.", vim.log.levels.WARN,
            { buf = buf, task_outcome = 'failed' })
          return
        end

        -- Lees huidige bufferinhoud zodat tussentijdse bewerkingen én een andere
        -- socialtaak die eerder klaar was bewaard blijven.
        local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local updated = upsert_tail_section(current_lines, opts.title, ai_output)
        require('article_notices').replace_content(buf, updated)
        local character_count = vim.fn.strchars(ai_output)
        if opts.title == "LinkedIn" and character_count > 420 then
          notifications.notify(
            "LinkedIn-tekst toegevoegd. LET OP: " .. character_count
              .. " tekens; maximaal 420. Kort in bij ## LinkedIn.",
            vim.log.levels.WARN,
            { buf = buf, inline = true, notice_key = 'social:LinkedIn', resolved = true }
          )
        else
          local variant = vim.b[buf].edition_variant
          local where = type(variant) == "table" and variant.name
          notify_workflow(opts.title .. '-tekst toegevoegd.'
              .. (where and (' Krant: ' .. where .. '.') or ''),
            vim.log.levels.INFO,
            { buf = buf, kind = 'success', detail = true, resolved = true,
              notice_key = 'social:' .. opts.title, task_outcome = 'applied' })
        end
      end)
    end,
    "AI · " .. opts.title,
    buf
  )
end

M._kamper_kiek_topics_runner = function(buf, body, done)
  ai_system(
    { aitext, "kamper_kiek_onderwerpen" },
    { text = true, stdin = body },
    function(result) notifications.schedule(function() done(result) end) end,
    "AI · Kamper Kiek-onderwerpen",
    buf
  )
end

local function generate_kamper_kiek_social(buf, body)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local source_body = editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  M._kamper_kiek_topics_runner(buf, body, function(result)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    if editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) ~= source_body then
      notifications.notify('De Kiek-tekst is intussen gewijzigd; de oudere socialtekst is niet toegepast.',
        vim.log.levels.WARN, { buf = buf })
      return
    end
    if result.code ~= 0 then
      local err = vim.trim(result.stderr or result.stdout or "")
      notifications.notify(
        "Kamper Kiek-socialtekst mislukt: " .. (err ~= "" and err or "onbekende fout"),
        vim.log.levels.WARN
      )
      return
    end
    local topics = vim.trim(result.stdout or "")
      :gsub("[\r\n]+", " ")
      :gsub("^Onderwerpen%s*:%s*", "")
      :gsub("[%.;:,]+%s*$", "")
    if topics == "" or vim.fn.strchars(topics) > 180 then
      notifications.notify("Kamper Kiek-AI gaf geen bruikbare onderwerpen.", vim.log.levels.WARN,
        { buf = buf, task_outcome = 'failed' })
      return
    end
    local social = "In De Brug kijkt burgemeester Sander de Rouwe wekelijks in fotovorm "
      .. "terug op de afgelopen week, deze week " .. topics
      .. ". Kijk snel op onze website."
    local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    current = upsert_tail_section(current, "Facebook", social)
    current = upsert_tail_section(current, "LinkedIn", social)
    require('article_notices').replace_content(buf, current)
    notify_workflow(
      "Facebook- en LinkedIn-tekst toegevoegd.",
      vim.log.levels.INFO,
      { buf = buf, kind = 'success', detail = true, resolved = true,
        notice_key = 'social:kamper-kiek', task_outcome = 'applied' }
    )
  end)
end
M._generate_kamper_kiek_social = generate_kamper_kiek_social
require("krant").on_kamper_kiek_applied = generate_kamper_kiek_social

--- Maak de socialtekst waar hij hoort: bij de afgeronde versie.
---
--- Op de bron met krantversies zou de AI het ruwe importbericht te zien
--- krijgen, want bij splitsen blijft de bron onherschreven. Elke versie krijgt
--- daarom haar eigen tekst, uit haar eigen afgeronde artikel. Een gedeelde
--- versie is één buffer, dus die telt als één tekst.
local function start_social_section(opts)
  local buf = vim.api.nvim_get_current_buf()
  if type(vim.b[buf].edition_variant) == "table" then
    generate_social_section(opts)
    return
  end
  local targets = edition_review.review_targets(buf)
  if #targets == 0 then
    generate_social_section(opts)
    return
  end

  local labels = {}
  for _, target in ipairs(targets) do table.insert(labels, "  " .. target.name) end
  local choice = require("user_dialog").confirm(
    "Dit artikel heeft " .. #targets .. " krantversies. De bron zelf is niet "
      .. "herschreven, dus een " .. opts.title .. "-tekst hier zou op de ruwe "
      .. "importtekst worden gemaakt.\n\n"
      .. table.concat(labels, "\n")
      .. "\n\nVoor iedere versie een eigen " .. opts.title .. "-tekst maken?",
    "&Ja, voor alle versies\n&Annuleren",
    1
  )
  if choice ~= 1 then
    notify_workflow(opts.title .. "-tekst niet gemaakt.", vim.log.levels.INFO)
    return
  end
  for _, target in ipairs(targets) do
    generate_social_section(opts, target.buf)
  end
  notify_workflow(
    opts.title .. "-tekst wordt voor " .. #targets .. " versies gemaakt; "
      .. "controleer ze in de krantbuffers en sla op met :w. Bestaande goedkeuring blijft behouden.",
    vim.log.levels.INFO,
    { ttl = 12 }
  )
end
M._start_social_section = start_social_section

function M.generate_facebook()
  start_social_section({
    title = "Facebook",
    prompt = "facebook_bericht",
    prompt_112 = "facebook_bericht_112",
  })
end

function M.generate_linkedin()
  start_social_section({
    title = "LinkedIn",
    prompt = "linkedin_bericht",
  })
end

require("user_dialog").keymap("n", "<leader>af", M.generate_facebook, {
  desc = "Facebooktekst genereren en ter controle tonen",
})

require("user_dialog").keymap("n", "<leader>al", M.generate_linkedin, {
  desc = "LinkedIn-tekst genereren en ter controle tonen",
})


-- <leader>ao — tekstcheck: alleen objectieve spel-/grammaticafouten worden
-- gefixt; twijfelgevallen komen als ## Suggesties onderaan (worden door
-- pubble-send automatisch gestript, dus hoeven nooit opgeruimd te worden).
function M.tekstcheck()
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  sections = drop_suggestions_block(sections)

  ai_system(
    { aitext, "tekstcheck" },
    { text = true, stdin = table.concat(body, "\n") },
    function(result)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        if editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) ~= vim.trim(table.concat(body, '\n')) then
          notify_workflow('Tekstcheck niet toegepast: de tekst is tijdens de controle gewijzigd. Start de controle opnieuw met <leader>ao.', vim.log.levels.WARN,
            { buf = buf, task_outcome = 'not_applied' })
          return
        end
        if result.code ~= 0 then
          notifications.notify("Tekstcheck mislukt: " .. (result.stderr or "")
            .. " Je tekst is behouden; probeer opnieuw met <leader>ao.", vim.log.levels.ERROR)
          return
        end
        local new_body = vim.split(result.stdout, "\n", { plain = true })
        while #new_body > 0 and vim.trim(new_body[#new_body]) == "" do table.remove(new_body) end
        if #new_body == 0 then
          notifications.notify('Tekstcheck gaf geen bruikbaar resultaat terug. Je tekst is behouden; probeer opnieuw met <leader>ao.', vim.log.levels.ERROR, { buf = buf })
          return
        end
        local current_fm, current_ctrl, _, current_sections, boundary =
          split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        require('article_notices').replace_content(buf,
          reassemble_article(current_fm, current_ctrl, new_body, drop_suggestions_block(current_sections), boundary))
        local unchanged = table.concat(new_body, '\n') == table.concat(body, '\n'):gsub('\n+$', '')
        notify_workflow(unchanged and 'Tekstcheck afgerond: geen correcties of suggesties.'
          or 'Tekstcheck afgerond: resultaat toegepast. Controleer de tekst.', vim.log.levels.INFO,
          { buf = buf, kind = 'success', task_outcome = 'applied', inline = not unchanged,
            notice_key = 'text-corrections', resolved = true })
      end)
    end,
    "AI · Tekstcheck",
    buf
  )
end

require("user_dialog").keymap("n", "<leader>ao", M.tekstcheck, {
  desc = "Tekstcheck: alleen taalfouten; tekst blijft verder gelijk (twijfel → ## Suggesties)",
})

-- <leader>an — laat Python plaatselijke redactie en bronopschoning beoordelen.
-- De centrale Python-validatie bewaakt citaten en concrete waarden. Een laat resultaat mag nieuwere
-- bufferbewerkingen nooit overschrijven.
function M.journalistic_neutralize(attribution_source)
  local buf = vim.api.nvim_get_current_buf()
  if vim.b[buf].texttools_proposal_review or vim.b[buf].texttools_pending_quote_review then
    notifications.notify('Beoordeel eerst het openstaande voorstel: <leader>aY overnemen, q origineel behouden.', vim.log.levels.WARN)
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local fm, ctrl, body, sections, has_boundary = split_article_parts(lines)
  local original_content = table.concat(lines, "\n")
  local generation = (vim.b[buf].an_request_generation or 0) + 1
  vim.b[buf].an_request_generation = generation
  local source_body = table.concat(body, '\n')
  local function is_current()
    return vim.api.nvim_buf_is_valid(buf)
      and editorial_body_text(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) == vim.trim(source_body)
      and vim.b[buf].an_request_generation == generation
  end
  local function apply(new_body, reviewed, notice)
    if not is_current() then return end
    -- Een lopende importcontrole beoordeelt nog de oorspronkelijke tekst.
    -- Pas AN daarna toe, zodat de nacontrole die beoordeling kan overnemen.
    if vim.b[buf].pubble_duplicate_check_running == true then
      M._pending_duplicate_neutralizations[buf] = function() apply(new_body, reviewed, notice) end
      return
    end
    -- Buiten de artikeltekst bezit deze taak niets: lees de nieuwste kopdata
    -- en staartsecties terug, ook bij een later geaccepteerd AN-voorstel.
    local current_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local duplicate_review = duplicate_review_snapshot(buf, current_lines)
    local current_fm, current_ctrl, _, current_sections, boundary = split_article_parts(current_lines)
    local new_lines = reassemble_article(current_fm, current_ctrl, new_body, current_sections, boundary)
    require('article_notices').replace_content(buf, new_lines)
    require('editorial_notice').show(buf, notice, split_article_parts)
    M._post_full_article_rewrite({
      buf = buf, document = table.concat(new_lines, '\n'),
      body = table.concat(new_body, '\n'), controls = current_ctrl, original_content = original_content,
      duplicate_review = duplicate_review,
      after_start = function()
        if vim.api.nvim_buf_is_valid(buf) then mark_ai_neutrality_completed(buf) end
      end,
    })
    notify_workflow(
      'Bewerkt met Behoudend publicatieklaar maken (<leader>an): minimale redactie. '
        .. (reviewed and 'Voorstel door jou beoordeeld en overgenomen.' or 'Controleer kop, lead en praktische informatie.'),
      vim.log.levels.INFO,
      { buf = buf, kind = 'success', inline = true, notice_key = 'rewrite-method',
        resolved = true, task_outcome = 'applied' }
    )
  end

  local neutrality_command = { aitext, "journalistiek_neutraliseren", '--review-json' }
  if type(attribution_source) == 'string' and vim.trim(attribution_source) ~= '' then
    vim.list_extend(neutrality_command, { '--attribution-source', vim.trim(attribution_source) })
  end
  local rubric = M._rubric_from_controls(ctrl)
  if rubric then
    vim.list_extend(neutrality_command, { '--rubric', rubric })
  end
  append_reference_date(neutrality_command, buf)
  ai_system(
    neutrality_command,
    { text = true, stdin = source_body },
    function(result)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        if not is_current() then
          notify_workflow(
            "Neutraliteitsresultaat niet toegepast: de tekst is tijdens de AI-controle gewijzigd. Start opnieuw met <leader>an.",
            vim.log.levels.WARN,
            { ttl = 9, task_outcome = 'not_applied' }
          )
          return
        end
        if result.code ~= 0 then
          local err = vim.trim(result.stderr or result.stdout or "")
          notifications.notify(
            "Behoudend publicatieklaar maken mislukt: " .. (err ~= "" and err or "onbekende fout")
              .. ". Je tekst is behouden; probeer opnieuw met <leader>an.",
            vim.log.levels.ERROR
          )
          return
        end

        local ok, report = pcall(vim.json.decode, result.stdout or '')
        local review = require('editorial_review')
        if not ok or not review.valid_report(report, source_body) then
          notifications.notify('Publicatiecontrole gaf geen geldig voorstel voor deze tekst terug. '
            .. 'Je tekst is behouden; probeer opnieuw met <leader>an.', vim.log.levels.ERROR)
          return
        end
        if report.source_required == true then
          if attribution_source then
            notifications.notify('De bron blijft onduidelijk na je antwoord. De oorspronkelijke tekst is behouden.', vim.log.levels.WARN)
            return
          end
          local detail = report.issues[1] and report.issues[1].message or ''
          vim.ui.input({ prompt = 'Wie is de bron van deze tekst? (persoon of organisatie): ' .. detail }, function(answer)
            if not is_current() then return end
            if not answer or vim.trim(answer) == '' then
              notify_workflow('Bronvraag geannuleerd; de oorspronkelijke tekst is behouden.', vim.log.levels.INFO,
                { buf = buf, task_outcome = 'not_applied' })
              return
            end
            vim.api.nvim_buf_call(buf, function() M.journalistic_neutralize(vim.trim(answer)) end)
          end)
        elseif report.status == 'needs_review' then
          review.open({ source_buf = buf, original = body, report = report,
            is_current = is_current, on_accept = function(new_body) apply(new_body, true, report.editorial_notice) end })
          notify_workflow('Controleer het AN-voorstel. Enter neemt de rechtertekst over, q behoudt het origineel.',
            vim.log.levels.INFO, { buf = buf, task_outcome = 'not_applied' })
        else
          apply(vim.split(vim.trim(report.article), '\n', { plain = true }), false, report.editorial_notice)
        end
      end)
    end,
    "AI · Behoudend publicatieklaar maken",
    buf
  )
end

require("user_dialog").keymap("n", "<leader>an", M.journalistic_neutralize, {
  desc = "Behoudend publicatieklaar: kop/lead, neutrale taal, praktische info als proza",
})

-- Scan de body in alinea's (blokken gescheiden door lege regels).
-- Geeft per alinea: s = eerste regel, e = laatste regel, heading = of het
-- een losse **vetgedrukte** regel is (tussenkop of vette lead).
local function scan_paragraphs(body)
  local paras = {}
  local i = 1
  while i <= #body do
    if vim.trim(body[i]) == "" then
      i = i + 1
    else
      local start_i = i
      while i <= #body and vim.trim(body[i]) ~= "" do i = i + 1 end
      local text = vim.trim(body[start_i])
      table.insert(paras, {
        s = start_i,
        e = i - 1,
        heading = i - 1 == start_i and (text:match("^%*%*.+%*%*$") ~= nil
          or text:match("^__.+__$") ~= nil or text:match("^#+%s+%S") ~= nil),
        streamer = text:match("^>") ~= nil or text:lower():match("^streamer%s*:") ~= nil,
      })
    end
  end
  return paras
end

-- Voeg tussenkopjes deterministisch in. `koppen` is een lijst {n=…, kop=…}
-- (kop hoort direct bóven alinea n). Ongeldige posities worden overgeslagen:
-- boven kop/lead, direct na de intro of naast een ander opmaakelement.
local function insert_headings(body, koppen, paras, has_headline)
  local first_allowed = has_headline and 4 or 3
  for _, k in ipairs(koppen) do
    local paragraph = paras[k.n]
    if k.n >= first_allowed and paragraph and not paragraph.heading and not paragraph.streamer
        and not paras[k.n - 1].heading and not paras[k.n - 1].streamer then
      local out = vim.deepcopy(body)
      table.insert(out, paragraph.s, "")
      table.insert(out, paragraph.s, "**" .. k.kop .. "**")
      return out
    end
  end
  return body
end

-- Plaats een streamer deterministisch rond het inhoudelijke midden. De eerste
-- bodyalinea is de kop; de tweede is de lead/eerste tekstalinea en telt mee,
-- ook wanneer die vet staat. Losse vetregels verderop zijn tussenkoppen en
-- tellen niet mee. De streamer komt nooit direct na die eerste tekstalinea,
-- nooit direct naast een **tussenkop**. Als er geen plek in de body is,
-- komt de streamer na de laatste tekstalinea.
-- Web maakt er een quote-widget van, print een <<STREAMER>>-markering — beide
-- op dezelfde plek.
local function insert_streamer_midway(body, streamer_text, has_headline)
  local paras = scan_paragraphs(body)
  local prose = {}
  local first_prose = has_headline and 2 or 1
  for i = first_prose, #paras do
    -- De eerste prozaalinea is de lead; scan_paragraphs kan een vette lead
    -- technisch als heading markeren, maar inhoudelijk blijft dit tekst.
    if i == first_prose or not paras[i].heading then
      table.insert(prose, i)
    end
  end
  if #prose == 0 then return nil end

  -- Kandidaatgrens = invoegen na een echte tekstalinea. Positie 1 (de lead)
  -- en de laatste positie vallen altijd af. Zoek vanaf het midden naar buiten.
  local mid = math.ceil(#prose / 2)
  local best
  for d = 0, #prose do
    for _, prose_pos in ipairs(d == 0 and { mid } or { mid + d, mid - d }) do
      if prose_pos >= 2 and prose_pos <= #prose - 1 then
        local para_idx = prose[prose_pos]
        if not paras[para_idx + 1].heading then
          best = para_idx
          break
        end
      end
    end
    if best then break end
  end
  best = best or prose[#prose]

  local out = {}
  for idx, l in ipairs(body) do
    table.insert(out, l)
    if idx == paras[best].e then
      table.insert(out, "")
      table.insert(out, "> " .. streamer_text)
    end
  end
  return out
end

-- Laat de Python-core bepalen of de eerste alinea een bestaande kop of de lead
-- is. Daardoor delen inspectie en plaatsing in alle clients exact dezelfde
-- deterministische regels.
local function inspect_article_headline(body, done, buf)
  ai_system(
    { article_headline, "inspect" },
    { text = true, stdin = table.concat(body, "\n"), timeout = 3000 }, function(result)
    notifications.schedule(function()
  local ok, inspection = pcall(vim.json.decode, result.stdout or "")
  if result.code ~= 0 or not ok or type(inspection) ~= "table" then
    local detail = vim.trim(result.stderr or "")
    notifications.notify(
      "Kopstructuur kon niet worden gecontroleerd"
        .. (detail ~= "" and (": " .. detail) or "."),
      vim.log.levels.ERROR
    )
    done(nil)
    return
  end
  done(inspection)
    end)
  end, 'Artikel · Kop inspecteren', buf)
end

local function apply_selected_headline(body, kop, done, buf)
  ai_system(
    { article_headline, "apply", "--headline", kop },
    { text = true, stdin = table.concat(body, "\n"), timeout = 3000 }, function(result)
    notifications.schedule(function()
  if result.code ~= 0 or type(result.stdout) ~= "string" or result.stdout == "" then
    local detail = vim.trim(result.stderr or "")
    notifications.notify(
      "Gekozen kop kon niet worden geplaatst"
        .. (detail ~= "" and (": " .. detail) or "."),
      vim.log.levels.ERROR
    )
    done(nil)
    return
  end
  done(vim.split((result.stdout:gsub("\n$", "")), "\n", { plain = true }))
    end)
  end, 'Artikel · Kop toepassen', buf)
end

-- <leader>at — tussenkopjes + streamer + kopopties, als korte AI-calls.
-- De AI levert alleen kopjes-met-positie ("3: Kopje"), één streamerregel en
-- twee alternatieve koppen; de artikeltekst zelf wordt nooit door de AI
-- geregenereerd; alle invoeging is deterministisch. De streamer-call wordt
-- overgeslagen als er al een eigen >-streamer in de tekst staat — die eigen
-- streamer gaat dan als context mee naar de kopopties, want kop en streamer
-- moeten elkaar aanvullen. Uit de kopopties kies je via een menu; de huidige
-- kop behouden kan altijd.
function M.tussenkopjes_streamer(options)
  options = options or {}
  local automatic = options.automatic == true
  local buf = options.buf or vim.api.nvim_get_current_buf()
  local job_buf = options.job_buf or buf
  local detached = options.body ~= nil
  local lock_held = false
  local completed = false
  local function set_running(running)
    if detached or not vim.api.nvim_buf_is_valid(buf) then return end
    lock_held = running
    vim.b[buf].article_structure_running = running
  end
  local function complete(ok, formatted_body)
    if completed then return end
    completed = true
    if lock_held then set_running(false) end
    if options.done then options.done(ok, formatted_body) end
  end
  local function cancelled()
    notifications.schedule(function() complete(false) end)
  end
  if not vim.api.nvim_buf_is_valid(buf) then complete(false); return end
  if not detached and vim.b[buf].article_structure_running then
    if not automatic then
      notify_workflow('De artikelopmaak loopt al. Gebruik <leader>at zodra die klaar is.', vim.log.levels.INFO)
    end
    complete(false)
    return
  end
  local function read_body()
    if detached then return options.body end
    local _, _, current_body = split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    return current_body
  end
  local body = read_body()
  if not options.headline then
    set_running(true)
    inspect_article_headline(body, function(inspection)
      if not vim.api.nvim_buf_is_valid(buf) then complete(false); return end
      set_running(false)
      if not inspection or not vim.deep_equal(read_body(), body) then complete(false); return end
      local next_options = vim.tbl_extend('force', {}, options, { headline = inspection, done = complete })
      M.tussenkopjes_streamer(next_options)
    end, job_buf)
    return
  end
  local headline = options.headline
  local subheadings_allowed = headline.subheadings_allowed
  local streamer_allowed = headline.streamer_allowed
  -- Compatibiliteit met een oudere article-headline-installatie.
  if subheadings_allowed == nil then subheadings_allowed = headline.automatic_structure == true end
  if streamer_allowed == nil then streamer_allowed = headline.automatic_structure == true end
  if automatic and not (subheadings_allowed or streamer_allowed) then complete(true, body); return end
  set_running(true)
  local has_headline = headline.has_headline == true
  local source_body = body
  local paras = scan_paragraphs(body)

  -- Bestaande tussenkoppen zijn redactionele keuzes.
  local has_subheadings = options.streamer_only == true
  local first_subheading = has_headline and 3 or 2
  for index = first_subheading, #paras do
    if paras[index].heading then
      has_subheadings = true
      break
    end
  end

  local existing_streamer = nil
  for _, l in ipairs(body) do
    local s = l:match("^%s*>%s*(.*)$")
    if s == nil and l:lower():match("^%s*streamer%s*:") then s = l:match(":%s*(.*)$") end
    if s ~= nil then existing_streamer = vim.trim(s); break end
  end
  local request_subheading = subheadings_allowed and not has_subheadings
    and #paras >= (has_headline and 4 or 3)
  local request_streamer = streamer_allowed and existing_streamer == nil

  local body_text = table.concat(body, "\n")

  -- Genummerde variant voor de tussenkopjes-prompt: elke alinea krijgt een
  -- [N]-marker zodat de AI posities kan teruggeven i.p.v. de hele tekst.
  local numbered = {}
  for i, l in ipairs(body) do numbered[i] = l end
  for n, p in ipairs(paras) do
    numbered[p.s] = "[" .. n .. "] " .. numbered[p.s]
  end
  local headline_status = has_headline and "aanwezig" or "ontbreekt"
  local numbered_text = "Kopstatus: " .. headline_status .. "\n" .. table.concat(numbered, "\n")

  local results = { koppen = nil, streamer = nil, kopopties = nil }
  -- Slots voor uitsluitend ontbrekende structuuronderdelen. In de handmatige
  -- route blijven kopopties beschikbaar, ook als de body al tussenkopjes heeft.
  local pending = (request_subheading and 1 or 0)
    + (request_streamer and 1 or 0)
    + (automatic and 0 or 1)

  if pending == 0 then
    complete(true, source_body)
    return
  end

  local function finish()
    if completed or pending > 0 then return end
    if not vim.api.nvim_buf_is_valid(buf) then complete(false); return end
    if not vim.deep_equal(read_body(), source_body) then
      notify_workflow('Artikel gewijzigd tijdens opmaak; gebruik <leader>at om opnieuw op te maken.', vim.log.levels.WARN)
      complete(false)
      return
    end

    -- Parse "N: Kopje"-regels; alles wat niet matcht (incl. GEEN) valt af.
    local koppen = {}
    for _, l in ipairs(vim.split(results.koppen or "", "\n", { plain = true })) do
      local n, kop = l:match("^%s*%[?(%d+)%]?%s*[:%.%)]%s*(.+)$")
      if n and kop then
        kop = vim.trim(kop):gsub("^%*+", ""):gsub("%*+$", ""):gsub("%.$", "")
        if kop ~= "" and #vim.split(kop, "%s+") <= 4 then
          table.insert(koppen, { n = tonumber(n), kop = kop })
        end
      end
    end

    local new_body = #koppen == 0 and body or insert_headings(body, koppen, paras, has_headline)
    local headings_added = not vim.deep_equal(new_body, body)

    local streamer_added = false
    if results.streamer and results.streamer ~= "" then
      local with_streamer = insert_streamer_midway(new_body, results.streamer, has_headline)
      if with_streamer then
        new_body = with_streamer
        streamer_added = true
      else
        notify_workflow(
          "Artikel te kort voor een mid-tekst streamer — overgeslagen.",
          vim.log.levels.WARN
        )
      end
    end

    local function write_body(final_body)
      if not vim.api.nvim_buf_is_valid(buf) then complete(false); return end
      local headline_changed = not vim.deep_equal(final_body, new_body)
      if not (headings_added or streamer_added or headline_changed) then
        complete(true, source_body)
        return
      end
      if detached then complete(true, final_body); return end
      local latest_fm, latest_ctrl, latest_body, latest_sections, latest_boundary =
        split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      if not vim.deep_equal(latest_body, source_body) then complete(false); return end
      vim.api.nvim_buf_set_lines(
        buf, 0, -1, false,
        reassemble_article(latest_fm, latest_ctrl, final_body, latest_sections, latest_boundary)
      )
      local changes = {}
      if headings_added then table.insert(changes, 'tussenkopjes toegevoegd') end
      if streamer_added then table.insert(changes, 'streamer toegevoegd') end
      if headline_changed then table.insert(changes, 'kop aangepast') end
      notify_workflow('Tekstopmaak: ' .. table.concat(changes, '; ') .. '.', vim.log.levels.INFO,
        { buf = buf, kind = 'success', inline = true, notice_key = 'text-structure', resolved = true })
      complete(true, final_body)
    end

    -- Twee kopregels; nummering/bullets/vetmarkering van de AI wordt gestript.
    local kop_options = {}
    for _, l in ipairs(vim.split(results.kopopties or "", "\n", { plain = true })) do
      local kop = vim.trim(l):gsub("^%d+[%.:%)]%s*", ""):gsub("^[-*]%s+", "")
      kop = vim.trim(kop:gsub("^%*+", ""):gsub("%*+$", "")):gsub("%.$", "")
      if kop ~= "" and #kop_options < 2 then table.insert(kop_options, kop) end
    end

    if #kop_options == 0 then
      write_body(new_body)
      return
    end

    local keep_label = "Huidige kop behouden"
    local items = {}
    for _, kop in ipairs(kop_options) do table.insert(items, kop) end
    table.insert(items, keep_label)
    vim.ui.select(items, { prompt = "Kop kiezen:" }, function(choice)
      if choice and choice ~= keep_label then
        apply_selected_headline(new_body, choice, function(with_headline)
          write_body(with_headline or new_body)
        end, job_buf)
        return
      end
      write_body(new_body)
    end)
  end

  -- De streamer gaat mee als context; de kop blijft zelfstandig het hoofdnieuws
  -- vertellen. Start zodra de streamertekst bekend is (eventueel leeg).
  local function launch_kopopties(streamer_text)
    if automatic or completed then return end
    local input = "Kopstatus: " .. headline_status .. "\n"
    if streamer_text and streamer_text ~= "" then
      input = input .. "Streamer: " .. streamer_text .. "\n"
    end
    input = input .. "\n" .. body_text
    ai_system(
      { aitext, "kopopties" },
      { text = true, stdin = input },
      function(result)
        notifications.schedule(function()
          if result.code == 0 then
            results.kopopties = result.stdout
          else
            notify_workflow(
              "Kopopties genereren mislukt — huidige kop blijft staan.",
              vim.log.levels.WARN
            )
          end
          pending = pending - 1
          finish()
        end)
      end,
      "AI · Kopopties",
      job_buf,
      cancelled
    )
  end

  if not request_streamer then
    launch_kopopties(existing_streamer)
  end

  if request_subheading then
    ai_system(
      { aitext, "tussenkopjes" },
      { text = true, stdin = numbered_text },
      function(result)
        notifications.schedule(function()
          if result.code == 0 then
            results.koppen = result.stdout
          else
            notifications.notify("Tussenkopjes mislukt: " .. (result.stderr or ""), vim.log.levels.WARN)
          end
          pending = pending - 1
          finish()
        end)
      end,
      "AI · Tussenkopjes",
      job_buf,
      cancelled
    )
  end

  if request_streamer then
    ai_system(
      { aitext, "streamer" },
      { text = true, stdin = body_text },
      function(result)
        notifications.schedule(function()
          if result.code == 0 then
            -- Eerste niet-lege regel = de streamertekst.
            for _, l in ipairs(vim.split(result.stdout or "", "\n", { plain = true })) do
              if vim.trim(l) ~= "" then results.streamer = vim.trim(l); break end
            end
          else
            notify_workflow(
              "Streamer genereren mislukt.",
              vim.log.levels.WARN
            )
          end
          launch_kopopties(results.streamer)
          pending = pending - 1
          finish()
        end)
      end,
      "AI · Streamer",
      job_buf,
      cancelled
    )
  end
end

require("user_dialog").keymap("n", "<leader>at", M.tussenkopjes_streamer, {
  desc = "2 kopopties, tussenkop vanaf 200 en streamer vanaf 306 woorden",
})

M._inspect_article_headline = inspect_article_headline
M._apply_selected_headline = apply_selected_headline


-- Split buffer on the LAST "***" line.
-- Returns article (lines before ***) and prompt (text after ***), or nil if no *** found.
local function split_on_prompt_marker(lines)
  local marker_idx = nil
  for i = #lines, 1, -1 do
    if vim.trim(lines[i]) == "***" then
      marker_idx = i
      break
    end
  end
  if not marker_idx then return nil, nil end

  local article_lines = {}
  for i = 1, marker_idx - 1 do
    -- Strip trailing blank lines before the marker
    if not (i == marker_idx - 1 and vim.trim(lines[i]) == "") then
      table.insert(article_lines, lines[i])
    end
  end

  local prompt_lines = {}
  for i = marker_idx + 1, #lines do
    table.insert(prompt_lines, lines[i])
  end

  local article = table.concat(article_lines, "\n")
  local prompt = vim.trim(table.concat(prompt_lines, "\n"))
  return article, prompt
end


-- Parse conversation history from buffer.
-- Returns article text (before first ***) and a history list of {role,content} dicts.
-- User turns are delimited by ***, assistant turns by ---.
local function parse_conversation(lines)
  -- Split into blocks separated by "***" or "---"
  local article_lines = {}
  local history = {}
  local state = "article"   -- article | user | assistant
  local current_block = {}

  local function flush(role)
    local text = vim.trim(table.concat(current_block, "\n"))
    if text ~= "" then
      table.insert(history, { role = role, content = text })
    end
    current_block = {}
  end

  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed == "***" then
      if state == "article" then
        article_lines = current_block
        current_block = {}
        state = "user"
      elseif state == "assistant" then
        flush("assistant")
        state = "user"
      else
        -- consecutive *** — start new user block
        flush("user")
      end
    elseif trimmed == "---" and state == "assistant" then
      -- ignore separator within assistant block
    elseif trimmed == "---" and state == "user" then
      flush("user")
      state = "assistant"
    else
      table.insert(current_block, line)
    end
  end

  -- The last block is always the current user prompt (not yet answered)
  local current_prompt = vim.trim(table.concat(current_block, "\n"))
  local article = vim.trim(table.concat(article_lines, "\n"))

  return article, history, current_prompt
end


-- <leader>ap — Ad-hoc rewrite: vervang de artikelBODY door AI-herschreven tekst.
-- Usage: type *** on a new line, then your instruction, then press <leader>ap.
-- Frontmatter, kopcodes en ## secties blijven onaangeraakt (canonieke splitser).
function M.ai_prompt_rewrite()
  local buf = vim.api.nvim_get_current_buf()
  if vim.b[buf].texttools_proposal_review or vim.b[buf].texttools_pending_quote_review then
    notify_workflow('Beoordeel eerst het citaatvoorstel met <leader>aY of behoud het origineel met q.', vim.log.levels.WARN)
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local article_lines = {}
  do
    -- Marker + instructie afsplitsen vóór de deelsplitsing.
    local marker_idx = nil
    for i = #lines, 1, -1 do
      if vim.trim(lines[i]) == "***" then marker_idx = i; break end
    end
    if not marker_idx then
      notifications.notify("Type *** on a new line followed by your instruction first.", vim.log.levels.WARN)
      return
    end
    for i = 1, marker_idx - 1 do table.insert(article_lines, lines[i]) end
  end
  local _, prompt = split_on_prompt_marker(lines)
  if not prompt or prompt == "" then
    notifications.notify("Type *** on a new line followed by your instruction first.", vim.log.levels.WARN)
    return
  end

  local fm, ctrl, body, sections, has_boundary = split_article_parts(article_lines)
  local original_content = table.concat(article_lines, "\n")
  local is_112_template = _parse_112_template(body)
  local requested_body = editorial_body_text(article_lines)
  local generation = (vim.b[buf].editorial_rewrite_generation or 0) + 1
  vim.b[buf].editorial_rewrite_generation = generation

  local function current()
    if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].editorial_rewrite_generation ~= generation then return false end
    local lines_now = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local article_now = split_on_prompt_marker(lines_now)
    return editorial_body_text(article_now and vim.split(article_now, '\n', { plain = true }) or lines_now) == requested_body
  end
  local function receive(result)
      notifications.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        if not current() then
          notify_workflow("Herschrijving niet toegepast: de tekst is intussen gewijzigd.", vim.log.levels.WARN,
            { buf = buf, task_outcome = 'not_applied' })
          return
        end
        if require('quote_review').handle(result, { buf = buf, source = table.concat(body, '\n'),
          label = 'AP', retry = '<leader>ap', is_current = current,
          ready = function(text) receive({ code = 0, stdout = text }) end,
          fail = function(err) notify_workflow(err, vim.log.levels.WARN, { buf = buf, task_outcome = 'not_applied' }) end,
        }) then return end
        if result.code ~= 0 then
          local err = vim.trim(result.stderr or result.stdout or "")
          notifications.notify("Herschrijven kon niet worden afgerond: " .. (err ~= "" and err or "onbekende fout")
            .. '. Je tekst is behouden. Bekijk :TexttoolsLog; probeer daarna <leader>ap opnieuw.', vim.log.levels.ERROR)
          return
        end
        local output = vim.trim(result.stdout or "")
        if output == "" then
          notifications.notify("Herschrijven gaf geen tekst terug. Probeer opnieuw met <leader>ap.", vim.log.levels.WARN,
            { buf = buf, task_outcome = 'failed' })
          return
        end
        local new_body = vim.split(output, "\n", { plain = true })
        local duplicate_review = duplicate_review_snapshot(buf, article_lines)
        local current_fm, current_ctrl, _, current_sections, boundary =
          split_article_parts(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        require('article_notices').replace_content(buf,
          reassemble_article(current_fm, current_ctrl, new_body, current_sections, boundary))
        mark_ai_rewrite_completed(buf)
        local rewritten_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        M._post_full_article_rewrite({
          buf = buf,
          document = table.concat(rewritten_lines, "\n"),
          body = table.concat(new_body, "\n"),
          controls = current_ctrl,
          original_content = original_content,
          is_112_template = is_112_template ~= nil,
          duplicate_review = duplicate_review,
        })
        notify_workflow("Herschreven met eigen instructie (<leader>ap). Controleer de tekst.", vim.log.levels.INFO,
          { buf = buf, kind = 'success', inline = true, notice_key = 'rewrite-method',
            resolved = true, task_outcome = 'applied' })
      end)
  end
  local rewrite_command = { aichat, prompt, "--mode", "rewrite", '--quote-review-json' }
  append_reference_date(rewrite_command, buf)
  ai_system(
    rewrite_command,
    { text = true, stdin = table.concat(body, "\n") },
    receive,
    "AI · Herschrijven",
    buf
  )
end

require("user_dialog").keymap("n", "<leader>ap", M.ai_prompt_rewrite, {
  desc = "Artikel herschrijven met eigen ***-instructie",
})


-- <leader>ag — AI gesprek: append AI answer below current *** prompt.
-- Builds full conversation history from prior *** / --- blocks.
function M.ai_chat()
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local article, history, prompt = parse_conversation(lines)

  if prompt == "" then
    notifications.notify("Type *** on a new line followed by your question first.", vim.log.levels.WARN)
    return
  end

  -- Ook een gesprek krijgt uitsluitend de artikelbody als context. Het
  -- tagblok, frontmatter en de zichtbare grens blijven lokaal in de buffer.
  local _, _, article_body = split_article_parts(
    vim.split(article, "\n", { plain = true })
  )
  article = table.concat(article_body, "\n")


  -- Build history JSON for the CLI. First entry in history must include the article.
  -- We embed the article in the first user message if history is empty.
  local history_arg = nil
  if #history > 0 then
    -- Prepend article context to the first user message in history.
    history[1].content = "Hier is de tekst:\n\n" .. article .. "\n\n" .. history[1].content
    local ok, encoded = pcall(vim.json.encode, history)
    if ok then history_arg = encoded end
  end

  local cmd = { aichat, prompt }
  if history_arg then
    vim.list_extend(cmd, { "--history", history_arg })
  end

  ai_system(
    cmd,
    { text = true, stdin = article },
    function(result)
      notifications.schedule(function()
        if result.code ~= 0 then
          local err = vim.trim(result.stderr or result.stdout or "")
          notifications.notify("aichat error: " .. (err ~= "" and err or "unknown"), vim.log.levels.ERROR)
          return
        end
        local answer = vim.trim(result.stdout or "")
        if answer == "" then
          notifications.notify("AI returned no output.", vim.log.levels.WARN)
          return
        end

        local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        -- Strip trailing blank lines
        while #current > 0 and vim.trim(current[#current]) == "" do
          table.remove(current)
        end
        table.insert(current, "")
        table.insert(current, "---")
        table.insert(current, "")
        for _, line in ipairs(vim.split(answer, "\n", { plain = true })) do
          table.insert(current, line)
        end
        table.insert(current, "")

        vim.api.nvim_buf_set_lines(buf, 0, -1, false, current)
        -- Place cursor at end so user can type the next ***
        local last = #vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        if vim.api.nvim_get_current_buf() == buf then
          vim.api.nvim_win_set_cursor(0, { last, 0 })
        end
        notify_workflow(
          "Antwoord toegevoegd. Typ *** met de volgende vraag en druk dan <leader>ag.",
          vim.log.levels.INFO,
          { ttl = 10 }
        )
      end)
    end,
    "AI · Gesprek",
    buf
  )
end

require("user_dialog").keymap("n", "<leader>ag", M.ai_chat, {
  desc = "AI-gesprek via *** over artikel voeren",
})



-- <leader>ah — centraal, hiërarchisch hulpmenu. De eerste laag bevat alleen
-- herkenbare categorieën; de tweede laag bevat de concrete codes of acties.
-- Houd editie-items synchroon met pubble_publications.py.
local function show_rubric_recognition_help()
  notify_workflow(
    table.concat({
      "Deterministische herkenning: kalender, 112, Kamper Kiek, Hondenhoek, Column Natuurvereniging en persoonsnamen uit rubriekfotomappen.",
      "Kamper Kiek: vaste naam + nummering 1-3. Hondenhoek: Bert Nieuwenhuis + hond/honden (of Hondenhoek + tweede signaal).",
      "Bij een expliciete rubriekkop wordt de templateflow automatisch toegepast; 112 en Natuurvereniging vragen altijd bevestiging.",
      "Een volledige naam uit Raadspraat/Ondernemen vraagt altijd bevestiging en selecteert daarna direct de persoon.",
      "Handmatig kiezen kan altijd via <leader>kt.",
      "<leader>kp gebruikt alleen planning; namen en foto's worden pas na je keuze ingevuld.",
    }, "\n"),
    vim.log.levels.INFO,
    { ttl = 12 }
  )
end

local help_categories = {
  {
    label = "Edities",
    prompt = "Editie invoegen:",
    items = {
      { label = "De Brug (B, standaard)", insert = "editie: B" },
      { label = "De Swollenaer (SW)", insert = "editie: SW" },
      { label = "De Stadskoerier (ST)", insert = "editie: ST" },
      { label = "Zeewolde Actueel (Z)", insert = "editie: Z" },
      { label = "De Drontenaar (D)", insert = "editie: D" },
      { label = "Nieuwsbode de Kop (K)", insert = "editie: K" },
      { label = "Alle edities", insert = "editie: all" },
      { label = "Overijssel (B, SW, ST, K)", insert = "editie: overijssel" },
      { label = "Flevoland (D, Z)", insert = "editie: flevoland" },
      { label = "Naam aan gekozen edities koppelen", insert = "koppel: " },
      { label = "Bestaande naamkoppeling verwijderen", insert = "ontkoppel: " },
    },
  },
  {
    label = "Publicatieplanning",
    prompt = "Publicatieplanning invoegen:",
    items = {
      { label = "Prioriteit 1 — moet mee", insert = "prio: 1" },
      { label = "Prioriteit 2 — graag", insert = "prio: 2" },
      { label = "Prioriteit 3 — mag", insert = "prio: 3" },
      { label = "Prioriteit 4 — rest", insert = "prio: 4" },
      { label = "Krantdeadline vóór de opening", insert = "plaatsingsgrens: opening" },
      { label = "Krantdeadline aan het eind van de looptijd", insert = "plaatsingsgrens: looptijd" },
      { label = "Uiterste publicatieweek — x betekent geen deadline", insert = "week: " },
    },
  },
  {
    label = "Foto en vormgeving",
    prompt = "Foto of vormgeving:",
    items = {
      { label = "Bestaande Pubble-foto zoeken en kiezen (<leader>pf)", action = function() require('pubble_photos').open() end },
      { label = "Bijschrift invoeren (globaal, alle foto's)", insert = "Bijschrift: " },
      { label = "Fotograaf of fotocredit invoeren (globaal)", insert = "Foto: " },
      { label = "Bijschrift foto 1 (b1:)", insert = "b1: " },
      { label = "Fotograaf foto 1 (c1:)", insert = "c1: " },
      { label = "Bijschrift foto 2 (b2:)", insert = "b2: " },
      { label = "Fotograaf foto 2 (c2:)", insert = "c2: " },
      { label = "Foto's: nummer ze foto1/foto2 → koppelt aan b1/c1, b2/c2 (Inbox)", insert = "" },
      { label = "Eigen streamer op cursorpositie invoeren", action = function() M.insert_streamer_at_cursor() end },
    },
  },
  {
    label = "Exporteren",
    prompt = "Artikel uitvoeren:",
    items = {
      { label = "Schone Markdown naar klembord (<leader>c)", action = function() require('article_export').copy_markdown() end },
      { label = "Schone rich text naar klembord (<leader>m)", action = function() require('article_export').copy_rich_text() end },
      { label = "Schone DOCX met losse foto's naar Bureaublad (<leader>ax)", action = function() M.export_designer_text() end },
      { label = "Uitleg: <leader>f formatteert code en exporteert geen artikel", action = function()
        notifications.notify(
          "<leader>f is de algemene codeformatter van NeoVim. Gebruik voor artikelen <leader>c, <leader>m of <leader>ax.",
          vim.log.levels.INFO
        )
      end },
    },
  },
  {
    label = "Rubrieken",
    prompt = "Rubrieken:",
    items = {
      { label = "Rubriektemplate handmatig kiezen (<leader>kt)", action = function() require("krant").menu() end },
      { label = "Planning Raadspraat/Ondernemen (<leader>kp)", action = function() vim.cmd("RubriekPlanning") end },
      { label = "Aanstaande krant op vaste pagina’s zoeken (<leader>ks)", action = function() require("newspaper_page_search").menu() end },
      { label = "Ingezonden berichten redigeren (<leader>ki)", action = function() require("submitted_articles").menu() end },
      { label = "Papieren agendapagina voorbereiden (<leader>ka)", action = function() require("agenda_page").prepare() end },
      { label = "Agendapagina omvang meten (<leader>km)", action = function() require("agenda_page").measure() end },
      { label = "Meestgelezen weekoverzicht (<leader>kv)", action = function() require("weekly_most_read").run() end },
      { label = "Eerder geschreven over dit onderwerp (<leader>aa)", action = function() require("archive_context").search() end },
      { label = "Wat wordt automatisch herkend?", action = show_rubric_recognition_help },
    },
  },
  {
    label = "Publicatie-extra's",
    prompt = "Publicatie-extra invoegen:",
    items = {
      { label = "Rubriek 112", insert = "rubriek: 112" },
      { label = "Agenda: AI beslist (standaard, regel niet nodig)", insert = "agenda: auto" },
      { label = "Agenda: forceer agenda-item", insert = "agenda: ja" },
      { label = "Agenda: weigeren (geen agenda-item)", insert = "agenda: nee" },
      { label = "Agenda: kalenderitem nu maken (<leader>ac)", action = function() M.articlemeta_calendar_buffer() end },
      { label = "Facebooktekst door AI laten maken", insert = "facebook: x" },
      { label = "LinkedIn-tekst door AI laten maken", action = function() M.generate_linkedin() end },
      { label = "Eigen Facebooktekst schrijven", action = function() M.edit_facebook_text() end },
      { label = "Eigen LinkedIn-tekst schrijven", action = function() M.edit_linkedin_text() end },
      { label = "Teams-boodschap voor alle ontvangers", insert = "@all " },
      { label = "Geen Teams-melding voor dit artikel", insert = "@none" },
    },
  },
  {
    label = "Acties",
    prompt = "Actie starten:",
    items = {
      { label = "Herschrijven — algemeen of gericht, met advies (<leader>ar)", action = function() M.rewrite_article_buffer() end },
      { label = "Herschrijven — één algemene tekst voor alle kranten (<leader>aA)", action = function() M.rewrite_article_buffer(true) end },
      { label = "Schone kopie voor een andere krant (<leader>aK)", action = function() require('article_copy').copy() end },
      { label = "Tekstcheck — alleen taalfouten, tekst blijft gelijk (<leader>ao)", action = function() M.tekstcheck() end },
      { label = "Behoudend publicatieklaar — neutrale tekst, praktische info als proza (<leader>an)", action = function() M.journalistic_neutralize() end },
      { label = "Eigen artikel voorbereiden, geen rewrite (<leader>av)", action = function() M.prepare_article() end },
      { label = "Tussenkopjes en streamer (<leader>at)", action = function() M.tussenkopjes_streamer() end },
      { label = "LinkedIn-tekst maken (<leader>al)", action = function() M.generate_linkedin() end },
      { label = "Eigen opdracht via *** (<leader>ap)", action = function() M.ai_prompt_rewrite() end },
      { label = "AI-gesprek via *** (<leader>ag)", action = function() M.ai_chat() end },
      { label = "Teams-meldingen beheren", action = function() M.teams_redactie() end },
    },
  },
  {
    label = "Volledige cheatsheet",
    action = function() M.show_cheatsheet() end,
  },
  {
    label = "Artikel-logboek tonen/verbergen (<leader>kl)",
    action = function() require('article_activity').toggle() end,
  },
  {
    label = "Artikel-logboek compact/uitgebreid",
    action = function() require('article_activity').expand() end,
  },
  {
    label = "Uitvoeringslogboek",
    action = function() workflow_log.show() end,
  },
  {
    label = "Technische artikelgegevens bekijken",
    action = function() require('article_metadata_fold').show() end,
  },
}

local function insert_snippet_above_cursor(text)
  if text == "" then return end
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for i, line in ipairs(lines) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      vim.api.nvim_buf_set_lines(0, i - 1, i - 1, false, { text })
      vim.api.nvim_win_set_cursor(0, { i, #text })
      if text:sub(-1) == " " then vim.cmd("startinsert!") end
      return
    end
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  vim.api.nvim_buf_set_lines(0, row - 1, row - 1, false, { text })
  vim.api.nvim_win_set_cursor(0, { row, #text })
  if text:sub(-1) == " " then
    vim.cmd("startinsert!")
  end
end

function M.insert_streamer_at_cursor()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local boundary
  local title_row
  local first_section
  for index, line in ipairs(lines) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      boundary = index
    elseif boundary and not title_row and vim.trim(line) ~= "" then
      title_row = index
    elseif boundary and line:match("^## ") then
      first_section = index
      break
    end
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  if boundary and (row <= (title_row or boundary)
      or (first_section and row >= first_section)) then
    notifications.notify(
      "Zet de cursor in de lopende artikeltekst waar de streamer moet komen.",
      vim.log.levels.WARN
    )
    return
  end
  vim.api.nvim_buf_set_lines(0, row - 1, row - 1, false, { "> " })
  vim.api.nvim_win_set_cursor(0, { row, 2 })
  vim.cmd("startinsert!")
end

local function edit_social_text(title)
  local buf = vim.api.nvim_get_current_buf()
  if title == "Facebook" then
    strip_leading_control_line(buf, "^[Ff]acebook%s*:%s*x%s*$")
    strip_leading_control_line(buf, "^[Ff]acebook_tekst%s*:")
  end
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for index, line in ipairs(lines) do
    if vim.trim(line) == "## " .. title then
      local line_after = index + 1
      if lines[line_after] == nil or lines[line_after] ~= "" then
        vim.api.nvim_buf_set_lines(0, index, index, false, { "" })
      end
      vim.api.nvim_win_set_cursor(0, { line_after, 0 })
      vim.cmd("startinsert!")
      return
    end
  end

  local updated = upsert_tail_section(lines, title, "")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, updated)
  for index, line in ipairs(updated) do
    if vim.trim(line) == "## " .. title then
      vim.api.nvim_win_set_cursor(0, { index + 1, 0 })
      vim.cmd("startinsert!")
      return
    end
  end
end

function M.edit_facebook_text()
  edit_social_text("Facebook")
end

function M.edit_linkedin_text()
  edit_social_text("LinkedIn")
end

function M.show_meta_cheatsheet()
  vim.ui.select(help_categories, {
    prompt = "Texttools hulp:",
    searchable = true,
    format_item = function(i) return i.label end,
  }, function(category)
    if not category then return end
    if category.action then
      category.action()
      return
    end
    local submenu = {}
    for _, item in ipairs(category.items) do table.insert(submenu, item) end
    table.insert(submenu, { label = "← Terug naar hoofdmenu", back = true })
    vim.ui.select(submenu, {
      prompt = category.prompt,
      searchable = true,
      format_item = function(i) return i.label end,
    }, function(item)
      if not item then return end
      if item.back then
        -- Plan het hoofdmenu na het sluiten van de huidige picker; sommige
        -- vim.ui.select-implementaties kunnen niet twee vensters tegelijk wisselen.
        notifications.schedule(M.show_meta_cheatsheet)
      elseif item.action then
        item.action()
      else
        insert_snippet_above_cursor(item.insert)
      end
    end)
  end)
end

require("user_dialog").keymap("n", "<leader>ah", M.show_meta_cheatsheet, {
  desc = "Texttools hulp: codes, acties en volledige cheatsheet",
})


-- Volledige texttools-cheatsheet, geopend vanuit het centrale <leader>ah-menu.
function M.show_cheatsheet()
  local cheatsheet = vim.fn.expand("~/.config/nvim/texttools-cheatsheet.md")
  local lines = vim.fn.readfile(cheatsheet)

  local width = 72
  local height = math.min(#lines, vim.o.lines - 6)
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " Texttools cheatsheet ",
    title_pos = "center",
  })
  vim.wo[win].wrap = false
  vim.wo[win].winblend = 0
  vim.wo[win].winhighlight = 'Normal:Normal,FloatBorder:FloatBorder'

  -- Sluit met q of Escape.
  for _, key in ipairs({ "q", "<Esc>" }) do
    require("user_dialog").keymap("n", key, "<cmd>close<cr>", { buffer = buf, silent = true })
  end
end

return M
