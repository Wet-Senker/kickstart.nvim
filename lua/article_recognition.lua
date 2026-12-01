-- Snelle, volledig deterministische herkenning van geplakte artikelen.
--
-- Deze module doet uitsluitend lokale string- en patrooncontroles. Acties
-- (templates, menu's, AI-metadata) horen bewust bij de aanroepende workflow.

local M = {}

M.EMERGENCY_THRESHOLD = 6
M.RUBRIC_PROMPT_THRESHOLD = 70
M.RUBRIC_AUTO_THRESHOLD = 100

local MONTHS = {
  januari = 1,
  februari = 2,
  maart = 3,
  april = 4,
  mei = 5,
  juni = 6,
  juli = 7,
  augustus = 8,
  september = 9,
  oktober = 10,
  november = 11,
  december = 12,
}

local function add_evidence(evidence, value)
  for _, existing in ipairs(evidence) do
    if existing == value then return end
  end
  table.insert(evidence, value)
end

local function threshold_confidence(points, threshold)
  if points <= 0 then return 0 end
  return math.min(100, math.floor((points * 70 / threshold) + 0.5))
end

local function result(fields)
  fields.evidence = fields.evidence or {}
  fields.points = fields.points or 0
  fields.confidence = fields.confidence or 0
  return fields
end

local WEEKDAYS = {
  'maandag', 'dinsdag', 'woensdag', 'donderdag',
  'vrijdag', 'zaterdag', 'zondag',
}

local function is_agenda_day_header(line)
  local trimmed = vim.trim(line):lower()
  if trimmed == '' then return false end
  for _, day in ipairs(WEEKDAYS) do
    local month = trimmed:match('^' .. day .. '%s+%d%d?%s+(%a+)%s*%d*$')
    if month and MONTHS[month] then return true end
  end
  return false
end

-- Tel losse dag-kopregels ("donderdag 2 oktober") zoals een geplakte, nog
-- niet voorbereide papieren agendapagina die onder elke dag heeft: een hele
-- regel die alleen uit weekdag + dagnummer + maand (optioneel jaartal)
-- bestaat. Puur lokaal en deterministisch, dezelfde regel als de Python-kant
-- gebruikt om dagkoppen te herkennen (agenda_page.py, _DATE_RE) — zodat vóór
-- de (dure, AI-gedreven) artikelclassificatie al bekend is of een geplakte
-- tekst eigenlijk een hele agendapagina met tientallen activiteiten is, in
-- plaats van één los artikel.
function M.agenda_page_day_header_count(text)
  local count = 0
  for _, line in ipairs(vim.split(type(text) == 'string' and text or '', '\n', { plain = true })) do
    if is_agenda_day_header(line) then count = count + 1 end
  end
  return count
end

local function emergency_detection(text)
  local t = text:lower()
  local score = 0
  local evidence = {}
  local has_service_signal = false
  local has_incident_signal = false

  for _, phrase in ipairs({
    'politie', 'brandweer', 'ambulance', 'traumahelikopter',
    '112', 'reanimatie', 'gereanimeerd',
    'spoedeisende', 'spoedhulp',
    'hulpdiensten ter plaatse', 'hulpverleners',
  }) do
    if t:find(phrase, 1, true) then
      score = score + 3
      has_service_signal = true
      add_evidence(evidence, 'hulpdienst: ' .. phrase)
    end
  end

  for _, phrase in ipairs({
    'brand', 'brandstichting', 'explosie', 'gaslek', 'ongeluk', 'aanrijding',
    'botsing', 'kop-staart', 'frontale botsing', 'ravage', 'zwaargewond',
    'lichtgewond', 'slachtoffer', 'omgekomen', 'gewonden', 'levensgevaar',
    'kritieke toestand', 'ziekenhuis overgebracht', 'overgebracht naar',
    'ingerekend', 'aangehouden', 'verdachte', 'vuurwerk', 'schietpartij',
    'steekpartij', 'mishandeling', 'beroving', 'overval',
    'vermiste', 'vermist', 'waterongeval', 'verdrinking',
    'medische noodsituatie', 'reanimatie', 'hartaanval',
    'bewusteloos', 'bewusteloze',
  }) do
    if t:find(phrase, 1, true) then
      score = score + 2
      has_incident_signal = true
      add_evidence(evidence, 'incident: ' .. phrase)
    end
  end

  if has_service_signal and has_incident_signal then
    score = score + 1
    add_evidence(evidence, 'combinatie: hulpdienst en incident')
  end

  if t:find('ter hoogte van') or t:find('op de hoek van') or t:find('nabij de') then
    score = score + 1
    add_evidence(evidence, 'precieze locatie')
  end
  if t:find('%d%d?[%.:]%d%d%s*uur') or t:find('om%s+%d%d?[%.:]%d%d') then
    score = score + 1
    add_evidence(evidence, 'precieze tijd')
  end
  if t:find('politie kampen') or t:find('ijsselland') or t:find('veiligheidsregio') then
    score = score + 1
    add_evidence(evidence, 'hulpdienstbron')
  end

  return result({
    id = '112',
    label = '112-bericht',
    category = 'rubric',
    policy = 'confirm',
    points = score,
    confidence = threshold_confidence(score, M.EMERGENCY_THRESHOLD),
    evidence = evidence,
  })
end

local function numbered_marker_position(text, number)
  local prefix = '%f[%d]' .. tostring(number)
  local parenthesized = text:find(prefix .. '%)%.?%s*')
  local dotted = text:find(prefix .. '%.%s+')
  if parenthesized and dotted then return math.min(parenthesized, dotted) end
  return parenthesized or dotted
end

local function kamper_kiek_detection(text)
  local t = text:lower()
  local evidence = {}
  local confidence = 0
  local has_phrase = t:find('kamper%s+kiek') ~= nil
    or t:find('kiek%s+op%s+de%s+wîêk') ~= nil
    or t:find('kiek%s+op%s+de%s+wiek') ~= nil

  local fixed_intro = 'in de brug kijkt burgemeester sander de rouwe wekelijks in fotovorm terug op de afgelopen week.'
  local already_applied = has_phrase and t:find(fixed_intro, 1, true) ~= nil
  if already_applied then
    return result({
      id = 'kamper_kiek',
      label = 'Kamper Kiek',
      category = 'rubric',
      policy = 'auto',
      state = 'already_applied',
      evidence = { 'vaste Kamper-Kiekintro staat al in het artikel' },
    })
  end

  if has_phrase then
    confidence = 70
    add_evidence(evidence, 'vaste tekst “Kamper Kiek”')
  end

  local first = numbered_marker_position(t, 1)
  local second = numbered_marker_position(t, 2)
  local third = numbered_marker_position(t, 3)
  if first then
    confidence = confidence + 10
    add_evidence(evidence, 'nummering begint bij 1')
  end
  if first and second and second > first then
    confidence = confidence + 10
    add_evidence(evidence, 'opeenvolgend nummer 2')
  end
  if second and third and third > second then
    confidence = confidence + 10
    add_evidence(evidence, 'opeenvolgend nummer 3')
  end

  -- Een willekeurige genummerde lijst is nooit een rubrieksignaal.
  if not has_phrase then confidence = 0 end

  return result({
    id = 'kamper_kiek',
    label = 'Kamper Kiek',
    category = 'rubric',
    policy = 'auto',
    points = confidence,
    confidence = math.min(100, confidence),
    evidence = evidence,
  })
end

local function hondenhoek_detection(text)
  local t = text:lower()
  local evidence = {}
  local confidence = 0
  local has_title = t:find('%f[%a]hondenhoek%f[%A]') ~= nil
  local has_author = t:find('bert%s+nieuwenhuis') ~= nil
  local has_dog_word = t:find('%f[%a]hond%f[%A]') ~= nil
    or t:find('%f[%a]honden%f[%A]') ~= nil

  local fixed_intro = 'in de column hondenhoek belicht kynologisch gedragstherapeut en doorgewinterd hondenkenner bert nieuwenhuis'
  if t:find(fixed_intro, 1, true) then
    return result({
      id = 'hondenhoek',
      label = 'Hondenhoek',
      category = 'rubric',
      policy = 'auto',
      state = 'already_applied',
      evidence = { 'vaste Hondenhoekintro staat al in het artikel' },
    })
  end

  if has_title then
    confidence = confidence + 70
    add_evidence(evidence, 'vaste tekst “Hondenhoek”')
  end
  if has_author then
    confidence = confidence + 70
    add_evidence(evidence, 'auteur Bert Nieuwenhuis')
  end
  if has_dog_word then
    confidence = confidence + 30
    add_evidence(evidence, 'zelfstandig woord hond/honden')
  end

  return result({
    id = 'hondenhoek',
    label = 'Hondenhoek',
    category = 'rubric',
    policy = 'auto',
    points = math.min(100, confidence),
    confidence = math.min(100, confidence),
    evidence = evidence,
  })
end

local function leugenbankien_detection(text)
  local t = text:lower()
  local evidence = {}
  local has_phrase = t:find('disse stad') ~= nil
  local has_author = t:find('appien floep') ~= nil

  -- Al toegepast: de vaste kop "Leugenbankien" staat al als losse regel
  -- (de werktitel "… LEUGENBANKIEN" telt niet mee door de hoofdletters/opmaak).
  local has_kop = false
  for line in (text .. '\n'):gmatch('([^\n]*)\n') do
    if line:gsub('[*_#>%s]', ''):lower() == 'leugenbankien' then
      has_kop = true
      break
    end
  end
  if has_kop and (has_phrase or has_author) then
    return result({
      id = 'leugenbankien',
      label = 'Leugenbankien',
      category = 'rubric',
      policy = 'auto',
      state = 'already_applied',
      evidence = { 'vaste Leugenbankien-kop staat al boven de tekst' },
    })
  end

  -- Herkenbaar aan de vaste "disse stad"-uitdrukking én de ondertekening
  -- "Appien Floep"; samen leveren ze automatische toepassing.
  local confidence = 0
  if has_phrase then
    confidence = confidence + 50
    add_evidence(evidence, 'vaste uitdrukking “disse stad”')
  end
  if has_author then
    confidence = confidence + 50
    add_evidence(evidence, 'ondertekening Appien Floep')
  end

  return result({
    id = 'leugenbankien',
    label = 'Leugenbankien',
    category = 'rubric',
    policy = 'auto',
    points = math.min(100, confidence),
    confidence = math.min(100, confidence),
    evidence = evidence,
  })
end

local DETECTORS = {
  emergency_detection,
  kamper_kiek_detection,
  hondenhoek_detection,
  leugenbankien_detection,
}

local function sort_by_confidence(results)
  table.sort(results, function(left, right)
    if left.confidence == right.confidence then return left.id < right.id end
    return left.confidence > right.confidence
  end)
  return results
end

function M.evaluate(text, column_candidates)
  text = type(text) == 'string' and text or ''
  local all, by_id, rubrics, workflows = {}, {}, {}, {}
  for _, detector in ipairs(DETECTORS) do
    local detected = detector(text)
    table.insert(all, detected)
    by_id[detected.id] = detected
    if detected.category == 'rubric' then
      table.insert(rubrics, detected)
    else
      table.insert(workflows, detected)
    end
  end
  -- De Python-core bezit de nieuwe columnregels; Lua combineert uitsluitend
  -- de getypeerde uitkomst met de bestaande detectorresultaten.
  for _, detected in ipairs(column_candidates or {}) do
    for index = #rubrics, 1, -1 do
      if rubrics[index].id == detected.id then table.remove(rubrics, index) end
    end
    table.insert(all, detected)
    by_id[detected.id] = detected
    table.insert(rubrics, detected)
  end
  return {
    all = all,
    by_id = by_id,
    rubrics = sort_by_confidence(rubrics),
    workflows = sort_by_confidence(workflows),
  }
end

function M.rubric_decision(evaluation)
  for _, detected in ipairs((evaluation or {}).rubrics or {}) do
    if detected.explicit then
      return { action = detected.policy == 'auto' and 'auto' or 'confirm',
        candidate = detected, candidates = { detected } }
    end
  end
  local candidates = {}
  for _, detected in ipairs((evaluation or {}).rubrics or {}) do
    -- Een al aanwezige vaste templatevorm is sterker bewijs dan losse
    -- signaalwoorden in de inhoud. Zo wordt een bestaande Kamper Kiek waarin
    -- politie of brandweer voorkomt niet alsnog als 112-bericht aangeboden.
    if detected.state == 'already_applied' then
      return { action = 'none', candidates = {}, existing = detected }
    end
    if detected.confidence >= M.RUBRIC_PROMPT_THRESHOLD then
      table.insert(candidates, detected)
    end
  end
  sort_by_confidence(candidates)
  if #candidates == 0 then return { action = 'none', candidates = {} } end

  local top = candidates[1]
  if #candidates == 1
      and top.policy == 'auto'
      and top.confidence >= M.RUBRIC_AUTO_THRESHOLD then
    return { action = 'auto', candidate = top, candidates = candidates }
  end
  return { action = 'confirm', candidate = top, candidates = candidates }
end

function M.emergency_signal_score(text)
  return emergency_detection(text).points
end

return M
