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
    pcall(ffi.cdef, "int NetConnectSilent(const char *name);")
    pcall(ffi.cdef, "int NetConnect2(const char *name, int showHourglass);")
    local function getInkViewFunction(name)
        return ffi.load("inkview")[name]
    end
    local has_silent, silent = pcall(getInkViewFunction, "NetConnectSilent")
    local has_connect, connect = pcall(getInkViewFunction, "NetConnect2")
    if has_silent or has_connect then
        local NetworkMgr = require("ui/network/manager")
        NetworkMgr.pocketbookConnect = function()
            if has_silent and silent(nil) == 0 then return true end
            if has_connect then return connect(nil, 0) == 0 end
        end
    else
        logger.warn("PocketBookPlus patch: native silent Wi-Fi functions unavailable")
    end
end
