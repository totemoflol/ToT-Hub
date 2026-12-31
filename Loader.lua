--[[
    ToT Hub loader
    ================
    loadstring(game:HttpGet("https://raw.githubusercontent.com/totemoflol/ToT-Hub/main/Loader.lua"))()

    Finds the game you are in (Loader/Catalog.lua), shows the window
    (Loader/Interface.lua), then downloads and runs that game's script.
    In any other game it lists the supported ones.

    A script gets one argument, `context`:
        context.status(text, seconds, share)
                                       what it is doing, how long the window may
                                       wait for it before closing, and how much
                                       of it is done (0 to 1, optional)
        context.cancelled()            true once the window was closed

    A script delivered by Luarmor (its address in the catalog starts with
    https://) checks its key itself. The key goes in front of the loadstring:
        script_key = "KEY HERE"
    While it still says to join the Discord for a key (NO_KEY), nothing is loaded:
    the window says where the key is, with the invite in Loader/Discord.txt.
]]

local NAME = "ToT Hub" -- what the player sees, whatever the game
local BASE = "https://raw.githubusercontent.com/totemoflol/ToT-Hub/main/"
local VERSION = "2.0"
local DOWNLOAD_TIMEOUT = 45
local START_SECONDS = 20 -- the window closes after this; the script goes on
local RELOAD = ('loadstring(game:HttpGet("%s"))()'):format(
    BASE .. "Loader.lua")
local KEY = script_key -- the line in front of the loadstring, or nil
local NO_KEY = { "JOIN THE DISCORD", "KEY HERE" } -- a "key" with one of these in it is the text that was there before

if not game:IsLoaded() then
    game.Loaded:Wait()
end

local Players = game:GetService("Players")
local MarketplaceService = game:GetService("MarketplaceService")
local TeleportService = game:GetService("TeleportService")
local StarterGui = game:GetService("StarterGui")
local LocalPlayer = Players.LocalPlayer
local globals = (type(getgenv) == "function" and getgenv()) or _G

-- Where Luarmor's scripts look for the key, also after "Play" joined another game.
KEY = KEY or globals.script_key
local keyless = false
for _, words in ipairs(NO_KEY) do
    keyless = keyless or type(KEY) == "string" and string.find(string.gsub(string.upper(KEY), "%s+", " "), words, 1, true) ~= nil
end
if type(KEY) == "string" and KEY ~= "" and not keyless then
    globals.script_key = KEY
    RELOAD = ("script_key = %q\n"):format(KEY) .. RELOAD
end

-- One loader at a time: a new run closes the window of the previous one.
if type(globals.ToTNexusSessionCleanup) == "function" then
    pcall(globals.ToTNexusSessionCleanup)
end
local session = { cancelled = false, window = nil }
local function endSession()
    session.cancelled = true
    if session.window then
        session.window:Close()
    end
end
globals.ToTNexusSessionCleanup = endSession

-- Used by the game scripts: starting an id again stops its previous instance.
globals.ToTNexusScriptRegistry = globals.ToTNexusScriptRegistry or {}
globals.ToTNexusStartScript = function(id, cleanup)
    assert(type(id) == "string" and id ~= "", "a script id is required")
    local registry = globals.ToTNexusScriptRegistry
    local previous = registry[id]
    if previous and type(previous.cleanup) == "function" then
        pcall(previous.cleanup)
    end
    local token = {}
    registry[id] = { token = token, cleanup = cleanup }
    return function()
        return registry[id] ~= nil and registry[id].token == token
    end
end
globals.ToTNexusStopScript = function(id)
    local current = globals.ToTNexusScriptRegistry[id]
    globals.ToTNexusScriptRegistry[id] = nil
    if current and type(current.cleanup) == "function" then
        pcall(current.cleanup)
    end
end

local function notify(text)
    warn("[ToT Hub] " .. text)
    pcall(function()
        StarterGui:SetCore("SendNotification", { Title = "ToT Hub", Text = string.sub(text, 1, 180), Duration = 8 })
    end)
end

-- Runs `work` in the background; the returned function waits for its result:
-- value, or nil and the reason.
local function background(work, timeout)
    local done, value, reason = false, nil, nil
    task.spawn(function()
        local ok, result, problem = pcall(work)
        if ok then
            value, reason = result, problem
        else
            reason = tostring(result)
        end
        done = true
    end)
    local deadline = os.clock() + timeout
    return function()
        while not done and os.clock() < deadline do
            task.wait()
        end
        if not done then
            return nil, ("no answer after %d seconds"):format(timeout)
        end
        return value, reason
    end
end

-- Downloads and compiles a file of the repository, or a script from a full address.
local function fetchChunk(path)
    return background(function()
        local address = string.find(path, "^https://") and path or BASE .. string.gsub(path, " ", "%%20")
        local source = game:HttpGet(address)
        if type(source) ~= "string" or source == "" or string.sub(source, 1, 4) == "404:" then
            return nil, "the file was not found"
        end
        return loadstring(source, "=" .. path)
    end, DOWNLOAD_TIMEOUT)
end

local function runModule(wait, name)
    local chunk, reason = wait()
    if not chunk then
        return nil, name .. ": " .. tostring(reason)
    end
    local ok, result = pcall(chunk)
    if not ok then
        return nil, name .. ": " .. tostring(result)
    end
    return result
end

local function findEntry(catalog)
    for _, entry in ipairs(catalog) do
        if table.find(entry.PlaceIds, game.PlaceId)
            or (entry.UniverseId and entry.UniverseId == game.GameId) then
            return entry
        end
    end
    return nil
end

local function productInfo(placeId)
    local ok, info = pcall(function()
        return MarketplaceService:GetProductInfo(placeId)
    end)
    return ok and type(info) == "table" and info or nil
end

local function join(entry, failed)
    local queue = queue_on_teleport or queueteleport or (syn and syn.queue_on_teleport)
    if queue then
        pcall(queue, RELOAD)
    end
    local connection
    connection = TeleportService.TeleportInitFailed:Connect(function(player, _, message)
        if player == LocalPlayer then
            connection:Disconnect()
            failed(message)
        end
    end)
    local ok, problem = pcall(function()
        TeleportService:Teleport(entry.PlaceIds[1], LocalPlayer)
    end)
    if not ok then
        connection:Disconnect()
        failed(problem)
    end
end

local function preload(entry)
    for key, url in pairs(entry.Preload or {}) do
        task.spawn(function()
            local ok, source = pcall(function()
                return game:HttpGet(url)
            end)
            if ok and type(source) == "string" and #source > 1000 then
                globals[key] = source
            end
        end)
    end
end

-- Downloads and runs the script. Returns true, or false and the reason.
local function launch(entry, waitForScript, window)
    local function step(index, state, text, share)
        if window then
            window:SetStep(index, state, text, share)
        end
    end

    step(1, "active", "Connecting")
    local chunk, reason = waitForScript()
    if session.cancelled then
        return true
    end
    if not chunk then
        step(1, "failed")
        return false, ("%s could not be downloaded: %s"):format(NAME, tostring(reason))
    end
    step(1, "done", "Connected")
    step(2, "active", "Starting " .. NAME)

    local finished, problem, abandoned = false, nil, false
    local deadline = os.clock() + START_SECONDS
    local context = {
        status = function(text, seconds, share)
            deadline = os.clock() + (seconds or START_SECONDS)
            if not finished and not abandoned then
                step(2, "active", text, share)
            end
        end,
        cancelled = function()
            return session.cancelled
        end,
    }
    task.spawn(function()
        local ok, result = pcall(chunk, context)
        if not ok then
            problem = tostring(result)
            if abandoned then -- the window is gone
                notify(NAME .. ": " .. problem)
            end
        end
        finished = true
    end)
    while not finished and not session.cancelled and os.clock() < deadline do
        task.wait()
    end
    if not finished then
        abandoned = true -- slow, not failed: it goes on without the window
        return true
    end
    if problem then
        step(2, "failed")
        return false, problem
    end
    step(2, "done", NAME .. " is running")
    return true
end

-- No key yet: a window that says where to get one, and no script.
if keyless then
    local waitWindow, waitInvite = fetchChunk("Loader/Interface.lua"), background(function()
        return string.match(game:HttpGet(BASE .. "Loader/Discord.txt"), "discord[%w%.]*/[%w%-_/]+")
    end, 10)
    local Interface = runModule(waitWindow, "Interface")
    local invite = waitInvite()
    if session.cancelled then
        return
    end
    local ok, window = pcall(function()
        local made = Interface.new({
            Version = VERSION,
            OnClose = function()
                session.cancelled = true
            end,
        })
        session.window = made
        made:ShowKey(invite)
        return made
    end)
    if not ok then
        if session.window then
            session.window:Close()
        end
        notify("Join the Discord server to get a free key" .. (invite and ": " .. invite or ""))
    elseif session.cancelled then -- a newer run started while the window opened
        window:Close()
    end
    return
end

local waitCatalog, waitInterface = fetchChunk("Loader/Catalog.lua"), fetchChunk("Loader/Interface.lua")
local catalog, catalogProblem = runModule(waitCatalog, "Catalog")
if not catalog then
    notify("could not load the list of games. " .. tostring(catalogProblem))
    return
end

local entry = findEntry(catalog)
local waitForScript
if entry then -- both start now, while the window opens
    waitForScript = fetchChunk(entry.Path)
    preload(entry)
end

local Interface, interfaceProblem = runModule(waitInterface, "Interface")
if session.cancelled then
    return
end
if Interface then
    local ok, result = pcall(Interface.new, {
        Entry = entry,
        Catalog = catalog,
        Version = VERSION,
        OnClose = function()
            session.cancelled = true
        end,
    })
    if ok then
        session.window = result
    else
        interfaceProblem = result
    end
end
if session.cancelled then -- a newer run started while the window opened
    if session.window then
        session.window:Close()
    end
    return
end
local window = session.window
if not window then
    warn("[ToT Hub] no window: " .. tostring(interfaceProblem))
end
if not entry then
    if not window then
        notify("this game is not supported")
        return
    end
    window:ShowCatalog(join)
    task.spawn(function()
        local info = productInfo(game.PlaceId)
        if info then
            window:SetGameName(info.Name)
        end
    end)
    for index, listed in ipairs(catalog) do
        task.spawn(function()
            local info = productInfo(listed.PlaceIds[1])
            if info and info.IconImageAssetId then
                window:SetCatalogIcon(index, "rbxassetid://" .. tostring(info.IconImageAssetId))
            end
        end)
    end
    return
end

local function attempt()
    local ok, reason = launch(entry, waitForScript, window)
    if session.cancelled then
        return
    end
    if ok then
        if window then
            window:Finish()
        end
        return
    end
    warn("[ToT Hub] " .. reason)
    if window then
        window:ShowError(reason, function()
            waitForScript = fetchChunk(entry.Path)
            attempt()
        end)
    else
        notify(reason)
    end
end
attempt()
