package.preload['fidget.progress'] = function()
  return {
    handle = {
      create = function()
        return { finish = function() end }
      end,
    },
  }
end

local ai = require 'ai_text'
local original_system = vim.system
local calls = {}
local callbacks = {}
vim.system = function(command, options, callback)
  if command[2] == 'tussenkopjes' or command[2] == 'streamer' or command[2] == 'kopopties' then
    table.insert(calls, command[2])
    callbacks[command[2]] = callback
    return { kill = function() end }
  end
  return original_system(command, options, callback)
end
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
local body = { '=== ARTIKEL ===', '', 'Een korte kop', '' }
for i = 1, 7 do
  table.insert(body, string.rep('inhoud ', 60))
  table.insert(body, '')
end
vim.api.nvim_buf_set_lines(buf, 0, -1, false, body)
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return #calls == 2 end))
assert(#calls == 2 and not callbacks.kopopties, 'automatisch pad moet precies twee calls zonder kopopties doen')
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { '## Kalender', '', 'Kalendergegevens' })
callbacks.tussenkopjes({ code = 0, stdout = '4: Onderwerp' })
callbacks.streamer({ code = 0, stdout = 'Een kernachtige streamer' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
local result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(result:find('**Onderwerp**', 1, true))
assert(result:find('> Een kernachtige streamer', 1, true))
assert(result:find('Kalendergegevens', 1, true), 'parallelle sectie ging verloren')

-- Een bestaande streamer is eigen redactie. De automatische route maakt dan
-- alleen tussenkopjes en start geen kopopties- of tweede streamer-call.
calls = {}
callbacks = {}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, body)
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { '> Eigen streamer' })
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return #calls == 1 end))
assert(#calls == 1 and calls[1] == 'tussenkopjes', 'eigen streamer startte extra AI-calls')
callbacks.tussenkopjes({ code = 0, stdout = '4: Eigen onderwerp' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(result:find('> Eigen streamer', 1, true), 'eigen streamer werd overschreven')

-- Tussenkopjes die de eerste herschrijf-AI zelf al oplevert blijven staan. De
-- automatische vervolgstap vraagt dan alleen nog om een ontbrekende streamer.
calls = {}
callbacks = {}
local with_heading = vim.deepcopy(body)
table.insert(with_heading, 9, '**Bestaand onderwerp**')
table.insert(with_heading, 10, '')
vim.api.nvim_buf_set_lines(buf, 0, -1, false, with_heading)
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return #calls == 1 end))
assert(#calls == 1 and calls[1] == 'streamer', 'bestaand tussenkopje startte toch de tussenkopjes-AI')
callbacks.streamer({ code = 0, stdout = 'Aanvullende streamer' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
local _, heading_count = result:gsub('%*%*Bestaand onderwerp%*%*', '')
assert(heading_count == 1, 'bestaand tussenkopje werd verdubbeld')
assert(result:find('> Aanvullende streamer', 1, true), 'ontbrekende streamer werd niet toegevoegd')

-- Een late opmaakreactie mag tekst die de redacteur inmiddels wijzigde niet
-- terugdraaien of aanvullen.
calls = {}
callbacks = {}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, body)
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return #calls == 2 end))
vim.api.nvim_buf_set_lines(buf, 4, 5, false, { 'Eigen nieuwere alinea.' })
callbacks.tussenkopjes({ code = 0, stdout = '4: Oude tussenkop' })
callbacks.streamer({ code = 0, stdout = 'Oude streamer' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(result:find('Eigen nieuwere alinea.', 1, true), 'late opmaak overschreef nieuwere tekst')
assert(not result:find('Oude tussenkop', 1, true), 'late tussenkop werd alsnog ingevoegd')
assert(not result:find('> Oude streamer', 1, true), 'late streamer werd alsnog ingevoegd')

calls = {}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Korte kop', '', 'Korte tekst.' })
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
assert(#calls == 0, 'kort artikel startte AI')

-- De rewrite-route bevat de tussenkopjes al in haar prompt. Ook als de AI er
-- geen levert, mag streamer-only niet ongemerkt een extra kopjescall starten.
calls, callbacks = {}, {}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, body)
local completed = false
ai.tussenkopjes_streamer({ automatic = true, streamer_only = true, buf = buf,
  done = function(ok) assert(ok); completed = true end })
assert(vim.wait(1000, function() return #calls == 1 end))
assert(#calls == 1 and calls[1] == 'streamer', 'rewrite-opmaak vroeg toch losse tussenkopjes')
callbacks.streamer({ code = 0, stdout = 'Definitieve streamer' })
assert(vim.wait(1000, function() return completed end))
assert(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'):find('> Definitieve streamer', 1, true))
calls = {}
completed = false
ai.tussenkopjes_streamer({ automatic = true, streamer_only = true, buf = buf,
  done = function(ok) assert(ok); completed = true end })
assert(vim.wait(1000, function() return completed end))
assert(completed and #calls == 0, 'bestaande streamer veroorzaakte extra AI-werk')

-- Handmatig <leader>at blijft bij een artikel onder de centrale woordgrens
-- bruikbaar voor de kop, maar start geen tussenkopjes- of streamer-AI.
calls, callbacks = {}, {}
local short_body = {
  '=== ARTIKEL ===', '', 'Bestaande korte kop', '',
  string.rep('korte inhoud ', 20), '',
  string.rep('meer inhoud ', 20), '',
  string.rep('slotinhoud ', 20),
}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, short_body)
local original_select = vim.ui.select
local selected_items
vim.ui.select = function(items, _, callback)
  selected_items = items
  callback(items[#items])
end
ai.tussenkopjes_streamer({
  buf = buf,
  headline = { has_headline = true, automatic_structure = false },
})
assert(vim.wait(1000, function() return #calls == 1 end))
assert(calls[1] == 'kopopties', 'kort handmatig artikel startte meer dan alleen kopopties')
callbacks.kopopties({ code = 0, stdout = 'Eerste nieuwe kop\nTweede nieuwe kop' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
assert(selected_items and #selected_items == 3, 'kopkeuze voor kort artikel ontbrak')
local short_result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(not short_result:find('^>', 1), 'kort artikel kreeg toch een streamer')

-- Bij precies 200 woorden kan de laatste alinea het tweede onderwerp zijn.
calls, callbacks = {}, {}
local two_topics = {
  '=== ARTIKEL ===', '', 'Bestaande kop', '',
  '**ZWOLLE - ' .. string.rep('inleiding ', 40) .. '**', '',
  string.rep('parkeren ', 80), '',
  string.rep('bereikbaarheid ', 80),
}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, two_topics)
ai.tussenkopjes_streamer({ automatic = true, buf = buf })
assert(vim.wait(1000, function() return #calls == 1 end))
assert(calls[1] == 'tussenkopjes')
callbacks.tussenkopjes({ code = 0, stdout = '4: Bereikbaarheid' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(result:find('**Bereikbaarheid**\n\nbereikbaarheid', 1, true))
assert(not result:find('\n> ', 1, true))

-- De handmatige route hergebruikt de opmaak, behoudt het kopje en past de
-- gekozen titel toe. Een volgende run vraagt alleen nog om kopopties.
calls, callbacks = {}, {}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, with_heading)
vim.ui.select = function(items, _, callback) callback(items[1]) end
ai.tussenkopjes_streamer()
assert(vim.wait(1000, function() return #calls == 1 end))
assert(calls[1] == 'streamer')
callbacks.streamer({ code = 0, stdout = 'Een detail uit de herschrijving' })
assert(vim.wait(1000, function() return #calls == 2 end))
assert(calls[2] == 'kopopties')
callbacks.kopopties({ code = 0, stdout = 'Aangescherpte titel\nTweede nieuwe kop' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
result = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
assert(result:find('Aangescherpte titel', 1, true) and not result:find('Een korte kop', 1, true))
assert(result:find('**Bestaand onderwerp**', 1, true))
assert(result:find('> Een detail uit de herschrijving', 1, true))
calls, callbacks = {}, {}
vim.ui.select = function(items, _, callback) callback(items[#items]) end
ai.tussenkopjes_streamer()
assert(vim.wait(1000, function() return #calls == 1 end))
assert(calls[1] == 'kopopties')
callbacks.kopopties({ code = 0, stdout = 'Opnieuw een titel\nNog een titel' })
assert(vim.wait(1000, function() return not vim.b[buf].article_structure_running end))
assert(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') == result)
vim.ui.select = original_select
vim.system = original_system
print 'automatic structure: OK'
