---@module scnvim.install
---@local

local path = require 'scnvim.path'
local M = {}

--- The class library folders this plugin ships.
---
--- `SCNvim` holds the editor-agnostic classes (SCNvim, SCNvimJSON, SCNvimDoc)
--- and is *not* IDE-gated, so it compiles under any sclang `-i` name — required
--- because LSP mode launches sclang as `-i vscode`.
---
--- `scide_scnvim` holds only the IDE-specific `Document` class. The `scide_`
--- prefix makes SuperCollider compile it only under `-i scnvim` (non-LSP mode);
--- in LSP mode the LanguageServer quark's Document takes over instead.
local folders = { 'SCNvim', 'scide_scnvim' }

local function link_target(name)
  local destination = path.get_user_extension_dir()
  vim.fn.mkdir(destination, 'p')
  return destination .. '/' .. name
end

--- Install the scnvim classes
---@local
function M.install()
  local root = path.get_plugin_root_dir()
  for _, name in ipairs(folders) do
    path.link(path.concat(root, name), link_target(name))
  end
end

--- Uninstall the scnvim classes
---@local
function M.uninstall()
  for _, name in ipairs(folders) do
    path.unlink(link_target(name))
  end
end

--- Check if classes are linked
---@return Absolute path to the primary (non-gated) extension link, or nil.
---@local
function M.check()
  -- the SCNvim folder holds the core classes; treat it as the install marker
  local target = link_target 'SCNvim'
  return path.is_symlink(target) and target or nil
end

return M
