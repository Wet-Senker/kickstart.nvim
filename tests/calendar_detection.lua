local ai_text = require("ai_text")
local recognition = require("calendar_recognition")
local buf = vim.api.nvim_create_buf(false, true)

local function inspect(body)
  local result
  recognition.inspect(buf, body, function(signals) result = signals end)
  assert(vim.wait(1500, function() return result ~= nil end), 'geen resultaat uit Python')
  return result
end

local function score(text) return inspect(text).score end
local function date_count(text) return inspect(text).date_count end

local threshold = 8

local kunstweekend = [[
Kunstweekend in de oude fabriek

Van zaterdag 26 september tot en met zondag 27 september 2026 wordt in De
Oude Fabriek aan de Havenweg 4 in Kampen een kunstweekend gehouden. Het
programma begint beide dagen om 10.00 uur. Bezoekers kunnen werk bekijken van
regionale kunstenaars en demonstraties bijwonen.
]]

local wegafsluiting = [[
Van zaterdag 26 september tot en met zondag 27 september 2026 is de Havenweg
afgesloten. De afsluiting begint om 10.00 uur. Verkeer wordt omgeleid.
]]

local gewone_vergadering = [[
De raad besprak op zaterdag 26 september 2026 de begroting. De vergadering
begon om 10.00 uur en was niet toegankelijk voor publiek.
]]

local wekelijkse_lessen = [[
De Kunstloods verzorgt van maandag 31 augustus tot en met vrijdag 2 oktober
2026 iedere maandag, dinsdag, woensdag, donderdag en vrijdag kunstlessen.
De lessen beginnen dagelijks om 09.00 uur. Deelnemers werken aan tekenen,
schilderen en boetseren.
]]

local crk_voices = [[
=== ARTIKEL ===

CRK Voices viert 25-jarig jubileum met feestelijk concert in de Bovenkerk

KAMPEN – CRK Voices bestaat dit jaar 25 jaar. Ter gelegenheid van dit
jubileum geeft het koor op zaterdag 19 september om 20.00 uur een groot
jubileumconcert in de Bovenkerk in Kampen. Het jubileumconcert vindt plaats op
zaterdag 19 september om 20.00 uur. Kaarten zijn in de voorverkoop
verkrijgbaar via info@crkvoices.nl voor 15 euro of aan de kerk voor 20 euro.
]]

local vakantiebijbelclub = [[
Vakantiebijbelclub houdt ochtend voor basisschoolkinderen

ZWOLLE - De Vakantiebijbelclub houdt dinsdag 13 oktober een ochtend voor alle
basisschoolkinderen. Het programma duurt van 10.00 tot 12.00 uur. Toneelstukjes,
liederen en knutselactiviteiten staan op het programma. Kinderen van alle
basisscholen zijn welkom.
]]

local schoolkoor = [[
Greijdanus Schoolkoor geeft uitzwaaiconcert voor reis naar Canada

ZWOLLE - Het Greijdanus Schoolkoor geeft op zaterdagavond 12 september om
19.30 uur een uitzwaaiconcert in de Jeruzalemkerk. De toegang is gratis en er
wordt een bijdrage gevraagd voor de kosten.
]]

assert(
  score(kunstweekend) >= threshold,
  "expliciet meerdaags kunstweekend werd niet als kalenderkandidaat herkend"
)
assert(
  score(wegafsluiting) < threshold,
  "meerdaagse wegafsluiting gaf een kalender-false-positive"
)
assert(
  score(gewone_vergadering) < threshold,
  "nieuwsverslag met datum en tijd gaf een kalender-false-positive"
)
assert(
  score(wekelijkse_lessen) >= threshold,
  "herhalende lessen voor deelnemers werden niet als kalenderkandidaat herkend"
)
assert(
  score(crk_voices) >= threshold,
  "CRK Voices-jubileumconcert werd inhoudelijk niet als kalenderkandidaat herkend"
)
assert(
  score(vakantiebijbelclub) >= threshold,
  "publiekssignaal 'zijn welkom' hief de veiligheidsbegrenzing niet op"
)
assert(
  score(schoolkoor) >= threshold,
  "uitzwaaiconcert met zaterdagavond werd niet herkend"
)
assert(
  score('Nieuwe medewerkers zijn welkom bij de organisatie.') < threshold,
  "een los welkom-signaal startte ten onrechte de kalenderdetectie"
)
assert(
  score(
    'De school hield zaterdagavond 12 september om 19.30 uur overleg over de kosten.'
  ) < threshold,
  "samengestelde weekdag maakte gewoon overleg tot kalenderkandidaat"
)

local veel_data = [[
maandag 24 augustus
dinsdag 25 augustus
woensdag 26 augustus
donderdag 27 augustus
Nogmaals op dinsdag 25 augustus.
]]
assert(
  date_count(veel_data) == 4,
  "afzonderlijke datums werden niet correct geteld of een herhaling telde dubbel"
)
assert(
  date_count("2026-08-24, 25/08/2026 en 26-08-2026") == 3,
  "numerieke datums werden niet correct geteld"
)

local incomplete_single = {
  "---",
  "calendar:",
  "  event_candidate: true",
  "  calendar_ready: false",
  "  event_title: Hanzefestival 2026",
  "  calendar_title: Hanzefestival Kampen",
  "  event_date: '2026-09-03'",
  "  event_end_date: '2026-09-05'",
  "  start_time: null",
  "  location_name: Binnenstad Kampen",
  "  city: Kampen",
  "  calendar_body: Drie dagen met muziek, kermis en maritiem erfgoed.",
  "  missing_event_fields:",
  "  - start_time",
  "  needs_manual_check: true",
  "  manual_check_reason: Begintijd ontbreekt.",
  "---",
}
local incomplete_section = ai_text._build_calendar_section_lines(incomplete_single)
assert(incomplete_section, "onvolledig enkel agenda-item werd volledig verborgen")
local incomplete_text = table.concat(incomplete_section, "\n")
assert(
  incomplete_text:find("Titel: Hanzefestival Kampen", 1, true),
  "bekende kalendervelden ontbreken in de controlesectie"
)
assert(
  incomplete_text:find(
    "<!-- Ontbreekt: Tijd (`Tijd: HH:MM`, bijvoorbeeld `Tijd: 10:00`) -->",
    1,
    true
  ),
  "ontbrekende begintijd kreeg geen zichtbaar invoerformaat"
)

local incomplete_date_and_place = vim.deepcopy(incomplete_single)
for index, line in ipairs(incomplete_date_and_place) do
  if line == "  missing_event_fields:" then
    table.insert(incomplete_date_and_place, index + 1, "  - event_date")
    table.insert(incomplete_date_and_place, index + 2, "  - city")
    break
  end
end
local multi_hint_text = table.concat(
  ai_text._build_calendar_section_lines(incomplete_date_and_place),
  "\n"
)
assert(
  multi_hint_text:find("Datum: YYYY-MM-DD", 1, true)
    and multi_hint_text:find("Stad (`Stad: ...`)", 1, true),
  "meerdere ontbrekende velden kregen niet ieder hun invoerhint"
)

local no_event = {
  "---",
  "calendar:",
  "  event_candidate: false",
  "  calendar_ready: false",
  "  missing_event_fields:",
  "---",
}
assert(
  ai_text._build_calendar_section_lines(no_event) == nil,
  "tekst zonder evenement kreeg toch een kalendersectie"
)

print("calendar detection: OK")
