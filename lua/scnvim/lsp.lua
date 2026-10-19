--- LSP bridge.
--- Boots the LanguageServer.quark *inside* scnvim's own sclang process and
--- relays neovim's LSP client to the quark's UDP ports entirely in-process.
---
--- This gives live-environment completions (e.g. `~myVar` defined at runtime)
--- because completion and evaluation then share a single interpreter and thus a
--- single `currentEnvironment`.
---@module scnvim.lsp
---@local

local config = require 'scnvim.config'

local uv = vim.loop
local M = {}

--- The marker the quark posts on stdout once `LSPConnection.start` completes.
local READY_MARKER = '***LSP READY***'

--- How long to wait for the ready marker before assuming the quark is absent.
M.READY_TIMEOUT_MS = 5000

--- How long to wait for the LSP `initialize` handshake to complete after the
--- client has been created. A timeout here means the marker was posted but the
--- transport is dead — typically a stolen `client_port` (the quark swallows the
--- bind failure and posts the marker anyway).
M.HANDSHAKE_TIMEOUT_MS = 5000

--- A fresh state table. Reset on every sclang (re)start.
local function new_state()
  return {
    client_port = nil, -- editor -> sclang (quark listens here)
    server_port = nil, -- sclang -> editor (we listen here)
    recv = nil, -- vim.loop udp handle we bind to server_port
    client_id = nil, -- neovim lsp client id
    autocmd = nil, -- FileType autocmd id
    timer = nil, -- ready-marker timeout timer
    handshake_timer = nil, -- initialize handshake timeout timer
    ready = false, -- saw the ***LSP READY*** marker
    initialized = false, -- the lsp client completed `initialize`
    stopping = false, -- sclang is being stopped on purpose (no warning)
    notified_missing = false,
    send_queue = {}, -- framed messages awaiting transmission
    sending = false, -- a message is currently being drained onto the wire
  }
end

--- Internal state, reset on every sclang (re)start.
local state = new_state()

--- Stop and close a libuv timer if it exists.
---@local
local function close_timer(timer)
  if timer then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
  end
end

--- Internal state accessor (used by tests and health checks).
---@local
function M._state()
  return state
end

--- Return true if the LSP bridge is enabled in the user config.
function M.enabled()
  return config.lsp and config.lsp.enabled or false
end

--- Find a free UDP port by binding an ephemeral socket and reading it back.
--- The socket is closed immediately, so there is a small race before the real
--- listener claims the port, but this is fine for localhost use.
---@return A free port number.
local function find_free_port()
  local handle = assert(uv.new_udp 'inet', 'Could not create UDP handle')
  -- reuseaddr improves the odds sclang can re-bind this port in the window
  -- between our close() and its own bind (vscode-supercollider uses the
  -- equivalent `exclusive: false` for the same reason).
  handle:bind('127.0.0.1', 0, { reuseaddr = true })
  local port = handle:getsockname().port
  handle:close()
  return port
end

--- Reserve the ports used by the bridge and build the environment additions
--- that make the quark boot inside sclang.
---
--- libuv's `options.env` *replaces* the inherited environment rather than
--- merging, so this forwards the current environment and appends our vars.
---@return A list of `KEY=VALUE` strings suitable for `uv.spawn` `options.env`.
function M.make_env()
  -- server_port is the one *we* listen on, so bind it up front and keep the
  -- handle. client_port is opened by sclang, so we only need a free number.
  state.recv = assert(uv.new_udp 'inet', 'Could not create UDP handle')
  state.recv:bind('127.0.0.1', 0, { reuseaddr = true })
  state.server_port = state.recv:getsockname().port
  state.client_port = find_free_port()

  local env = {}
  for key, value in pairs(vim.fn.environ()) do
    env[#env + 1] = string.format('%s=%s', key, value)
  end
  env[#env + 1] = 'SCLANG_LSP_ENABLE=1'
  env[#env + 1] = 'SCLANG_LSP_CLIENTPORT=' .. state.client_port
  env[#env + 1] = 'SCLANG_LSP_SERVERPORT=' .. state.server_port
  return env
end

--- Frame a JSON-RPC body as an LSP message.
--- Only a bare `Content-Length` header is emitted; a `Content-Type` line would
--- break the quark's incoming header regex.
---@local
local function frame(body)
  return string.format('Content-Length: %d\r\n\r\n%s', #body, body)
end

--- Maximum bytes per outgoing datagram.
--- A single UDP datagram cannot exceed the OS limit (macOS caps
--- `net.inet.udp.maxdgram` at 9216 by default), so a large framed message —
--- e.g. a `didOpen`/`didChange` carrying a whole buffer — must be split across
--- several datagrams. The receive side (`drain`) already reassembles by
--- `Content-Length`, so any chunking that preserves byte order is transparent.
local MAX_DATAGRAM = 8192

--- Drain the send queue one message at a time. A message larger than
--- `MAX_DATAGRAM` is split across several datagrams whose sends are chained
--- through their callbacks, so its chunks leave in order. Crucially, the *next*
--- queued message is not started until the current one has been fully sent —
--- otherwise chunks from concurrent messages would interleave on the wire and
--- corrupt the receiver's `Content-Length` reassembly.
---@local
local function pump_send_queue()
  if state.sending then
    return
  end
  local framed = table.remove(state.send_queue, 1)
  if not framed then
    return
  end
  state.sending = true

  local function send_chunk(offset)
    if not state.recv or state.recv:is_closing() then
      state.sending = false
      return
    end
    if offset > #framed then
      -- this message is done; move on to the next
      state.sending = false
      pump_send_queue()
      return
    end
    local chunk = framed:sub(offset, offset + MAX_DATAGRAM - 1)
    state.recv:send(chunk, '127.0.0.1', state.client_port, function(err)
      if err then
        vim.schedule(function()
          vim.notify('[scnvim] LSP send error: ' .. err, vim.log.levels.WARN)
        end)
        state.sending = false
        pump_send_queue()
        return
      end
      send_chunk(offset + MAX_DATAGRAM)
    end)
  end

  send_chunk(1)
end

--- Queue an already-framed message for transmission to the quark.
---@local
local function send_framed(framed)
  if not state.recv then
    return false
  end
  state.send_queue[#state.send_queue + 1] = framed
  pump_send_queue()
  return true
end

--- Send an already-encoded JSON-RPC message to the quark.
---@local
local function udp_send(body)
  return send_framed(frame(body))
end

--- Build the in-process RPC transport object passed to `vim.lsp.start`.
--- Neovim calls this table instead of writing to a child process's stdin.
---@local
local function make_transport(dispatchers)
  local message_id = 0
  local callbacks = {}
  local closing = false
  local buffer = ''

  --- Pull complete `Content-Length` framed messages out of the receive buffer.
  local function drain()
    while true do
      local header_end = buffer:find('\r\n\r\n', 1, true)
      if not header_end then
        return
      end
      local header = buffer:sub(1, header_end - 1)
      local length = header:match 'Content%-Length: (%d+)'
      if not length then
        -- malformed header, drop up to the separator and keep going
        buffer = buffer:sub(header_end + 4)
      else
        length = tonumber(length)
        local body_start = header_end + 4
        if #buffer < body_start + length - 1 then
          return -- wait for more datagrams; a message can span several
        end
        local body = buffer:sub(body_start, body_start + length - 1)
        buffer = buffer:sub(body_start + length)
        local ok, decoded = pcall(vim.json.decode, body)
        if ok and decoded then
          M._dispatch(decoded, dispatchers, callbacks)
        end
      end
    end
  end

  state.recv:recv_start(vim.schedule_wrap(function(err, chunk)
    if err then
      vim.notify('[scnvim] LSP recv error: ' .. err, vim.log.levels.WARN)
      return
    end
    if chunk then
      buffer = buffer .. chunk
      drain()
    end
  end))

  local function encode(msg)
    return vim.json.encode(msg)
  end

  local transport = {}

  function transport.request(method, params, callback, notify_reply_callback)
    message_id = message_id + 1
    local id = message_id
    callbacks[id] = callback
    local msg = { jsonrpc = '2.0', id = id, method = method }
    if params ~= nil then
      msg.params = params
    end
    if not udp_send(encode(msg)) then
      callbacks[id] = nil
      return false
    end
    if notify_reply_callback then
      notify_reply_callback(id)
    end
    return true, id
  end

  function transport.notify(method, params)
    local msg = { jsonrpc = '2.0', method = method }
    if params ~= nil then
      msg.params = params
    end
    return udp_send(encode(msg))
  end

  function transport.is_closing()
    return closing
  end

  function transport.terminate()
    if closing then
      return
    end
    closing = true
    -- frees the shared handle so the next transport can recv_start on it
    if state.recv and not state.recv:is_closing() then
      state.recv:recv_stop()
    end
    if dispatchers.on_exit then
      dispatchers.on_exit(0, 0)
    end
  end

  return transport
end

--- Stop the neovim LSP client and forget everything tied to it, keeping the
--- UDP handle and ports so a new client can reconnect after a recompile.
--- Stopping is synchronous (the transport's `terminate` runs immediately), so
--- the old client is already `is_stopped()` and `vim.lsp.start` won't reuse it.
---@local
local function reset_client()
  if state.autocmd then
    pcall(vim.api.nvim_del_autocmd, state.autocmd)
  end
  if state.client_id then
    local client = vim.lsp.get_client_by_id(state.client_id)
    if client then
      pcall(function()
        client:stop(true)
      end)
    end
  end
  close_timer(state.handshake_timer)
  state.handshake_timer = nil
  state.autocmd = nil
  state.client_id = nil
  state.initialized = false
  state.notified_missing = false
  -- `sending` is left alone: a chunked message already in flight must finish
  -- before the next one starts, or their datagrams would interleave
  state.send_queue = {}
end

--- Route a decoded JSON-RPC message to the right neovim dispatcher.
---@local
function M._dispatch(decoded, dispatchers, callbacks)
  local id = decoded.id
  if type(decoded.method) == 'string' and id ~= nil then
    -- server -> client request; respond with the dispatcher's result
    local ok, result, err = pcall(dispatchers.server_request, decoded.method, decoded.params)
    local response = { jsonrpc = '2.0', id = id }
    if ok then
      if err then
        response.error = err
      else
        response.result = result
      end
    else
      response.error = { code = -32603, message = tostring(result) }
    end
    udp_send(vim.json.encode(response))
  elseif id ~= nil then
    -- response to a request we sent
    local callback = callbacks[id]
    if callback then
      callbacks[id] = nil
      callback(decoded.error, decoded.result)
    end
  elseif type(decoded.method) == 'string' then
    -- notification
    dispatchers.notification(decoded.method, decoded.params)
  end
end

--- Arm the handshake timeout. Fires if the client never reaches `initialize`,
--- which means the marker was posted but the transport is dead.
---@local
local function arm_handshake_timeout()
  state.handshake_timer = uv.new_timer()
  state.handshake_timer:start(
    M.HANDSHAKE_TIMEOUT_MS,
    0,
    vim.schedule_wrap(function()
      close_timer(state.handshake_timer)
      state.handshake_timer = nil
      if not state.initialized and not state.notified_missing then
        state.notified_missing = true
        vim.notify(
          '[scnvim] LSP initialize timed out — completions disabled (possible port conflict)',
          vim.log.levels.WARN
        )
        M.stop() -- tear down the dead bridge; sclang keeps running
      end
    end)
  )
end

--- Start (or reuse) the neovim LSP client and attach supercollider buffers.
---@local
local function start_client()
  local function attach(bufnr)
    local first = state.client_id == nil
    local client_id = vim.lsp.start({
      name = 'scnvim-supercollider',
      cmd = function(dispatchers)
        return make_transport(dispatchers)
      end,
      root_dir = uv.cwd(),
      on_init = function()
        state.initialized = true
        close_timer(state.handshake_timer)
        state.handshake_timer = nil
      end,
    }, { bufnr = bufnr })
    if client_id then
      state.client_id = client_id
      -- only start counting once a client actually exists; if no supercollider
      -- buffer is open yet, the client (and this timer) waits for the autocmd.
      if first then
        arm_handshake_timeout()
      end
    end
  end

  -- attach any already-open supercollider buffers
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      local ft = vim.api.nvim_buf_get_option(bufnr, 'filetype')
      if ft == 'supercollider' then
        attach(bufnr)
      end
    end
  end

  -- and attach future ones
  state.autocmd = vim.api.nvim_create_autocmd('FileType', {
    pattern = 'supercollider',
    callback = function(args)
      attach(args.buf)
    end,
  })
end

--- Handle a line of sclang output.
--- Returns true if the line was the ready marker and should be stripped from
--- the post window.
---@param line A complete line of sclang output.
---@return True if the line was consumed.
function M.handle_output(line)
  if not M.enabled() then
    return false
  end
  if line:find(READY_MARKER, 1, true) then
    local recompiled = state.ready
    if recompiled then
      reset_client()
    end
    state.ready = true
    close_timer(state.timer)
    state.timer = nil
    -- no delay needed on a recompile: reset_client() stops the old client
    -- synchronously, so vim.lsp.start's is_stopped() check won't reuse it
    vim.schedule(start_client)
    return true
  end
  return false
end

--- Called from sclang.start after the process has spawned. Arms the timeout
--- that warns the user if the quark never announces itself.
function M.on_spawn()
  if not M.enabled() then
    return
  end
  state.timer = uv.new_timer()
  state.timer:start(
    M.READY_TIMEOUT_MS,
    0,
    vim.schedule_wrap(function()
      close_timer(state.timer)
      state.timer = nil
      if not state.ready and not state.notified_missing then
        state.notified_missing = true
        vim.notify(
          '[scnvim] LanguageServer.quark not found — live-environment completions disabled',
          vim.log.levels.WARN
        )
      end
    end)
  )
end

--- Mark that sclang is being stopped deliberately, so a subsequent exit is not
--- reported as an initialization failure.
function M.mark_stopping()
  state.stopping = true
end

--- Called when the sclang process exits. Detects the case where sclang died
--- before the LSP bridge finished initializing and warns once, then tears down.
function M.on_sclang_exit()
  if
    M.enabled()
    and not state.stopping
    and not state.initialized
    and not state.notified_missing
    -- only meaningful if we were actually trying to bring the bridge up
    and (state.ready or state.timer ~= nil)
  then
    state.notified_missing = true
    vim.notify('[scnvim] sclang exited before the LanguageServer initialized', vim.log.levels.WARN)
  end
  M.stop()
end

--- Tear everything down. Safe to call when nothing was started.
function M.stop()
  reset_client()
  close_timer(state.timer)
  if state.recv and not state.recv:is_closing() then
    state.recv:close()
  end
  state = new_state()
end

return M
