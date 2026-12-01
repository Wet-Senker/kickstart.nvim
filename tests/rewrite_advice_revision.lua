package.preload['fidget.progress'] = function()
  return { handle = { create = function() return { finish = function() end } end } }
end
local ai = require('ai_text')
local activity = require('article_activity')
activity.setup { preferences = vim.fn.tempname() .. '/activity.json' }
local dialog = require('user_dialog')
local original_system, original_select, original_post = vim.system, dialog.select, ai._post_full_article_rewrite
local source = 'Syon geeft judoles\n\nSyon woont in Genemuiden, studeert in Zwolle en loopt stage in IJsselmuiden.'
local reason = 'Eigen invalshoek aanbevolen.\nDe Stadskoerier: Syon geeft judoles in Genemuiden.\nDe Brug: Syon loopt stage in IJsselmuiden.\nDe Swollenaer: Syon studeert in Zwolle.'
local strategy = {
  requires_choice = true, recommended_option_id = 'targeted', assessment_status = 'assessed',
  recommendation_reason = reason,
  options = { { id = 'general', tasks = {} }, { id = 'targeted', tasks = { { code = 'ST' } } } },
}

-- Een werkelijk uitgestelde menukeuze: eigen logregels verschijnen nadat de
-- adviescallback klaar is, terwijl de redacteur nog naar de keuze kijkt.
for _, change in ipairs({ 'none', 'notice', 'edition', 'free_header', 'body' }) do
  for _, selected in ipairs({ 1, 2 }) do
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(
      'e: ST, B, SW\n\n=== LOG ===\n[21:17] Import opgeschoond (zonder AI).\n\n=== ARTIKEL ===\n\n' .. source,
      '\n', { plain = true }))
    ai._mark_duplicate_check_done(buf)
    local menu_done, menu_items, pending_advice
    local advise_calls, rewrite_calls, applied = 0, 0, 0
    dialog.select = function(items, _, done) menu_items, menu_done = items, done end
    ai._post_full_article_rewrite = function(options)
      applied = applied + 1
      assert(options.edition_mode == 'splitsen')
      assert(vim.deep_equal(options.edition_tasks, strategy.options[2].tasks))
      assert(options.variant_origin == source, 'gerichte versies kregen gewijzigde bron')
    end
    vim.system = function(cmd, opts, done)
      if vim.tbl_contains(cmd, '--resolve-editions') then
        done { code = 0, stdout = vim.json.encode({ editions = { 'ST', 'B', 'SW' },
          names = { 'De Stadskoerier', 'De Brug', 'De Swollenaer' }, rewrite_strategies = strategy }), stderr = '' }
      elseif vim.tbl_contains(cmd, 'advise') then
        advise_calls = advise_calls + 1
        pending_advice = done
      elseif cmd[2] == 'krantversie_algemeen' then
        rewrite_calls = rewrite_calls + 1
        assert(opts.stdin == source, 'algemene versie kreeg gewijzigde bron')
        done { code = 1, stdout = '', stderr = 'bewuste teststop na advieskeuze' }
      else error('Onverwachte taak: ' .. table.concat(cmd, ' ')) end
      return { kill = function() end }
    end
    ai.rewrite_article_buffer()
    assert(vim.wait(1000, function() return pending_advice ~= nil end, 10))
    -- Ook tijdens het wachten op de AI mag presentatie worden bijgewerkt.
    activity.record(buf, 'Status tijdens advies.', vim.log.levels.INFO,
      { inline = true, notice_key = 'pending-status', resolved = true })
    pending_advice { code = 0, stdout = vim.json.encode({ contract_version = 1, strategy = strategy }), stderr = '' }
    assert(vim.wait(1000, function() return menu_done ~= nil end, 10), 'advies bereikte menu niet')
    assert(vim.wait(1000, function()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'):find('Eigen invalshoek aanbevolen', 1, true) ~= nil
    end, 10), 'eigen advieslog werd niet getoond')
    if change == 'notice' then
      activity.record(buf, 'Een nieuwe statusregel.', vim.log.levels.INFO,
        { inline = true, notice_key = 'pending-status', resolved = true })
      vim.wait(40)
    elseif change == 'edition' then
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'e: B' })
    elseif change == 'free_header' then
      vim.api.nvim_buf_set_lines(buf, 1, 1, false, { 'Eigen notitie boven het artikel.' })
    elseif change == 'body' then
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'Nieuwe broninformatie.' })
    end
    assert(rewrite_calls == 0 and applied == 0, 'voortijdige herschrijving')
    -- Het aanbevolen gerichte item staat bovenaan en houdt strategie-index 2.
    menu_done(menu_items[selected])
    vim.wait(60)
    local accepted = change == 'none' or change == 'notice'
    assert(advise_calls == 1, 'onverwachte extra adviescall')
    assert(applied == (accepted and selected == 1 and 1 or 0),
      'gerichte keuze onjuist verwerkt bij ' .. change)
    assert(rewrite_calls == (accepted and selected == 2 and 1 or 0),
      'algemene keuze onjuist verwerkt bij ' .. change)
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end
vim.system, dialog.select, ai._post_full_article_rewrite = original_system, original_select, original_post
print('rewrite advice revision: OK')
