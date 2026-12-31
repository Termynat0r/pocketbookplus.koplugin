-- PocketBook Plus: hide only Wi-Fi progress and SSH start/stop notices.
-- Installed and removed by the plugin's Patches menu.

local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

-- Match translated message templates and require the complete first line.
-- SSH start uses two more lines for the port and network address.
local messages = {
    "Turning on Wi-Fi…",
    "Turning off Wi-Fi…",
    "Connecting to Wi-Fi…",
    "Scanning for networks…",
    "Connecting to network %1…",
    "Connected to network %1",
    "SSH server started.\n\nSSH port: %1\n%2",
    "SSH server stopped.",
    "SSH server stopped. Any active connections remain until they are closed.",
    "SSH server forcefully stopped.",
}
local patterns = {}

local function addPattern(message)
    local line = message:match("^[^\n]*")
    local pattern = line:gsub("([^%w])", "%%%1"):gsub("%%%%[12]", ".+")
    patterns[#patterns + 1] = "^" .. pattern .. "$"
end

for _i, message in ipairs(messages) do
    addPattern(message)
    local translated = _(message)
    if translated ~= message then addPattern(translated) end
end

local function isProgress(widget)
    local class = getmetatable(widget)
    if class ~= InfoMessage and class ~= Notification then return false end
    if type(widget.text) ~= "string" then return false end
    local line = widget.text:match("^[^\n]*")
    for _, pattern in ipairs(patterns) do
        if line:match(pattern) then return true end
    end
    return false
end

local show = UIManager.show
function UIManager:show(widget, ...)
    if not (type(widget) == "table" and isProgress(widget)) then
        return show(self, widget, ...)
    end
end

-- KOReader widgets are separate from PocketBook's native InkView dialogs.
-- Connect silently to a known network before allowing interactive setup.
if Device:isPocketBook() then
    local ffi = require("ffi")
    ffi.cdef[[
        int NetConnectSilent(const char *name);
        int NetConnect2(const char *name, int showHourglass);
        void ShowHourglassForce(void);
        void ShowHourglass(void);
        void HideHourglass(void);
    ]]
    local loaded, inkview = pcall(ffi.load, "inkview")
    local function getInkViewFunction(name)
        if not loaded then return end
        local ok, fn = pcall(function() return inkview[name] end)
        if ok then return fn end
    end
    local silent = getInkViewFunction("NetConnectSilent")
    local connect = getInkViewFunction("NetConnect2")
    if silent or connect then
        local NetworkMgr = require("ui/network/manager")
        local show_hourglass = getInkViewFunction("ShowHourglassForce") or getInkViewFunction("ShowHourglass")
        local hide_hourglass = getInkViewFunction("HideHourglass")
        -- Both powering on the radio and associating can block the main loop.
        -- Draw the native hourglass before either call, and dismiss it before
        -- returning control to KOReader or invoking its completion callback.
        local turn_on = NetworkMgr.turnOnWifi
        local own_hourglass = show_hourglass and hide_hourglass and type(turn_on) == "function"
        if own_hourglass then
            function NetworkMgr:turnOnWifi(complete, ...)
                local shown, err = pcall(show_hourglass)
                if not shown then logger.warn("PocketBookPlus patch: could not show the Wi-Fi hourglass", err) end
                local function dismiss()
                    if not shown then return end
                    shown = false
                    local ok, hide_err = pcall(hide_hourglass)
                    if not ok then logger.warn("PocketBookPlus patch: could not hide the Wi-Fi hourglass", hide_err) end
                end
                local function on_complete(...)
                    dismiss()
                    return complete(...)
                end
                local ok, result = pcall(turn_on, self, complete and on_complete or nil, ...)
                dismiss()
                if not ok then error(result, 0) end
                return result
            end
            jit.off(NetworkMgr.turnOnWifi, true)
            logger.info("PocketBookPlus patch: native hourglass enabled during Wi-Fi connection")
        end
        NetworkMgr.pocketbookConnect = function()
            if silent and silent(nil) == 0 then return true end
            if connect then return connect(nil, own_hourglass and 0 or 1) == 0 end
        end
    else
        logger.warn("PocketBookPlus patch: native silent Wi-Fi functions unavailable")
    end
end
