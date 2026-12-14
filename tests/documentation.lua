local test_file = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(test_file, ":h:h")

local function read(relative_path)
  return table.concat(vim.fn.readfile(repo_root .. "/" .. relative_path), "\n")
    :gsub('require%("user_dialog"%).keymap%(', 'vim.keymap.set(')
    :gsub('require%("user_dialog"%).command%(', 'vim.api.nvim_create_user_command(')
    :gsub("require%('workflow_log'%).keymap%(", 'vim.keymap.set(')
    :gsub("require%('workflow_log'%).command%(", 'vim.api.nvim_create_user_command(')
end

local documentation = read("README.md") .. "\n" .. read("texttools-cheatsheet.md")
local ai_text = read("lua/ai_text.lua")
local init = read("init.lua")
local reminders = read("plugin/column_reminders.lua")
local agenda_page = read("lua/agenda_page.lua")
local site_duplicates = read("lua/site_duplicates.lua")
local weekly_most_read = read("lua/weekly_most_read.lua")
local context_help = read("lua/context_help.lua")
local edition_review = read("lua/edition_review.lua")
local archive_context = read("lua/archive_context.lua")
local article_copy = read("lua/article_copy.lua")
local article_activity = read("lua/article_activity.lua")
local newspaper_page_search = read("lua/newspaper_page_search.lua")

local documented_mappings = {
  { key = "<leader>ar", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ar"' },
  { key = "<leader>ac", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ac"' },
  { key = "<leader>ad", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ad"' },
  { key = "<leader>ao", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ao"' },
  { key = "<leader>an", source = ai_text, registration = 'vim.keymap.set("n", "<leader>an"' },
  { key = "<leader>at", source = ai_text, registration = 'vim.keymap.set("n", "<leader>at"' },
  { key = "<leader>af", source = ai_text, registration = 'vim.keymap.set("n", "<leader>af"' },
  { key = "<leader>aV", source = edition_review, registration = 'vim.keymap.set("n", "<leader>aV"' },
  { key = "<leader>aG", source = edition_review, registration = 'vim.keymap.set("n", "<leader>aG"' },
  { key = "<leader>aK", source = article_copy, registration = "vim.keymap.set('n', '<leader>aK'" },
  { key = "<leader>aw", source = ai_text, registration = 'vim.keymap.set("n", "<leader>aw"' },
  { key = "<leader>ap", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ap"' },
  { key = "<leader>ag", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ag"' },
  { key = "<leader>aa", source = archive_context, registration = "vim.keymap.set('n', '<leader>aa'" },
  { key = "<leader>as", source = archive_context, registration = "vim.keymap.set('n', '<leader>as'" },
  { key = "<leader>ah", source = ai_text, registration = 'vim.keymap.set("n", "<leader>ah"' },
  { key = "<leader>ai", source = ai_text, registration = 'vim.keymap.set("v", "<leader>ai"' },
  { key = "<leader>aq", source = ai_text, registration = 'vim.keymap.set("n", "<leader>aq"' },
  { key = "<leader>kt", source = init, registration = "vim.keymap.set('n', '<leader>kt'" },
  { key = "<leader>kp", source = reminders, registration = "vim.keymap.set('n', '<leader>kp'" },
  { key = "<leader>ks", source = newspaper_page_search, registration = "vim.keymap.set('n', '<leader>ks'" },
  { key = "<leader>ka", source = agenda_page, registration = "vim.keymap.set('n', '<leader>ka'" },
  { key = "<leader>km", source = agenda_page, registration = "vim.keymap.set('n', '<leader>km'" },
  { key = "<leader>kd", source = site_duplicates, registration = "vim.keymap.set('n', '<leader>kd'" },
  { key = "<leader>kv", source = weekly_most_read, registration = "vim.keymap.set('n', '<leader>kv'" },
  { key = "<leader>kf", source = weekly_most_read, registration = "vim.keymap.set('n', '<leader>kf'" },
  { key = "<leader>kh", source = context_help, registration = "vim.keymap.set('n', '<leader>kh'" },
  { key = "<leader>kl", source = article_activity, registration = "vim.keymap.set('n', '<leader>kl'" },
}

for _, mapping in ipairs(documented_mappings) do
  assert(documentation:find(mapping.key, 1, true), mapping.key .. " ontbreekt in de gebruikersdocumentatie")
  assert(mapping.source:find(mapping.registration, 1, true), mapping.key .. " is gedocumenteerd maar niet geregistreerd")
end

for _, removed_mapping in ipairs({ "<leader>am", "<leader>ak", "<leader>aC" }) do
  assert(not documentation:find(removed_mapping, 1, true), removed_mapping .. " zwerft nog rond in de documentatie")
end

for _, rubric in ipairs({ "Raadspraat", "Ondernemen in Kampen", "Kamper Kiek" }) do
  assert(documentation:find(rubric, 1, true), rubric .. " ontbreekt in de rubriekdocumentatie")
end
assert(
  documentation:find("Een vermelding in een", 1, true)
    and documentation:find("gewone tekstzin geldt niet als opdracht", 1, true),
  "de grens tussen automatische detectie en handmatige rubriekkeuze ontbreekt"
)
assert(
  documentation:find("volledige naam", 1, true)
    and documentation:find("nooit stil een persoonsrubriek", 1, true),
  "de bevestigde naamsherkenning voor persoonsrubrieken ontbreekt"
)
assert(documentation:find("Nardus Koster", 1, true), "dubbele persoonsrol ontbreekt in de documentatie")
assert(
  documentation:find("naam plus nummering 1–3", 1, true),
  "automatische Kamper-Kiekherkenning ontbreekt in de gebruikersdocumentatie"
)
assert(
  documentation:find("Bert Nieuwenhuis", 1, true) and documentation:find("hond/honden", 1, true),
  "automatische Hondenhoekherkenning ontbreekt in de gebruikersdocumentatie"
)
assert(ai_text:find('label = "Rubrieken"', 1, true), "Rubrieken ontbreekt in <leader>ah")
assert(ai_text:find('vim.cmd("RubriekPlanning")', 1, true), "rubriekplanning is niet bereikbaar vanuit <leader>ah")
assert(ai_text:find('require("newspaper_page_search").menu()', 1, true), "vaste-paginazoeker ontbreekt in <leader>ah")
assert(ai_text:find('require("agenda_page").prepare()', 1, true), "agendapagina is niet bereikbaar vanuit <leader>ah")
assert(ai_text:find('require("weekly_most_read").run()', 1, true), "meestgelezen ontbreekt in <leader>ah")
assert(
  weekly_most_read:find("~/Desktop/meestgelezen", 1, true),
  "meestgelezen-hoofdfoto's gaan niet naar Bureaublad/meestgelezen"
)
assert(ai_text:find('agenda_page.is_prepared(buf)', 1, true), "<leader>aw routeert voorbereide agendapagina niet apart")
assert(
  reminders:find("nvim_create_user_command('RubriekPlanning'", 1, true),
  "RubriekPlanning-opdracht ontbreekt"
)
assert(documentation:find("De nummering volgt na succesvolle publicatie", 1, true),
  "uitgesteld exportmoment ontbreekt in de documentatie")
assert(documentation:find("precies één", 1, true), "enkelvoudige vormgevingsexport ontbreekt in de documentatie")
assert(documentation:find("!agendapagina", 1, true), "papieren agendapagina ontbreekt in de documentatie")
assert(documentation:find("3–4", 1, true), "korte agendakoppen ontbreken in de documentatie")
assert(documentation:find("los slotblok", 1, true), "herstel van losse agendatekst ontbreekt in de documentatie")
assert(documentation:find("Pubble Inbox/werk", 1, true), "de handmatige pv-werkmap ontbreekt in de documentatie")
assert(documentation:find("niet-schrijfbare", 1, true), "de veilige nacontrolebuffer ontbreekt in de documentatie")

print("documentation mappings: OK")
