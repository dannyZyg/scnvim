local install = require 'scnvim.install'
local path = require 'scnvim.path'

-- override for unit test runner: use the repo as the plugin root and a
-- throwaway extension dir so the real SuperCollider Extensions are untouched.
local sandbox = vim.fn.tempname()
path.get_plugin_root_dir = function()
  return vim.fn.expand '%:p:h:h'
end
path.get_user_extension_dir = function()
  vim.fn.mkdir(sandbox, 'p')
  return sandbox
end

describe('install', function()
  it('links both the gated and non-gated class folders', function()
    install.install()
    assert.not_nil(install.check())
    assert.is_true(path.is_symlink(sandbox .. '/SCNvim'))
    assert.is_true(path.is_symlink(sandbox .. '/scide_scnvim'))
  end)

  it('can unlink scnvim classes', function()
    install.uninstall()
    assert.is_nil(install.check())
    assert.is_false(path.is_symlink(sandbox .. '/SCNvim'))
    assert.is_false(path.is_symlink(sandbox .. '/scide_scnvim'))
    install.install() -- reset for next test
  end)
end)
