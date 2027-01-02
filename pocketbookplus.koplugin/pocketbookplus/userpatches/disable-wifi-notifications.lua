-- PocketBook Plus Wi-Fi options. The Patches menu installs this file with
-- separate values for hide_wifi_notices and background_wifi.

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

if hide_wifi_notices then
    local show = UIManager.show
    function UIManager:show(widget, ...)
        if not (type(widget) == "table" and isProgress(widget)) then
            return show(self, widget, ...)
        end
    end
end

-- Run the same InkView calls in a fresh process with no window or task
-- registration. The power-on call can block just like NetConnectSilent.
local background_worker = [=[
local ffi = require("ffi")
ffi.cdef[[
    int hw_init(void);
    int WiFiPower(int status);
    int NetConnectSilent(const char *name);
    int fflush(void *stream);
    unsigned int alarm(unsigned int seconds);
    void _exit(int status);
]]
local C = ffi.C
C.alarm(15)
local ok, result = pcall(function()
    local inkview = ffi.load("inkview")
    inkview.hw_init()
    inkview.WiFiPower(1)
    return inkview.NetConnectSilent(nil)
end)
print("PocketBookPlus background Wi-Fi worker:", result)
C.fflush(nil)
C._exit(ok and result == 0 and 0 or 1)
]=]

local function getWifiTxPackets(lfs)
    for name in lfs.dir("/sys/class/net") do
        local path = "/sys/class/net/" .. name
        if lfs.attributes(path .. "/wireless", "mode") == "directory" then
            local file = io.open(path .. "/statistics/tx_packets", "r")
            if not file then return end
            local packets = file:read("*number")
            file:close()
            return packets
        end
    end
end

local function enableBackgroundWifi(NetworkMgr, ping)
    local ffi = require("ffi")
    require("ffi/posix_h")
    local C = ffi.C
    local ffiutil = require("ffi/util")
    local lfs = require("libs/libkoreader-lfs")
    local time = require("ui/time")
    local POLL_SECONDS = 0.25
    local WORKER_TIMEOUT = time.s(17) -- Backup if the worker's own alarm fails.
    local ROUTE_TIMEOUT = time.s(2)
    local SIGKILL = 9
    local wait_with_callback -- nil outside turnOnWifiAndWaitForConnection
    local job
    local last_tx_packets

    if not hide_wifi_notices then
        local show = UIManager.show
        local connecting = _("Connecting to Wi-Fi…")
        function UIManager:show(widget, ...)
            -- Let the user turn pages while the connection notice is shown.
            if wait_with_callback and getmetatable(widget) == InfoMessage
                and (widget.text == connecting or widget.text == "Connecting to Wi-Fi…") then
                widget.toast = true
                widget.modal = false
                widget.readonly = true
            end
            return show(self, widget, ...)
        end
    end

    local function keepWifiAlive()
        if not NetworkMgr:isWifiOn() then
            if NetworkMgr:getWifiState() then
                UIManager:broadcastEvent(require("ui/event"):new("NetworkDisconnected"))
            end
            return
        end
        -- Like KOReader's PocketBook backend, let the firmware turn idle Wi-Fi off.
        local packets = getWifiTxPackets(lfs)
        local delta = packets and last_tx_packets and packets - last_tx_packets
        if not delta or delta < 0 or delta > 2 then
            ping()
        end
        last_tx_packets = packets
        UIManager:scheduleIn(30, keepWifiAlive)
    end

    local function cancelAttempt(attempt)
        if attempt.cancelled then return end
        attempt.cancelled = true
        if attempt.running then C.kill(attempt.pid, SIGKILL) end
    end

    local function cancel()
        UIManager:unschedule(keepWifiAlive)
        if job then
            cancelAttempt(job)
            job = nil
        end
    end

    local turn_off = NetworkMgr.turnOffWifi
    function NetworkMgr:turnOffWifi(...)
        cancel()
        return turn_off(self, ...)
    end

    local exit = Device.exit
    if exit then
        function Device:exit(...)
            cancel()
            return exit(self, ...)
        end
    end

    -- goOnlineToRun calls without a callback and can block the UI scheduler.
    local wait_for_connection = NetworkMgr.turnOnWifiAndWaitForConnection
    function NetworkMgr:turnOnWifiAndWaitForConnection(callback, ...)
        local previous = wait_with_callback
        wait_with_callback = type(callback) == "function"
        local ok, result = pcall(wait_for_connection, self, callback, ...)
        wait_with_callback = previous
        if not ok then error(result, 0) end
        return result
    end

    local foreground = NetworkMgr.turnOnWifi -- includes the native hourglass
    function NetworkMgr:turnOnWifi(complete, interactive, ...)
        cancel()
        -- The network manager supplies a completion callback when it owns
        -- the request, including manual toggles and reconnects after sleep.
        if not self.pending_connection or type(complete) ~= "function" or wait_with_callback == false then
            return foreground(self, complete, interactive, ...)
        end

        local pid, err = ffiutil.runInSubProcess(function()
            C.execl("./luajit", "./luajit", "-e", background_worker, ffi.cast("char *", nil))
            C._exit(1)
        end)
        if not pid then
            logger.warn("PocketBookPlus Wi-Fi: background process unavailable, connecting in foreground", err)
            return foreground(self, complete, interactive, ...)
        end

        local attempt = { pid = pid, running = true }
        job = attempt
        local args = { n = select("#", ...), ... }
        local started = time.monotonic()
        local status = ffi.new("int[1]")
        local timed_out, route_deadline
        logger.info("PocketBookPlus Wi-Fi: connecting in background", pid)

        local function poll()
            if not self.pending_connection then cancelAttempt(attempt) end
            if attempt.running then
                local reaped = C.waitpid(pid, status, C.WNOHANG)
                if reaped == 0 or (reaped < 0 and ffi.errno() == C.EINTR) then
                    if not attempt.cancelled and not timed_out and time.monotonic() - started >= WORKER_TIMEOUT then
                        -- The firmware owns any netagent process; stop only our worker.
                        timed_out = true
                        C.kill(pid, SIGKILL)
                    end
                    UIManager:scheduleIn(POLL_SECONDS, poll)
                    return
                end
                attempt.running = false
                if reaped == pid and status[0] == 0 then
                    route_deadline = time.monotonic() + ROUTE_TIMEOUT
                end
            end

            if attempt.cancelled then
                if job == attempt then job = nil end
                return
            end
            local connected = self:isConnected()
            if not connected and route_deadline and time.monotonic() < route_deadline then
                UIManager:scheduleIn(POLL_SECONDS, poll)
                return
            end

            job = nil
            if connected then
                logger.info("PocketBookPlus Wi-Fi: background connection ready", time.to_s(time.monotonic() - started), "s")
                if ping then
                    last_tx_packets = getWifiTxPackets(lfs)
                    UIManager:scheduleIn(30, keepWifiAlive)
                end
                complete() -- KOReader checks connectivity and broadcasts NetworkConnected.
            else
                logger.info("PocketBookPlus Wi-Fi: background connection failed, connecting in foreground")
                foreground(self, complete, interactive, unpack(args, 1, args.n))
            end
        end
        UIManager:scheduleIn(POLL_SECONDS, poll)
    end
end

-- KOReader widgets are separate from PocketBook's native InkView hourglass.
local wants_background_wifi = background_wifi and Device.model == "PB5084"
if Device:isPocketBook() and (hide_wifi_notices or wants_background_wifi) then
    local ffi = require("ffi")
    ffi.cdef[[
        int NetConnectSilent(const char *name);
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
    local NetworkMgr = require("ui/network/manager")
    local show_hourglass = getInkViewFunction("ShowHourglassForce") or getInkViewFunction("ShowHourglass")
    local hide_hourglass = getInkViewFunction("HideHourglass")
    -- Both powering on the radio and associating can block the main loop.
    -- Draw the native hourglass before either call, and dismiss it before
    -- returning control to KOReader or invoking its completion callback.
    local turn_on = NetworkMgr.turnOnWifi
    if show_hourglass and hide_hourglass and type(turn_on) == "function" then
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
    if wants_background_wifi and silent then
        enableBackgroundWifi(NetworkMgr, getInkViewFunction("NetMgrPing"))
    end
end
