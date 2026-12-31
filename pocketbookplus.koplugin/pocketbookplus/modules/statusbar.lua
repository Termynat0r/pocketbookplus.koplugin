-- Real InkView panel in the firmware's standard, touch-aware display mode.
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local StatusBar = {
    id = "statusbar",
    name = _("Native status bar (experimental)"),
    default_enabled = false,
}
local ENABLED_KEY = "statusbar.enabled"
local STARTING_KEY = "statusbar.starting"
local PANEL_ENABLED = 2 -- InkView PANEL_FLAGS
local PREVIEW_SECONDS = 45
local PLACEMENT_RETRY_SECONDS = 0.35
local PLACEMENT_ATTEMPTS = 5
local WIFI_PANEL_SETTLE_SECONDS = 0.8

local screen = Device.screen
local iv, owner, active, preview
local original_rotate
local reconcile

local function notice(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 4 })
end

local function inkview()
    if not iv then
        local ffi = require("ffi")
        require("ffi/inkview_h")
        ffi.cdef[[
            int GetPanelType(void);
            int PanelHeight(void);
            int DrawPanel(const void *icon, const char *text, const char *title, int percent);
            void GetActiveTask(int *task, int *subtask);
            int SetActiveTask(int task, int subtask);
            int GetThemeInt(const char *name, int deflt);
        ]]
        local lib = ffi.load("inkview")
        -- Resolve every symbol before touching the firmware panel.
        iv = {
            set = lib.SetPanelType,
            get = lib.GetPanelType,
            height = lib.PanelHeight,
            draw = lib.DrawPanel,
            framebuffer = lib.GetTaskFramebuffer,
            task = lib.GetCurrentTask,
        }
        if Device.model == "PB5084" then
            local ok, get_active, set_active = pcall(function() return lib.GetActiveTask, lib.SetActiveTask end)
            if ok then iv.get_active, iv.set_active = get_active, set_active end
            local has_theme, theme = pcall(function() return lib.GetThemeInt end)
            if has_theme then iv.theme = theme end
        end
    end
    return iv
end

local function relayout()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    local reader = ReaderUI and ReaderUI.instance
    local fm = FileManager and FileManager.instance
    if reader and reader.document and reader.view then
        local size = screen:getSize()
        reader:handleEvent(Event:new("SetDimensions", size))
        reader:onScreenResize(size)
        reader:handleEvent(Event:new("InitScrollPageStates"))
    elseif fm and fm.file_chooser then
        fm:reinit()
    end
    UIManager:setDirty("all", "full")
end

-- InkView stores the panel at the end of the task framebuffer. The firmware
-- applies the Line theme's screen offset when presenting the foreground task.
-- On the Q, re-present our own task after the initial window has been painted.
local function refreshPlacement(saved, attempts, reason)
    if saved ~= active or not owner then return end
    local api = saved.api
    local info = require("ffi").new("int[2]", -1, -1)
    api.get_active(info, info + 1)
    local task = tonumber(api.task())
    if task ~= info[0] or info[1] < 0 then
        if attempts > 1 then
            UIManager:scheduleIn(PLACEMENT_RETRY_SECONDS, refreshPlacement, saved, attempts - 1, reason)
        else
            saved.placement_refreshed = nil
            logger.info("PocketBookPlus status bar: placement refresh deferred to next foreground")
        end
        return
    end

    api.set(PANEL_ENABLED)
    local result = api.set_active(task, info[1])
    saved.placement_refreshed = true
    logger.info("PocketBookPlus status bar: refreshed foreground placement", reason, "task", task, "subtask", info[1],
        "theme position", api.theme and tonumber(api.theme("panel_position", -1)) or "unavailable", "result", tonumber(result))
    UIManager:setDirty("all", "full")
end
jit.off(refreshPlacement)

local function schedulePlacement(delay, reason)
    if not active or not active.api.get_active then return end
    active.placement_refreshed = false
    UIManager:unschedule(refreshPlacement)
    UIManager:scheduleIn(delay, refreshPlacement, active, PLACEMENT_ATTEMPTS, reason)
end

local function stop(redraw)
    if not active then return end
    local saved = active
    active = nil
    UIManager:unschedule(refreshPlacement)
    screen.refreshFullImp = saved.refreshFullImp
    screen.bb, screen.full_bb, screen.viewport = saved.bb, nil, nil
    saved.api.set(saved.panel_type)
    logger.info("PocketBookPlus status bar: original panel mode restored", saved.panel_type)
    if redraw then relayout() end
end

local function drawPanel()
    return iv.draw(nil, "", "", 0)
end
-- InkView can refresh the display from DrawPanel on this firmware family.
jit.off(drawPanel)

-- GetTaskFramebuffer can reattach the same System V shared segment at a
-- different address. Compare the mapped segment and byte offset in that case.
local function sameFramebuffer(first, second)
    if first == nil or second == nil then return false end
    if first == second then return true end
    local ffi = require("ffi")
    local a = tonumber(ffi.cast("uintptr_t", first))
    local b = tonumber(ffi.cast("uintptr_t", second))
    local maps = io.open("/proc/self/maps", "r")
    if not maps then return false end
    local first_location, second_location
    for line in maps:lines() do
        local low, high, offset, device, inode, name =
            line:match("^(%x+)%-(%x+)%s+%S+%s+(%x+)%s+(%S+)%s+(%d+)%s+(/SYSV%S+)")
        if name then
            local begin, finish = tonumber(low, 16), tonumber(high, 16)
            local segment = device .. "/" .. inode .. "/" .. name .. "/"
            if a >= begin and a < finish then first_location = segment .. (tonumber(offset, 16) + a - begin) end
            if b >= begin and b < finish then second_location = segment .. (tonumber(offset, 16) + b - begin) end
            if first_location and second_location then break end
        end
    end
    maps:close()
    return first_location ~= nil and first_location == second_location
end

-- InkView paints into the last framebuffer rows and handles the panel's
-- physical placement and touch offset. Leave those rows out of KOReader's
-- surface while keeping the original framebuffer and stride.
local function start()
    local api = inkview()
    local size = screen:getSize()
    assert(not screen.viewport and not screen.full_bb, "KOReader already has a display viewport")
    local saved = {
        api = api,
        panel_type = tonumber(api.get()),
        bb = screen.bb,
        refreshFullImp = screen.refreshFullImp,
    }
    active = saved
    api.set(PANEL_ENABLED)
    local mode, height = tonumber(api.get()), tonumber(api.height())
    assert(mode and mode ~= 0, "InkView did not enable the panel")
    assert(height and height > 0 and height < size.h / 4, "unexpected panel height: " .. tostring(height))
    local fb = api.framebuffer(api.task())
    assert(fb ~= nil, "InkView returned no task framebuffer")
    local width, canvas_height, stride = tonumber(fb.width), tonumber(fb.height), tonumber(fb.scanline)
    logger.info("PocketBookPlus status bar: native canvas", width, canvas_height, stride, "panel height", height)
    assert(width == size.w and (canvas_height == size.h or canvas_height == size.h - height)
        and stride == tonumber(saved.bb.stride) and sameFramebuffer(screen.data, fb.addr),
        "InkView returned a different task framebuffer")
    screen.refreshFullImp = function(self, ...)
        drawPanel()
        return saved.refreshFullImp(self, ...)
    end
    screen:setViewport(Geom:new{ x = 0, y = 0, w = size.w, h = size.h - height })
    local result = drawPanel()
    logger.info("PocketBookPlus status bar: enabled", "mode", mode, "panel height", height,
        "reading surface", size.w, size.h - height, "DrawPanel result", tonumber(result))
    relayout()
end

local function endPreview()
    if not preview then return end
    preview = nil
    owner = nil
    stop(true)
    logger.info("PocketBookPlus status bar: preview finished")
end

local function reportFailure(settings, err)
    owner, preview = nil, nil
    UIManager:unschedule(endPreview)
    pcall(stop, true)
    if settings:read(ENABLED_KEY) == true then settings:save(ENABLED_KEY, false) end
    settings:save(STARTING_KEY, nil)
    logger.warn("PocketBookPlus status bar:", err)
    notice(_("The native status bar could not be enabled. See crash.log."))
end

reconcile = function()
    if not owner then return end
    if screen:getRotationMode() ~= screen.DEVICE_ROTATED_UPRIGHT then return end
    local settings = owner.registry.settings
    local ok, err = pcall(function()
        if active then
            if tonumber(iv.get()) == 0 then iv.set(PANEL_ENABLED) end
            return UIManager:setDirty("all", "full")
        end
        -- If the firmware aborts KOReader during a persistent activation,
        -- the next launch clears the option before entering InkView again.
        if not preview then settings:save(STARTING_KEY, true) end
        start()
        UIManager:forceRePaint()
        schedulePlacement(PLACEMENT_RETRY_SECONDS, "startup")
        if not preview then settings:save(STARTING_KEY, nil) end
    end)
    if not ok then reportFailure(settings, err) end
end

local function use(ctx)
    owner = ctx
    if original_rotate then return end
    original_rotate = screen.setRotationMode
    local exit = Device.exit
    if Device.model == "PB5084" and type(exit) == "function" then
        function Device:exit(...)
            stop(false)
            return exit(self, ...)
        end
    end
    function screen:setRotationMode(mode, ...)
        local changed = mode ~= nil and mode ~= self:getRotationMode()
        local was_active = changed and active ~= nil
        if was_active then stop(false) end
        local result = original_rotate(self, mode, ...)
        if changed and owner then
            if was_active then UIManager:nextTick(relayout) end
            if mode == self.DEVICE_ROTATED_UPRIGHT then UIManager:nextTick(reconcile) end
        end
        return result
    end
end

function StatusBar.init(ctx)
    local settings = ctx.registry.settings
    if settings:read(STARTING_KEY) == true then
        settings:save(ENABLED_KEY, false)
        settings:save(STARTING_KEY, nil)
        logger.warn("PocketBookPlus status bar: disabled after interrupted activation")
        return
    end
    use(ctx)
    UIManager:nextTick(reconcile)
end

function StatusBar.onToggle(ctx, enabled)
    preview = nil
    UIManager:unschedule(endPreview)
    if enabled then
        use(ctx)
        UIManager:nextTick(reconcile)
    else
        owner = nil
        stop(true)
        ctx.registry.settings:save(STARTING_KEY, nil)
    end
end

function StatusBar.onReaderReady()
    UIManager:nextTick(reconcile)
end

function StatusBar.onResume()
    StatusBar.onReaderReady()
    if active and active.placement_refreshed == nil then
        schedulePlacement(PLACEMENT_RETRY_SECONDS, "resume")
    end
end

-- The Q's firmware updates the Wi-Fi icon independently of KOReader. Restore
-- the foreground placement after that update has had a chance to finish.
function StatusBar.onNetworkConnected()
    schedulePlacement(WIFI_PANEL_SETTLE_SECONDS, "Wi-Fi connected")
end

function StatusBar.onNetworkDisconnected()
    schedulePlacement(WIFI_PANEL_SETTLE_SECONDS, "Wi-Fi disconnected")
end

function StatusBar.onPowerOff()
    stop(false)
end

StatusBar.onReboot = StatusBar.onPowerOff

function StatusBar.menuItems(ctx)
    return {
        {
            text = _("Test for 45 seconds"),
            help_text = _("Temporarily shows the PocketBook firmware bar. Try a page turn and a tap, then wait for the test to end. Portrait (upright) only."),
            enabled_func = function() return not ctx.registry:isEnabled(StatusBar) and not preview end,
            callback = function()
                if screen:getRotationMode() ~= screen.DEVICE_ROTATED_UPRIGHT then
                    return notice(_("Turn the device upright to test the native status bar."))
                end
                use(ctx)
                preview = true
                UIManager:nextTick(reconcile)
                UIManager:scheduleIn(PREVIEW_SECONDS, endPreview)
            end,
        },
    }
end

return StatusBar
