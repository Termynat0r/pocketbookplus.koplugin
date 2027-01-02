--[[--
Patches: KOReader user patches the plugin installs into koreader/patches/.

Enabled options install a patch from pocketbookplus/userpatches/ into
patches/2-pbplus-<name>.lua. Wi-Fi options share one patch file.
KOReader runs patches at startup, before plugins load, which is the only way
to reach things like the "Opening file" message of the book reopened at boot.
So every change takes effect at the next start.

The patches are based on community patches whose authors are unknown; see
the header of each file.
--]]--

local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")

local Patches = {
    id = "patches",
    name = _("Patches"),
    default_enabled = true,
}

local HIDE_WIFI_NOTICES = {
    name = "disable-wifi-notifications",
    text = _("Hide Wi-Fi and SSH pop-ups"),
    help = _("Hides Wi-Fi progress messages and SSH start and stop notices. Questions, connection errors and the SSH shutdown warning are still shown. The SSH address stays under Network → Network info."),
}
local BACKGROUND_WIFI = {
    name = "background-wifi",
    text = _("Connect to Wi-Fi in the background"),
    help = _("On PocketBook Q, Wi-Fi connections can run while you read, including when a sync reconnects after sleep. If a background attempt fails, KOReader retries in the foreground with the PocketBook hourglass."),
}
local KEEP_WIFI_ON_KEY = "patches.keep-wifi-on-while-reading"
local WIFI_PING_INTERVAL = 30

-- Menu order. Off by default: a patch changes KOReader's behaviour, so it
-- should be a choice.
local PATCHES = {
    {
        name = "suppress-opening-dialog",
        text = _("Hide the \"Opening file\" message"),
        help = _("Hides the message that flashes while a book opens, including the book reopened at start-up."),
    },
    {
        name = "skip-first-repaint",
        text = _("Keep the screen while the first book loads"),
        help = _("After a reboot, KOReader's first refresh blanks the screen while the book loads. This skips that refresh so the previous screen stays until the page is ready."),
    },
    {
        name = "suppress-frontlight-notifications",
        text = _("Hide frontlight and warmth pop-ups"),
        help = _("No \"Frontlight intensity set to…\" or \"Warmth set to…\" message when changing them by gesture. The change itself still happens."),
    },
    HIDE_WIFI_NOTICES,
}

local settings

local function key(p) return "patches." .. p.name end
local function isOn(p) return settings:read(key(p)) == true end

local function loadSettings(ctx)
    settings = ctx.registry.settings
    -- Preserve the old combined setting on the Q until the user chooses otherwise.
    if Device.model == "PB5084" and settings:read(key(BACKGROUND_WIFI)) == nil then
        settings:save(key(BACKGROUND_WIFI), isOn(HIDE_WIFI_NOTICES))
    end
end

local function exists(path) return lfs.attributes(path, "mode") == "file" end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function pluginDir()
    local src = debug.getinfo(1, "S").source:gsub("^@", "")
    return src:match("^(.*)/pocketbookplus/modules/[^/]+$") or (DataStorage:getDataDir() .. "/plugins/pocketbookplus.koplugin")
end

local function patchDir() return DataStorage:getDataDir() .. "/patches" end
local function sourcePath(p) return pluginDir() .. "/pocketbookplus/userpatches/" .. p.name .. ".lua" end
local function installedPath(p) return patchDir() .. "/2-pbplus-" .. p.name .. ".lua" end

-- Temp file then rename, so an interrupted write never leaves KOReader a
-- half-written patch to run at start-up.
local function writeFile(path, data)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    return true
end

-- Brings one patch file in line with its toggle. Also refreshes an installed
-- copy that a plugin update has made stale. Returns false only on failure.
local function sync(p, on, preamble)
    local installed = installedPath(p)
    if not on then
        if not exists(installed) then return true end
        os.remove(installed .. ".disabled")
        local ok = os.rename(installed, installed .. ".disabled")
        logger.info("PocketBookPlus patches: disabled", p.name, ok and "ok" or "FAILED")
        return ok and true or false
    end
    local data = readFile(sourcePath(p))
    if not data then
        logger.warn("PocketBookPlus patches: missing source for", p.name)
        return false
    end
    if preamble then data = preamble .. data end
    if readFile(installed) == data then return true end
    if lfs.attributes(patchDir(), "mode") ~= "directory" then lfs.mkdir(patchDir()) end
    local ok = writeFile(installed, data)
    if ok then os.remove(installed .. ".disabled") end
    logger.info("PocketBookPlus patches: installed", p.name, ok and "ok" or "FAILED")
    return ok
end

local function syncOption(p, enabled)
    if p == HIDE_WIFI_NOTICES or p == BACKGROUND_WIFI then
        local hide = enabled and isOn(HIDE_WIFI_NOTICES)
        local background = enabled and Device.model == "PB5084" and isOn(BACKGROUND_WIFI)
        local preamble = ("local hide_wifi_notices, background_wifi = %s, %s\n"):format(tostring(hide), tostring(background))
        return sync(HIDE_WIFI_NOTICES, hide or background, preamble)
    end
    return sync(p, enabled and isOn(p))
end

local function syncAll(enabled)
    for _i, p in ipairs(PATCHES) do
        pcall(syncOption, p, enabled)
    end
end

local function restartNotice(ok)
    UIManager:show(InfoMessage:new{
        text = ok and _("Restart KOReader to apply.")
            or _("Could not change the patch file in koreader/patches."),
        timeout = 3,
    })
end

local wifi_reader

local function pingWhileReading(network, ping)
    if not network:isWifiOn() then return end
    ping()
    UIManager:scheduleIn(WIFI_PING_INTERVAL, pingWhileReading, network, ping)
    return true
end

local function refreshWifiKeepalive(ctx)
    UIManager:unschedule(pingWhileReading)
    if wifi_reader ~= ctx then return end
    local ok, ping = pcall(function() return require("ffi/inkview").NetMgrPing end)
    if ok and ping and pingWhileReading(require("ui/network/manager"), ping) then
        logger.info("PocketBookPlus Wi-Fi: keeping connection active while reading")
    end
end

local function startWifiKeepalive(ctx)
    if Device.model ~= "PB5084" or not ctx.ui or not ctx.ui.document
        or not ctx.registry.settings:read(KEEP_WIFI_ON_KEY) then return end
    wifi_reader = ctx
    refreshWifiKeepalive(ctx)
end

local function stopWifiKeepalive(ctx)
    if wifi_reader ~= ctx then return end
    wifi_reader = nil
    UIManager:unschedule(pingWhileReading)
end

Patches.onReaderReady = startWifiKeepalive
Patches.onResume = startWifiKeepalive
Patches.onSuspend = stopWifiKeepalive
Patches.onCloseDocument = stopWifiKeepalive
Patches.onPowerOff = stopWifiKeepalive
Patches.onReboot = stopWifiKeepalive

function Patches.onNetworkConnected(ctx)
    if wifi_reader == ctx then refreshWifiKeepalive(ctx) end
end

function Patches.onNetworkDisconnected(ctx)
    if wifi_reader == ctx then UIManager:unschedule(pingWhileReading) end
end

function Patches.init(ctx)
    loadSettings(ctx)
    syncAll(true)
end

function Patches.onToggle(ctx, on)
    loadSettings(ctx)
    syncAll(on)
    if on then startWifiKeepalive(ctx) else stopWifiKeepalive(ctx) end
    restartNotice(true)
end

function Patches.menuItems(ctx)
    loadSettings(ctx)
    local items = {}
    local function addOption(p)
        items[#items + 1] = {
            text = p.text,
            help_text = p.help .. "\n\n" .. _("Takes effect after restarting KOReader."),
            checked_func = function() return isOn(p) end,
            callback = function()
                local on = not isOn(p)
                settings:save(key(p), on)
                local ok, synced = pcall(syncOption, p, ctx.registry:isEnabled(Patches))
                restartNotice(ok and synced)
            end,
        }
    end
    for _i, p in ipairs(PATCHES) do
        addOption(p)
    end
    if Device.model == "PB5084" then
        addOption(BACKGROUND_WIFI)
        local wifi_settings = ctx.registry.settings
        items[#items + 1] = {
            text = _("Keep Wi-Fi on while reading"),
            help_text = _("Keeps an existing Wi-Fi connection active while a book is open. It lets the firmware manage Wi-Fi again when you put the device to sleep or close the book. This can increase battery use."),
            checked_func = function() return wifi_settings:read(KEEP_WIFI_ON_KEY) == true end,
            enabled_func = function() return ctx.registry:isEnabled(Patches) end,
            callback = function()
                local on = wifi_settings:read(KEEP_WIFI_ON_KEY) ~= true
                wifi_settings:save(KEEP_WIFI_ON_KEY, on)
                if on then startWifiKeepalive(ctx) else stopWifiKeepalive(ctx) end
            end,
        }
    end
    return items
end

return Patches
