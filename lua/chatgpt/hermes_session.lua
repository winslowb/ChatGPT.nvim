-- hermes_session.lua — read a Hermes session back into the chat window.
--
-- The plugin is an HTTP client: if nvim closes mid-turn the server finishes the
-- work and writes the answer to the session, but this window never sees it.
-- Hermes exposes the transcript over HTTP (GET /api/sessions/<id>/messages), so
-- the chat can re-attach and pull the tail in.
local Job = require("plenary.job")
local Api = require("chatgpt.api")

local M = {}

--- Fetch the message list for a Hermes session.
--- cb(messages, err)
function M.fetch(session_id, cb)
  local base = Api.OPENAI_API_HOST
  if not base or base == "" then
    return vim.schedule(function() cb(nil, "no API host configured") end)
  end
  if not session_id or session_id == "" then
    return vim.schedule(function() cb(nil, "no session id") end)
  end

  local url = base .. "/api/sessions/" .. session_id .. "/messages"
  Job:new({
    command = "curl",
    args = {
      "--silent",
      "--show-error",
      "--max-time",
      "30",
      url,
      "-H",
      Api.AUTHORIZATION_HEADER,
    },
    on_exit = function(j, code)
      local body = table.concat(j:result(), "")
      if code ~= 0 then
        return vim.schedule(function() cb(nil, "curl exit " .. tostring(code)) end)
      end
      local ok, data = pcall(vim.json.decode, body)
      if not ok or type(data) ~= "table" or type(data.data) ~= "table" then
        return vim.schedule(function() cb(nil, "unexpected response") end)
      end
      vim.schedule(function() cb(data.data) end)
    end,
  }):start()
end

return M
