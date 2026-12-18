local submitted = require 'submitted_articles'
local notifications = require 'texttools_notify'
local browser = require 'ordered_browser'
local old_select, old_system = vim.ui.select, notifications.system
local old_open = browser.open_urls
local executed = {}
local choices = { 1, 1, 1 }
local prompts = {}
local article = { article_id = 4, headline = 'Clubnieuws', dossier = 'Ingezonden - Sport', revision = 'paper' }
local flagged = { article_id = 5, headline = 'Sponsoring', dossier = 'Ingezonden - Algemeen', revision = 'paper2' }
local rejected = { article_id = 6, headline = 'Lezersbrief', dossier = 'Ingezonden - Opinie', revision = 'paper3' }
local approved = { article_id = 7, headline = 'Verkeersplan', dossier = 'Ingezonden - Algemeen', revision = 'paper4' }
local partial = { article_id = 8, headline = 'Hanzeshow', dossier = 'Ingezonden - Algemeen', revision = 'paper5' }
local function manual(article, category, reason)
  return {
    article = article, status = 'te beoordelen',
    manual = {
      category = category, reason = reason, source = article.headline .. '\n\nDe oorspronkelijke inzending.',
      editor_url = 'https://redactie.example/articles/newspaper/' .. article.article_id,
      web_revision = 'web-' .. article.article_id,
    },
  }
end
local result = {
  entries = {
    { article = article, status = 'verwerkt', working_title = '52 - 3 Clubnieuws 51-15-12' },
    manual(flagged, 'regio', 'De overhandiging was in Oosterwolde.'),
    manual(rejected, 'opinie', 'Brief aan de redactie.'),
    manual(approved, 'regio', 'De locatie vraagt controle.'),
    manual({ article_id = 10, headline = 'Sneeuw in Kampen' }, 'foto', 'Alleen een bijschrift.'),
    { article = partial, status = 'onvolledig', stage = 'Webtekst en auteur',
      completed = { 'krant' }, editor_url = 'https://redactie.example/articles/internet/91',
      reason = 'Teruggelezen webbericht wijkt af van het voorstel bij: artikeltekst.' },
    { article = { article_id = 9, headline = 'Evenement van afgelopen vrijdag' }, status = 'verwerkt',
      completed = { 'web' }, working_title = 'z - Evenement',
      print_notice = 'Krant overgeslagen: de editie verschijnt op 22-12-2026, na de uiterste plaatsingsdatum 19-12-2026.',
      editor_url = 'https://redactie.example/articles/internet/92' },
  },
}

local opened = {}
browser.open_urls = function(urls, options)
  table.insert(opened, {urls = urls, bundle_id = options.bundle_id})
end
vim.ui.select = function(items, options, callback)
  table.insert(prompts, options.prompt)
  callback(items[table.remove(choices, 1)])
end
notifications.system = function(cmd, opts, callback)
  local action = cmd[4]
  local data = {
    publicaties = { { label = 'De Brug', code = 'B' } },
    edities = { { id = 15, day = '2026-12-22' } },
    scan = { articles = { article, flagged, rejected, approved, partial }, failed = {} },
    verwerken = result,
    ['alsnog-verwerken'] = { entries = {
      { article = flagged, status = 'verwerkt' },
      { article = approved, status = 'verwerkt' },
    } },
  }
  if opts.stdin then executed[action] = vim.json.decode(opts.stdin) end
  assert(type(data[action]) == 'table')
  callback({ code = 0, stdout = vim.json.encode({ version = 1, result = data[action] }) })
end
submitted.setup()
assert(type(vim.fn.maparg('<leader>ki', 'n', false, true).callback) == 'function')
assert(vim.fn.exists(':KrantIngezonden') == 2)
submitted.menu()
assert(vim.wait(1000, function() return submitted.last_outcome ~= nil end))
assert(vim.deep_equal(prompts, {
  'Voor welke krant?', 'Welke kranteditie?', 'Welke dossiers wil je direct verwerken?',
}))
assert(#executed.verwerken.entries == 5)
assert(executed.voorstel == nil and executed.opslaan == nil)
assert(#opened == 0)
local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(text:find('Verspreidingsgebied controleren', 1, true))
assert(text:find('De overhandiging was in Oosterwolde.', 1, true))
assert(text:find('De oorspronkelijke inzending.', 1, true))
assert(text:find('AANDACHT VEREIST · Ingezonden brief of opinie', 1, true))
assert(text:find('AANDACHT VEREIST · Ingezonden foto', 1, true))
assert(text:find('Deels verwerkt · Webtekst en auteur', 1, true))
assert(text:find('Website verwerkt', 1, true))
assert(text:find('Krantplanning · z - Evenement', 1, true))
assert(text:find('na de uiterste plaatsingsdatum 19-12-2026', 1, true))
assert(text:find('`Bevestigd` toont wat is gecontroleerd', 1, true))
assert(not text:find('Clubnieuws', 1, true))

local function press(key, headline)
  for row, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line == '## ' .. headline then vim.api.nvim_win_set_cursor(0, { row, 0 }) end
  end
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
    if key == mapping.lhs then return mapping.callback() end
  end
  error('Ontbrekende knop ' .. key)
end

press('o', 'Sponsoring')
assert(opened[1].bundle_id == 'com.google.Chrome' and opened[1].urls[1]:match('/5$'))
press('o', 'Hanzeshow')
assert(opened[2].urls[1]:match('/internet/91$'))
press('b', 'Hanzeshow')
press('b', 'Sponsoring')
press('b', 'Verkeersplan')
press('n', 'Lezersbrief')
assert(executed['alsnog-verwerken'] == nil)
press('s', 'Lezersbrief')
assert(vim.wait(1000, function() return not submitted.running end))
local chosen = executed['alsnog-verwerken'].entries
assert(#chosen == 2 and chosen[1].article.article_id == 5 and chosen[2].article.article_id == 7)
assert(chosen[1].reviewed_web_revision == 'web-5')
text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(text:find('Niet bewerken', 1, true) and text:find('Lezersbrief', 1, true))
assert(not text:find('Sponsoring', 1, true))
vim.cmd.KrantIngezondenResultaat()
text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(text:find('52 - 3 Clubnieuws 51-15-12', 1, true))
vim.ui.select, notifications.system = old_select, old_system
browser.open_urls = old_open
print 'Ingezonden: OK'
