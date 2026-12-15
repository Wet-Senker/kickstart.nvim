local M = {}

local function with_archive_root(callback)
  local python = require("texttools_commands").bin("python")
  local notify = require("texttools_notify").notify
  local started, err = pcall(vim.system,
    { python, "-m", "texttools.pubble_archive", "--root", "--json" },
    { text = true, timeout = 5000 }, vim.schedule_wrap(function(result)
      if result.code ~= 0 then
        local message = vim.trim(result.stderr or "")
        notify(message ~= "" and message or "Pubble Archief is niet beschikbaar.", vim.log.levels.ERROR)
        return
      end
      local ok, data = pcall(vim.json.decode, result.stdout or "")
      if not ok or type(data) ~= "table" or type(data.path) ~= "string" or data.path == "" then
        notify("Texttools gaf geen geldig archiefpad terug.", vim.log.levels.ERROR)
        return
      end
      callback(data.path)
    end))
  if not started then
    notify("Texttools kon niet worden gestart. " .. tostring(err), vim.log.levels.ERROR)
  end
end

-- Alle .md's onder het archief, nieuwste bestand eerst (op mtime). Bewust op
-- mtime en niet op bestandsnaam: het archief bevat naast YYYYMMDD-namen ook
-- fallbacknamen (verzenden-<epoch>, x_Naam) in een Historisch-submap, waar een
-- naam-sortering de volgorde zou verstoren.
local function archive_markdown_files(root)
  local files = {}
  local function scan(dir)
    local handle = vim.uv.fs_scandir(dir)
    if not handle then return end
    while true do
      local name, typ = vim.uv.fs_scandir_next(handle)
      if not name then break end
      local full = dir .. "/" .. name
      if typ == "directory" then
        scan(full)
      elseif name:match("%.md$") then
        local st = vim.uv.fs_stat(full)
        table.insert(files, { path = full, mtime = st and st.mtime.sec or 0 })
      end
    end
  end
  scan(root)
  table.sort(files, function(a, b) return a.mtime > b.mtime end)

  local paths = {}
  for _, f in ipairs(files) do table.insert(paths, f.path) end
  return paths
end
M._archive_markdown_files = archive_markdown_files

local function find_articles(root)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local make_entry = require("telescope.make_entry")

  pickers.new({}, {
    prompt_title = "Pubble-archief · artikelen (nieuwste eerst)",
    -- sorting_strategy = "ascending": de eerste finder-regel (nieuwste)
    -- staat bovenaan. Typen filtert daarna fuzzy zoals gebruikelijk.
    sorting_strategy = "ascending",
    finder = finders.new_table {
      results = archive_markdown_files(root),
      entry_maker = make_entry.gen_from_file { cwd = root },
    },
    sorter = conf.file_sorter {},
    previewer = conf.file_previewer {},
  }):find()
end

function M.find_articles()
  with_archive_root(find_articles)
end

function M.search_contents()
  with_archive_root(function(root)
    require("telescope.builtin").live_grep {
      cwd = root,
      prompt_title = "Pubble-archief · inhoud",
      glob_pattern = "*.md",
    }
  end)
end

function M.setup()
  require('workflow_log').command("PubbleArchief", M.find_articles, {
    desc = "Zoek artikelen in het operationele Pubble-archief",
  })
  require('workflow_log').command("PubbleArchiefZoek", M.search_contents, {
    desc = "Zoek in de inhoud van het operationele Pubble-archief",
  })
  require('workflow_log').keymap("n", "<leader>pa", M.find_articles, { desc = "[P]ubble-archief: [A]rtikelen" })
  require('workflow_log').keymap("n", "<leader>ps", M.search_contents, { desc = "[P]ubble-archief: inhoud doorzoeken" })
end

return M
