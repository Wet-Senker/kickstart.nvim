local M = {}
local activity = require('article_activity')

local function log_path()
  local directory = vim.env.TEXTTOOLS_LOG_DIR
  if type(directory) ~= 'string' or directory == '' then
    directory = vim.fn.expand('~/.texttools')
  end
  return directory .. '/pubble.log'
end
M.log_path = log_path

local function timestamp()
  local seconds, microseconds = vim.uv.gettimeofday()
  return os.date('!%Y-%m-%dT%H:%M:%S', seconds)
    .. string.format('.%03d+00:00', math.floor(microseconds / 1000))
end

local serial = 0
local function identifier(prefix, buf)
  serial = serial + 1
  return table.concat({
    prefix,
    tostring(vim.fn.getpid()),
    tostring(buf or 0),
    tostring(vim.uv.hrtime()),
    tostring(serial),
  }, '-')
end

local function append(entry)
  -- vim.system/uv-callbacks zijn fast events. vim.fn.expand/mkdir mogen daar
  -- niet draaien; anders slikte pcall iedere action_finished stil in.
  if vim.in_fast_event() then
    local pending = vim.deepcopy(entry)
    vim.schedule(function() append(pending) end)
    return true
  end
  local ok = pcall(function()
    local path = log_path()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
    local handle = assert(io.open(path, 'a'))
    handle:write(vim.json.encode(entry), '\n')
    handle:close()
  end)
  return ok
end
M._append = append

local function pack(...) return { n = select('#', ...), ... } end

local function valid_buffer(buf)
  return type(buf) == 'number' and vim.api.nvim_buf_is_valid(buf)
end

function M.workflow_id(buf)
  if not valid_buffer(buf) then return identifier('nvim-workflow', 0) end
  local existing = vim.b[buf].texttools_workflow_id
  if type(existing) == 'string' and existing ~= '' then return existing end
  local created = identifier('nvim-workflow', buf)
  vim.b[buf].texttools_workflow_id = created
  return created
end

local function source_for(buf)
  if not valid_buffer(buf) then return nil end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' then return nil end
  return vim.fn.resolve(vim.fn.fnamemodify(name, ':p'))
end

function M.start(buf, action, detail, quiet)
  local workflow_id = M.workflow_id(buf)
  local token = {
    action = tostring(action or 'Handeling'),
    action_id = identifier('nvim-action', buf),
    workflow_id = workflow_id,
    source = source_for(buf),
    started_ns = vim.uv.hrtime(),
    buf = buf,
    quiet = quiet,
  }
  append {
    ts = timestamp(),
    kind = 'workflow',
    event = 'action_started',
    client = 'nvim',
    run_id = workflow_id,
    workflow_id = workflow_id,
    source = token.source,
    action = token.action,
    action_id = token.action_id,
    detail = detail,
  }
  if not quiet then activity.start(buf, token.action_id, token.action) end
  return token
end

function M.finish(token, outcome, detail)
  if type(token) ~= 'table' or token.finished then return end
  token.finished = true
  -- De procescallback plant vaak eerst de daadwerkelijke bufferbewerking.
  -- Laat die uitkomst vóór de visuele voltooiing registreren. Exitcode 0 is
  -- op zichzelf geen bewijs dat het resultaat is toegepast.
  if not token.quiet then
    vim.schedule(function()
      activity.finish(token.buf, token.action_id, outcome == 'cancelled' and 'cancelled' or nil)
    end)
  end
  append {
    ts = timestamp(),
    kind = 'workflow',
    event = 'action_finished',
    client = 'nvim',
    run_id = token.workflow_id,
    workflow_id = token.workflow_id,
    source = token.source,
    action = token.action,
    action_id = token.action_id,
    outcome = outcome or 'unknown',
    duration_ms = math.max(0, math.floor((vim.uv.hrtime() - token.started_ns) / 1e6 + 0.5)),
    detail = detail,
  }
end

local function instrument(action, callback)
  return function(...)
    local buf = require('texttools_notify').source_buffer()
    if not activity.is_article(buf) then return callback(...) end
    local trace = M.start(buf, action, nil, true)
    local result = pack(pcall(callback, ...))
    M.finish(trace, result[1] and 'dispatched' or 'failed',
      not result[1] and { error = 'LuaCallbackError' } or nil)
    if not result[1] then error(result[2], 0) end
    return unpack(result, 2, result.n)
  end
end

-- Bestaande onafhankelijke acties houden hun eigen venster-/dialooggedrag.
function M.keymap(mode, lhs, callback, options)
  vim.keymap.set(mode, lhs, instrument('Texttools · ' .. lhs, callback), options)
end

function M.command(name, callback, options)
  vim.api.nvim_create_user_command(name, instrument('Texttools · :' .. name, callback), options)
end

-- Log uitsluitend de keuze en editiecodes: geen artikeltekst of vrije reden.
function M.decision(buf, action, choice, editions)
  append {
    ts = timestamp(),
    kind = 'workflow',
    event = 'decision',
    client = 'nvim',
    run_id = M.workflow_id(buf),
    workflow_id = M.workflow_id(buf),
    source = source_for(buf),
    action = action,
    choice = choice,
    editions = editions or {},
  }
end

-- Schrijf alleen vooraf benoemde, niet-vrije diagnosevelden. Zo kan de
-- tijdlijn uitleggen waarom een deterministische controle koos of vastliep,
-- zonder artikeltekst, adresregels of andere redactionele inhoud te loggen.
local diagnostic_keys = {
  status = true,
  reason = true,
  request_mode = true,
  chosen = true,
  literal_area_count = true,
  street_count = true,
  cache_hits = true,
  pdok_requests = true,
  pdok_matches = true,
  unresolved_count = true,
  lookup_error_types = true,
  location_id = true,
  keyword_count = true,
}

function M.diagnostic(buf, action, detail)
  local safe = {}
  for key, value in pairs(type(detail) == 'table' and detail or {}) do
    if diagnostic_keys[key] then safe[key] = value end
  end
  append(vim.tbl_extend('force', {
    ts = timestamp(),
    kind = 'workflow',
    event = 'diagnostic',
    client = 'nvim',
    run_id = M.workflow_id(buf),
    workflow_id = M.workflow_id(buf),
    source = source_for(buf),
    action = action,
  }, safe))
end

function M.environment(token)
  if type(token) ~= 'table' then return {} end
  return {
    TEXTTOOLS_RUN_ID = token.workflow_id,
    TEXTTOOLS_RUN_COMMAND = token.action,
    TEXTTOOLS_RUN_SOURCE = token.source or '',
  }
end

function M.with_environment(options, token)
  local result = vim.deepcopy(options or {})
  result.env = vim.tbl_extend('force', result.env or {}, M.environment(token))
  if type(token) == 'table' then
    result.texttools_activity = { action = token.action, id = token.action_id, buf = token.buf, tracked = true }
  end
  return result
end

local function open_summary(text)
  local lines = vim.split(vim.trim(text or ''), '\n', { plain = true })
  if #lines == 0 or (#lines == 1 and lines[1] == '') then
    lines = { 'Het Texttools-logboek bevat geen leesbare tijdlijn.' }
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'text'
  vim.bo[buf].modifiable = false
  require('buffer_navigation').show(buf)
  vim.keymap.set('n', 'q', function() require('buffer_navigation').back(buf) end, {
    buffer = buf,
    silent = true,
    desc = 'Texttools-logboek sluiten',
  })
end

function M.show(options)
  options = options or {}
  local source_buf = options.buf or vim.api.nvim_get_current_buf()
  source_buf = activity.source(source_buf) or source_buf
  local command = {
    require('texttools_commands').bin('python'),
    '-m',
    'texttools.execution_log_cli',
    '--limit',
    tostring(options.limit or 80),
  }
  local workflow_id = valid_buffer(source_buf)
      and vim.b[source_buf].texttools_workflow_id
      or nil
  local article_path = not options.latest and source_for(source_buf)
  if not options.latest and not article_path and not workflow_id and activity.is_article(source_buf) then
    workflow_id = M.workflow_id(source_buf)
  end
  local fallback
  if not options.latest and type(workflow_id) == 'string' and workflow_id ~= '' then
    fallback = vim.list_extend(vim.deepcopy(command), { '--id', workflow_id })
  end
  if article_path then vim.list_extend(command, { '--article', article_path })
  elseif fallback then command, fallback = fallback, nil end

  local function run(current, alternative)
    vim.system(current, { text = true }, function(result)
      if result.code ~= 0 and alternative then
        run(alternative)
        return
      end
      vim.schedule(function()
        local output = result.stderr ~= '' and result.code ~= 0 and result.stderr or result.stdout
        open_summary(output ~= '' and output or 'Het Texttools-logboek kon niet worden gelezen.')
      end)
    end)
  end
  run(command, fallback)
end

function M.setup()
  vim.api.nvim_create_user_command('TexttoolsLog', function(command)
    M.show { latest = command.bang }
  end, {
    bang = true,
    desc = 'Toon de veilige Texttools-tijdlijn (! = laatste workflow)',
    force = true,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = vim.api.nvim_create_augroup('texttools_workflow_log', { clear = true }),
    callback = function(event)
      if activity.is_article(event.buf) then
        M.diagnostic(event.buf, 'Artikel · Opslaan', { status = 'saved' })
      end
    end,
  })
end

return M
