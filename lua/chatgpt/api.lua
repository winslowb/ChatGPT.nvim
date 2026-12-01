local job = require("plenary.job")
local Config = require("chatgpt.config")
local logger = require("chatgpt.common.logger")
local Utils = require("chatgpt.utils")

local Api = {}

function Api.completions(custom_params, cb)
  local openai_params = Utils.collapsed_openai_params(Config.options.openai_params)
  local params = vim.tbl_extend("keep", custom_params, openai_params)
  Api.make_call(Api.COMPLETIONS_URL, params, cb)
end

function Api.chat_completions(custom_params, cb, should_stop)
  local openai_params = Utils.collapsed_openai_params(Config.options.openai_params)
  local params = vim.tbl_extend("keep", custom_params, openai_params)
  -- the custom params contains <dynamic> if model is not constant but function
  -- therefore, use collapsed openai params (with function evaluated to get model) if that is the case
  if params.model == "<dynamic>" then
    params.model = openai_params.model
  end
  local stream = params.stream or false
  if stream then
    local raw_chunks = ""
    local state = "START"

    cb = vim.schedule_wrap(cb)

    local extra_curl_params = Config.options.extra_curl_params
    -- Capture the response headers so the Hermes session id can be surfaced:
    -- X-Hermes-Session-Id arrives with the stream, so the id is known before the
    -- answer finishes (and before the window might be closed).
    local header_file = vim.fn.tempname()
    local header_read = false
    local function capture_session_id()
      if header_read then
        return
      end
      header_read = true
      local fd = io.open(header_file, "r")
      if not fd then
        return
      end
      local text = fd:read("*a") or ""
      fd:close()
      os.remove(header_file)
      local id = text:match("[Xx]%-Hermes%-Session%-Id:%s*([%w%-_%.]+)")
      if id then
        Api.last_session_id = id
        if Api.on_session_id then
          Api.on_session_id(id)
        end
      end
    end

    local args = {
      "--silent",
      "--show-error",
      "--no-buffer",
      "-D",
      header_file,
      Api.CHAT_COMPLETIONS_URL,
      "-H",
      "Content-Type: application/json",
      "-H",
      Api.AUTHORIZATION_HEADER,
      "-d",
      vim.json.encode(params),
    }

    if extra_curl_params ~= nil then
      for _, param in ipairs(extra_curl_params) do
        table.insert(args, param)
      end
    end

    Api.exec(
      "curl",
      args,
      function(chunk)
        capture_session_id()
        local ok, json = pcall(vim.json.decode, chunk)
        if ok and json ~= nil then
          if json.error ~= nil then
            cb(json.error.message, "ERROR")
            return
          end
        end
        for line in chunk:gmatch("[^\n]+") do
          local raw_json = string.gsub(line, "^data: ", "")
          if raw_json == "[DONE]" then
            cb(raw_chunks, "END")
          else
            ok, json = pcall(vim.json.decode, raw_json, {
              luanil = {
                object = true,
                array = true,
              },
            })
            if ok and json ~= nil then
              if
                json
                and json.choices
                and json.choices[1]
                and json.choices[1].delta
                and json.choices[1].delta.content
              then
                cb(json.choices[1].delta.content, state)
                raw_chunks = raw_chunks .. json.choices[1].delta.content
                state = "CONTINUE"
              end
            end
          end
        end
      end,
      function(err, _)
        cb(err, "ERROR")
      end,
      should_stop,
      function()
        cb(raw_chunks, "END")
      end
    )
  else
    Api.make_call(Api.CHAT_COMPLETIONS_URL, params, cb)
  end
end

local EDIT_SYSTEM_PROMPT = [[You are a code editing assistant. Apply the requested changes to the provided code.

Rules:
- Output ONLY the modified code, nothing else
- Do NOT wrap the code in markdown code blocks or backticks
- Preserve the original indentation and code style
- Only change what is necessary to fulfill the request
- Keep all unrelated code exactly as it was]]

function Api.edits(custom_params, cb)
  local messages = {
    { role = "system", content = EDIT_SYSTEM_PROMPT },
    { role = "user", content = custom_params.input or "" },
    { role = "user", content = custom_params.instruction or "Apply the requested changes" },
  }

  local params = {
    model = custom_params.model or Config.options.openai_edit_params.model,
    messages = messages,
    temperature = custom_params.temperature,
    top_p = custom_params.top_p,
  }

  Api.chat_completions(params, cb)
end

function Api.make_call(url, params, cb)
  TMP_MSG_FILENAME = os.tmpname()
  local f = io.open(TMP_MSG_FILENAME, "w+")
  if f == nil then
    vim.notify("Cannot open temporary message file: " .. TMP_MSG_FILENAME, vim.log.levels.ERROR)
    return
  end
  f:write(vim.fn.json_encode(params))
  f:close()

  local args = {
    url,
    "-H",
    "Content-Type: application/json",
    "-H",
    Api.AUTHORIZATION_HEADER,
    "-d",
    "@" .. TMP_MSG_FILENAME,
  }

  local extra_curl_params = Config.options.extra_curl_params
  if extra_curl_params ~= nil then
    for _, param in ipairs(extra_curl_params) do
      table.insert(args, param)
    end
  end

  Api.job = job
    :new({
      command = "curl",
      args = args,
      on_exit = vim.schedule_wrap(function(response, exit_code)
        Api.handle_response(response, exit_code, cb)
      end),
    })
    :start()
end

Api.handle_response = vim.schedule_wrap(function(response, exit_code, cb)
  os.remove(TMP_MSG_FILENAME)
  if exit_code ~= 0 then
    vim.notify("An Error Occurred ...", vim.log.levels.ERROR)
    cb("ERROR: API Error")
  end

  local result = table.concat(response:result(), "\n")
  local json = vim.fn.json_decode(result)
  if json == nil then
    cb("No Response.")
  elseif json.error then
    cb("// API ERROR: " .. json.error.message)
  else
    local message = json.choices[1].message
    if message ~= nil then
      local message_response
      local first_message = json.choices[1].message
      if first_message.function_call then
        message_response = vim.fn.json_decode(first_message.function_call.arguments)
      else
        message_response = first_message.content
      end
      if (type(message_response) == "string" and message_response ~= "") or type(message_response) == "table" then
        cb(message_response, json.usage)
      else
        cb("...")
      end
    else
      local response_text = json.choices[1].text
      if type(response_text) == "string" and response_text ~= "" then
        cb(response_text, json.usage)
      else
        cb("...")
      end
    end
  end
end)

function Api.close()
  if Api.job then
    job:shutdown()
  end
end

local splitCommandIntoTable = function(command)
  local cmd = {}
  for word in command:gmatch("%S+") do
    table.insert(cmd, word)
  end
  return cmd
end

local function loadConfigFromCommand(command, optionName, callback, defaultValue)
  -- Resolve synchronously. These commands are tiny (an `echo`, or a script that
  -- reads one value), and the old async job left Api.<OPTION> nil for a moment
  -- after setup(), so any request issued right after startup went out with no
  -- host or no bearer token and was rejected by the server. Startup cost of a
  -- synchronous call here is negligible; a 401 at the first keypress is not.
  local cmd = splitCommandIntoTable(command)
  local ok, result = pcall(vim.fn.systemlist, cmd)
  local value = (ok and result and result[1]) and result[1]:gsub("%s+$", "") or nil
  if not ok or vim.v.shell_error ~= 0 then
    logger.warn("Config '" .. optionName .. "' did not return a value when executed")
    return
  end
  if value ~= nil and value ~= "" then
    callback(value)
  elseif defaultValue ~= nil and defaultValue ~= "" then
    callback(defaultValue)
  end
end

local function loadConfigFromEnv(envName, configName, callback)
  local variable = os.getenv(envName)
  if not variable then
    return
  end
  local value = variable:gsub("%s+$", "")
  Api[configName] = value
  if callback then
    callback(value)
  end
end

local function loadOptionalConfig(envName, configName, optionName, callback, defaultValue)
  -- An explicitly configured command wins over an ambient environment variable.
  -- Otherwise a stray OPENAI_API_KEY inherited from a shell silently overrides
  -- api_key_cmd/api_host_cmd and the request goes out authenticated with the
  -- wrong credential.
  if Config.options[optionName] ~= nil and Config.options[optionName] ~= "" then
    local from_command = false
    loadConfigFromCommand(Config.options[optionName], optionName, function(value)
      from_command = true
      callback(value)
    end, defaultValue)
    if from_command then
      return
    end
  end
  loadConfigFromEnv(envName, configName)
  if Api[configName] then
    callback(Api[configName])
  else
    callback(defaultValue)
  end
end

local function loadRequiredConfig(envName, configName, optionName, callback, defaultValue)
  if Config.options[optionName] ~= nil and Config.options[optionName] ~= "" then
    local from_command = false
    loadConfigFromCommand(Config.options[optionName], optionName, function(value)
      from_command = true
      callback(value)
    end, defaultValue)
    if from_command then
      return
    end
  end
  loadConfigFromEnv(envName, configName, callback)
  if not Api[configName] then
    logger.warn(configName .. " variable not set")
  end
end

local function loadAzureConfigs()
  loadRequiredConfig("OPENAI_API_BASE", "OPENAI_API_BASE", "azure_api_base_cmd", function(base)
    Api.OPENAI_API_BASE = base

    loadRequiredConfig("OPENAI_API_AZURE_ENGINE", "OPENAI_API_AZURE_ENGINE", "azure_api_engine_cmd", function(engine)
      Api.OPENAI_API_AZURE_ENGINE = engine

      loadOptionalConfig(
        "OPENAI_API_AZURE_VERSION",
        "OPENAI_API_AZURE_VERSION",
        "azure_api_version_cmd",
        function(version)
          Api.OPENAI_API_AZURE_VERSION = version

          if Api["OPENAI_API_BASE"] and Api["OPENAI_API_AZURE_ENGINE"] then
            Api.COMPLETIONS_URL = Api.OPENAI_API_BASE
              .. "/openai/deployments/"
              .. Api.OPENAI_API_AZURE_ENGINE
              .. "/completions?api-version="
              .. Api.OPENAI_API_AZURE_VERSION
            Api.CHAT_COMPLETIONS_URL = Api.OPENAI_API_BASE
              .. "/openai/deployments/"
              .. Api.OPENAI_API_AZURE_ENGINE
              .. "/chat/completions?api-version="
              .. Api.OPENAI_API_AZURE_VERSION
          end
        end,
        "2023-05-15"
      )
    end)
  end)
end

local function startsWith(str, start)
  return string.sub(str, 1, string.len(start)) == start
end

local function ensureUrlProtocol(str)
  if startsWith(str, "https://") or startsWith(str, "http://") then
    return str
  end

  return "https://" .. str
end

function Api.setup()
  loadOptionalConfig("OPENAI_API_HOST", "OPENAI_API_HOST", "api_host_cmd", function(host)
    Api.OPENAI_API_HOST = host
    Api.COMPLETIONS_URL = ensureUrlProtocol(Api.OPENAI_API_HOST .. "/v1/completions")
    Api.CHAT_COMPLETIONS_URL = ensureUrlProtocol(Api.OPENAI_API_HOST .. "/v1/chat/completions")
  end, "api.openai.com")

  loadRequiredConfig("OPENAI_API_KEY", "OPENAI_API_KEY", "api_key_cmd", function(key)
    Api.OPENAI_API_KEY = key

    loadOptionalConfig("OPENAI_API_TYPE", "OPENAI_API_TYPE", "api_type_cmd", function(type)
      if type == "azure" then
        loadAzureConfigs()
        Api.AUTHORIZATION_HEADER = "api-key: " .. Api.OPENAI_API_KEY
      else
        Api.AUTHORIZATION_HEADER = "Authorization: Bearer " .. Api.OPENAI_API_KEY
      end
    end, "")
  end)
end

function Api.exec(cmd, args, on_stdout_chunk, on_complete, should_stop, on_stop)
  local stdout = vim.loop.new_pipe()
  local stderr = vim.loop.new_pipe()
  local stderr_chunks = {}

  local handle, err
  local function on_stdout_read(_, chunk)
    if chunk then
      vim.schedule(function()
        if should_stop and should_stop() then
          if handle ~= nil then
            handle:kill(2) -- send SIGINT
            stdout:close()
            stderr:close()
            handle:close()
            on_stop()
          end
          return
        end
        on_stdout_chunk(chunk)
      end)
    end
  end

  local function on_stderr_read(_, chunk)
    if chunk then
      table.insert(stderr_chunks, chunk)
    end
  end

  handle, err = vim.loop.spawn(cmd, {
    args = args,
    stdio = { nil, stdout, stderr },
  }, function(code)
    stdout:close()
    stderr:close()
    if handle ~= nil then
      handle:close()
    end

    vim.schedule(function()
      if code ~= 0 then
        on_complete(vim.trim(table.concat(stderr_chunks, "")))
      end
    end)
  end)

  if not handle then
    on_complete(cmd .. " could not be started: " .. err)
  else
    -- Let callers abort the in-flight request (closing the window does not mean
    -- the turn should keep streaming into unmounted windows).
    Api._cancel = function()
      pcall(function()
        handle:kill(2)
      end)
    end
    stdout:read_start(on_stdout_read)
    stderr:read_start(on_stderr_read)
  end
end

--- Abort whatever request is currently streaming, if any. The server keeps
--- working on the turn; only this client stops listening.
function Api.cancel_current()
  local cancel = Api._cancel
  Api._cancel = nil
  if cancel then
    cancel()
  end
end

return Api
