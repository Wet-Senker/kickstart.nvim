-- Headless test: het archief sorteert .md's nieuwste-bestand-eerst (mtime).
-- Draai met:  nvim --headless -l tests/archive_sort.lua

package.loaded["pubble_archive"] = nil
local test_file = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(test_file, ":h:h")
vim.opt.runtimepath:prepend(repo_root)
local M = dofile(repo_root .. "/lua/pubble_archive.lua")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/2026/07/Historisch", "p")

local function touch(rel, mtime)
  local p = tmp .. "/" .. rel
  vim.fn.writefile({ "inhoud" }, p)
  vim.uv.fs_utime(p, mtime, mtime)
end

-- Bewust namen die op naam-sortering de verkeerde volgorde zouden geven,
-- maar op mtime juist: oudste naam = nieuwste bestand.
touch("2026/07/20260701 Oud bericht.md", 1000)
touch("2026/07/Historisch/verzenden-9999.md", 2000)
touch("2026/07/20260724 Nieuw bericht.md", 3000)

local files = M._archive_markdown_files(tmp)
assert(#files == 3, "verwacht 3 bestanden, kreeg " .. #files)
assert(files[1]:match("20260724 Nieuw"), "nieuwste (mtime 3000) hoort bovenaan")
assert(files[2]:match("verzenden%-9999"), "middelste (mtime 2000) als tweede")
assert(files[3]:match("20260701 Oud"), "oudste (mtime 1000) onderaan")

vim.fn.delete(tmp, "rf")
print("archive sort: OK")

local shared = vim.fn.tempname() .. " gedeelde opslag"
local root = shared .. "/Pubble Archief"
vim.env.TEXTTOOLS_SHARED_DIR = shared
vim.env.TEXTTOOLS_ARCHIVE_DIR = nil
local opened, failure
package.loaded["telescope.builtin"] = {
  live_grep = function(options) opened = options.cwd end,
}
package.loaded["texttools_notify"] = {
  notify = function(message) failure = message end,
}
M.search_contents()
assert(vim.wait(6000, function() return failure ~= nil end), "ontbrekend archief niet gemeld")
assert(failure:find("Pubble Archief is niet beschikbaar", 1, true), failure)
assert(not opened and vim.fn.isdirectory(shared) == 0, "zoekactie maakte een archief aan")

vim.fn.mkdir(root, "p")
M.search_contents()
assert(vim.wait(6000, function() return opened ~= nil end), "archiefzoeker niet geopend")
assert(opened == root, "NeoVim gebruikt het gedeelde pad niet")
vim.fn.delete(shared, "rf")
print("archive root: OK")
