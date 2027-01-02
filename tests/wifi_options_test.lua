-- Run: luajit tests/wifi_options_test.lua
package.path = "pocketbookplus.koplugin/?.lua;" .. package.path

local model = { model = "PB5084" }
local installed = "/mock/patches/2-pbplus-disable-wifi-notifications.lua"
local files, values = {}, { ["patches.disable-wifi-notifications"] = true }
local enabled = true
package.loaded.device = model
package.loaded.datastorage = { getDataDir = function() return "/mock" end }
package.loaded.gettext = function(s) return s end
package.loaded.logger = { info = function() end, warn = error }
local scheduled = {}
package.loaded["ui/uimanager"] = {
    show = function() end,
    scheduleIn = function(_, delay, cb, ...)
        assert(delay == 30)
        scheduled[cb] = { ... }
    end,
    unschedule = function(_, cb) scheduled[cb] = nil end,
}
local online, pings = false, 0
package.loaded["ui/network/manager"] = { isWifiOn = function() return online end }
package.loaded["ffi/inkview"] = { NetMgrPing = function() pings = pings + 1 end }
package.loaded["ui/widget/infomessage"] = { new = function(_, t) return t end }
package.loaded["libs/libkoreader-lfs"] = { attributes = function(path)
    if path == "/mock/patches" then return "directory" end
    if files[path] then return "file" end
end }

local open = io.open
io.open = function(path, mode)
    if path:sub(1, 6) ~= "/mock/" then return open(path, mode) end
    if mode == "wb" then
        return { write = function(_, content) files[path] = content end, close = function() end }
    end
    if files[path] then return { read = function() return files[path] end, close = function() end } end
end
os.rename = function(old, new)
    assert(files[old])
    files[new], files[old] = files[old], nil
    return true
end
os.remove = function(path) files[path] = nil end

local ctx = { registry = {
    isEnabled = function() return enabled end,
    settings = {
        read = function(_, key) return values[key] end,
        save = function(_, key, value) values[key] = value end,
    },
} }
local Patches = require("pocketbookplus/modules/patches")
local function menuItems()
    local by_name = {}
    for _, item in ipairs(Patches.menuItems(ctx)) do by_name[item.text] = item end
    return by_name["Hide Wi-Fi and SSH pop-ups"], by_name["Connect to Wi-Fi in the background"],
        by_name["Keep Wi-Fi on while reading"]
end

local function installedOptions(hide, background)
    local expected = ("local hide_wifi_notices, background_wifi = %s, %s"):format(tostring(hide), tostring(background))
    assert(files[installed] and files[installed]:match("^[^\n]+") == expected)
end

Patches.init(ctx)
local hide, background, keep_wifi = menuItems()
assert(hide.checked_func() and background.checked_func()) -- migrate the old combined option
assert(not keep_wifi.checked_func())
installedOptions(true, true)
hide.callback()
assert(not hide.checked_func() and background.checked_func())
installedOptions(false, true)
background.callback()
assert(not files[installed] and files[installed .. ".disabled"])
hide.callback()
installedOptions(true, false)
Patches.init(ctx)
installedOptions(true, false) -- startup never re-enables an explicitly disabled option
background.callback()
installedOptions(true, true)
enabled = false
Patches.onToggle(ctx, enabled)
assert(not files[installed])
enabled = true
Patches.onToggle(ctx, enabled)
installedOptions(true, true)

ctx.ui = { document = {} }
Patches.onReaderReady(ctx)
assert(pings == 0 and not next(scheduled))
keep_wifi.callback()
assert(keep_wifi.checked_func() and not next(scheduled))
installedOptions(true, true)
online = true
Patches.onNetworkConnected(ctx)
assert(pings == 1)
local tick, args = next(scheduled)
scheduled[tick] = nil
tick(unpack(args))
assert(pings == 2 and next(scheduled))
Patches.onSuspend(ctx)
Patches.onNetworkConnected(ctx)
assert(pings == 2 and not next(scheduled))
Patches.onResume(ctx)
assert(pings == 3 and next(scheduled))
Patches.onNetworkDisconnected(ctx)
assert(not next(scheduled))
Patches.onCloseDocument(ctx)
Patches.onNetworkConnected(ctx)
assert(pings == 3 and not next(scheduled))
ctx.ui.document = nil
Patches.onResume(ctx)
assert(pings == 3 and not next(scheduled))
ctx.ui.document = {}
Patches.onReaderReady(ctx)
assert(pings == 4 and next(scheduled))
keep_wifi.callback()
assert(not keep_wifi.checked_func() and not next(scheduled))
installedOptions(true, true)

model.model = "PB634"
Patches.init(ctx)
hide, background, keep_wifi = menuItems()
assert(hide and background == nil and keep_wifi == nil)
installedOptions(true, false)

print("wifi_options_test: independent switches, migration, model gating and reading keepalive passed")
