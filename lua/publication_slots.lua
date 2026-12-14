-- Python levert de geldige tijdstippen in Amsterdam. Toon alleen de kloktijd,
-- maar geef bij een keuze het hele tijdstip inclusief tijdzone ongewijzigd door.
local M = {}

local function clock(value)
  return type(value) == 'string' and value:match('T(%d%d:%d%d)')
end

local function label(slots, detail)
  if #slots.times == 0 then return slots.reason end
  if slots.gap_minutes == 30 then return 'Vandaag geen uur vrij — bekijk halfuurplekken' end
  if detail then return 'Kies een vrije plek vandaag — vanaf ' .. clock(slots.times[1]) end
  return 'Eerstvolgende vrije plek — vandaag ' .. clock(slots.times[1]) .. ' uur'
end

local function pick(buf, name, slots, done, back)
  local items = {}
  for _, time in ipairs(slots.times) do items[#items + 1] = clock(time) .. ' uur' end
  local prompt = #items == 0 and slots.reason
    or ('Vandaag · minimaal %d minuten afstand'):format(slots.gap_minutes)
  items[#items + 1] = 'Terug'
  vim.ui.select(items, { prompt = name .. ' — ' .. prompt, source_buf = buf }, function(item, index)
    if not item then done(nil); return end
    if item == 'Terug' then back(); return end
    local time = slots.times[index or (vim.fn.index(items, item) + 1)]
    done(time)
  end)
end

function M.offer(codes, data, names, detail)
  if type(data) ~= 'table' or #codes == 0 then return end
  local choices = {}
  for _, code in ipairs(codes) do
    local slots = type(data[code]) == 'table' and data[code].today_slots
    if type(slots) ~= 'table' or type(slots.times) ~= 'table' then return end
    if #slots.times == 0 then
      if type(slots.reason) ~= 'string' then return end
    elseif slots.gap_minutes ~= 60 and slots.gap_minutes ~= 30 then
      return
    end
    for _, time in ipairs(slots.times) do if not clock(time) then return end end
    choices[code] = slots
  end

  local single = #codes == 1 and codes[1]
  local offer = { label = single and label(choices[single], detail)
    or 'Eerstvolgende vrije plek — vandaag per editie' }

  function offer.choose(buf, done, back)
    local dates, gaps = {}, {}
    for _, code in ipairs(codes) do
      local slots = choices[code]
      gaps[code] = slots.gap_minutes
      if slots.gap_minutes == 60 then dates[code] = slots.times[1] end
    end
    if single then
      if dates[single] and not detail then done(dates, gaps); return end
      pick(buf, names[single] or single, choices[single], function(time)
        if time then done({ [single] = time }, gaps) else done(nil) end
      end, back)
      return
    end

    local function overview()
      local items, complete = {}, true
      for _, code in ipairs(codes) do
        local time = dates[code]
        if not time then complete = false end
        local value = time and (clock(time) .. ' uur' .. (gaps[code] == 30 and ' · 30 min' or ''))
          or label(choices[code])
        items[#items + 1] = (names[code] or code) .. ' — ' .. value
      end
      if complete then items[#items + 1] = 'Tijdstippen accepteren' end
      items[#items + 1] = 'Terug naar publicatieplanning'
      vim.ui.select(items, { prompt = 'Vandaag · kies een editie om de tijd aan te passen', source_buf = buf },
        function(item, index)
          if not item then done(nil); return end
          if item == 'Terug naar publicatieplanning' then back(); return end
          if complete and item == 'Tijdstippen accepteren' then done(dates, gaps); return end
          local code = codes[index or (vim.fn.index(items, item) + 1)]
          if not code then done(nil); return end
          pick(buf, names[code] or code, choices[code], function(time)
            if not time then done(nil); return end
            dates[code] = time
            overview()
          end, overview)
        end)
    end
    overview()
  end
  return offer
end

return M
