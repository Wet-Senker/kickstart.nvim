-- Alleen presentatie en revisiebeveiliging. Python bepaalt de controlepunten.
local M = {}
local notify = require('texttools_notify')
local workflow_log = require('workflow_log')
local serial = 0

function M.valid_report(report, source)
  if type(report) ~= 'table' or report.version ~= 1
      or (report.status ~= 'ready' and report.status ~= 'needs_review')
      or type(report.article) ~= 'string' or vim.trim(report.article) == ''
      or report.source_sha256 ~= vim.fn.sha256(source)
      or type(report.issues) ~= 'table' or not vim.islist(report.issues) then return false end
  for _, issue in ipairs(report.issues) do
    if type(issue) ~= 'table' or type(issue.code) ~= 'string'
        or type(issue.message) ~= 'string' then return false end
  end
  return (report.status == 'ready') == (#report.issues == 0)
end

function M.open(options)
  serial = serial + 1
  local source_win = vim.fn.bufwinid(options.source_buf)
  local session = { buffers = {}, windows = {}, closed = false }
  local close_autocmd
  function session.set_status(message)
    session.status = message
    if options.status then options.status(session) end
  end
  local label = options.label or 'AN'
  local retry = options.retry or '<leader>an'
  local review_controls = 'Enter overnemen  |  q origineel'
  local function buffer(role, lines, editable)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, 'texttools://editorial-review/' .. serial .. '/' .. role)
    vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = 'nofile', 'wipe', false
    vim.b[buf].texttools_proposal_review = true
    vim.b[buf].texttools_activity_source = options.source_buf
    vim.bo[buf].filetype = 'markdown'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = editable
    session.buffers[#session.buffers + 1] = buf
    return buf
  end
  local function close()
    if session.closed then return end
    session.closed = true
    if close_autocmd then vim.api.nvim_del_autocmd(close_autocmd) end
    for _, win in ipairs(session.windows) do
      if vim.api.nvim_win_is_valid(win) then
        vim.wo[win].diff = false
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    for _, buf in ipairs(session.buffers) do
      if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
    end
    if source_win > 0 and vim.api.nvim_win_is_valid(source_win) then vim.api.nvim_set_current_win(source_win) end
  end
  function session.accept()
    if session.closed or session.validating or not vim.api.nvim_buf_is_valid(session.proposal) then return end
    local action = label .. ' · Voorstel overnemen'
    workflow_log.diagnostic(options.source_buf, action, { status = 'requested' })
    if not options.is_current() then
      workflow_log.diagnostic(options.source_buf, action, { status = 'blocked', reason = 'source_changed' })
      session.set_status('Bron gewijzigd: niets overgenomen. Behoud de bron met q en start opnieuw met ' .. retry .. '.')
      notify.notify('Artikel gewijzigd of een nieuwere bewerking gestart. Dit voorstel is niet overgenomen. '
        .. 'Behoud het origineel met q en start opnieuw met ' .. retry .. '.', vim.log.levels.WARN)
      return
    end
    local lines = vim.api.nvim_buf_get_lines(session.proposal, 0, -1, false)
    if vim.trim(table.concat(lines, '\n')) == '' then
      workflow_log.diagnostic(options.source_buf, action, { status = 'blocked', reason = 'empty_proposal' })
      session.set_status('Voorstel leeg: vul de tekst aan of behoud de bron met q.')
      notify.notify('Het voorstel is leeg. Pas het aan of behoud het origineel met q.', vim.log.levels.WARN)
      return
    end
    local tick = vim.api.nvim_buf_get_changedtick(session.proposal)
    local function accept(ok, report, err, approved_lines)
      session.validating = false
      if session.closed then return end
      if not options.is_current() or not vim.api.nvim_buf_is_valid(session.proposal)
          or vim.api.nvim_buf_get_changedtick(session.proposal) ~= tick then
        workflow_log.diagnostic(options.source_buf, action, { status = 'blocked', reason = 'revision_changed' })
        session.set_status('Bron of voorstel gewijzigd tijdens controle: niets overgenomen. Controleer opnieuw met <leader>aY.')
        notify.notify('Bron of voorstel gewijzigd tijdens de controle. Nog niets overgenomen; controleer opnieuw met <leader>aY.',
          vim.log.levels.WARN)
        return
      end
      if not ok then
        workflow_log.diagnostic(options.source_buf, action, {
          status = 'blocked', reason = report and 'needs_review' or 'validation_failed',
        })
        if report and session.update then session.update(report) end
        session.set_status(err or 'Nog afgekeurd. Pas het gemarkeerde citaat aan of behoud het origineel met q.')
        notify.notify(err or 'Het citaat wijkt nog af. Pas het aan of behoud het origineel met q.', vim.log.levels.WARN)
        return
      end
      close()
      workflow_log.decision(options.source_buf, label .. ' · Voorstel beoordelen', 'accepted')
      options.on_accept(approved_lines or lines)
    end
    if options.validate then
      session.validating = true
      session.set_status('Citaatcontrole loopt lokaal; bij een kleine woordwijziging volgt een gerichte taalbeoordeling. Nog niets overgenomen.')
      options.validate(lines, accept)
    else accept(true) end
  end
  function session.keep()
    if session.closed then return end
    close()
    workflow_log.decision(options.source_buf, label .. ' · Voorstel beoordelen', 'kept_original')
    if options.on_keep then options.on_keep() end
  end
  local info = { options.compact and 'Beoordeel het controlepunt en pas zo nodig de tekst aan.'
      or 'Pas zo nodig de rechtertekst aan. Druk na het bewerken op Esc en dan Enter.',
    options.compact and '<leader>aY overnemen  |  q origineel behouden' or review_controls .. ' behouden', '' }
  for _, issue in ipairs(options.report.issues) do
    vim.list_extend(info, vim.split(issue.message, '\n', { plain = true }))
  end
  vim.cmd('tabnew')
  session.tab = vim.api.nvim_get_current_tabpage()
  if not options.compact or options.review_panel then
    local header = buffer('controlepunten', info, false)
    vim.api.nvim_win_set_buf(0, header)
    session.panel, session.panel_win = header, vim.api.nvim_get_current_win()
    session.windows[1] = session.panel_win
    vim.wo.winbar = options.compact and (' ' .. label .. ' · Controlepunten · nog niets overgenomen')
      or (' ' .. review_controls .. ' behouden')
    vim.cmd('belowright split')
  end
  if not options.proposal_only then
    local left = buffer('onbewerkt', options.original, false)
    session.original = left
    session.original_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(0, left)
    session.windows[#session.windows + 1] = vim.api.nvim_get_current_win()
    vim.wo.winbar = ' Onbewerkt — oorspronkelijke tekst'
    vim.cmd('diffthis')
    vim.cmd('rightbelow vsplit')
  end
  session.proposal_win = vim.api.nvim_get_current_win()
  session.proposal = buffer('bewerkt', vim.split(options.report.article, '\n', { plain = true }), true)
  vim.api.nvim_win_set_buf(0, session.proposal)
  session.windows[#session.windows + 1] = vim.api.nvim_get_current_win()
  vim.wo.winbar = options.proposal_only and ' Herschreven tekst · hier kun je het citaat aanpassen'
    or (' Bewerkt · ' .. review_controls)
  if not options.proposal_only then vim.cmd('diffthis') end
  if session.panel_win then vim.api.nvim_win_set_height(session.panel_win, math.min(#info, 8)) end
  if options.decorate then options.decorate(session, options.report) end
  for _, win in ipairs(session.windows) do
    vim.wo[win].number = not options.proposal_only or win ~= session.panel_win
    vim.wo[win].relativenumber, vim.wo[win].wrap = false, true
  end
  for _, buf in ipairs(session.buffers) do
    vim.keymap.set('n', '<leader>aY', session.accept, { buffer = buf, desc = options.validate and 'Voorstel controleren en indien geldig overnemen' or 'Bewerkt voorstel overnemen' })
    if not options.compact then
      vim.keymap.set('n', '<CR>', session.accept, { buffer = buf, desc = 'Bewerkt voorstel overnemen' })
    end
    vim.keymap.set('n', 'q', session.keep, { buffer = buf, desc = 'Origineel behouden' })
    vim.api.nvim_buf_create_user_command(buf, 'ArtikelBewerkingOvernemen', session.accept, {})
    vim.api.nvim_buf_create_user_command(buf, 'ArtikelBewerkingBehouden', session.keep, {})
    if options.compact then
      vim.keymap.set('n', '?', function()
        notify.notify('Boven staat het controlepunt. Pas het citaat aan in het artikel eronder. ]q/[q wisselt citaat. '
          .. 'Gebruik de letterlijke bronwoorden of maak er gewone tekst van zonder aanhalingstekens. '
          .. '<leader>aY controleert opnieuw en neemt alleen een geldig voorstel over. q behoudt het origineel.',
          vim.log.levels.INFO, { buf = options.source_buf })
      end, { buffer = buf, desc = 'Uitleg citaatvergelijking' })
    end
  end
  if options.on_keep then
    close_autocmd = vim.api.nvim_create_autocmd('TabClosed', { callback = function()
      if not session.closed and not vim.api.nvim_tabpage_is_valid(session.tab) then session.keep() end
    end })
    vim.api.nvim_create_autocmd('BufWipeout', { buffer = session.proposal, once = true, callback = function()
      if not session.closed then vim.schedule(session.keep) end
    end })
  end
  return session
end

return M
