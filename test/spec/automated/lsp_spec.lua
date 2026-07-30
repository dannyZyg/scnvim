local config = require 'scnvim.config'
local lsp = require 'scnvim.lsp'
local eq = assert.are.same
local uv = vim.loop

local function frame(body)
  return string.format('Content-Length: %d\r\n\r\n%s', #body, body)
end

describe('lsp', function()
  after_each(function()
    lsp.stop()
    config.resolve {}
  end)

  it('is disabled by default', function()
    config.resolve {}
    assert.is_false(lsp.enabled())
  end)

  it('is enabled via config', function()
    config.resolve { lsp = { enabled = true } }
    assert.is_true(lsp.enabled())
  end)

  it('builds the spawn environment with distinct ports and forwards PATH', function()
    config.resolve { lsp = { enabled = true } }
    local env = lsp.make_env()
    local vars, path_ok = {}, false
    for _, e in ipairs(env) do
      local key, val = e:match '^(SCLANG_LSP_%w+)=(.*)$'
      if key then
        vars[key] = val
      end
      if e:match '^PATH=' then
        path_ok = true
      end
    end
    eq('1', vars.SCLANG_LSP_ENABLE)
    assert.not_nil(vars.SCLANG_LSP_CLIENTPORT)
    assert.not_nil(vars.SCLANG_LSP_SERVERPORT)
    assert.are_not.equal(vars.SCLANG_LSP_CLIENTPORT, vars.SCLANG_LSP_SERVERPORT)
    assert.is_true(path_ok)
  end)

  it('does not consume output when disabled', function()
    config.resolve {}
    assert.is_false(lsp.handle_output '***LSP READY***')
  end)

  it('completes an LSP handshake through the UDP transport', function()
    config.resolve { lsp = { enabled = true } }
    lsp.make_env()
    local st = lsp._state()

    -- mock quark listening where sclang would
    local mock = uv.new_udp 'inet'
    mock:bind('127.0.0.1', st.client_port, { reuseaddr = true })
    local buf = ''
    mock:recv_start(vim.schedule_wrap(function(err, chunk)
      assert(not err, err)
      if not chunk then
        return
      end
      buf = buf .. chunk
      while true do
        local he = buf:find('\r\n\r\n', 1, true)
        if not he then
          break
        end
        local len = tonumber(buf:sub(1, he - 1):match 'Content%-Length: (%d+)')
        local bs = he + 4
        if #buf < bs + len - 1 then
          break
        end
        local msg = vim.json.decode(buf:sub(bs, bs + len - 1))
        buf = buf:sub(bs + len)
        if msg.method == 'initialize' then
          local reply = frame(vim.json.encode {
            id = msg.id,
            result = { capabilities = { completionProvider = { triggerCharacters = { '~' } } } },
          })
          -- split across datagrams to exercise reassembly
          local half = math.floor(#reply / 2)
          mock:send(reply:sub(1, half), '127.0.0.1', st.server_port, function() end)
          mock:send(reply:sub(half + 1), '127.0.0.1', st.server_port, function() end)
        end
      end
    end))

    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_option(bufnr, 'filetype', 'supercollider')
    vim.api.nvim_set_current_buf(bufnr)

    assert.is_true(lsp.handle_output '***LSP READY***')

    local get_clients = vim.lsp.get_clients or vim.lsp.get_active_clients
    local ok = vim.wait(4000, function()
      local cs = get_clients { name = 'scnvim-supercollider' }
      return #cs > 0 and cs[1].initialized == true
    end, 20)

    local cs = get_clients { name = 'scnvim-supercollider' }
    assert.is_true(ok)
    eq(1, #cs)
    assert.not_nil(cs[1].server_capabilities.completionProvider)

    mock:recv_stop()
    mock:close()
  end)

  it('sends a large message across multiple datagrams without EMSGSIZE', function()
    config.resolve { lsp = { enabled = true } }
    lsp.make_env()
    local st = lsp._state()

    -- a mock quark that reassembles by Content-Length and echoes back the byte
    -- length it received, so we can assert the whole payload arrived intact
    local mock = uv.new_udp 'inet'
    mock:bind('127.0.0.1', st.client_port, { reuseaddr = true })
    local buf = ''
    mock:recv_start(vim.schedule_wrap(function(err, chunk)
      assert(not err, err)
      if not chunk then
        return
      end
      buf = buf .. chunk
      while true do
        local he = buf:find('\r\n\r\n', 1, true)
        if not he then
          break
        end
        local len = tonumber(buf:sub(1, he - 1):match 'Content%-Length: (%d+)')
        local bs = he + 4
        if #buf < bs + len - 1 then
          break
        end
        local msg = vim.json.decode(buf:sub(bs, bs + len - 1))
        buf = buf:sub(bs + len)
        if msg.method == 'initialize' then
          local reply = frame(vim.json.encode {
            id = msg.id,
            result = { capabilities = {} },
          })
          mock:send(reply, '127.0.0.1', st.server_port, function() end)
        elseif msg.method == 'test/large' then
          local reply = frame(vim.json.encode {
            id = msg.id,
            result = { received = #msg.params.blob },
          })
          mock:send(reply, '127.0.0.1', st.server_port, function() end)
        end
      end
    end))

    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_option(bufnr, 'filetype', 'supercollider')
    vim.api.nvim_set_current_buf(bufnr)
    lsp.handle_output '***LSP READY***'

    local get_client = vim.lsp.get_client_by_id
    assert.is_true(vim.wait(4000, function()
      local c = st.client_id and get_client(st.client_id)
      return c ~= nil and c.initialized == true
    end, 20))

    -- a payload well over the macOS 9216-byte per-datagram limit
    local blob = string.rep('x', 40000)
    local client = get_client(st.client_id)
    local got
    client.rpc.request('test/large', { blob = blob }, function(_, result)
      got = result
    end)

    assert.is_true(vim.wait(4000, function()
      return got ~= nil
    end, 20))
    eq(40000, got.received)

    mock:recv_stop()
    mock:close()
  end)

  it('warns and tears down if the initialize handshake times out', function()
    config.resolve { lsp = { enabled = true } }
    lsp.HANDSHAKE_TIMEOUT_MS = 150
    lsp.make_env()

    -- a mock that binds the port but never answers `initialize`, simulating a
    -- dead/stolen client_port (marker posted, transport unusable)
    local st = lsp._state()
    local mock = uv.new_udp 'inet'
    mock:bind('127.0.0.1', st.client_port, { reuseaddr = true })

    local messages = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end

    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_option(bufnr, 'filetype', 'supercollider')
    vim.api.nvim_set_current_buf(bufnr)
    lsp.handle_output '***LSP READY***'

    local function saw_timeout()
      for _, m in ipairs(messages) do
        if type(m) == 'string' and m:find('timed out', 1, true) then
          return true
        end
      end
      return false
    end

    vim.wait(2000, saw_timeout, 20)
    vim.notify = orig_notify

    assert.is_true(saw_timeout())
    -- bridge was torn down
    eq(nil, lsp._state().recv)

    mock:recv_stop()
    mock:close()
  end)

  it('warns if sclang exits before the LanguageServer initialized', function()
    config.resolve { lsp = { enabled = true } }
    lsp.make_env()
    lsp.on_spawn() -- arms the ready-marker timer, marking startup in progress

    local warned
    local orig_notify = vim.notify
    vim.notify = function(msg)
      warned = msg
    end
    lsp.on_sclang_exit()
    vim.notify = orig_notify

    assert.not_nil(warned)
    assert.is_true(warned:find('before the LanguageServer', 1, true) ~= nil)
  end)

  it('does not warn on a deliberate stop before init', function()
    config.resolve { lsp = { enabled = true } }
    lsp.make_env()
    lsp.on_spawn()
    lsp.mark_stopping()

    local warned
    local orig_notify = vim.notify
    vim.notify = function(msg)
      warned = msg
    end
    lsp.on_sclang_exit()
    vim.notify = orig_notify

    eq(nil, warned)
  end)
end)
