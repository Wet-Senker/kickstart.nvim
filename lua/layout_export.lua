local M = {}
local notifications = require('texttools_notify')

local ARTICLE_BOUNDARY = '=== ARTIKEL ==='

function M.valid_plan(plan)
  local function filename(value)
    return type(value) == 'string' and value ~= '' and value ~= '.' and value ~= '..'
      and vim.fn.fnamemodify(value, ':t') == value and not value:find('\\', 1, true)
  end
  return type(plan) == 'table' and type(plan.dir) == 'string' and plan.dir:sub(1, 1) == '/'
    and filename(plan.txt_name) and plan.txt_name:match('%.txt$') ~= nil
    and (plan.img_name == nil or filename(plan.img_name))
end

local function plan_for(buf)
  local plan = vim.b[buf].gn_export
  if not M.valid_plan(plan) then
    return nil
  end
  return plan
end

function M.prepare(buf, options)
  buf = buf or vim.api.nvim_get_current_buf()
  options = options or {}
  if type(options.dir) ~= 'string' or options.dir == '' then return nil, 'Vormgevingsmap ontbreekt.' end
  if type(options.txt_name) ~= 'string' or options.txt_name == '' then return nil, 'Naam van vormgevingstekst ontbreekt.' end

  if vim.fn.mkdir(options.dir, 'p') == 0 and vim.fn.isdirectory(options.dir) ~= 1 then
    return nil, 'Vormgevingsmap kon niet worden gemaakt: ' .. options.dir
  end

  if options.photo_src or (options.img_name and not options.defer_media) then
    if type(options.photo_src) ~= 'string' or options.photo_src == '' then return nil, 'Bronfoto ontbreekt.' end
    if type(options.img_name) ~= 'string' or options.img_name == '' then return nil, 'Naam van vormgevingsfoto ontbreekt.' end
    local destination = options.dir .. '/' .. options.img_name
    local ok, error_message = vim.uv.fs_copyfile(options.photo_src, destination)
    if not ok then
      return nil, 'Foto kopiëren naar vormgeving mislukt: ' .. (error_message or destination)
    end
  end

  if options.defer_media and options.img_name ~= nil
      and (type(options.img_name) ~= 'string' or vim.fn.fnamemodify(options.img_name, ':t') ~= options.img_name) then
    return nil, 'Ongeldige naam van de latere vormgevingsfoto.'
  end
  local plan = {
    dir = options.dir,
    txt_name = options.txt_name,
    img_name = options.img_name,
    label = options.label,
  }
  vim.b[buf].gn_export = plan
  return plan
end

function M.pending(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  return plan_for(buf)
end

function M.placeholders(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local found, seen = {}, {}
  local in_article = false
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      in_article = true
    elseif in_article then
      for placeholder in line:gmatch('{{.-}}') do
        if not seen[placeholder] then
          seen[placeholder] = true
          table.insert(found, placeholder)
        end
      end
    end
  end
  return found
end

function M.validate(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local placeholders = M.placeholders(buf)
  if #placeholders == 0 then return true end
  return false, 'Vul eerst de templatevelden in: ' .. table.concat(placeholders, ', ')
end

local function export_content(buf)
  local export_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  local fm_caption, fm_credit
  if export_lines[1] == '---' then
    local in_media = false
    for i = 2, #export_lines do
      if export_lines[i] == '---' then break end
      if export_lines[i]:match('^media:') then
        in_media = true
      elseif in_media and export_lines[i]:match('^%S') then
        in_media = false
      elseif in_media then
        local value = export_lines[i]:match('^%s+caption:%s*"?(.-)"?%s*$')
        if value and value ~= 'null' and value ~= '' then fm_caption = value end
        value = export_lines[i]:match('^%s+credit:%s*"?(.-)"?%s*$')
        if value and value ~= 'null' and value ~= '' then fm_credit = value end
      end
    end
  end

  if export_lines[1] == '---' then
    for i = 2, #export_lines do
      if export_lines[i] == '---' then
        local stripped = {}
        for j = i + 1, #export_lines do table.insert(stripped, export_lines[j]) end
        export_lines = stripped
        break
      end
    end
  end

  for i, line in ipairs(export_lines) do
    if vim.trim(line) == ARTICLE_BOUNDARY then
      local article_only = {}
      for j = i + 1, #export_lines do table.insert(article_only, export_lines[j]) end
      export_lines = article_only
      break
    end
  end

  local streamer_text
  local body = {}
  local skip_next_streamer = false
  for _, line in ipairs(export_lines) do
    local trimmed = vim.trim(line)
    local streamer = trimmed:match('^[Ss]treamer:%s*(.+)$')
    if streamer then
      streamer_text = streamer
    elseif trimmed:match('^Eindredactie:%s*') then
      -- Alleen workflowmetadata; niet exporteren.
    elseif trimmed == '***' then
      skip_next_streamer = true
    elseif skip_next_streamer then
      if trimmed ~= '' then skip_next_streamer = false end
    elseif trimmed:match('^>%s') or trimmed == '>' then
      local quote = trimmed:match('^>%s*(.+)$')
      if quote and not streamer_text then streamer_text = quote end
    else
      table.insert(body, line)
    end
  end

  local header = {}
  if fm_credit then
    local credit_name = fm_credit:gsub('^[Ff]oto:%s*', '')
    table.insert(header, 'FOTO: ' .. credit_name)
  end
  if fm_caption then table.insert(header, 'FOTOBIJSCHRIFT: ' .. fm_caption) end
  if streamer_text then table.insert(header, 'STREAMER: ' .. streamer_text) end

  while #body > 0 and vim.trim(body[1]) == '' do table.remove(body, 1) end
  while #body > 0 and vim.trim(body[#body]) == '' do table.remove(body) end

  local final = {}
  for _, line in ipairs(header) do table.insert(final, line) end
  if #header > 0 then table.insert(final, '') end
  for _, line in ipairs(body) do table.insert(final, line) end
  return final
end

function M.finalize(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local plan = plan_for(buf)
  if not plan then return nil end

  local valid, validation_error = M.validate(buf)
  if not valid then return nil, validation_error end
  if vim.fn.mkdir(plan.dir, 'p') == 0 and vim.fn.isdirectory(plan.dir) ~= 1 then
    return nil, 'Vormgevingsmap kon niet worden gemaakt: ' .. plan.dir
  end

  local path = plan.dir .. '/' .. plan.txt_name
  if vim.fn.writefile(export_content(buf), path) ~= 0 then
    return nil, 'Vormgevingstekst kon niet worden geschreven: ' .. path
  end
  vim.b[buf].gn_export = nil
  return path
end

-- Kopieer definitieve uploadbestanden asynchroon vóór de tekst wordt afgerond.
-- De Python-core resolveert verplaatste foto's en controleert hun inhoudshash.
function M.finalize_with_media(buf, article_path, done)
  local plan = plan_for(buf)
  if not plan then done(nil); return end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local command = {
    require('texttools_commands').bin('python'), '-m', 'texttools.layout_media',
    article_path, plan.dir, plan.txt_name,
  }
  if plan.img_name then
    table.insert(command, '--image-name')
    table.insert(command, plan.img_name)
  end
  local started = pcall(notifications.system, command, {
    text = true, timeout = 60000, texttools_activity = { action = 'Artikel · Vormgevingsexport', buf = buf },
  }, function(result)
    notifications.schedule(function()
      if not vim.api.nvim_buf_is_valid(buf) then done(nil, 'Artikelbuffer gesloten; publicatiestatus is behouden.'); return end
      if result.code ~= 0 then
        done(nil, vim.trim(result.stderr or '') ~= '' and vim.trim(result.stderr) or 'Foto-export mislukt.')
        return
      end
      if vim.api.nvim_buf_get_changedtick(buf) ~= tick or not vim.deep_equal(plan_for(buf), plan) then
        done(nil, 'Artikel gewijzigd tijdens foto-export; tekstexport niet afgerond.')
        return
      end
      -- Dezelfde asynchrone Python-actie heeft naast de gecontroleerde foto's
      -- ook de schone plattetekstexport atomisch geschreven. Daarmee blijven
      -- bijschriftontdubbeling, digitale secties en Markdownconversie gedeelde
      -- corelogica voor iedere toekomstige client.
      vim.b[buf].gn_export = nil
      done(plan.dir .. '/' .. plan.txt_name)
    end)
  end)
  if not started then done(nil, 'Foto-export kon niet worden gestart.') end
end

return M
