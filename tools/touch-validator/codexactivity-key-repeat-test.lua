-- LuaJIT tests for the held-key repeat in payload/activity/codexactivity.lua:
-- the processButtonCommand wrapper that answers the whole press-hold-release
-- of a repeatable key (the screenless remotes' directional keys) itself. The
-- press fires at once; a repeat task then spawns a step task per key at the
-- hub's own pace until the release, because the remote's RF hold pulses
-- arrive far slower than the old Harmony feel and must not pace the repeat.
-- The steps are tasks of their own, so the stock hold action's press-to-
-- release wait (~180 ms on the hub) does not hold up the pace, and the slot
-- goes in before the press dispatches, so a quick tap's release -- which can
-- be processed while the press is still dispatching -- can never leave a
-- slot behind for the task to fire as a ghost step.
--
-- The same wrapper also answers a held-down key -- OK -- itself: a key down on
-- the press and a key up on the release, posted straight to the Android TV
-- daemon (Name:start / Name:end), because the engine fires one tap for a press
-- and a hold alike and its command path cannot send a command the map does not
-- define. The tests drive that path through stubbed socket.http / ltn12 and a
-- stubbed DeviceList, and check the fallbacks keep the engine's handling.
--
-- Same loading pattern as codexactivity-home-buttons-test.lua: stub the hub
-- modules, here also the engine modules the hooks wrap, and drive the hook
-- through the stock handler entry point. No hub is contacted. The tasks are
-- captured, not run by the scheduler: the tests drive the repeat task's cycle
-- through keyRepeat.cycle with a controllable clock, run the captured step
-- tasks where a cycle is expected to fire, and run the repeat task function
-- once, with nothing held, to see it stop.
--
-- Run from the repo root:
--   luajit tools/touch-validator/codexactivity-key-repeat-test.lua

local scriptDir = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local repoRoot = scriptDir .. "../.."

local NULL = setmetatable({}, { __tostring = function() return "null" end })
local function noop() return nil end

-- A controllable clock: nowMillis reads system.jiffies live.
local clock = { ms = 1000 }
local function advance(ms) clock.ms = clock.ms + ms end

-- The task stub captures instead of running: a captured task is driven by
-- the tests, never by the scheduler. Step tasks are kept separately so the
-- tests can run them where a cycle is expected to fire a step.
local addedTasks = {}
local stepTasks = {}
local taskHandles = {}
local addTaskNil = false
local sleeps = {}
package.preload["system"] = function()
  return {
    uuid = noop,
    sleep = function(ms) sleeps[#sleeps + 1] = ms end,
    blockingSleep = noop,
    jiffies = function() return { tomillis = function() return clock.ms end } end,
    -- start() must not run the worker loop here.
    addTask = function(name, fn)
      addedTasks[#addedTasks + 1] = { name = name, fn = fn }
      if addTaskNil then return nil end
      if name == "codexactivity-key-repeat-step" then
        stepTasks[#stepTasks + 1] = fn
      end
      local handle = { name = name }
      taskHandles[handle] = true
      return handle
    end,
    taskStatus = function(handle)
      return taskHandles[handle] and "running" or "dead"
    end,
    isMessageRegistered = function() return true end,
    sendMessage = function() return true end,
  }
end

-- The action JSON the hook encodes: a flat table, as the hold action takes.
-- encodeError injects a failure to prove the hook never costs the key.
local encodeError = false
package.preload["json"] = function()
  return {
    null = NULL,
    encode = function(value)
      if encodeError then error("encode broke") end
      if type(value) ~= "table" then return tostring(value) end
      local parts = {}
      for _, k in ipairs({ "type", "deviceId", "device", "command" }) do
        if value[k] ~= nil then parts[#parts + 1] = '"' .. k .. '":"' .. tostring(value[k]) .. '"' end
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end,
    decode = noop,
  }
end

local notices = {}
package.preload["log"] = function()
  local logger = {
    notice = function(...)
      local parts = {}
      for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
      notices[#notices + 1] = table.concat(parts, " ")
    end,
    -- A warning or an error writes a crash log on the hub.
    error = function(...) notices[#notices + 1] = "ERROR " .. tostring((...)) end,
    warning = function(...) notices[#notices + 1] = "WARNING " .. tostring((...)) end,
    debug = noop, info = noop,
  }
  return { logger = function() return logger end }
end

-- Control knobs for the held-down (OK) tests: the DeviceList the resource
-- manager serves for the daemon id, and what the Android TV daemon answers.
local testDeviceList = nil
local daemonPosts = {}
local daemonResponse = '{"ok":true}'
local daemonCode = 200
local daemonError = false

package.preload["tasks.harmonywebservices.core.resourcemanager"] = function()
  return {
    getResource = function(name)
      if name == "DeviceList" and testDeviceList ~= nil then
        return 200, "etag-device", testDeviceList
      end
      return 500, nil, nil
    end,
    getHubEtag = function() return "hetag" end,
  }
end

-- The LuaSocket HTTP client the hook posts the daemon command with, in the
-- real ltn12 shapes so the hook's request table works as on the hub; the
-- captured body is what the daemon would have read.
package.preload["ltn12"] = function()
  return {
    source = {
      string = function(s)
        local done = false
        return function()
          if done then return nil end
          done = true
          return s
        end
      end,
    },
    sink = {
      table = function(t)
        return function(chunk)
          if chunk ~= nil then t[#t + 1] = chunk end
          return chunk
        end
      end,
    },
  }
end
package.preload["socket.http"] = function()
  return {
    request = function(req)
      local body = ""
      if type(req.source) == "function" then
        local chunk = req.source()
        while type(chunk) == "string" and chunk ~= "" do
          body = body .. chunk
          chunk = req.source()
        end
      end
      daemonPosts[#daemonPosts + 1] = { url = req.url, body = body }
      if daemonError then error("connection refused") end
      if type(req.sink) == "function" then req.sink(daemonResponse) end
      return daemonCode, {}, "OK"
    end,
  }
end

package.preload["tasks.harmonywebservices.core.statedigest"] = function()
  return { instance = function() return { configVersion = 0, stateVersion = 0 } end }
end
package.preload["tasks.connectserver.core.utils"] = function()
  return {
    broadcastEvent = noop,
    -- As the stock one builds an answer.
    createResponse = function(cmd, code, message, body)
      return { data = { cmd = cmd, errorCode = code, errorString = message, body = body } }
    end,
  }
end

-- Stand-in for userconfigreader: the hook reads the maps from the account the
-- engine hands it on a config load.
local reader = {}
function reader.getAutomationConfiguration() return true end
package.preload["tasks.harmonyengine.loader.userconfigreader"] = function() return reader end

-- Stand-in for the engine's activity API handler: records what reaches the
-- engine and what the repeat dispatches through the stock hold action.
-- onDispatch, when set, runs once inside the next dispatch -- as the engine
-- processing a key event while a dispatch's press-to-release wait yields.
local engineCalls, dispatches = {}, {}
local holdActionMode = "ok"
local onDispatch = nil
local handler = {}
function handler.processButtonCommand(cmd, verb, params)
  engineCalls[#engineCalls + 1] = { verb = verb, key = params.buttonKey }
  return { data = { cmd = cmd, errorCode = "200", errorString = "engine" } }
end
function handler.processHoldAction(cmd, verb, params)
  dispatches[#dispatches + 1] = params
  if onDispatch then
    local hook = onDispatch
    onDispatch = nil
    hook()
  end
  if holdActionMode == "error" then error("hold action broke") end
  if holdActionMode == "refuse" then
    return { data = { cmd = cmd, errorCode = "504", errorString = "Insufficient Arguments" } }
  end
  return { data = { cmd = cmd, errorCode = "200", errorString = "OK" } }
end
package.preload["tasks.harmonyengine.apihandler.activity"] = function() return handler end

local account

package.path = repoRoot .. "/payload/activity/?.lua;" .. package.path
local plugin = require("codexactivity")

-- The chunk runs under module(..., package.seeall): keyRepeat is a field of
-- the module table, as pair and the other public functions are.
if type(plugin.keyRepeat) ~= "table" then
  io.stderr:write("codexactivity.lua did not publish keyRepeat\n")
  os.exit(2)
end
local KR = plugin.keyRepeat

local failures, count = 0, 0
local function check(name, ok, detail)
  count = count + 1
  if ok then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (" (" .. tostring(detail) .. ")") or ""))
  end
end

-- The engine's parsed buttons, as userconfigreader builds them.
local function sendButton(deviceId, command)
  return {
    actions = { { name = "SendCommand", parameters = { DeviceId = deviceId, Command = command } } },
    longActions = { { name = "SendCommand", parameters = { DeviceId = deviceId, Command = command } } },
  }
end
local function activityButton()
  return {
    actions = { { name = "StartActivity", parameters = { activityId = "100" } } },
    longActions = {},
  }
end

local function hub(activityButtons, rootButtons)
  local maps = { ["16414Root"] = { buttons = rootButtons or {} } }
  if activityButtons then maps["16414Activity100"] = { buttons = activityButtons } end
  account = { currentActivityId = "100", buttonMaps = maps }
  reader.getAutomationConfiguration({}, account)
end

-- One key event, as hal sends it. Returns the answer, the last call that
-- reached the engine (if any) and the dispatches so far.
local function send(verb, key, equadId)
  local answer = handler.processButtonCommand("control.button?" .. verb, verb, {
    buttonKey = key, equadId = equadId or "16414", clientId = "c1", timestamp = "1000",
  })
  return answer, engineCalls[#engineCalls], dispatches
end
local function reset()
  engineCalls, dispatches, notices, addedTasks, sleeps, stepTasks = {}, {}, {}, {}, {}, {}
  KR.held, KR.task, KR.nextDue = {}, nil, nil
  KR.down, KR.daemonIds = {}, nil
  daemonPosts, daemonResponse, daemonCode, daemonError, testDeviceList =
    {}, '{"ok":true}', 200, false, nil
end
-- A DeviceList serving one device's {d} token, for the daemon-id lookup.
local function androidTvDeviceList(deviceId, tvId)
  testDeviceList = {
    DevicesWithFeatures = {
      { Device = {
        ["Id-"] = deviceId,
        Tokens = { Parameters = { { Key = "{d}", Value = tvId } } },
      } },
    },
  }
end
-- Run the step tasks a cycle spawned, as the scheduler would.
local function runSteps()
  local pending = stepTasks
  stepTasks = {}
  for _, fn in ipairs(pending) do fn() end
end
local function answered200(answer)
  return type(answer) == "table" and type(answer.data) == "table" and answer.data.errorCode == "200"
end
local function dispatchAction(d)
  return type(d) == "table" and type(d.action) == "string" and d.action or tostring(d and d.action)
end
local function repeatTaskFn()
  for _, t in ipairs(addedTasks) do
    if t.name == "codexactivity-key-repeat" then return t.fn end
  end
  return nil
end
local function countNotices(text)
  local n = 0
  for _, line in ipairs(notices) do
    if line:find(text, 1, true) then n = n + 1 end
  end
  return n
end
local function logged(text)
  return countNotices(text) > 0
end

-- start() on a hub without home keys asks for a MapList reload too, so the
-- reload flag and the hub's MapList go to temporary files, as in the
-- home-buttons test: no run may write the real /data/codex.
local function findUpvalue(fn, name, seen)
  seen = seen or {}
  if type(fn) ~= "function" or seen[fn] then return nil end
  seen[fn] = true
  local i = 1
  while true do
    local upName, value = debug.getupvalue(fn, i)
    if upName == nil then return nil end
    if upName == name then return value end
    if type(value) == "function" then
      local found = findUpvalue(value, name, seen)
      if found ~= nil then return found end
    end
    i = i + 1
  end
end

local function upvalueIndex(fn, name)
  local i = 1
  while true do
    local upName = debug.getupvalue(fn, i)
    if upName == nil then return nil end
    if upName == name then return i end
    i = i + 1
  end
end

local requestReload = findUpvalue(plugin.pair, "requestResourceReload")
local hasRootHomeKeys = findUpvalue(plugin.pair, "hasRootHomeKeys")
if type(requestReload) ~= "function" or type(hasRootHomeKeys) ~= "function" then
  io.stderr:write("could not reach the reload paths in codexactivity.lua\n")
  os.exit(2)
end
local flagPath = os.tmpname()
os.remove(flagPath)
debug.setupvalue(requestReload, upvalueIndex(requestReload, "RESOURCE_RELOAD_FLAG"), flagPath)
local function readFlag()
  local f = io.open(flagPath, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end
local mapListPath = os.tmpname()
os.remove(mapListPath)
debug.setupvalue(hasRootHomeKeys, upvalueIndex(hasRootHomeKeys, "MAP_LIST_FILE"), mapListPath)

-- == Installing the hooks ==================================================

plugin:pair("gateway", {})
check("start() wraps processButtonCommand for the repeat too",
  handler.codexHomeControlHook == true and handler.codexKeyRepeatHook == true)
check("a hub without home keys asks for the MapList reload the repeat needs",
  readFlag() ~= nil and readFlag():find("MapList", 1, true) ~= nil, tostring(readFlag()))
local flagAfterFirst = readFlag()
local hooked = handler.processButtonCommand
plugin:pair("gateway", {})
check("starting again wraps nothing twice",
  handler.processButtonCommand == hooked and handler.codexKeyRepeatHook == true)
check("starting again asks for no second reload", readFlag() == flagAfterFirst, tostring(readFlag()))
check("the repeat hook says it installed", logged("key repeat hook installed"))
os.remove(flagPath)

hub({
  VolumeUp = sendButton("39000079", "VolumeUp"),
  DirectionLeft = sendButton("39000002", "DirectionLeft"),
  Select = sendButton("39000002", "Select"),
  DirectionUp = activityButton(),
}, nil)

-- == The press fires at once and starts the repeat task ====================

reset()
local answer, seen, disp = send("press", "DirectionLeft")
check("a repeatable key's press fires at once and the engine never sees it",
  answered200(answer) and seen == nil and #disp == 1,
  tostring(seen and seen.verb) .. " dispatches=" .. #disp)
check("the dispatch carries the map's device and command",
  #disp == 1 and dispatchAction(disp[1]):find('"deviceId":"39000002"', 1, true) and
  dispatchAction(disp[1]):find('"command":"DirectionLeft"', 1, true), dispatchAction(disp[1]))
check("the dispatch is a stock pressrelease with the event's client",
  #disp == 1 and disp[1].status == "pressrelease" and disp[1].count == 1 and disp[1].clientId == "c1")
check("the press starts one repeat task", repeatTaskFn() ~= nil)
check("the held key is recorded", type(KR.held["16414DirectionLeft"]) == "table")
check("the first step is due initialMs after the press",
  KR.nextDue == clock.ms + KR.initialMs, tostring(KR.nextDue))

-- The task function is captured now, while its entry is in addedTasks.
local taskFn = repeatTaskFn()

-- == A quick tap's release lands while the press still dispatches ===========
-- The stock hold action's press-to-release wait yields, so the engine can
-- process the tap's release before the press handler finishes. The slot went
-- in before the dispatch, so the release clears it: no ghost step follows.

reset()
onDispatch = function()
  handler.processButtonCommand("control.button?release", "release", {
    buttonKey = "DirectionLeft", equadId = "16414", clientId = "c1", timestamp = "1000",
  })
end
answer, seen = send("press", "DirectionLeft")
check("a release during the press dispatch is swallowed, not the engine's",
  answered200(answer) and #engineCalls == 0, "engine calls=" .. #engineCalls)
check("the tap fired its one step and left no slot behind",
  #dispatches == 1 and KR.held["16414DirectionLeft"] == nil,
  "dispatches=" .. #dispatches)
check("no repeat task starts for a tap that already ended", KR.task == nil)
check("a cycle after it finds nothing to fire", KR.cycle(handler) == false and #stepTasks == 0)

-- == The RF pulses only mark the key =======================================

reset()
send("press", "DirectionLeft")
for _ = 1, 3 do send("hold", "DirectionLeft") end
check("the hold pulses fire nothing and never reach the engine",
  #dispatches == 1 and #engineCalls == 0, "dispatches=" .. #dispatches)
check("the key stays held through its pulses", KR.held["16414DirectionLeft"] ~= nil)

-- == The cycles fire the repeat, at the hub's own pace ======================

advance(KR.initialMs)
check("a due cycle spawns the held key's step", KR.cycle(handler) == true and #stepTasks == 1)
runSteps()
check("the step fires the key again", #dispatches == 2)
check("a repeat step carries no client of its own",
  dispatches[2].clientId == nil and dispatches[2].status == "pressrelease")
check("the next step is due one pace later",
  KR.nextDue == clock.ms + KR.paceMs, tostring(KR.nextDue))
advance(KR.paceMs)
KR.cycle(handler)
runSteps()
check("the cycles keep firing until the release", #dispatches == 3)

-- A batch that overruns its pace: the next one goes out at once.
advance(KR.paceMs + 600)
KR.cycle(handler)
runSteps()
check("an overrun batch schedules the next step at once",
  #dispatches == 4 and KR.nextDue == clock.ms, "dispatches=" .. #dispatches ..
  " due=" .. tostring(KR.nextDue))

answer, seen = send("release", "DirectionLeft")
check("the release ends it without a fire",
  answered200(answer) and seen == nil and #dispatches == 4)
check("the released key is dropped", KR.held["16414DirectionLeft"] == nil)
check("a cycle after the release stops the task", KR.cycle(handler) == false and #stepTasks == 0)

-- == A slot younger than the initial delay is not fired =====================

reset()
send("press", "DirectionLeft")
advance(200) -- the task woke early (a re-press of another key reset the deadline)
check("an early cycle keeps the task but fires nothing yet",
  KR.cycle(handler) == true and #stepTasks == 0, "steps=" .. #stepTasks)
advance(KR.initialMs - 200 + 10)
check("the step fires once the slot has earned it",
  KR.cycle(handler) == true and #stepTasks == 1)
runSteps()
send("release", "DirectionLeft")
check("a young slot's first step is one dispatch", #dispatches == 2)

-- == A tap ==================================================================

reset()
send("press", "DirectionLeft")
send("release", "DirectionLeft")
check("a tap fires once, at the press", #dispatches == 1 and #engineCalls == 0)
check("a tap leaves nothing held", next(KR.held) == nil)

-- == The task function stops when nothing is held ===========================

if taskFn == nil then
  check("the repeat task was captured", false, "no task function")
else
  local ok, err = pcall(taskFn)
  check("the task stops when no key is held", ok and KR.task == nil, tostring(err))
end

-- == A step released before it ran is skipped ===============================

reset()
send("press", "DirectionLeft")
advance(KR.initialMs)
check("a due cycle spawns the step", KR.cycle(handler) == true and #stepTasks == 1)
send("release", "DirectionLeft")
runSteps()
check("a step whose key was released before it ran fires nothing", #dispatches == 1)

-- == The root map and a numeric equadId =====================================

hub(nil, { ChannelUp = sendButton("39000002", "ChannelUp") })
reset()
send("press", "ChannelUp")
advance(KR.initialMs)
KR.cycle(handler)
runSteps()
send("release", "ChannelUp")
check("a key the root map answers repeats too", #dispatches == 2 and #engineCalls == 0,
  "dispatches=" .. #dispatches)
check("the root map's release clears the slot", KR.held["16414ChannelUp"] == nil)

hub({ DirectionRight = sendButton("39000002", "DirectionRight") }, nil)
reset()
send("press", "DirectionRight", 16414)
send("release", "DirectionRight", 16414)
check("a numeric equadId repeats too", #dispatches == 1 and #engineCalls == 0)

-- == What keeps the engine's ================================================

hub({
  VolumeUp = sendButton("39000079", "VolumeUp"),
  DirectionLeft = sendButton("39000002", "DirectionLeft"),
  Select = sendButton("39000002", "Select"),
  DirectionUp = activityButton(),
  Info = sendButton("39000002", "Info"),
}, nil)

reset()
send("press", "Info")
send("hold", "Info")
send("release", "Info")
check("a key outside the repeat and hold lists keeps the engine's handling",
  #dispatches == 0 and #daemonPosts == 0 and #engineCalls == 3 and
  engineCalls[1].key == "Info" and engineCalls[3].verb == "release",
  "engine calls=" .. #engineCalls)

reset()
send("press", "DirectionUp")
send("hold", "DirectionUp")
send("release", "DirectionUp")
check("a press that is not a plain command keeps the engine's handling",
  #dispatches == 0 and #engineCalls == 3, "engine calls=" .. #engineCalls)

reset()
send("hold", "DirectionLeft")
send("release", "DirectionLeft")
check("a hold or release without its press goes to the engine",
  #dispatches == 0 and #engineCalls == 2, "engine calls=" .. #engineCalls)

reset()
send("press", "DirectionLeft", "16422")
send("release", "DirectionLeft", "16422")
check("a home-control remote's keys keep that hook's handling",
  #dispatches == 0 and #engineCalls == 2, "engine calls=" .. #engineCalls)

-- A press the hold action refuses goes to the engine, key included.
holdActionMode = "refuse"
reset()
answer, seen = send("press", "DirectionLeft")
send("hold", "DirectionLeft")
send("release", "DirectionLeft")
check("a refused press leaves the key to the engine",
  seen ~= nil and seen.verb == "press" and #dispatches == 1 and #engineCalls == 3 and
  logged("could not fire DirectionLeft"), "engine=" .. tostring(seen and seen.verb))
check("a refused press leaves no slot for the task to fire",
  KR.held["16414DirectionLeft"] == nil)
check("and the refusal is a notice, not a crash log", not logged("ERROR") and not logged("WARNING"))
holdActionMode = "ok"

-- A failed repeat step: reported once, the key stays held.
reset()
send("press", "DirectionLeft")
advance(KR.initialMs)
holdActionMode = "refuse"
KR.cycle(handler)
runSteps()
advance(KR.paceMs)
KR.cycle(handler)
runSteps()
holdActionMode = "ok"
send("release", "DirectionLeft")
check("a failed repeat step is noticed once and swallowed",
  #dispatches == 3 and #engineCalls == 0 and countNotices("key repeat dispatch failed") == 1,
  "notices=" .. #notices)

-- An error inside the hook never costs the key.
encodeError = true
reset()
answer, seen = send("press", "DirectionLeft")
check("an error inside the hook leaves the key to the engine",
  seen ~= nil and seen.verb == "press" and #dispatches == 0 and logged("ERROR"),
  "engine=" .. tostring(seen and seen.verb))
encodeError = false
reset()
send("press", "DirectionLeft")
send("release", "DirectionLeft")
check("after the error the key repeats again", #dispatches == 1 and #engineCalls == 0)

-- == The cap =================================================================

-- A hold whose release never arrives stops after the cap.
hub({ DirectionLeft = sendButton("39000002", "DirectionLeft") }, nil)
reset()
send("press", "DirectionLeft")
check("the cap bounds a hold's whole life", KR.maxHoldMs >= 30000, tostring(KR.maxHoldMs))
advance(KR.maxHoldMs)
check("a hold past the cap stops without its release",
  KR.cycle(handler) == false and #dispatches == 1 and logged("held past the cap"),
  "dispatches=" .. #dispatches)

-- == No task can start =======================================================

KR.task = nil
addTaskNil = true
reset()
answer, seen = send("press", "DirectionLeft")
send("hold", "DirectionLeft")
send("release", "DirectionLeft")
check("the press still fires when no task can start",
  answered200(answer) and #dispatches == 1 and logged("could not start"))
check("without a task the engine takes the rest of the gesture",
  #engineCalls == 2 and KR.held["16414DirectionLeft"] == nil,
  "engine calls=" .. #engineCalls)
addTaskNil = false

-- == A step task that cannot start ===========================================

KR.task = nil
reset()
send("press", "DirectionLeft") -- task starts (addTask works again)
advance(KR.initialMs)
addTaskNil = true
check("a cycle with no step task to start is noticed once",
  KR.cycle(handler) == true and logged("step task could not start"))
check("and fires nothing", #dispatches == 1 and #stepTasks == 0)
addTaskNil = false
send("release", "DirectionLeft")

-- == A held-down key: OK sends the key down and up =========================
-- The engine fires one tap for a press and a hold alike, so holding OK cannot
-- open the menu a long press opens. The hook answers the gesture itself -- a
-- key down on the press, a key up on the release -- straight to the daemon,
-- which the engine's command path cannot reach for a command the map does not
-- define. Anything it cannot do goes back to the engine, so OK never stops.

local function okHub()
  hub({ Select = sendButton("39000002", "Select") }, nil)
  reset()
  androidTvDeviceList("39000002", "androidtv0d39aaa6")
end

okHub()
answer = send("press", "Select")
check("a held-down key's press goes to the daemon, not the engine",
  answered200(answer) and #engineCalls == 0 and #daemonPosts == 1,
  "engine=" .. #engineCalls .. " posts=" .. #daemonPosts)
check("the press sends the key down to the device's daemon id",
  #daemonPosts == 1 and daemonPosts[1].body:find('"command":"Select:start"', 1, true) and
  daemonPosts[1].body:find('"device":"androidtv0d39aaa6"', 1, true),
  daemonPosts[1] and daemonPosts[1].body)
check("the key is recorded as down and starts no repeat task",
  type(KR.down["16414Select"]) == "table" and KR.task == nil and #addedTasks == 0,
  "tasks=" .. #addedTasks)

okHub()
send("press", "Select")
send("hold", "Select")
send("hold", "Select")
answer = send("release", "Select")
check("a hold keeps the key down and never reaches the engine",
  answered200(answer) and #engineCalls == 0 and #daemonPosts == 2,
  "engine=" .. #engineCalls .. " posts=" .. #daemonPosts)
check("the release sends the key up after the press sent it down",
  daemonPosts[1].body:find("Select:start", 1, true) and
  daemonPosts[2].body:find("Select:end", 1, true))
check("the released key is dropped", KR.down["16414Select"] == nil)

okHub()
send("press", "Select")
send("release", "Select")
check("a tap sends the key down and up, in order",
  #daemonPosts == 2 and daemonPosts[1].body:find("Select:start", 1, true) and
  daemonPosts[2].body:find("Select:end", 1, true) and #engineCalls == 0)

okHub()
send("hold", "Select")
send("release", "Select")
check("a hold or release without its press goes to the engine",
  #daemonPosts == 0 and #engineCalls == 2)

-- A press the daemon will not take leaves the key to the engine.
okHub()
daemonError = true
answer, seen = send("press", "Select")
send("release", "Select")
check("an unreachable daemon leaves the press and the release to the engine",
  seen ~= nil and seen.verb == "press" and #engineCalls == 2 and
  KR.down["16414Select"] == nil and logged("long press could not reach the TV daemon"),
  "engine=" .. #engineCalls)

-- The daemon's ok:false (an id or a name it does not know) is not a take.
okHub()
daemonResponse = '{"ok":false}'
answer, seen = send("press", "Select")
check("an ok:false daemon leaves the press to the engine",
  seen ~= nil and seen.verb == "press" and KR.down["16414Select"] == nil)

-- A device whose id is not an Android TV one keeps the engine's handling.
okHub()
androidTvDeviceList("39000002", "webos12345")
answer, seen = send("press", "Select")
send("release", "Select")
check("a non-Android-TV device keeps the engine's handling",
  #daemonPosts == 0 and #engineCalls == 2 and seen ~= nil and seen.verb == "press")

-- A held-down key on a home-control remote keeps that hook's handling.
okHub()
send("press", "Select", "16422")
send("release", "Select", "16422")
check("a home-control remote's OK keeps that hook's handling",
  #daemonPosts == 0 and #engineCalls == 2)

-- A press whose release never arrives is let up before the next press.
okHub()
send("press", "Select")
send("press", "Select")
check("a second press lets the stuck key up before pressing again",
  #daemonPosts == 3 and daemonPosts[2].body:find("Select:end", 1, true) and
  daemonPosts[3].body:find("Select:start", 1, true), "posts=" .. #daemonPosts)

-- == The whole run stays quiet ============================================

check("no warning was logged for any normal key", not logged("WARNING"))

print(string.format("%d/%d checks passed", count - failures, count))
os.exit(failures == 0 and 0 or 1)