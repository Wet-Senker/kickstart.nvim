-- krant.lua — template insertion for news articles
--
-- Place at: ~/.config/nvim/lua/krant.lua
-- In your init.lua:
--   vim.keymap.set('n', '<leader>kt', function() require('krant').menu() end, { desc = '[K]rant [T]emplate' })
--   -- which-key group:  { '<leader>k', group = '[K]rant' },

local M = {}
local texttools_commands = require('texttools_commands')
local editions = require('editions')
local layout_export = require('layout_export')
local notifications = require('texttools_notify')
local ARTICLE_BOUNDARY = '=== ARTIKEL ==='
local KAMPER_KIEK_TITLE = 'De Kamper Kiek op de Wîêk van burgemeester Sander de Rouwe'
local KAMPER_KIEK_INTRO = 'In De Brug kijkt burgemeester Sander de Rouwe wekelijks in fotovorm terug op de afgelopen week.'

-- ============================================================
-- CONFIG — set this path once.
-- ============================================================
M.config = {
  -- Fixed images for specific rubrieken (Hondenhoek, Open Hof, ...).
  stock_images = vim.fn.expand('~/krant-fotos/stock'),
  photo_root = vim.fn.expand('~/krant-fotos'),
  desktop = vim.fn.expand('~/Desktop'),
  brug = vim.fn.expand(vim.env.TEXTTOOLS_BRUG_EXPORT_ROOT or '~/Documents/1.Brugmedia/Brug'),
  export_folders = {
    gemeentenieuws = { ' Gemeentenieuws', '_gemeentenieuws' },
    lezersnieuws = { '_lezersnieuws' },
    ondernemen_in_kampen = { '_ondernemen_in_kampen' },
  },
}

-- ============================================================
-- DATA — your templates. Adding one never requires touching the LOGIC below.
--
--   name     : menu label                                   (required)
--   text     : list of lines                                (required)
--   position : 'prepend' (default) or 'cursor'  -- ignored when {{body}} is present
--   image    : filename under M.config.stock_images, copied into the article folder
--
-- A line that is exactly {{body}} is a SEAM: lines above it go to the top of
-- the article, lines below it go to the bottom, your imported text stays in
-- the middle. Any other {{marker}} is left in place for you to fill by hand.
-- ============================================================
-- Leugenbankien (Appien Floep): de openingszin hoort zonder punt te eindigen
-- ("'t Is maar wat in disse stad"); haal die ene punt standaard weg.
local function normalize_leugenbankien(lines)
  local text = table.concat(lines, '\n')
  text = text:gsub('disse stad%.', 'disse stad', 1)
  return vim.split(text, '\n', { plain = true })
end

M.templates = {
  -- TIER 1 — plain stock text
  {
    name = 'Column Natuurvereniging',
    edition = 'B',
    id = 'natuurvereniging',
    column = true,
    working_title = 'z - NATUURVERENIGING',
    text = {
  'Column Natuurvereniging: {{title}}',
  '',
  'Maandelijks vertelt een lid van Natuurvereniging IJsseldelta in De Brug iets interessants over de natuur in onze omgeving.',
  '',
  '{{body}}',
  },
  },
  {
    name = "Kiek op de wiek (Sander de Rouwe)",
    -- id koppelt deze rubriek aan article_recognition; edition is de bron van
    -- waarheid voor de bestemming (nu De Brug; voor een andere/meerdere kranten
    -- volstaat hier bv. edition = 'D' of edition = 'B, SW').
    id = 'kamper_kiek',
    edition = 'B',
    working_title = 'z - KAMPER KIEK',
    -- De speciale Kiek-flow registreert gemeentenieuws; nooit de generieke
    -- lezersnieuwsexport uit apply().
    no_export = true,
    text = {
      KAMPER_KIEK_TITLE,
      "",
      KAMPER_KIEK_INTRO,
      "",
      "{{body}}",
    },
  },

  {
    name = 'Column Kamper Ambassadeur',
    edition = 'B',
    column = true,
    working_title = 'x - 1 KAMPER AMBASSADEUR',
    -- Geen lezersnieuws-export: deze column gaat gewoon naar website + print.
    no_export = true,
    text = {
    'Kamper Ambassadeur: {{title}}',
    '',
    'Brug-columniste en oud-Kampense Margriet Vonno-Landman heeft, na vijf jaar op de Nederlandse ambassade in Singapore, een nieuwe functie bij het ministerie van Buitenlandse Zaken. Ze bezoekt Nederlandse ambassades op alle continenten en blijft in die hoedanigheid verslag doen van haar reizen, en van de verschillen en overeenkomsten met haar geboortestad Kampen. Tot de zomer van 2028 is Margriet Vonno ambassadeur van Nederland in Canada.',
    '{{body}}',
    },
  },
  {
    name = 'Column Vogelgroep Kampen',
    edition = 'B',
    column = true,
    working_title = 'z - VOGELGROEP KAMPEN',
    text = {
      "Column Vogelgroep Kampen: {{title}}",
      "",
      "De Vogelgroep Kampen en Omstreken zet zich in voor het welzijn van de (water)vogels in Kampen. In De Brug reflecteert zij periodiek op wat er speelt rond vogels in en rondom Kampen.",
      "",
      "{{body}}",
    },
  },
  {
    name = 'Uit de Kunst',
    edition = 'B',
    column = true,
    working_title = 'z - UIT DE KUNST',
    text = {
      "Uit de Kunst",
      "",
      "Onze stad bruist van creativiteit. Sta eens stil bij al het moois dat je in onze hartelijke Hanzestad kunt zien, horen en proeven. In de rubriek Uit de Kunst tonen de organisatoren van de Inspiratieroute Kampen periodiek wat er allemaal te zien is. Deze week deelt {{naam}} {{onderwerp/toelichting}}.",
      "",
      "{{body}}",
    },
  },

 {
    name = 'Stadsdichter Berber Bouma',
    edition = 'B',
    working_title = 'z - STADSDICHTER',
    text = {
      "Stadsdichter Berber Bouma geeft woorden aan Kampen",
      "",
      "Een stadsdichter kijkt met een scherpe en vaak verrassende blik naar wat er speelt in de stad en de dorpen eromheen. Sinds de verkiezing van Bas Nijhof als eerste stadsdichter van Kampen in 2015 verschijnen in deze krant gedichten over actuele onderwerpen, grote en kleine momenten. Sinds februari 2026 vervult Berber Bouma het stadsdichterschap. De komende twee jaar verschijnen gedichten van haar hand in onze krant. Het gedicht van deze editie heet: {{titel gedicht}}.",
      "",
      "{{body}}",
    },
  },
  {
    name = 'Eregalerij kampioenen',
    edition = 'B',
    working_title = 'x - 1 EREGALERIJ',
    no_export = true,
    text = {
      "De Brug zet kampioenen in de eregalerij",
      "",
      "Deze zomer geeft De Brug regionale kampioenen opnieuw een plek in de eregalerij. Teams en individuele sporters uit Kampen, IJsselmuiden en omgeving die dit seizoen een titel behaalden, worden met hun kampioensfoto in het zonnetje gezet. Zo maken we samen zichtbaar hoeveel sportief succes er in de regio te vieren valt. Ook op deze pagina staan weer nieuwe kampioenen. Foto's en gegevens kunnen nog steeds worden gestuurd naar redactie.debrug@brugmedia.nl onder vermelding van 'Kampioenen 2026'.",
      "",
      "{{body}}",
    },
  },

  {
    name = 'Humor met een boodschap',
    edition = 'B',
    working_title = 'x - 1 HUMOR',
    column = true,
    image = 'humor.jpg',
    no_export = true,
    text = {
      'Humor met een Boodschap: {{titel}}',
      '',
      '*(door Marcel Kalter)*',
      '{{body}}',
    },
  },

  -- TIER 3 — wraps the article body; {{Title}} stays for you to fill
  {
    name = '112 nieuws',
    edition = 'B',
    no_export = true,
    text = {
      '{{prefix}} {{titel}}',
      '',
      '{{body}}',
      '',
      'Wij vinden zorgvuldige berichtgeving belangrijk en gaan zorgvuldig om met de privacy van betrokkenen. Zie je iets dat niet klopt of heb je aanvullende informatie? Mail het de redactie via redactie.debrug@brugmedia.nl.',
    },
  },

  {
    -- Dialectcolumn van "Appien Floep"; wordt bij import automatisch herkend aan
    -- de "disse stad"-uitdrukking + de ondertekening. Alleen een vaste kop en de
    -- tekst; geen intro-alinea. Print + web (x - 1).
    name = 'Leugenbankien',
    edition = 'B',
    id = 'leugenbankien',
    column = true,
    no_export = true,
    working_title = 'x - 1 LEUGENBANKIEN',
    normalize = normalize_leugenbankien,
    text = {
      'Leugenbankien',
      '',
      '{{body}}',
    },
  },

  -- ... paste your remaining rubrieken here, same shapes as above ...

  -- Ondernemen in Kampen en Raadspraat zijn dynamische templates: persoon,
  -- foto en bijschrift worden eerst gekozen. Hun menu-ingangen staan daarom
  -- in M.menu() en roepen de gespecialiseerde flows hieronder aan.
}

-- ============================================================
-- LOGIC — you should not need to edit this to add a template.
-- ============================================================

-- Scan a directory; return sorted list of entries of the given type ('file'/'directory').
local function scan_dir(path, filter_type)
  local handle = vim.uv.fs_scandir(path)
  if not handle then return {} end
  local entries = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then break end
    if not name:match('^%.') and (filter_type == nil or ftype == filter_type) then
      table.insert(entries, name)
    end
  end
  table.sort(entries)
  return entries
end

local function is_image(filename)
  return filename:match('%.[jJ][pP][eE]?[gG]$') or filename:match('%.[pP][nN][gG]$')
end

local function image_files(path)
  local images = {}
  for _, filename in ipairs(scan_dir(path, 'file')) do
    if is_image(filename) then table.insert(images, filename) end
  end
  return images
end

-- De core bewaart de expliciete fotokeuze; Lua presenteert alleen de opties.
local function with_rubric_photo(source, label, buf, done)
  local inbox = require('texttools_paths').photos()
  vim.fn.mkdir(inbox, 'p')
  local images = image_files(inbox)
  if #images == 0 then done({ path = source, source = 'standard' }); return true end
  local revision = require('buffer_revision').capture(buf)
  local choice = notifications.bind(buf, function()
    return require('user_dialog').confirm(
      label .. ': welke foto gebruiken?\n\nStandaardfoto: ' .. vim.fn.fnamemodify(source, ':t')
        .. '\nPubble Inbox: ' .. table.concat(images, ', '),
      '&Standaardfoto gebruiken\n&Foto uit Pubble Inbox gebruiken\n&Rubriek niet toepassen', 1, true)
  end)()
  if choice ~= 1 and choice ~= 2 then return false end
  local filename
  if choice == 2 then
    if #images == 1 then filename = images[1]
    else
      local index = notifications.bind(buf, function()
        return require('user_dialog').confirm('Welke Inboxfoto?', table.concat(images, '\n'), 1, true)
      end)()
      filename = images[index]
      if not filename then return false end
    end
  end
  if not require('buffer_revision').matches(buf, revision) then
    notifications.notify('Artikel gewijzigd tijdens de fotokeuze; kies de rubriek opnieuw.', vim.log.levels.WARN, { buf = buf })
    return false
  end
  local command = { require('texttools_commands').bin('python'), '-m', 'texttools.rubric_photo', '--standard-photo', source }
  if filename then vim.list_extend(command, { '--inbox-filename', filename }) end
  local input = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  notifications.system(command, { text = true, stdin = input }, function(result)
    notifications.schedule(function()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      if not require('buffer_revision').matches(buf, revision) then
        notifications.notify('Artikel gewijzigd tijdens fotovoorbereiding; niets toegepast.', vim.log.levels.WARN, { buf = buf })
        done(nil); return
      end
      local ok, photo = pcall(vim.json.decode, result.stdout or '', { luanil = { object = true, array = true } })
      if result.code ~= 0 or not ok or type(photo) ~= 'table' or photo.version ~= 1 then
        notifications.notify('Rubriekfoto niet voorbereid: ' .. (result.stderr or ''), vim.log.levels.ERROR, { buf = buf })
        done(nil); return
      end
      done(photo)
    end)
  end)
  return true
end

local function add_rubric_photo(fm, photo)
  if not photo.yaml_lines then return end
  local last = #fm
  while last > 1 and fm[last] ~= '---' do last = last - 1 end
  local media, at
  for index = 2, last - 1 do if fm[index] == 'media:' then media = index; break end end
  if media then
    at = media + 1
    while at < last and (fm[at]:match('^%s') or fm[at] == '') do at = at + 1 end
    local index = media + 1
    while index < at do
      if fm[index]:match('^  rubric_image:') then
        table.remove(fm, index); at = at - 1
        while index < at and fm[index]:match('^    ') do table.remove(fm, index); at = at - 1 end
      else index = index + 1 end
    end
  else
    at = last
    table.insert(fm, at, 'media:'); at = at + 1
    for _, key in ipairs({ 'caption', 'credit' }) do
      if photo[key] then table.insert(fm, at, '  ' .. key .. ': ' .. vim.json.encode(photo[key])); at = at + 1 end
    end
  end
  for _, line in ipairs(photo.yaml_lines) do table.insert(fm, at, line); at = at + 1 end
end

-- Strip YAML frontmatter (--- … ---) uit een tabel van regels.
local function strip_frontmatter(lines)
  if lines[1] ~= '---' then return lines end
  for i = 2, #lines do
    if lines[i] == '---' then
      local result = {}
      for j = i + 1, #lines do table.insert(result, lines[j]) end
      return result
    end
  end
  return lines
end

local function visible_frontmatter(lines)
  if lines[1] ~= '---' then return {} end
  local result = {}
  for i, line in ipairs(lines) do
    table.insert(result, line)
    if i > 1 and line == '---' then return result end
  end
  return {}
end

-- Voeg vaste krantmetadata toe zonder eventuele al aanwezige AI-/Pubblevelden
-- uit de frontmatter te verwijderen. Op dit moment gebruikt Kamper Kiek dit
-- voor dezelfde z-werktitelconventie als de andere vaste rubrieken.
local function upsert_newspaper_frontmatter(frontmatter, working_title, priority)
  if not working_title then return frontmatter end
  if #frontmatter == 0 then
    return {
      '---',
      'newspaper:',
      '  working_title: "' .. working_title .. '"',
      '  priority: ' .. tostring(priority or 1),
      '---',
    }
  end

  local result = vim.deepcopy(frontmatter)
  local newspaper_index
  local section_end = #result
  for index = 2, #result - 1 do
    if result[index]:match('^newspaper:%s*$') then
      newspaper_index = index
      break
    end
  end

  if not newspaper_index then
    table.insert(result, #result, 'newspaper:')
    table.insert(result, #result, '  working_title: "' .. working_title .. '"')
    table.insert(result, #result, '  priority: ' .. tostring(priority or 1))
    return result
  end

  for index = newspaper_index + 1, #result - 1 do
    if result[index]:match('^%S') then
      section_end = index
      break
    end
  end

  local found_title = false
  local found_priority = false
  for index = newspaper_index + 1, section_end - 1 do
    if result[index]:match('^%s+working_title:%s*') then
      result[index] = '  working_title: "' .. working_title .. '"'
      found_title = true
    elseif result[index]:match('^%s+priority:%s*') then
      result[index] = '  priority: ' .. tostring(priority or 1)
      found_priority = true
    end
  end
  if not found_priority then
    table.insert(result, section_end, '  priority: ' .. tostring(priority or 1))
  end
  if not found_title then
    table.insert(result, newspaper_index + 1, '  working_title: "' .. working_title .. '"')
  end
  return result
end

-- Lees één veld uit het `newspaper:`-blok van de frontmatter (bv. `keyword`,
-- `planning_date`); nil als het ontbreekt of leeg/null is.
local function read_newspaper_field(frontmatter, key)
  if type(frontmatter) ~= 'table' then return nil end
  local in_newspaper = false
  for _, line in ipairs(frontmatter) do
    if line:match('^newspaper:%s*$') then
      in_newspaper = true
    elseif in_newspaper and line:match('^%S') then
      break -- volgend top-level blok of sluit-delimiter
    elseif in_newspaper then
      local value = line:match('^%s+' .. key .. ':%s*(.-)%s*$')
      if value then
        value = value:gsub('^"(.*)"$', '%1'):gsub("^'(.*)'$", '%1')
        if value == '' or value == 'null' then return nil end
        return value
      end
    end
  end
  return nil
end

-- Vaste-titel-rubrieken krijgen een AI-trefwoord + aanleverdatum achter de
-- werktitel, zodat twee columns van dezelfde rubriek die kort na elkaar
-- binnenkomen niet dezelfde werktitel krijgen. Trefwoord en datum komen uit de
-- gedeelde metadata-stap (newspaper.keyword / newspaper.planning_date). De
-- aanwezigheid van planning_date is het signaal dat die stap gedraaid heeft;
-- zonder dat (bv. een kale buffer) blijft de werktitel ongewijzigd.
local function with_rubriek_disambiguator(working_title, frontmatter)
  if type(working_title) ~= 'string' then return working_title end
  local date = read_newspaper_field(frontmatter, 'planning_date')
  if not date then return working_title end
  -- Alleen titelweergave; planning_date blijft ISO voor de gedeelde kern.
  local year, month, day = date:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)$')
  if year then date = day .. '-' .. month .. '-' .. year:sub(3) end
  local keyword = read_newspaper_field(frontmatter, 'keyword')
  local suffix = keyword and (keyword .. ' ' .. date) or date
  return working_title .. ' ' .. suffix
end

-- Splits een zichtbare pv-buffer in beschermd tagblok en artikeltekst. Oude
-- buffers zonder marker blijven als artikeltekst leesbaar; iedere template
-- bouwt bij terugschrijven vervolgens wél de nieuwe markerstructuur.
local function split_visible_article(lines)
  local content = strip_frontmatter(lines)
  for marker_index, line in ipairs(content) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      local header, article = {}, {}
      for i = 1, marker_index - 1 do
        if vim.trim(content[i]) ~= '' then table.insert(header, content[i]) end
      end
      local i = marker_index + 1
      while i <= #content and vim.trim(content[i]) == '' do i = i + 1 end
      for j = i, #content do table.insert(article, content[j]) end
      return header, article
    end
  end
  return {}, content
end

-- Vaste rubrieken mogen een standaardeditie invullen, maar een zichtbare
-- handmatige e:/editie:-keuze blijft altijd leidend.
local function with_default_edition(header, edition)
  local original = vim.deepcopy(header or {})
  if type(edition) ~= 'string' or vim.trim(edition) == '' then return original end
  local function edition_value(line)
    local key, value = vim.trim(line):match('^([%a][%a%d_]*)%s*:%s*(.*)$')
    key = (key or ''):lower()
    if key == 'e' or key == 'editie' then return vim.trim(value) end
  end
  local function suggestion_only_confirms_default(value)
    if not value:find('SUGGESTIE', 1, true) then return false end
    local chosen = vim.trim((value:match('^(.-)SUGGESTIE') or ''):gsub(',%s*$', ''))
    local normalize = function(raw)
      local codes = {}
      for code in raw:gmatch('[%a]+') do codes[#codes + 1] = code:upper() end
      table.sort(codes)
      return table.concat(codes, ',')
    end
    return chosen == '' or normalize(chosen) == normalize(edition)
  end
  -- An empty import placeholder is not a manual destination choice.
  local discard_suggestion = false
  for _, line in ipairs(original) do
    local value = edition_value(line)
    if value and value ~= '' then
      if suggestion_only_confirms_default(value) then
        discard_suggestion = true
      else
        return original
      end
    end
  end
  local result, filled = {}, false
  for _, line in ipairs(original) do
    if edition_value(line) ~= nil then
      if not filled then
        local field = vim.trim(line):match('^([%a][%a%d_]*%s*:)')
        result[#result + 1], filled = field .. ' ' .. vim.trim(edition), true
      end
    elseif discard_suggestion and vim.trim(line):lower():match('^suggestiereden%s*:') then
      -- Een vaste rubriek heeft al een definitieve bestemming; een automatisch
      -- plaatsnaamalternatief hoort daar niet als open keuze bij te blijven.
    else result[#result + 1] = line end
  end
  if not filled then
    local index = 1
    for position, line in ipairs(result) do
      if line:lower():match('^%s*fotocode%s*:') then index = position + 1; break end
    end
    table.insert(result, index, 'e: ' .. vim.trim(edition))
  end
  return result
end

local function append_visible_article(out, header, article)
  for _, line in ipairs(header) do table.insert(out, line) end
  if #header > 0 then table.insert(out, '') end
  table.insert(out, ARTICLE_BOUNDARY)
  table.insert(out, '')
  for _, line in ipairs(article) do table.insert(out, line) end
end

local function has_media_credit(frontmatter)
  local in_media = false
  for _, line in ipairs(frontmatter or {}) do
    if line:match('^media:%s*$') then
      in_media = true
    elseif in_media and line:match('^%S') then
      break
    elseif in_media then
      local value = line:match('^%s+credit:%s*(.-)%s*$')
      if value then
        value = value:gsub('^"(.*)"$', '%1'):gsub("^'(.*)'$", '%1')
        local normalized = value:lower()
        return value ~= '' and normalized ~= 'null' and normalized ~= '~'
      end
    end
  end
  return false
end

local function has_global_credit_control(header)
  for _, line in ipairs(header or {}) do
    local key = (vim.trim(line):match('^([%a][%a%d_]*)%s*:') or ''):lower()
    if key == 'c' or key == 'c1'
        or key == 'foto' or key == 'foto1'
        or key == 'fotograaf' or key == 'fotograaf1'
        or key == 'credit' or key == 'credit1' then
      return true
    end
  end
  return false
end

local function has_112_control(header)
  for _, line in ipairs(header or {}) do
    local key, value = vim.trim(line):match('^([%a][%a%d_]*)%s*:%s*(.-)%s*$')
    key = key and key:lower() or ''
    if (key == 'rubriek' or key == 'r') and value and value:lower() == '112' then
      return true
    end
  end
  return false
end

local function explicit_edition_codes(header)
  local result = {}
  for _, line in ipairs(header or {}) do
    local key, value = vim.trim(line):match('^([%a][%a%d_]*)%s*:%s*(.-)%s*$')
    key = key and key:lower() or ''
    if key == 'e' or key == 'editie' then
      for token in (value .. ','):gmatch('(.-),') do
        local cleaned = vim.trim(token)
        if cleaned:lower() == 'suggestie' then break end
        local code = cleaned:upper()
        if editions.by_code(code) then table.insert(result, code) end
      end
      break
    end
  end
  return result
end

--- Toon configureerbare fotografen als twee bewuste c:-keuzes.
---
--- De dubbele regels zijn expres tijdelijk ongeldig: de centrale artikelparser
--- weigert verzending totdat de redacteur met `dd` precies één keuze overlaat.
--- Een bestaande zichtbare of opgeslagen credit wordt nooit overschreven.
function M.ensure_112_photo_credit_candidates(target_buf, edition_codes)
  local buf = target_buf or vim.api.nvim_get_current_buf()
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  if not vim.api.nvim_buf_is_valid(buf) then return false end

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if not vim.tbl_contains(lines, ARTICLE_BOUNDARY) then return false end
  local frontmatter = visible_frontmatter(lines)
  local header, article = split_visible_article(lines)
  if not has_112_control(header)
      or has_global_credit_control(header)
      or has_media_credit(frontmatter) then
    return false
  end

  local codes = type(edition_codes) == 'table'
      and edition_codes or explicit_edition_codes(header)
  local suggestions = editions.photo_credit_suggestions(codes, '112')
  if #suggestions == 0 then return false end

  local updated_header = {}
  for _, name in ipairs(suggestions) do
    table.insert(updated_header, 'c: ' .. name)
  end
  for _, line in ipairs(header) do table.insert(updated_header, line) end

  local updated = {}
  for _, line in ipairs(frontmatter) do table.insert(updated, line) end
  if #frontmatter > 0 then table.insert(updated, '') end
  append_visible_article(updated, updated_header, article)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, updated)
  return true
end

-- Bepaal de 112-kop via dezelfde centrale plaatsentabel die pubble-send voor
-- verspreidingsgebieden gebruikt. Alleen deze template start het lokale
-- hulpproces; bij geen bekende stad/plaats blijft de veilige prefix `112:`.
local function detect_112_prefix(lines)
  local pubble_places = texttools_commands.bin('pubble-places')
  local result = notifications.system(
    { pubble_places, '--json' },
    { text = true, stdin = table.concat(lines, '\n') }
  ):wait()

  if result.code == 0 then
    local ok, data = pcall(vim.fn.json_decode, result.stdout or '')
    if ok and type(data) == 'table' and type(data.primary_place) == 'string'
        and vim.trim(data.primary_place) ~= '' then
      return '112 ' .. vim.fn.toupper(vim.trim(data.primary_place)) .. ':'
    end
  end
  return '112:'
end

-- Weeknummer voor de aankomende krant: maandag = huidige week, anders volgende week.
local function publication_week()
  local weekday = tonumber(os.date('%u'))
  local ref_time = weekday == 1 and os.time() or (os.time() + 7 * 24 * 3600)
  return os.date('%V', ref_time)
end

local function export_directory(week, section)
  local command = {
    texttools_commands.bin('python'), '-m', 'texttools.layout_directory',
    '--desktop', M.config.desktop, '--alternate', M.config.brug,
    '--default-name', week .. '_' .. section,
  }
  for _, suffix in ipairs(M.config.export_folders[section]) do
    vim.list_extend(command, { '--name', week .. suffix })
  end
  local result = vim.fn.system(command)
  if vim.v.shell_error ~= 0 then
    error('Vormgevingsmap kiezen mislukt: ' .. vim.trim(result))
  end
  return vim.trim(result)
end

local function template_values(content, vars)
  local values = vim.deepcopy(vars or {})
  local title_index
  for index, line in ipairs(content or {}) do
    if vim.trim(line) ~= '' then
      title_index = index
      break
    end
  end

  if title_index then
    local title = vim.trim(content[title_index])
    if not values.titel then values.titel = title end
    if not values.title then values.title = title end
  end

  if values.body == nil then
    local body = {}
    local started = false
    for index = (title_index or 0) + 1, #(content or {}) do
      if started or vim.trim(content[index]) ~= '' then
        started = true
        table.insert(body, content[index])
      end
    end
    values.body = table.concat(body, '\n')
  end
  return values
end

local function render_template(template, content, vars)
  local values = template_values(content, vars)
  local result = {}
  for _, line in ipairs(template) do
    if line:match('^%s*{{body}}%s*$') then
      if values.body ~= '' then
        for _, body_line in ipairs(vim.split(values.body, '\n', { plain = true })) do
          table.insert(result, body_line)
        end
      end
    else
      local substituted = (line:gsub('{{(.-)}}', function(key)
        key = vim.trim(key)
        return values[key] or ('{{' .. key .. '}}')
      end))
      table.insert(result, substituted)
    end
  end
  return result
end

local function prepare_layout_export(buf, options)
  options.template = true
  local plan, error_message = layout_export.prepare(buf, options)
  if not plan then
    notifications.notify(error_message, vim.log.levels.ERROR)
    return nil
  end
  return plan
end

-- De kern levert categorie en bestandsnaam; de client gebruikt dezelfde
-- weekmap als de templates en exporteert pas na succesvolle publicatie.
function M.ensure_category_export(buf, spec)
  if type(spec) ~= 'table' or layout_export.pending(buf) then return true end
  if not M.config.export_folders[spec.section] then
    return false, 'Onbekende vormgevingsmap voor deze rubriek.'
  end
  local ok, directory = pcall(export_directory, publication_week(), spec.section)
  if not ok then return false, tostring(directory) end
  local txt_name = spec.txt_name
  if spec.has_photo and txt_name:sub(-4):lower() == '.txt' and not txt_name:match('FOTO%.txt$') then
    txt_name = txt_name:sub(1, -5) .. 'FOTO.txt'
  end
  local plan, err = layout_export.prepare(buf, {
    dir = directory, txt_name = txt_name, label = spec.label, template = false,
  })
  return plan ~= nil, err
end

local function copy_to_inbox(source, destination)
  local ok, error_message = vim.uv.fs_copyfile(source, destination)
  if not ok then
    notifications.notify('Foto kopiëren naar Pubble-foto mislukt: ' .. (error_message or source), vim.log.levels.ERROR)
    return false
  end
  return true
end

-- Bijschrift-vorm van de partijnaam: raadsfracties heten "de <partij>-fractie",
-- maar eenmansfracties/groepen zijn geen fractie en houden hun eigen naam.
local NIET_FRACTIE = {
  ['Hart voor Kampen'] = true,
  ['Groep Azer-Zwitser'] = true,
  ['Lid Schmidt-Blokzijl'] = true,
}

local function partij_in_bijschrift(party)
  if NIET_FRACTIE[party] then return party end
  return 'de ' .. party .. '-fractie'
end

-- Importkeuzes gebruiken de verplichte native overlay met nummerkeuzes.
-- De headless inputlist-fallback behoudt de bestaande testinterface.
M._choose_detected_person = function(items, prompt)
  local menu = { prompt }
  for i, item in ipairs(items) do
    menu[#menu + 1] = string.format('%d. %s', i, item)
  end
  local index = require('user_dialog').inputlist(menu)
  if type(index) ~= 'number' or index < 1 or index > #items then return nil end
  return items[index]
end

local function choose_person(items, prompt, context, preferred, callback)
  -- Bij import: een betrouwbaar vooraf gedetecteerde keuze (bijv. partij uit de
  -- byline) wordt automatisch genomen, anders het genummerde importmenu.
  -- Handmatig (<leader>kt, geen context) blijft altijd het volledige keuzemenu:
  -- dat is de override/terugdraai-route als de detectie niet klopt.
  if context then
    if preferred and vim.tbl_contains(items, preferred) then
      callback(preferred)
    else
      callback(M._choose_detected_person(items, prompt))
    end
  else
    vim.ui.select(items, { prompt = prompt, searchable = true }, callback)
  end
end

-- Initialen van een partijnaam (eerste letter van elk woorddeel, ook over
-- koppeltekens): "Forum voor Democratie" → "FVD", "Hart voor Kampen" → "HVK",
-- "Groep Azer-Zwitser" → "GAZ", "Lid Schmidt-Blokzijl" → "LSB".
local function _party_initials(name)
  local letters = {}
  for part in tostring(name):gmatch('[%aÀ-ÿ]+') do
    letters[#letters + 1] = part:sub(1, 1):upper()
  end
  return table.concat(letters)
end

-- Detecteer de partij van de auteur uit de byline (alleen de "door … (Partij)"-
-- regel, niet losse vermeldingen in de tekst). Matcht op exacte naam of op
-- initialen; alleen bij precies één treffer wordt er voorgeselecteerd.
M._detect_party = function(parties, text)
  local byline
  for line in tostring(text or ''):gmatch('[^\n]+') do
    if line:lower():find('door%s') and line:find('%b()') then byline = line; break end
  end
  if not byline then return nil end
  local inside = byline:match('%(([^)]+)%)')
  if not inside then return nil end

  local tokens = { vim.trim(inside) }
  for word in inside:gmatch('[%wÀ-ÿ%-]+') do tokens[#tokens + 1] = word end

  local hits = {}
  for _, party in ipairs(parties) do
    local name = party:lower()
    local initials = _party_initials(party):lower()
    for _, token in ipairs(tokens) do
      local t = token:lower():gsub('%.', '')
      if t ~= '' and (t == name or t == initials) then
        hits[party] = true
        break
      end
    end
  end

  local matched = vim.tbl_keys(hits)
  if #matched == 1 then return matched[1] end
  return nil
end

local function selection_is_current(buf, tick)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
    notifications.notify('Artikel gewijzigd tijdens persoonskeuze; template niet toegepast. Kies het template opnieuw via <leader>kt.', vim.log.levels.WARN)
    return false
  end
  return true
end

--- Leg vast dat deze buffer uit een rubriektemplate komt.
---
--- Zulke kopij is bewust aangeleverd: een column, een raadspraat, een Kamper
--- Kiek. De importwaarborg vergelijkt de tekst met wat er bij import binnenkwam
--- en klaagt als die nauwelijks afwijkt. Bij templatekopij zegt dat niets: de
--- tekst hóórt te zijn wat de auteur aanleverde.
local function mark_template_applied(target_buf, name, done)
  local buf = target_buf or vim.api.nvim_get_current_buf()
  if buf == 0 then buf = vim.api.nvim_get_current_buf() end
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.b[buf].krant_template = name
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local request = {}
  vim.b[buf]._rubric_dateline_pending = true
  -- Request identity is local UI state only; the Python action owns the rule.
  M._dateline_requests = M._dateline_requests or {}
  M._dateline_requests[buf] = request
  local input = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  local settled = false
  local function settle(result)
    if settled then return end
    settled = true
    if not vim.api.nvim_buf_is_valid(buf) then
      if M._dateline_requests[buf] == request then M._dateline_requests[buf] = nil end
      return
    end
    if M._dateline_requests[buf] ~= request then return end
    M._dateline_requests[buf] = nil
    vim.b[buf]._rubric_dateline_pending = nil
    local ok, data = pcall(vim.json.decode, result.stdout or '')
    if result.code ~= 0 or not ok or type(data) ~= 'table'
        or data.version ~= 1 or type(data.markdown) ~= 'string'
        or type(data.removed_count) ~= 'number' then
      notifications.notify('Datelinecontrole voor de rubriek mislukt; controleer de plaatsaanduiding.', vim.log.levels.ERROR)
      if done then done(false) end
      return
    end
    if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      if data.removed_count > 0 then
        notifications.notify('Artikel gewijzigd tijdens datelinecontrole; verwijder de plaatsaanduiding handmatig.', vim.log.levels.WARN)
      end
      if done then done(false) end
      return
    end
    if data.markdown ~= input then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(data.markdown, '\n', { plain = true }))
    end
    notifications.workflow('Rubriekvorm toegepast: ' .. name
      .. '. Kop en vaste rubriekgegevens ingesteld.'
      .. (data.removed_count > 0 and ' Plaatsaanduiding verwijderd.' or ''),
      vim.log.levels.INFO, { buf = buf, kind = 'success', inline = true,
        notice_key = 'rubric-form', resolved = true })
    if done then done(true) end
  end
  local started = pcall(notifications.system,
    { texttools_commands.bin('article-dateline'), '--rubric-template', name },
    { text = true, stdin = input, texttools_activity = { await_result = true } }, function(result)
      local scope = notifications.task_scope()
      notifications.schedule(function()
        local ok, err = pcall(settle, result)
        notifications.task_result(ok and 'silent' or 'failed', scope)
        if not ok then error(err, 0) end
      end)
    end)
  if not started then notifications.schedule(function() settle({ code = 1 }) end) end
end
M._mark_template_applied = mark_template_applied

function M.raadspraat_menu(target_buf, context, done)
  local started = false
  target_buf = target_buf or vim.api.nvim_get_current_buf()
  local tick = vim.api.nvim_buf_get_changedtick(target_buf)
  local base = M.config.photo_root .. '/raadspraat'
  local parties = scan_dir(base, 'directory')
  if #parties == 0 then
    notifications.notify('Geen partijmappen gevonden in ' .. base, vim.log.levels.WARN)
    return
  end

  local byline_text = table.concat(vim.api.nvim_buf_get_lines(target_buf, 0, 40, false), '\n')
  local preferred_party = M._detect_party(parties, byline_text)
    or (context and context.photo and vim.fn.fnamemodify(context.photo, ':h:t'))
  choose_person(parties, 'Partij:', context, preferred_party, function(party)
    if not party then return end

    local party_dir = base .. '/' .. party
    local photos = image_files(party_dir)

    if #photos == 0 then
      notifications.notify("Geen foto's gevonden voor " .. party, vim.log.levels.WARN)
      return
    end

    choose_person(photos, 'Persoon (' .. party .. '):', context, context and context.photo and vim.fn.fnamemodify(context.photo, ':t'), function(photo_file)
      if not photo_file or not selection_is_current(target_buf, tick) then return end

      local naam = vim.fn.fnamemodify(photo_file, ':r')
      local photo_src = party_dir .. '/' .. photo_file
      local inbox = require('texttools_paths').photos()
      local choosing = with_rubric_photo(photo_src, 'Raadspraat', target_buf, function(chosen)
      if not chosen then if done then done(false) end; return end
      photo_src = chosen.path


      local bijschrift = 'Deze editie van Raadspraat is geschreven door ' .. naam .. ' van ' .. partij_in_bijschrift(party) .. '.'
      local working_title = 'z - RAADSPRAAT ' .. party .. ' ' .. naam

      -- Minimal frontmatter stub — articlemeta preserves working_title and caption if set.
      local fm_lines = {
        '---',
        'newspaper:',
        '  working_title: "' .. working_title .. '"',
        '  priority: 1',
        'media:',
        '  caption: ' .. vim.json.encode(chosen.caption or bijschrift),
        '---',
        '',
      }

      add_rubric_photo(fm_lines, chosen, true)

      -- Template ({{body}} seam: existing buffer content stays in between)
      local template = {
        'Raadspraat ' .. party .. ': {{title}}',
        '',
        '{{body}}',
        '',
        'Wilt u reageren op deze column van ' .. naam .. '? Stuur dan een reactie naar '
          .. 'redactie.debrug@brugmedia.nl met als onderwerp: Reactie Raadspraat ' .. party
          .. '. De interessantste vragen leggen wij voor aan de partij. Uw inzending en de '
          .. 'reactie van de partij publiceren we op [www.brugnieuws.nl](https://www.brugnieuws.nl) '
          .. 'of in de volgende krant.',
      }

      local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
      local existing_header, article_lines = split_visible_article(buf_lines)
      if context and context.normalized_body then article_lines = vim.split(context.normalized_body, '\n', { plain = true }) end
      local new_lines = {}
      for _, l in ipairs(fm_lines) do table.insert(new_lines, l) end
      local article = render_template(template, article_lines)
      local header = with_default_edition(existing_header, 'B')
      -- Het zichtbare bijschrift hoort bij de fotogegevens, boven de grens.
      -- Vervang een oud algemeen bijschrift door dat van de gekozen auteur.
      for index = #header, 1, -1 do
        local key = header[index]:match('^%s*([%a%d_]+)%s*:')
        key = key and key:lower()
        if key == 'b' or key == 'bijschrift' or key == 'fotobijschrift' then
          table.remove(header, index)
        end
      end
      table.insert(header, 'b: ' .. bijschrift)
      append_visible_article(new_lines, header, article)

      require('article_notices').replace_content(target_buf, new_lines)
      started = true
      local prepared = false
      mark_template_applied(target_buf, 'Raadspraat', function(success)
        if done then done(success and prepared) end
      end)

      local week_prefix = publication_week()

      -- Foto's worden nu voorbereid; de actuele tekst wordt pas na een
      -- succesvolle <leader>aw door layout_export geschreven.
      local gn_dir = export_directory(week_prefix, 'gemeentenieuws')
      local photo_ext = photo_src:match('%.([^%.]+)$') or 'jpg'

      -- Zet de partij in de exportnaam. Anders krijgt elke raadspraat dezelfde
      -- vaste naam (1.raadspraatFOTO.txt) en overschrijft een tweede raadspraat
      -- in dezelfde week de eerste. De partij maakt de naam per aflevering uniek.
      -- Niet-alfanumerieke tekens (spaties, koppeltekens) worden underscores,
      -- net als bij "ondernemen_in_kampen".
      local party_slug = party:gsub('[^%w]+', '_'):gsub('^_+', ''):gsub('_+$', '')
      local export_base = '1.raadspraat_' .. party_slug .. 'FOTO'

      -- Copy photo to Pubble Inbox dropzone so <leader>aw picks it up automatically.
      if not chosen.state and not copy_to_inbox(photo_src, inbox .. '/' .. photo_file) then return end
      if not prepare_layout_export(target_buf, {
        dir = gn_dir,
        txt_name = export_base .. '.txt',
        img_name = export_base .. '.' .. photo_ext,
        photo_src = photo_src,
        label = 'Raadspraat',
      }) then return end

      prepared = true
      notifications.workflow(
        'Raadspraat: ' .. naam .. ' (' .. party .. ')\n'
        .. '→ ' .. gn_dir .. '\n'
        .. 'Gekozen foto: ' .. vim.fn.fnamemodify(photo_src, ':t') .. '\n'
        .. 'Tekst wordt na succesvolle <leader>aw definitief weggeschreven.',
        vim.log.levels.INFO,
        { annote = 'Rubriek', ttl = 12 }
      )
      end)
      if choosing then started = true end
    end)
  end)
  return started
end

-- Copy an image into the folder of the article you're editing (the staging
-- folder), so it travels with the text to the CMS later.
local function copy_to_staging(src)
  local dir = vim.fn.expand('%:p:h')
  if dir == '' then
    notifications.notify('Save the article first so there is a folder to copy into.', vim.log.levels.WARN)
    return
  end
  local dst = dir .. '/' .. vim.fn.fnamemodify(src, ':t')
  if vim.uv.fs_copyfile(src, dst) then
    notifications.workflow(
      'Afbeelding gekopieerd: ' .. vim.fn.fnamemodify(dst, ':t'),
      nil,
      { annote = 'Rubriek' }
    )
  else
    notifications.notify('Could not copy image: ' .. src, vim.log.levels.ERROR)
  end
end

-- Parse personen.md: blocks separated by blank lines, each with key: value lines.
-- Returns a table keyed by lowercase naam.
--
-- Het bestand staat in de fotomap (iCloud), niet in git. Twee dingen om te
-- weten als je een `functie:` schrijft, want die belandt via het bijschrift in
-- de YAML-frontmatter als  caption: "<tekst>"  :
--
--   \n   wordt een échte regelovergang. YAML leest dat als escape binnen
--        dubbele aanhalingstekens. Ziet eruit als een tikfout, is het niet —
--        Jenneke Palland heeft er bewust een. (Een schuine streep, /n, doet
--        niks en wordt letterlijk afgedrukt.)
--   "    breekt de frontmatter. De regel wordt hieronder simpel aan elkaar
--        geplakt, dus een dubbel aanhalingsteken sluit de caption te vroeg.
--        Gebruik ze niet in een functieomschrijving.
--
-- De `naam:` wordt letterlijk in het bijschrift overgenomen: schrijf hem dus
-- met hoofdletters, ook al is de sleutel case-insensitief.
local function parse_personen_md(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return {} end
  local result = {}
  local current = {}
  local function flush()
    if current.naam then
      result[current.naam:lower()] = current
    end
    current = {}
  end
  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    if trimmed == '' then
      flush()
    else
      local k, v = trimmed:match('^([%a_]+)%s*:%s*(.+)$')
      if k and v then current[k:lower()] = vim.trim(v) end
    end
  end
  flush()
  return result
end

function M.ondernemen_menu(target_buf, context, done)
  local started = false
  target_buf = target_buf or vim.api.nvim_get_current_buf()
  local tick = vim.api.nvim_buf_get_changedtick(target_buf)
  local base = M.config.photo_root .. '/ondernemen_in_kampen'
  local photos = image_files(base)
  if #photos == 0 then
    notifications.notify('Geen foto\'s gevonden in ' .. base, vim.log.levels.WARN)
    return
  end

  local personen = parse_personen_md(base .. '/personen.md')

  choose_person(photos, 'Ondernemen in Kampen — persoon:', context, context and context.photo and vim.fn.fnamemodify(context.photo, ':t'), function(photo_file)
    if not photo_file or not selection_is_current(target_buf, tick) then return end

    local naam_raw = vim.fn.fnamemodify(photo_file, ':r')  -- bestandsnaam zonder extensie
    local photo_src = base .. '/' .. photo_file
    local choosing = with_rubric_photo(photo_src, 'Ondernemen in Kampen', target_buf, function(chosen)
    if not chosen then if done then done(false) end; return end
    photo_src = chosen.path
    local photo_ext = photo_src:match('%.([^%.]+)$') or 'jpg'

    -- Opzoeken in personen.md (case-insensitief)
    local info = personen[naam_raw:lower()] or {}
    local naam     = info.naam or naam_raw
    local functie  = info.functie or ''
    local fotograaf = chosen.source == 'standard' and (info.fotograaf or '') or (chosen.credit or '')

    -- Zorg dat functie eindigt met een punt
    if functie ~= '' and not functie:match('%.$') then functie = functie .. '.' end

    local bijschrift = 'Deze editie van Ondernemen in Kampen is geschreven door ' .. naam .. ', ' .. functie
    local working_title = 'z - OIK ' .. naam

    local fm_lines = {
      '---',
      'newspaper:',
      '  working_title: "' .. working_title .. '"',
      '  priority: 1',
      'media:',
      '  caption: ' .. vim.json.encode(chosen.caption or bijschrift),
    }
    if fotograaf ~= '' then
      table.insert(fm_lines, '  credit: ' .. vim.json.encode(fotograaf))
    end
    table.insert(fm_lines, '---')
    table.insert(fm_lines, '')

    -- Template
    local template = {
      'Column Ondernemen in Kampen: {{titel}}',
      '',
      '{{body}}',
      '',
      'Wilt u reageren op deze column van ' .. naam .. '? Stuur dan een reactie naar '
        .. 'redactie.debrug@brugmedia.nl met als onderwerp Reactie Ondernemen in Kampen '
        .. naam .. '. De interessantste vragen leggen wij voor. Uw inzending en de reactie '
        .. 'publiceren we op [www.brugnieuws.nl](https://www.brugnieuws.nl) of eventueel in de volgende krant.',
    }

    -- Waarschuw als er al foto's in de inbox staan (voorkomt verwarring met oude foto's).
    local inbox = require('texttools_paths').photos()
    add_rubric_photo(fm_lines, chosen, true)

    local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
    local existing_header, article_lines = split_visible_article(buf_lines)
    if context and context.normalized_body then article_lines = vim.split(context.normalized_body, '\n', { plain = true }) end
    local new_lines = {}
    for _, l in ipairs(fm_lines) do table.insert(new_lines, l) end
    local article = render_template(template, article_lines)
    append_visible_article(new_lines, with_default_edition(existing_header, 'B'), article)
    require('article_notices').replace_content(target_buf, new_lines)
    started = true
    local prepared = false
    mark_template_applied(target_buf, 'Ondernemen in Kampen', function(success)
      if done then done(success and prepared) end
    end)

    -- Kopieer foto naar Pubble Inbox.
    if not chosen.state and not copy_to_inbox(photo_src, inbox .. '/' .. photo_file) then return end

    -- Sla exportinfo op in buffervariabele; het txt-bestand wordt geschreven bij <leader>aw
    -- zodat de volledig ingevulde buffer (inclusief columntekst) wordt geëxporteerd.
    local week_prefix = publication_week()
    local gn_dir = export_directory(week_prefix, 'ondernemen_in_kampen')
    if not prepare_layout_export(target_buf, {
      dir = gn_dir,
      txt_name = '1.ondernemen_in_kampenFOTO.txt',
      img_name = '1.ondernemen_in_kampenFOTO.' .. photo_ext,
      photo_src = photo_src,
      label = 'Ondernemen in Kampen',
    }) then return end

    prepared = true
    notifications.workflow(
      'Ondernemen in Kampen: ' .. naam .. '\n'
      .. 'Gekozen foto: ' .. vim.fn.fnamemodify(photo_src, ':t') .. '\n'
      .. '→ ' .. gn_dir .. '\n'
      .. 'Tekst wordt na succesvolle <leader>aw definitief weggeschreven.',
      vim.log.levels.INFO,
      { annote = 'Rubriek', ttl = 12 }
    )
    end)
    if choosing then started = true end
  end)
  return started
end

local function apply(t, vars, target_buf, done)
  vars = vars or {}
  target_buf = target_buf or 0
  if target_buf == 0 then target_buf = vim.api.nvim_get_current_buf() end

  if t.image and not vars._rubric_photo then
    return with_rubric_photo(M.config.stock_images .. '/' .. t.image, t.name, target_buf, function(chosen)
      if not chosen then if done then done(false) end; return end
      vars._rubric_photo = chosen
      apply(t, vars, target_buf, done)
    end)
  end
  local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local existing_fm = visible_frontmatter(buf_lines)
  local existing_header, content = split_visible_article(buf_lines)
  if vars.source_body then content = vim.split(vars.source_body, '\n', { plain = true }) end
  -- Templategebonden opschoning van de aangeleverde tekst (bv. Leugenbankien:
  -- de punt na de openingszin weg) vóór de titel/body-substitutie.
  if type(t.normalize) == 'function' then content = t.normalize(content) end
  existing_header = with_default_edition(
    existing_header,
    t.edition or (t.column and 'B' or nil)
  )

  local resolved_working_title = with_rubriek_disambiguator(t.working_title, existing_fm)
  existing_fm = upsert_newspaper_frontmatter(existing_fm, resolved_working_title, 1)
  if vars._rubric_photo then add_rubric_photo(existing_fm, vars._rubric_photo) end

  if t.name == '112 nieuws' and not vars.prefix then
    vars.prefix = detect_112_prefix(content)
  end

  -- Alle templates gebruiken dezelfde titel/body-substitutie. Zowel
  -- {{titel}} als het historische {{title}} krijgen de bestaande kop.
  local result = render_template(t.text, content, vars)

  if t.image and not vars._rubric_photo.state then
    copy_to_staging(M.config.stock_images .. '/' .. t.image)
  end

  -- Rubriek templates krijgen priority 1 (vaste rubriek = moet mee), behalve
  -- 112-berichten: die krijgen priority 2 (mag mee). De prio zit zowel in de
  -- werktitel (week - prio titel) als in newspaper.priority; beide komen uit
  -- deze inline `prio:`-regel die pubble-send verderop toepast.
  -- Columns krijgen daarnaast rubriek: column, zodat pubble-send op de
  -- website de column-slotregel eronder zet ("Wil je reageren op deze
  -- column?") i.p.v. de gewone nieuwsregel. Zie web_closing.py.
  local is_112 = t.name == '112 nieuws'
  -- Map-export-rubrieken (werktitel begint met `z `) lopen buiten de
  -- krantweekplanning en krijgen daarom geen prio in de werktitel: dan geen
  -- prio-controlregel, zodat articlemeta de prio-loze `z - NAAM`-titel behoudt.
  local is_map_export = type(t.working_title) == 'string'
    and t.working_title:match('^z%s')
  local control = {}
  if not is_map_export then
    table.insert(control, is_112 and 'prio: 2' or 'prio: 1')
  end
  local replaces_rubriek = false
  if t.column then
    table.insert(control, 'rubriek: column')
    replaces_rubriek = true
  elseif is_112 then
    table.insert(control, 'rubriek: 112')
    replaces_rubriek = true
  end
  for _, line in ipairs(existing_header) do
    local key = (vim.trim(line):match('^([%a][%a%d_]*)%s*:') or ''):lower()
    local is_priority = key == 'p' or key == 'r' or key == 'prio'
    local is_replaced_rubriek = replaces_rubriek and key == 'rubriek'
    if not is_priority and not is_replaced_rubriek then
      table.insert(control, line)
    end
  end
  local final_lines = {}
  for _, line in ipairs(existing_fm) do table.insert(final_lines, line) end
  if #existing_fm > 0 then table.insert(final_lines, '') end
  append_visible_article(final_lines, control, result)
  vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, final_lines)
  mark_template_applied(target_buf, t.name, function(success)
    -- Bij de automatische import loopt editie- en doublureherkenning nog. In
    -- dat geval plaatst ai_text de keuzes pas ná die stappen. Handmatig
    -- toepassen op een reeds bestemd artikel kan ze hier veilig tonen.
    if success ~= false and is_112
        and vim.b[target_buf].pubble_duplicate_gate_pending ~= true then
      M.ensure_112_photo_credit_candidates(target_buf)
    end
    if done then done(success) end
  end)

  -- Stel lezersnieuws export in; txt wordt geschreven bij <leader>aw.
  if not t.no_export then
    local slug = t.name:lower():gsub('[^%a%d]+', '_'):gsub('^_+', ''):gsub('_+$', '')
    local week_prefix = publication_week()
    local ln_dir = export_directory(week_prefix, 'lezersnieuws')
    prepare_layout_export(target_buf, {
      dir = ln_dir,
      txt_name = '1.' .. slug .. '.txt',
      label = t.name,
    })
  end

  notifications.workflow('Template ingevoegd: ' .. t.name, nil, { annote = 'Rubriek' })
end

-- Pas een template bij naam toe op een specifieke buffer, met optionele
-- vooraf ingevulde vars. Geeft true terug als het template gevonden is.
-- De optionele done(success) volgt na de asynchrone datelinecontrole.
function M.apply_template_by_name(name, vars, buf, done)
  for _, t in ipairs(M.templates) do
    if t.name == name then
      apply(t, vars, buf, done)
      return true
    end
  end
  return false
end

local function normalize_kamper_kiek(content)
  local text = vim.trim(table.concat(content or {}, '\n'))
  local short_title_pattern = '^[Dd]e%s+[Kk]amper%s+[Kk]iek%s+op%s+de%s+[Ww]îêk'
  local full_title_pattern = short_title_pattern
    .. '%s+[Vv]an%s+burgemeester%s+[Ss]ander%s+de%s+[Rr]ouwe'

  -- De burgemeester levert de Kiek doorgaans als één doorlopende regel aan:
  -- "De Kamper kiek op de wîêk: 1). ... 2). ...". De vaste rubriekkop staat
  -- al in het template en mag daarom niet nogmaals in de artikelbody komen.
  local removed
  text, removed = text:gsub(full_title_pattern .. '%s*:%s*', '', 1)
  if removed == 0 then text, removed = text:gsub(short_title_pattern .. '%s*:%s*', '', 1) end
  if removed == 0 then
    -- Maakt opnieuw toepassen veilig voor een tekst die al in de goede vorm
    -- staat: vaste kop en intro worden niet dubbel gestapeld.
    local full_removed
    text, full_removed = text:gsub(full_title_pattern .. '%s*\n%s*', '', 1)
    if full_removed == 0 then text = text:gsub(short_title_pattern .. '%s*\n%s*', '', 1) end
    if text:sub(1, #KAMPER_KIEK_INTRO) == KAMPER_KIEK_INTRO then
      text = vim.trim(text:sub(#KAMPER_KIEK_INTRO + 1))
    end
  end

  -- Alleen de kenmerkende aangeleverde nummering activeren. Daardoor blijven
  -- datums en andere getallen in een al netjes opgemaakt artikel ongemoeid.
  local legacy_numbering = text:find('%f[%d]1%)') and text:find('%f[%d]2%)')
  if legacy_numbering then
    text = text:gsub('%s+', ' ')
    text = text:gsub('(%d+)%)%.?%s*', '\n%1. ')
  end

  text = vim.trim(text)
  local lines = vim.split(text, '\n', { plain = true })
  for index, line in ipairs(lines) do
    lines[index] = vim.trim(line)
  end
  return lines
end
M._normalize_kamper_kiek = normalize_kamper_kiek

local function normalize_hondenhoek(content)
  local lines = vim.deepcopy(content or {})
  while #lines > 0 and vim.trim(lines[1]) == '' do table.remove(lines, 1) end
  while #lines > 0 and vim.trim(lines[#lines]) == '' do table.remove(lines) end

  -- De vaste template bevat de rubriekkop al. Alleen een losse, exacte
  -- aangeleverde kop verwijderen; titel, body en auteursregel blijven verder
  -- byte-for-byte staan.
  if #lines > 0 then
    local first = vim.trim(lines[1]):lower()
    if first == 'hondenhoek' or first == 'hondenhoek:' then
      table.remove(lines, 1)
      while #lines > 0 and vim.trim(lines[1]) == '' do table.remove(lines, 1) end
    end
  end
  return lines
end
M._normalize_hondenhoek = normalize_hondenhoek

function M.kamperkiek_flow(template, target_buf, candidate, done)
  target_buf = target_buf or vim.api.nvim_get_current_buf()
  -- De Kiek is een echte wrap-template: behoud de volledige aangeleverde
  -- tekst (dus ook de eerste regel), normaliseer de inline nummering en zet
  -- vervolgens de vaste rubriekkop en intro erboven.
  local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local _, article_lines = split_visible_article(buf_lines)
  if candidate and candidate.normalized_body then
    article_lines = vim.split(candidate.normalized_body, '\n', { plain = true })
  end
  local normalized = normalize_kamper_kiek(article_lines)
  local prepared = false
  apply(template, { body = table.concat(normalized, '\n') }, target_buf, function(success)
    -- Socialteksten mogen de buffer pas wijzigen nadat de datelinecontrole
    -- klaar is; ook een direct/cached resultaat kan anders de controle inhalen.
    success = success and prepared
    if success and type(M.on_kamper_kiek_applied) == 'function' then
      M.on_kamper_kiek_applied(target_buf, table.concat(normalized, '\n'))
    end
    if done then done(success) end
  end)

  -- Bereid één gemeentenieuwsexport voor; de tekst volgt pas na een
  -- succesvolle <leader>aw en komt daardoor altijd uit de actuele buffer.
  local week_prefix = publication_week()
  local gn_dir = export_directory(week_prefix, 'gemeentenieuws')
  if not prepare_layout_export(target_buf, {
    dir = gn_dir,
    txt_name = '2.kamperkiekFOTO.txt',
    img_name = '2.kamperkiek.jpg',
    defer_media = true,
    label = 'Kamper Kiek op de Wiek',
  }) then return false, 'layout_export_failed' end

  prepared = true
  notifications.workflow(
    'Kamper Kiek op de Wiek\n'
    .. '→ ' .. gn_dir .. '\n'
    .. 'De uiteindelijke foto en tekst worden na succesvolle <leader>aw naar gemeentenieuws geschreven.',
    vim.log.levels.INFO,
    { annote = 'Rubriek', ttl = 12 }
  )
  return true
end

local stock_rubrieken

function M.apply_detected_rubric(id, buf, candidate, done)
  candidate = candidate or {}
  local function apply_named(name)
    local ok = M.apply_template_by_name(name, { source_body = candidate.normalized_body }, buf, done)
    return ok, ok and 'pending' or 'template_missing'
  end
  if id == 'raadspraat' or id == 'ondernemen' then
    local started
    if id == 'raadspraat' then started = M.raadspraat_menu(buf, candidate, done)
    else started = M.ondernemen_menu(buf, candidate, done) end
    if started then return true, 'pending' end
    return false, 'person_cancelled'
  end
  if id == 'natuurvereniging' then
    return apply_named('Column Natuurvereniging')
  end
  if id == 'leugenbankien' then
    return apply_named('Leugenbankien')
  end
  if id == 'kamper_kiek' then
    for _, template in ipairs(M.templates) do
      if template.name == 'Kiek op de wiek (Sander de Rouwe)' then
        local ok, reason = M.kamperkiek_flow(template, buf, candidate, done)
        return ok, ok and 'pending' or reason
      end
    end
    return false, 'template_missing'
  end
  if id == 'hondenhoek' then
    for _, config in ipairs(stock_rubrieken or {}) do
      if config.name == 'Hondenhoek' then
        local ok, reason = M.stock_rubriek_flow(config, buf, candidate, done)
        return ok, ok and 'pending' or reason
      end
    end
    return false, 'template_missing'
  end
  for _, config in ipairs(stock_rubrieken or {}) do
    if config.name == candidate.template_name then
      local ok, reason = M.stock_rubriek_flow(config, buf, candidate, done)
      return ok, ok and 'pending' or reason
    end
  end
  if candidate.template_name then
    return apply_named(candidate.template_name)
  end
  return false, 'unknown_rubric'
end

-- Vaste rubrieken met stockfoto → lezersnieuws export.
stock_rubrieken = {
  {
    name        = 'Hondenhoek',
    id          = 'hondenhoek',
    edition     = 'B',
    stock_image = 'hondenhoek.jpg',
    txt_name    = '1.hondenhoekFOTO.txt',
    working_title = 'z - HONDENHOEK',
    normalize = normalize_hondenhoek,
    preserve_full_body = true,
    template    = {
      'Hondenhoek',
      '',
      'In de column Hondenhoek belicht kynologisch gedragstherapeut en doorgewinterd hondenkenner Bert Nieuwenhuis telkens één actueel gedragsthema. Aan de hand van herkenbare voorbeelden vertaalt hij dat naar heldere, direct toepasbare tips voor een harmonieuzer leven met uw hond.',
      '',
      '{{body}}',
    },
  },
  {
    name        = 'Open Hof',
    id          = 'open_hof',
    edition     = 'B',
    stock_image = 'open-hof.jpg',
    txt_name    = '1.openHofFOTO.txt',
    working_title = 'z - OPEN HOF',
    template    = {
      'Verslag Open Hof: {{title}}',
      '',
      'Wijkgemeente Open Hof, onderdeel van de Protestantse Gemeente Kampen, biedt sinds 21 november 2024 kerkasiel aan de familie Babayants, die met uitzetting wordt bedreigd. Kerkasiel is een eeuwenoude traditie waarbij kerken bescherming bieden aan mensen die vervolgd worden of dreigen te worden uitgezet. Op www.brugnieuws.nl doet voormalig predikant Kasper Jager wekelijks verslag van het kerkasiel. Ook in de krant wordt periodiek een editie opgenomen.',
      '',
      '{{body}}',
    },
  },
  {
    name        = 'Nog Even Dit',
    id          = 'nog_even_dit',
    edition     = 'B',
    stock_image = 'nog-even-dit.jpg',
    txt_name    = '1.nogEvenDitFOTO.txt',
    working_title = 'z - NOG EVEN DIT',
    template    = {
      'Nog Even Dit',
      '',
      'In de column Nog Even Dit reflecteert oud-journalist, Henk de Koning, op zijn welbekende humorvolle en ironische wijze op de zaken spelen in zijn leven en dat van zijn mede-Kampenaren.',
      '',
      '(door Henk de Koning)',
      '{{body}}',
    },
  },
}

-- Namen van templates die door een stock_rubriek_flow worden aangeboden.
local stock_rubriek_names = {}
for _, r in ipairs(stock_rubrieken) do
  stock_rubriek_names[r.name] = true
end

function M.stock_rubriek_flow(config, target_buf, candidate, done)
  target_buf = target_buf or vim.api.nvim_get_current_buf()
  local stock_src = M.config.stock_images .. '/' .. config.stock_image
  local inbox = require('texttools_paths').photos()

  if vim.fn.filereadable(stock_src) ~= 1 then
    notifications.notify('Stockfoto niet gevonden: ' .. stock_src, vim.log.levels.ERROR)
    return false, 'stock_image_missing'
  end

  local choosing = with_rubric_photo(stock_src, config.name, target_buf, function(chosen)
  if not chosen then if done then done(false) end; return end
  stock_src = chosen.path
  -- Minimale frontmatter stub voor working_title en priority. Lees het
  -- AI-trefwoord + de aanleverdatum uit de bestaande frontmatter, zodat de vaste
  -- rubriektitel ook hier onderscheidend wordt en bij herhaald toepassen stabiel
  -- blijft.
  local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local original_fm = visible_frontmatter(buf_lines)
  local fm_lines = {
    '---',
    'newspaper:',
    '  working_title: "' .. with_rubriek_disambiguator(config.working_title, original_fm) .. '"',
    '  priority: 1',
  }
  local kw = read_newspaper_field(original_fm, 'keyword')
  if kw then table.insert(fm_lines, '  keyword: "' .. kw .. '"') end
  local pd = read_newspaper_field(original_fm, 'planning_date')
  if pd then table.insert(fm_lines, '  planning_date: ' .. pd) end
  table.insert(fm_lines, '---')
  table.insert(fm_lines, '')

  add_rubric_photo(fm_lines, chosen, false)

  local existing_header, article_lines = split_visible_article(buf_lines)
  if candidate and candidate.normalized_body then article_lines = vim.split(candidate.normalized_body, '\n', { plain = true }) end
  if config.normalize then article_lines = config.normalize(article_lines) end
  local new_lines = {}
  for _, l in ipairs(fm_lines)  do table.insert(new_lines, l) end
  local template_vars = nil
  if config.preserve_full_body then
    template_vars = { body = table.concat(article_lines, '\n') }
  end
  local article = render_template(config.template, article_lines, template_vars)
  append_visible_article(new_lines, with_default_edition(existing_header, config.edition), article)

  -- Eerst de stockfoto valideren/kopiëren; bij een fout blijft het artikel
  -- volledig ongemoeid, wat bij automatische herkenning essentieel is.
  if not chosen.state and not copy_to_inbox(stock_src, inbox .. '/' .. config.stock_image) then
    return false, 'photo_copy_failed'
  end
  require('article_notices').replace_content(target_buf, new_lines)
  local prepared = false
  mark_template_applied(target_buf, (config and config.name) or 'rubriektemplate', function(success)
    if done then done(success and prepared) end
  end)

  -- Bereid één lezersnieuwsexport voor; de actuele tekst volgt bij <leader>aw.
  local week_prefix = publication_week()
  local ln_dir = export_directory(week_prefix, 'lezersnieuws')
  local img_name = config.txt_name:gsub('%.txt$', '.' .. (stock_src:match('%.([^%.]+)$') or 'jpg'))
  if not prepare_layout_export(target_buf, {
    dir = ln_dir,
    txt_name = config.txt_name,
    img_name = img_name,
    photo_src = stock_src,
    label = config.name,
  }) then return false, 'layout_export_failed' end

  prepared = true
  notifications.workflow(
    config.name .. '\n'
    .. 'Gekozen foto: ' .. vim.fn.fnamemodify(stock_src, ':t') .. '\n'
    .. '→ ' .. ln_dir .. '\n'
    .. 'Tekst wordt na succesvolle <leader>aw definitief weggeschreven.',
    vim.log.levels.INFO,
    { annote = 'Rubriek', ttl = 12 }
  )
  end)
  if not choosing then return false, 'photo_choice_cancelled' end
  return true
end

-- Backwards compatibility voor reeds getemplate Kamper-Kiek- en
-- Hondenhoekbestanden van vóór de zichtbare e:-regel.
-- Editie(s) die bij een auto-herkende rubriek horen, gelezen uit de
-- rubriekdefinitie zelf (één bron van waarheid). Ondersteunt een enkele krant
-- ('B'), meerdere ('B, SW') of een groep ('overijssel'); een generieke column
-- zonder eigen editie valt terug op De Brug. Geen editie gevonden → nil, dan
-- verandert er niets. Zo werkt een toekomstige rubriek voor een andere of
-- meerdere kranten vanzelf mee zodra die z'n `edition` declareert.
local function rubric_edition_for(rubric_id)
  if type(rubric_id) ~= 'string' or rubric_id == '' then return nil end
  for _, template in ipairs(M.templates) do
    if template.id == rubric_id then
      return template.edition or (template.column and 'B' or nil)
    end
  end
  for _, config in ipairs(stock_rubrieken or {}) do
    if config.id == rubric_id then
      return config.edition or (config.column and 'B' or nil)
    end
  end
  return nil
end
M._rubric_edition_for = rubric_edition_for

function M.ensure_detected_rubric_edition(rubric_id, target_buf, restore_template)
  local edition = rubric_edition_for(rubric_id)
  if not edition then return false end
  target_buf = target_buf or vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local frontmatter = visible_frontmatter(lines)
  local header, article = split_visible_article(lines)
  local updated_header = with_default_edition(header, edition)
  if not restore_template and vim.deep_equal(updated_header, header) then return false end
  local template
  if restore_template then
    for _, candidate in ipairs(M.templates) do
      if candidate.id == rubric_id then template = candidate; break end
    end
  end
  -- Heropenen van reeds getemplate kopij mag de eerder gekozen vorm niet
  -- opnieuw om de body wikkelen. Herstel uitsluitend ontbrekende bestaande
  -- templatevelden uit dezelfde definitie als apply(), geen tweede tabel.
  if template then
    local has_title, has_rubric = false, false
    for _, line in ipairs(frontmatter) do
      if line:match('^%s+working_title:%s*%S') then has_title = true end
    end
    for _, line in ipairs(updated_header) do
      if line:lower():match('^%s*rubriek%s*:') or line:lower():match('^%s*r%s*:') then has_rubric = true end
    end
    if not has_title and template.working_title then
      frontmatter = upsert_newspaper_frontmatter(frontmatter,
        with_rubriek_disambiguator(template.working_title, frontmatter), 1)
    end
    if template.column and not has_rubric then table.insert(updated_header, 1, 'rubriek: column') end
    vim.b[target_buf].krant_template = template.name
    if not template.no_export and not layout_export.pending(target_buf) then
      local slug = template.name:lower():gsub('[^%a%d]+', '_'):gsub('^_+', ''):gsub('_+$', '')
      prepare_layout_export(target_buf, {
        dir = export_directory(publication_week(), 'lezersnieuws'),
        txt_name = '1.' .. slug .. '.txt', label = template.name,
      })
    end
  end
  local updated = {}
  for _, line in ipairs(frontmatter) do table.insert(updated, line) end
  if #frontmatter > 0 then table.insert(updated, '') end
  append_visible_article(updated, updated_header, article)
  if vim.deep_equal(updated, lines) then return false end
  vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, updated)
  return true
end

function M.ensure_detected_rubric_state(rubric_id, target_buf)
  return M.ensure_detected_rubric_edition(rubric_id, target_buf, true)
end

function M.menu()
  local items = {
    { name = 'Raadspraat (foto + template)', _special = 'raadspraat' },
    { name = 'Ondernemen in Kampen (foto + template)', _special = 'ondernemen' },
    { name = 'Kamper Kiek op de Wiek', _special = 'kamperkiek' },
  }
  for _, r in ipairs(stock_rubrieken) do
    table.insert(items, { name = r.name, _special = 'stock_rubriek', _config = r })
  end
  local skip = { ['Kiek op de wiek (Sander de Rouwe)'] = true }
  for k in pairs(stock_rubriek_names) do skip[k] = true end
  for _, t in ipairs(M.templates) do
    if not skip[t.name] then
      table.insert(items, t)
    end
  end

  vim.ui.select(items, {
    prompt = 'Rubriek zoeken (typ bijvoorbeeld honden of raads):',
    searchable = true,
    format_item = function(t) return t.name end,
  }, function(choice)
    if not choice then return end
    if choice._special == 'stock_rubriek' then
      M.stock_rubriek_flow(choice._config)
    elseif choice._special == 'ondernemen' then
      M.ondernemen_menu()
    elseif choice._special == 'raadspraat' then
      M.raadspraat_menu()
    elseif choice._special == 'kamperkiek' then
      local kiek_template = nil
      for _, t in ipairs(M.templates) do
        if t.name == 'Kiek op de wiek (Sander de Rouwe)' then
          kiek_template = t
          break
        end
      end
      if kiek_template then
        M.kamperkiek_flow(kiek_template)
      end
    else
      apply(choice)
    end
  end)
end

return M
