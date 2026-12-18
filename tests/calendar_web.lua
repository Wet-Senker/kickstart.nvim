-- Echte kalendertransitie met een offline articlemeta-antwoord.
local ai = require("ai_text")
local original_system = vim.system
local calls = 0
local note = "Online aangevuld – controleer Tijd: 20:30 · Bron: https://podium.example/agenda/concert"
vim.system = dofile("tests/helpers/calendar_core.lua")(function(command, _, done)
  assert(command[2] == "--calendar" and vim.tbl_contains(command, "--calendar-web-search"))
  calls = calls + 1
  done({ code = 0, stdout = table.concat({
    "---", "calendar:", "  event_candidate: true", "  calendar_ready: true",
    "  web_notes:", "  - '" .. note .. "'", "  calendar_title: Concert",
    "  event_date: '2031-02-14'", "  start_time: '20:30'", "  location_name: Hedon",
    "  city: Zwolle", "  calendar_body: De band speelt.", "---", "",
  }, "\n") })
  return { kill = function() error("kalenderanalyse gestopt") end }
end)
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "e: SW", "", "=== ARTIKEL ===", "", "Concert", "", "De band speelt in Zwolle.",
})
ai._check_agenda_duplicates = function(_, _, done) if done then done(true) end end
vim.b[buf].pubble_duplicate_gate_pending = true
ai.articlemeta_calendar_buffer()
assert(vim.wait(5000, function()
  local document = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  return document:find("De band speelt.\n<!-- " .. note .. " · o = openen -->", 1, true)
    and document:find("Tijd: 20:30", 1, true)
    and document:find("De band speelt in Zwolle.", 1, true)
end), "Kalender mist de bronmelding of de aanvulling")
assert(calls == 1)
vim.system = original_system
local opened = {}
require("ordered_browser").open_urls = function(urls) vim.list_extend(opened, urls) end
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
for row, line in ipairs(lines) do
  if line:find("<!-- Online aangevuld", 1, true) then
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.api.nvim_feedkeys("o", "mx", false)
    assert(vim.wait(500, function() return #opened == 1 end))
    assert(opened[1] == "https://podium.example/agenda/concert")
    assert(vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false)))
  end
end
assert(#opened == 1)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Tekst met https://podium.example/andere" })
vim.api.nvim_feedkeys("onieuw" .. string.char(27), "mx", false)
assert(vim.api.nvim_buf_get_lines(buf, 1, 2, false)[1] == "nieuw" and #opened == 1)
print("calendar web review: OK")
