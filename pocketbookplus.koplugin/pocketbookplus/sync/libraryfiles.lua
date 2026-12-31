-- Feed completed files to the firmware scanner and mirror closed-book sidecars.
local DocSettings = require("docsettings")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local LibraryFiles = {}
local ROOT = "/mnt/ext1"
local SCANNER = "/ebrmain/bin/scanner.app"
local INTERVAL = 20
local FORMATS = {
    epub = true, epub3 = true, pdf = true, mobi = true, fb2 = true,
    cbz = true, cbr = true, txt = true, djvu = true, doc = true, docx = true,
    rtf = true, html = true, htm = true, chm = true, acsm = true,
}
local SYSTEM_DIRS = { system = true, applications = true, screens = true, ["system volume information"] = true }
local STATUSES = { new = true, reading = true, abandoned = true, complete = true }

local function eachBook(dir, visit)
    local ok, iter, handle = pcall(lfs.dir, dir)
    if not ok then return end
    for name in iter, handle do
        if name:sub(1, 1) ~= "." then
            local path = dir .. "/" .. name
            local lower = name:lower()
            local attr = lfs.symlinkattributes(path)
            if attr and attr.mode == "directory" and not lower:match("%.sdr$")
                and not (dir == ROOT and SYSTEM_DIRS[lower]) then
                eachBook(path, visit)
            elseif attr and attr.mode == "file" and attr.size > 0
                and (FORMATS[lower:match("%.([^.]*)$")] or lower:match("%.fb2%.zip$")) then
                visit(path, attr)
            end
        end
    end
end

local function scannerRunning()
    local ok, iter, handle = pcall(lfs.dir, "/proc")
    if not ok then return nil end
    for pid in iter, handle do
        if pid:match("^%d+$") then
            local f = io.open("/proc/" .. pid .. "/comm", "r")
            if f then
                local name = f:read("*l")
                f:close()
                if name == "scanner.app" then
                    handle:close()
                    return true
                end
            end
        end
    end
    return false
end

local function loadBookReady()
    pcall(ffi.cdef, "void BookReady(const char *path);")
    local inkview = ffi.load("inkview")
    return inkview.BookReady
end

function LibraryFiles.catalogProgress(doc_settings, status)
    local catalog = doc_settings:readSetting("bookorbit_catalog_progress")
    local local_percent = doc_settings:readSetting("percent_finished")
    if type(catalog) == "table" and catalog.status == status
        and catalog.local_percent == local_percent then
        return tonumber(catalog.percent)
    end
end

local function mirrorStatus(db, id, profile, sidecar, modified, hide_finished)
    local ok, doc = pcall(DocSettings.openSettingsFile, sidecar)
    if not ok then
        logger.warn("PocketBookPlus sync: could not read sidecar:", doc)
        return true
    end
    local summary = doc:readSetting("summary")
    local status = type(summary) == "table" and summary.status
    local downloaded
    if not status and (tonumber(doc:readSetting("percent_finished")) or 0) <= 0 then
        local saved = doc:readSetting("bookorbit_download_status")
        if type(saved) == "table" and STATUSES[saved.status] then
            downloaded = saved
            status = saved.status
        end
    end
    if not STATUSES[status] then return true end

    local row = db:readRow(id, profile)
    if db.errors > 0 then return false end
    if downloaded and not row and status == "new" then return true end
    row = row or {}
    if modified < math.max(row.position_ts or 0, row.completed_ts or 0) then return true end
    local remote_time = downloaded and tonumber(downloaded.changed_at) or 0
    if downloaded and (row.position or row.completed == 1 or (row.npage or 0) > 0) then
        local native_time = math.max(row.position_ts or 0, row.completed_ts or 0, row.opentime or 0)
        if remote_time == 0 or remote_time < native_time then return true end
    end

    local data = { completed = status == "complete" and 1 or 0 }
    if status == "new" then
        data.cpage, data.npage, data.opentime = 0, 0, 0
    else
        local catalog_percent = LibraryFiles.catalogProgress(doc, status)
        local downloaded_percent = downloaded and tonumber(downloaded.percent)
        if downloaded_percent then catalog_percent = downloaded_percent / 100 end
        local percent = catalog_percent or tonumber(doc:readSetting("percent_finished"))
        local last = doc:readSetting("pocketbookplus_sync_last")
        local has_exact_page = not catalog_percent and last and last.ts == row.position_ts and (row.npage or 0) > 0
        data.npage = has_exact_page and row.npage or tonumber(doc:readSetting("doc_pages"))
        if not data.npage or data.npage < 1 then
            data.npage = (row.npage or 0) > 0 and row.npage or 100
        end
        data.cpage = row.cpage or 0
        if data.completed == 1 then
            data.cpage = data.npage - 1
        elseif percent and not has_exact_page then
            data.cpage = math.min(data.npage - 1, math.floor(data.npage * math.max(0, percent)))
        end
        data.opentime = data.completed == 1 and hide_finished and 0
            or ((row.opentime or 0) > 0 and row.opentime or (remote_time > 0 and remote_time or modified))
    end

    if data.completed == row.completed and data.cpage == row.cpage
        and data.npage == row.npage and data.opentime == row.opentime then return true end
    if not db:backupOnce() or not db:writeRow(id, profile, data, modified) then return false end
    logger.info("PocketBookPlus sync: mirrored closed-book status", id, status)
    return true
end

-- One observer per KOReader process. Reader and file manager share the state,
-- so switching screens does not resend all paths or replay closed-book edits.
local pending, seen, published, deleted = {}, {}, {}, {}
local current, bookReady, last_scanner

local function fileAbsent(path)
    local mode, _, code = lfs.symlinkattributes(path, "mode")
    if mode then return false end
    if code == 2 then return true end -- ENOENT
    return nil -- Retry permission and I/O errors.
end

local function processDeletions()
    if not current or not next(deleted) then return end
    local db = current.db
    local indexed = db:indexedPaths()
    if not indexed then return end
    local normalize = require("ffi/utf8proc").normalize_NFC
    local candidates, retry = {}, {}

    for path, is_folder in pairs(deleted) do
        local absent = fileAbsent(path)
        if absent == nil then
            retry[path] = is_folder
        elseif absent then
            if not is_folder and indexed[path] then
                candidates[path] = path
            else
                local normalized = normalize(path)
                for indexed_path in pairs(indexed) do
                    local actual = normalize(indexed_path)
                    if (is_folder and actual:sub(1, #normalized + 1) == normalized .. "/")
                        or (not is_folder and actual == normalized) then
                        candidates[indexed_path] = path
                    end
                end
            end
        end
    end

    local paths = {}
    for path in pairs(candidates) do paths[#paths + 1] = path end
    local ok, count = db:removeDeletedFiles(paths, function(path)
        local indexed_absent, original_absent = fileAbsent(path), fileAbsent(candidates[path])
        if indexed_absent == nil or original_absent == nil then
            retry[candidates[path]] = deleted[candidates[path]]
        end
        return indexed_absent and original_absent
    end)
    if ok then
        deleted = retry
        if count > 0 then logger.info("PocketBookPlus sync: removed missing local library files:", count) end
    end
end

local function filesDeleted(paths)
    if not current or current.ctx.registry.settings:read("sync.enabled") == false then return end
    for path, is_folder in pairs(paths) do
        if path:sub(1, #ROOT + 1) == ROOT .. "/" then
            deleted[path] = is_folder
        end
    end
    processDeletions()
end

-- Keep the file manager hooks in the plugin instead of modifying KOReader's core.
local deletion_hooks_installed = false
local function installDeletionHooks()
    if deletion_hooks_installed then return end
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok or type(FileManager.deleteFile) ~= "function" or type(FileManager.deleteSelectedFiles) ~= "function" then
        logger.warn("PocketBookPlus sync: file manager deletion hooks unavailable")
        return
    end

    local function report(paths)
        local reported, err = pcall(filesDeleted, paths)
        if not reported then logger.warn("PocketBookPlus sync: could not report deleted files:", err) end
    end

    local deleteFile = FileManager.deleteFile
    function FileManager:deleteFile(path, is_file, ...)
        local removed = deleteFile(self, path, is_file, ...)
        if removed then report({ [path] = not is_file }) end
        return removed
    end

    local deleteSelectedFiles = FileManager.deleteSelectedFiles
    function FileManager:deleteSelectedFiles(...)
        local selected = self.selected_files
        if not selected then return deleteSelectedFiles(self, ...) end
        local absolute_paths = {}
        local realpath = require("ffi/util").realpath
        for path in pairs(selected) do absolute_paths[path] = realpath(path) end
        local result = deleteSelectedFiles(self, ...)
        local removed = {}
        for path, absolute in pairs(absolute_paths) do
            if selected[path] == nil then removed[absolute] = false end
        end
        if next(removed) then report(removed) end
        return result
    end
    deletion_hooks_installed = true
end

local function scan()
    processDeletions()
    local ctx, db = current.ctx, current.db
    local indexed = db:indexedPaths()
    if not indexed then return end
    local profile = db:profileId()
    local open_file = ctx.ui.document and ctx.ui.document.file
    local now = os.time()
    local remaining, notified = {}, 0

    eachBook(ROOT, function(path, attr)
        local id = indexed[path]
        if id then
            if path == open_file then
                seen[path] = nil
                return
            end
            local sidecar = DocSettings:findSidecarFile(path)
            local modified = sidecar and lfs.attributes(sidecar, "modification")
            local prior = seen[path]
            if modified and not (prior and prior.path == sidecar and prior.modified == modified and prior.id == id)
                and mirrorStatus(db, id, profile, sidecar, modified, current.hide_finished()) then
                seen[path] = { path = sidecar, modified = modified, id = id }
            end
            return
        end

        local item = pending[path]
        local stable = item and item.size == attr.size and item.modified == attr.modification
        if not stable or published[path] then
            item = { size = attr.size, modified = attr.modification }
        end
        if (stable or published[path]) and (not item.sent or now - item.sent >= 60) then
            if (not last_scanner or now - last_scanner >= 60)
                and lfs.attributes(SCANNER, "mode") == "file" then
                last_scanner = now
                if scannerRunning() == false then
                    os.execute(SCANNER .. " </dev/null >/dev/null 2>&1 &")
                    logger.info("PocketBookPlus sync: started firmware scanner")
                end
            end
            local ok = bookReady and pcall(bookReady, path)
            item.sent = now
            if ok then notified = notified + 1 end
        end
        remaining[path] = item
    end)

    pending, published = remaining, {}
    if notified > 0 then logger.info("PocketBookPlus sync: new files reported to InkView:", notified) end
end

local function tick()
    if not current or current.ctx.registry.settings:read("sync.enabled") == false then return end
    local ok, err = pcall(scan)
    if not ok then logger.warn("PocketBookPlus sync: file/status scan failed:", err) end
    UIManager:scheduleIn(INTERVAL, tick)
end

function LibraryFiles.request(path, download_complete)
    if path then
        seen[path] = nil
        if download_complete then published[path] = true end
    end
    UIManager:unschedule(tick)
    UIManager:scheduleIn(1, tick)
end

function LibraryFiles.start(ctx, db, hide_finished)
    current = { ctx = ctx, db = db, hide_finished = hide_finished }
    installDeletionHooks()
    if bookReady == nil then
        local ok, result = pcall(loadBookReady)
        bookReady = ok and result or false
        if not ok then logger.warn("PocketBookPlus sync: BookReady unavailable:", result) end
    end
    LibraryFiles.request()
end

return LibraryFiles
