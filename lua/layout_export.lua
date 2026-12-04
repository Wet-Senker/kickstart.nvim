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
    and (plan.template == nil or type(plan.template) == 'boolean')
    and (plan.bundle_id == nil or (type(plan.bundle_id) == 'string'
      and #plan.bundle_id == 64 and plan.bundle_id:match('^[0-9a-f]+$') ~= nil))
end

local function plan_for(buf)
  local plan = vim.b[buf].gn_export
  if not M.valid_plan(plan) then
    return nil
  end
  return plan
end

function M.preview_path(plan)
  if not plan.img_name then return nil end
  local directory = plan.bundle_id and plan.dir .. '/.layout-order/previews/' .. plan.bundle_id or plan.dir
  return directory .. '/' .. plan.img_name
end

function M.prepare(buf, options)
  buf = buf or vim.api.nvim_get_current_buf()
  options = options or {}
  if type(options.dir) ~= 'string' or options.dir == '' then return nil, 'Vormgevingsmap ontbreekt.' end
  if type(options.txt_name) ~= 'string' or options.txt_name == '' then return nil, 'Naam van vormgevingstekst ontbreekt.' end

  local plan = {
    dir = options.dir,
    txt_name = options.txt_name,
    img_name = options.img_name,
    label = options.label,
    template = options.template,
  }
  if plan.txt_name:match('^%d+%.') then
    plan.bundle_id = vim.fn.sha256(vim.fn.tempname())
  end
  if not M.valid_plan(plan) then return nil, 'Ongeldige naam voor de vormgevingsexport.' end

  if vim.fn.mkdir(options.dir, 'p') == 0 and vim.fn.isdirectory(options.dir) ~= 1 then
    return nil, 'Vormgevingsmap kon niet worden gemaakt: ' .. options.dir
  end

  if options.photo_src or (options.img_name and not options.defer_media) then
    if type(options.photo_src) ~= 'string' or options.photo_src == '' then return nil, 'Bronfoto ontbreekt.' end
    if type(options.img_name) ~= 'string' or options.img_name == '' then return nil, 'Naam van vormgevingsfoto ontbreekt.' end
    local destination = M.preview_path(plan)
    local photo_dir = vim.fs.dirname(destination)
    if vim.fn.mkdir(photo_dir, 'p') == 0 and vim.fn.isdirectory(photo_dir) ~= 1 then
      return nil, 'Voorbereidingsmap voor de foto kon niet worden gemaakt.'
    end
    local ok, error_message = vim.uv.fs_copyfile(options.photo_src, destination)
    if not ok then
      return nil, 'Foto kopiëren naar vormgeving mislukt: ' .. (error_message or destination)
    end
  end

  if options.defer_media and options.img_name ~= nil
      and (type(options.img_name) ~= 'string' or vim.fn.fnamemodify(options.img_name, ':t') ~= options.img_name) then
    return nil, 'Ongeldige naam van de latere vormgevingsfoto.'
  end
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

local function export_command(plan, article_path)
  local command = {
    require('texttools_commands').bin('python'), '-m', 'texttools.layout_media',
    article_path, plan.dir, plan.txt_name,
  }
  if plan.img_name then vim.list_extend(command, { '--image-name', plan.img_name }) end
  if plan.txt_name:match('^%d+%.') then
    table.insert(command, '--numbered')
    if plan.bundle_id then vim.list_extend(command, { '--bundle-id', plan.bundle_id }) end
    if plan.template ~= nil then table.insert(command, plan.template and '--template' or '--no-template') end
  end
  return command
end

local function exported_path(stdout)
  local ok, result = pcall(vim.json.decode, stdout or '')
  if ok and type(result) == 'table' and type(result.text_path) == 'string' and result.text_path ~= '' then
    return result.text_path
  end
  return nil, 'Het definitieve vormgevingspad ontbreekt.'
end

function M.finalize(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local plan = plan_for(buf)
  if not plan then return nil end
  local valid, validation_error = M.validate(buf)
  if not valid then return nil, validation_error end

  local input = vim.fn.tempname()
  if vim.fn.writefile(vim.api.nvim_buf_get_lines(buf, 0, -1, false), input) ~= 0 then
    return nil, 'Vormgevingstekst kon niet worden voorbereid.'
  end
  local output = vim.fn.system(export_command(plan, input))
  local success = vim.v.shell_error == 0
  vim.fn.delete(input)
  if not success then return nil, vim.trim(output) end
  local path, error_message = exported_path(output)
  if path then vim.b[buf].gn_export = nil end
  return path, error_message
end

-- Kopieer definitieve uploadbestanden asynchroon vóór de tekst wordt afgerond.
-- De Python-core resolveert verplaatste foto's en controleert hun inhoudshash.
function M.finalize_with_media(buf, article_path, done)
  local plan = plan_for(buf)
  if not plan then done(nil); return end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local command = export_command(plan, article_path)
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
      local path, error_message = exported_path(result.stdout)
      if path then vim.b[buf].gn_export = nil end
      done(path, error_message)
    end)
  end)
  if not started then done(nil, 'Foto-export kon niet worden gestart.') end
end

return M
