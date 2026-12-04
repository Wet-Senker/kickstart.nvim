local krant = require('krant')
local dialog = require('user_dialog')
local layout = require('layout_export')
local tmp = vim.fn.tempname()
local inbox, photos = tmp .. '/inbox', tmp .. '/photos'
local publication_photos = inbox .. '/Pubble-foto'
vim.fn.mkdir(photos .. '/raadspraat/CDA', 'p')
vim.fn.mkdir(photos .. '/ondernemen_in_kampen', 'p')
vim.fn.mkdir(photos .. '/stock', 'p')
vim.fn.mkdir(tmp .. '/Desktop', 'p')
vim.fn.writefile({ 'standard' }, photos .. '/raadspraat/CDA/Ada.jpg')
vim.fn.writefile({ 'standard' }, photos .. '/ondernemen_in_kampen/Bert.jpg')
vim.fn.writefile({ 'naam: Bert', 'functie: ondernemer', 'fotograaf: Oude fotograaf' }, photos .. '/ondernemen_in_kampen/personen.md')
vim.fn.writefile({ 'standard' }, photos .. '/stock/fixed.jpg')
vim.fn.writefile({ 'standard' }, photos .. '/stock/humor.jpg')
vim.env.TEXTTOOLS_INBOX_DIR = inbox
krant.config.photo_root, krant.config.stock_images, krant.config.desktop = photos, photos .. '/stock', tmp .. '/Desktop'
local stock = { name = 'Stockrubriek', edition = 'B', stock_image = 'fixed.jpg',
  txt_name = '1.stockFOTO.txt', working_title = 'z - STOCK', template = { 'Rubriek: {{titel}}', '', '{{body}}' } }
local original_confirm = dialog.confirm
for _, kind in ipairs({ 'raadspraat', 'ondernemen', 'stock', 'ordinary' }) do
  for _, choice in ipairs({ 1, 2, 3 }) do
    vim.fn.delete(inbox, 'rf'); vim.fn.mkdir(publication_photos, 'p')
    vim.fn.writefile({ 'new' }, publication_photos .. '/new.png')
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false,
      { 'e: B', 'c: Nieuwe fotograaf', '', '=== ARTIKEL ===', '', 'Eigen kop', '', 'Eigen tekst.' })
    local before = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    local calls, finished = 0, nil
    dialog.confirm = function(prompt, buttons, _, required)
      calls = calls + 1
      assert(required and prompt:find('welke foto', 1, true))
      assert(buttons:find('Standaardfoto', 1, true) and buttons:find('Pubble Inbox', 1, true))
      return choice
    end
    local done = function(ok) finished = ok end
    if kind == 'raadspraat' then krant.raadspraat_menu(buf, { photo = photos .. '/raadspraat/CDA/Ada.jpg' }, done)
    elseif kind == 'ondernemen' then krant.ondernemen_menu(buf, { photo = photos .. '/ondernemen_in_kampen/Bert.jpg' }, done)
    elseif kind == 'ordinary' then krant.apply_template_by_name('Humor met een boodschap', {}, buf, done)
    else krant.stock_rubriek_flow(stock, buf, nil, done) end
    if choice == 3 then
      assert(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') == before)
      assert(not layout.pending(buf))
    else
      assert(vim.wait(3000, function() return finished ~= nil end, 10), kind .. ': fotokeuze hervatte niet')
      assert(finished, kind .. ': fotokeuze mislukt')
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      assert(text:find('rubric_image:', 1, true) and text:find(choice == 1 and 'source: standard' or 'source: inbox', 1, true))
      assert(text:find('Eigen tekst.', 1, true), 'artikeltekst ging verloren')
      if kind ~= 'ordinary' then
        local plan = assert(layout.pending(buf))
        assert(plan.img_name:match(choice == 1 and '%.jpg$' or '%.png$'), 'verkeerde foto-extensie')
        assert(vim.fn.readfile(require('layout_export').preview_path(plan))[1] == (choice == 1 and 'standard' or 'new'), 'verkeerde exportfoto')
      end
      if kind == 'ondernemen' and choice == 2 then
        assert(not text:find('Oude fotograaf', 1, true), 'nieuwe foto erfde de standaardfotograaf')
      end
    end
    assert(calls == 1, 'onnodige extra keuze')
    assert(vim.fn.readfile(publication_photos .. '/new.png')[1] == 'new', 'Inboxfoto is weggehaald of overschreven')
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end
-- Bij meerdere Inboxfoto's kiest de redacteur precies één beeld.
vim.fn.delete(inbox, 'rf'); vim.fn.mkdir(publication_photos, 'p')
vim.fn.writefile({ 'first' }, publication_photos .. '/a.jpg')
vim.fn.writefile({ 'second' }, publication_photos .. '/b.png')
local target = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(target)
vim.api.nvim_buf_set_lines(target, 0, -1, false, { 'e: B', '', '=== ARTIKEL ===', '', 'Kop', '', 'Tekst' })
local selections, finished = 0, nil
dialog.confirm = function() selections = selections + 1; return 2 end
krant.stock_rubriek_flow(stock, target, nil, function(ok) finished = ok end)
assert(vim.wait(3000, function() return finished ~= nil end, 10) and finished)
local plan = assert(layout.pending(target))
assert(vim.fn.readfile(require('layout_export').preview_path(plan))[1] == 'second')
assert(selections == 2 and vim.fn.filereadable(publication_photos .. '/a.jpg') == 1 and vim.fn.filereadable(publication_photos .. '/b.png') == 1)

dialog.confirm = original_confirm
vim.fn.delete(tmp, 'rf')
print('rubric photo choice: OK')
