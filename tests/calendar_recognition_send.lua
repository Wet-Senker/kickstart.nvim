local ai = require('ai_text')
local calls, prompts, response = 0, 0, nil
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  'e: B', '', '=== ARTIKEL ===', '', 'Concert', '', 'KAMPEN - De zaal gaat open.',
  '', '## Niet voor publicatie', '', 'Privétekst.',
})

vim.system = function(command, options, done)
  assert(command[2] == '-m' and command[3] == 'texttools.calendar_signal',
    'herkenning startte onverwacht voorbereiding of verzending')
  assert(not options.stdin:find('Privétekst', 1, true))
  calls = calls + 1
  response = done
  return {}
end
ai._calendar_send_confirm = function(score)
  assert(score == 8)
  prompts = prompts + 1
  return 0
end

local candidate = { code = 0, stdout = vim.json.encode({
  version = 1, score = 8, candidate = true, date_count = 1,
}) }
local function finish(result)
  response(result)
  assert(vim.wait(1000, function() return not vim.b[buf].calendar_send_inspection_pending end))
end

ai.pubble_send(buf)
ai.pubble_send(buf)
assert(calls == 1, 'dubbele aw startte een tweede herkenning')
vim.api.nvim_buf_set_lines(buf, 6, 7, false, { 'KAMPEN - Eigen nieuwe artikeltekst.' })
finish(candidate)
assert(prompts == 0, 'oude herkenning opende alsnog een vraag')

ai.pubble_send(buf)
finish({ code = 1, stdout = '' })
assert(calls == 2 and prompts == 0, 'herkenningsfout zette verzending toch voort')

ai.pubble_send(buf)
finish(candidate)
ai.pubble_send(buf)
assert(calls == 3 and prompts == 2, 'dezelfde artikeltekst werd onnodig opnieuw herkend')
print('calendar recognition send: OK')
