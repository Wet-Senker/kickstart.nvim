package.preload['fidget.progress'] = function()
  return {
    handle = {
      create = function()
        return { finish = function() end }
      end,
    },
  }
end
package.preload['fidget.notification'] = function()
  return { notify = function() end }
end

local ai = require 'ai_text'

local original_system = vim.system
local original_notify = vim.notify
local calls = {}
local post_rewrite_calls = {}
local original_post_rewrite = ai._post_full_article_rewrite

ai._post_full_article_rewrite = function(options)
  table.insert(post_rewrite_calls, options)
  if options.after_start then options.after_start() end
end

vim.notify = function() end

local function response(source, article, issues, notice)
  issues = issues or {}
  return vim.json.encode({ version = 1, source_sha256 = vim.fn.sha256(source),
    editorial_notice = notice, status = #issues > 0 and 'needs_review' or 'ready', article = article, issues = issues })
end

local first_callback
vim.system = function(cmd, opts, callback)
  table.insert(calls, { cmd = cmd, opts = opts })
  first_callback = function()
    callback {
      code = 0,
      stdout = response(opts.stdin, 'Feestelijk concert\n\nKAMPEN - Het concert begint om 20.00 uur.\n', nil, 'Overweeg wederhoor.'),
      stderr = '',
    }
  end
  return { kill = function() end }
end

local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  'e: B',
  'rubriek: sport',
  '',
  '=== ARTIKEL ===',
  '',
  'Fantastisch feestelijk concert',
  '',
  'KAMPEN - Het indrukwekkende concert begint om 20.00 uur.',
})

ai.journalistic_neutralize()
assert(first_callback, 'neutraliteitsactie startte niet')
-- Praktijksituatie: de importcontrole wordt afgerond terwijl AN al loopt.
local original_runner = ai._duplicate_stage_runner
local finish_import
ai._duplicate_stage_runner = function(_, done) finish_import = done end
ai._check_duplicate_stage(buf, { 'B' }, 'importeren', function() end)
first_callback()
assert(vim.wait(1000, function() return ai._pending_duplicate_neutralizations[buf] ~= nil end, 5),
  'AN wachtte niet op de lopende doublurecontrole')
assert(vim.api.nvim_buf_get_lines(buf, 5, 6, false)[1] == 'Fantastisch feestelijk concert',
  'AN wijzigde de bron die nog wordt gecontroleerd')
finish_import(true, { version = 1, performed = true, candidates = {} })
ai._duplicate_stage_runner = original_runner
assert(
  vim.wait(1000, function() return vim.api.nvim_buf_get_lines(buf, 5, 6, false)[1] == 'Feestelijk concert' end, 10),
  'neutraliteitsresultaat werd niet in de body geplaatst'
)
local notices = require('editorial_notice')
local marks = vim.api.nvim_buf_get_extmarks(buf, notices.ns, 0, -1, { details = true })
assert(#marks == 1 and marks[1][2] == 7)
assert(marks[1][4].virt_lines[2][1][1] == 'Overweeg wederhoor.')
assert(not post_rewrite_calls[1].document:find('wederhoor'))
assert(not table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):find('wederhoor'))
assert(notices.read('{"editorial_notice":"Controleer."}\n') == 'Controleer.')
assert(#calls == 1, 'neutraliteitsactie startte niet exact één AI-call')
assert(calls[1].cmd[2] == 'journalistiek_neutraliseren', 'verkeerde prompt gestart')
assert(calls[1].cmd[3] == '--review-json', 'AN vraagt het getypeerde voorstel niet op')
assert(calls[1].cmd[4] == '--rubric' and calls[1].cmd[5] == 'sport',
  'AN gaf het bestaande sportrubrieklabel niet door')
assert(calls[1].opts.stdin:find('Fantastisch feestelijk concert', 1, true), 'artikelbody ontbrak in AI-input')
assert(not calls[1].opts.stdin:find('e: B', 1, true), 'controlecode kwam in AI-input terecht')
assert(not calls[1].opts.stdin:find('rubriek: sport', 1, true), 'rubriekcode kwam in AI-input terecht')
assert(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == 'e: B', 'controlecode ging verloren bij neutraliseren')
assert(#post_rewrite_calls == 1, 'neutraliseren startte de gedeelde herschrijfnacontrole niet')
assert(post_rewrite_calls[1].controls[1] == 'e: B', 'nacontrole kreeg de controleregels niet')
assert(post_rewrite_calls[1].controls[2] == 'rubriek: sport', 'sportrubriek ging verloren na neutraliseren')
assert(post_rewrite_calls[1].document:find('Feestelijk concert', 1, true), 'nacontrole kreeg de nieuwe tekst niet')
assert(post_rewrite_calls[1].original_content:find('Fantastisch feestelijk concert', 1, true),
  'nacontrole kreeg de oorspronkelijke tekst niet')
assert(post_rewrite_calls[1].duplicate_review
    and vim.deep_equal(post_rewrite_calls[1].duplicate_review.editions, { 'B' }),
  'AN gaf de afgeronde doublurecontrole niet door aan de nacontrole')

-- Een resultaat dat na een nieuwere gebruikersbewerking arriveert, blijft weg.
vim.system = function(_, opts, callback)
  vim.api.nvim_buf_set_lines(buf, 5, 6, false, { 'Eigen nieuwere kop' })
  callback { code = 0, stdout = response(opts.stdin, 'Oude AI-kop\n'), stderr = '' }
  return { kill = function() end }
end
ai.journalistic_neutralize()
assert(
  vim.wait(1000, function() return vim.api.nvim_buf_get_lines(buf, 5, 6, false)[1] == 'Eigen nieuwere kop' end, 10),
  'laat AI-resultaat overschreef een nieuwere bufferbewerking'
)
assert(#post_rewrite_calls == 1, 'verouderd neutraliteitsresultaat startte toch nacontroles')

-- Praktische lijstjes mogen proza worden; controls, frontmatter en losse
-- social-/kalender-/redactiesecties blijven buiten de schrijfopdracht.
local concert = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(concert)
local protected_sections = {
  '---', '', '## Facebook', '', 'Bestaande Facebooktekst.', '',
  '## LinkedIn', '', 'Bestaande LinkedIntekst.', '',
  '## Kalender', '', 'Titel: Concert', 'Tijd: 20:00', '',
  '## Niet voor publicatie', '', '> Alleen voor de redactie: Testpersoon.',
}
local concert_lines = {
  '---', 'source_document:', '  id: test-concert', '---', '',
  'e: B, SUGGESTIE, SW', "suggestiereden: SW — plaatsnaam ‘Zwolle’", '',
  '=== ARTIKEL ===', '', 'Allerzielenconcert', '',
  'KAMPEN - Op maandag 2 november is er een concert.', '',
  'Praktische informatie', '', 'Aanvang: 20.00 uur', 'Kerk open: 19.15 uur', '',
}
vim.list_extend(concert_lines, protected_sections)
vim.api.nvim_buf_set_lines(concert, 0, -1, false, concert_lines)
local concert_input
local edited_concert = 'Allerzielenconcert\n\n**KAMPEN - Het concert is op maandag 2 november.**\n\n'
  .. 'Het concert begint om 20.00 uur; de kerk gaat om 19.15 uur open.'
vim.system = function(command, opts, callback)
  concert_input = opts.stdin
  assert(command[2] == 'journalistiek_neutraliseren', 'AN veranderde van kernactie')
  callback { code = 0, stdout = response(opts.stdin, edited_concert), stderr = '' }
  return { kill = function() end }
end
ai.journalistic_neutralize()
assert(vim.wait(1000, function() return #post_rewrite_calls == 2 end, 10), 'concertnacontrole ontbrak')
assert(concert_input:find('Praktische informatie', 1, true), 'publieke praktische info ontbrak in AI-input')
for _, private in ipairs { 'source_document', 'suggestiereden', 'Facebook', 'LinkedIn', 'Kalender', 'Testpersoon' } do
  assert(not concert_input:find(private, 1, true), private .. ' kwam onterecht in AI-input')
end
local concert_result = table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n')
assert(concert_result:find(edited_concert, 1, true), 'praktische proza werd niet toegepast')
assert(concert_result:find('source_document:\n  id: test-concert', 1, true), 'frontmatter ging verloren')
assert(concert_result:find('e: B, SUGGESTIE, SW', 1, true), 'editiekeuzes gingen verloren')
assert(concert_result:find(table.concat(protected_sections, '\n'), 1, true), 'beschermde secties veranderden')

-- Een geweigerde waarde-/citaatcontrole houdt ook deze volledige buffer intact.
vim.system = function(_, _, callback)
  callback { code = 1, stdout = '', stderr = 'Neutraliteitscontrole geweigerd: gewijzigde tijd.' }
  return { kill = function() end }
end
ai.journalistic_neutralize()
vim.wait(100, function() return false end, 10)
assert(concert_result == table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n'),
  'een geweigerd resultaat veranderde het concertdocument')
assert(#post_rewrite_calls == 2, 'geweigerd resultaat startte toch nacontroles')

-- Inhoudelijk verschil is een voorstel, geen fout of automatische overschrijving.
local review = require('editorial_review')
local real_open, pending = review.open, nil
review.open = function(options) pending = real_open(options); return pending end
vim.system = function(_, opts, callback)
  callback { code = 0, stdout = response(opts.stdin,
    edited_concert:gsub('20.00', '21.00'), { { code = 'times', message = 'Tijd veranderd: 20.00 naar 21.00.' } }, 'Controleer de bron.'), stderr = '' }
  return { kill = function() end }
end
vim.api.nvim_set_current_buf(concert)
ai.journalistic_neutralize()
assert(vim.wait(1000, function() return pending ~= nil end, 10), 'controlevoorstel bleef onzichtbaar')
assert(concert_result == table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n'),
  'voorstel veranderde het origineel voordat het is beoordeeld')
assert(#post_rewrite_calls == 2, 'voorstel startte te vroeg nacontroles')
assert(#vim.api.nvim_buf_get_extmarks(concert, notices.ns, 0, -1, {}) == 0)
pending.accept()
local after_review = vim.api.nvim_buf_get_extmarks(concert, notices.ns, 0, -1, { details = true })
assert(#after_review == 1 and after_review[1][4].virt_lines[2][1][1] == 'Controleer de bron.')
local row = after_review[1][2]
assert(vim.api.nvim_buf_get_lines(concert, row, row + 1, false)[1]:find('19.15 uur open.', 1, true))
local file = vim.fn.tempname()
vim.api.nvim_buf_call(concert, function() vim.cmd('silent noautocmd write! ' .. vim.fn.fnameescape(file)) end)
assert(not table.concat(vim.fn.readfile(file)):find('Controleer de bron.', 1, true))
vim.fn.delete(file)
assert(#post_rewrite_calls == 3, 'overgenomen voorstel startte geen nacontrole')
local accepted = table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n')
assert(accepted:find('21.00', 1, true) and accepted:find(table.concat(protected_sections, '\n'), 1, true),
  'overgenomen tekst/beschermde secties kloppen niet')
review.open = real_open

-- Ongeldige JSON / verkeerde bronbinding / nieuwere AN laten niets toepassen.
for _, output in ipairs { 'geen JSON', response('andere bron', 'Verkeerde kop') } do
  vim.system = function(_, _, callback)
    callback { code = 0, stdout = output, stderr = '' }; return { kill = function() end }
  end
  ai.journalistic_neutralize()
  vim.wait(40, function() return false end, 10)
  assert(accepted == table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n'))
end
local callbacks = {}
vim.system = function(_, opts, callback)
  callbacks[#callbacks + 1] = { opts = opts, callback = callback }
  return { kill = function() end }
end
ai.journalistic_neutralize()
ai.journalistic_neutralize()
callbacks[1].callback { code = 0, stdout = response(callbacks[1].opts.stdin, 'Verouderde kop'), stderr = '' }
vim.wait(40, function() return false end, 10)
assert(accepted == table.concat(vim.api.nvim_buf_get_lines(concert, 0, -1, false), '\n'),
  'oud resultaat won van een nieuwere AN-aanvraag met dezelfde bufferrevisie')

ai._post_full_article_rewrite = original_post_rewrite

-- Regressie: als minimaal publicatieklaar maken voor het eerst een betrouwbare
-- dateline oplevert, gebruikt de gedeelde nacontrole die meteen voor e:.
local original_formatter = ai.tussenkopjes_streamer
local original_duplicate_runner = ai._duplicate_stage_runner
ai.tussenkopjes_streamer = function()
  error('neutraliseren startte onterecht automatische opmaak')
end
ai._duplicate_stage_runner = function(_, callback)
  callback(false, { performed = true, candidates = {} })
end
vim.system = function(command, opts, callback)
  if command[1]:match('aitext$') then
    callback {
      code = 0,
      stdout = response(opts.stdin, 'Halloween Spooktocht\n\n**ZWOLLE - De spooktocht vindt plaats in Zwolle Zuid.**\n'),
      stderr = '',
    }
    return { kill = function() end }
  end
  return original_system(command, opts, callback)
end

local zwolle = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(zwolle)
vim.api.nvim_buf_set_lines(zwolle, 0, -1, false, {
  '=== ARTIKEL ===', '', 'Halloween Spooktocht in Zwolle Zuid', '',
  'De populaire tocht wordt opnieuw gehouden in Zwolle Zuid.',
})
ai.journalistic_neutralize()
assert(
  vim.wait(5000, function()
    return table.concat(vim.api.nvim_buf_get_lines(zwolle, 0, -1, false), '\n')
      :find('e: SW', 1, true) ~= nil
  end, 20),
  'nieuwe betrouwbare dateline zette e: SW niet na neutraliseren'
)

ai.tussenkopjes_streamer = original_formatter
ai._duplicate_stage_runner = original_duplicate_runner
vim.system = original_system
vim.notify = original_notify

print 'journalistic neutrality: OK'
