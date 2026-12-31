--[[--
From pbposition.koplugin by glaucon1984 (AGPL-3.0),
https://github.com/glaucon1984/pbposition.koplugin

The PocketBook library database (`explorer-3.db`): book lookup and the
`books_settings` row PBReader and the home screen read.

Facts this relies on (verified on an Era Lite, firmware U710.6.11.2124):
  * `/mnt/ext1/system/explorer-3/explorer-3.db`, SQLite in WAL mode, owned by
    the firmware; `explorer-3.db.lock` next to it is the firmware's own lock.
  * `folders.name` is the directory without trailing slash, `files.filename`
    the file name, `files.book_id` the book; `profiles(id, name)`, the device
    usually has one profile `(1, 'default')`.
  * `books_settings(bookid, profileid, position TEXT, position_ts INTEGER,
    cpage, npage, opentime, completed, completed_ts, favorite, favorite_ts,
    custom)`, primary key (bookid, profileid). Triggers fill `completed_ts`.
    `cpage` is 0-based, `opentime` and `position_ts` are unix seconds.
  * PBReader restores its place from `position`; for EPUBs that is
    `pbr:/webkit?##epubcfi(...)`.
  * An UPSERT, never `REPLACE INTO`: REPLACE deletes the row first and wipes
    `favorite` and `position`.
]]

local logger = require("logger")

local LibraryDB = {}
LibraryDB.__index = LibraryDB

LibraryDB.DB_PATH = "/mnt/ext1/system/explorer-3/explorer-3.db"
LibraryDB.BACKUP_PATH = LibraryDB.DB_PATH .. ".before-pocketbookplus"
LibraryDB.POSITION_PREFIX = "pbr:/webkit?##"
LibraryDB.BUSY_TIMEOUT_MS = 2000
LibraryDB.MAX_ERRORS = 3

local function num(v)
    if v == nil then return nil end
    return tonumber(v) -- int64 cdata from ljsqlite3 -> Lua number
end

--- @param opts table|nil { db_path=, backup_path=, profile_name_func=function() -> string|nil }
function LibraryDB.new(opts)
    opts = opts or {}
    return setmetatable({
        db_path = opts.db_path or LibraryDB.DB_PATH,
        backup_path = opts.backup_path or LibraryDB.BACKUP_PATH,
        profile_name_func = opts.profile_name_func,
        conn = nil,
        errors = 0,
        profile_id = nil,
    }, LibraryDB)
end

function LibraryDB:disabled()
    return self.errors >= LibraryDB.MAX_ERRORS
end

function LibraryDB:_fail(what, err)
    self.errors = self.errors + 1
    logger.warn("PocketBookPlus sync: database", what, "failed:", tostring(err),
        self:disabled() and "(giving up for this session)" or "")
end

--- Opens the connection on first use. Returns the connection or nil.
function LibraryDB:open()
    if self.conn then return self.conn end
    if self:disabled() then return nil end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(self.db_path, "mode") ~= "file" then
        logger.info("PocketBookPlus sync: no library database at", self.db_path)
        self.errors = LibraryDB.MAX_ERRORS
        return nil
    end
    local ok, err = pcall(function()
        local SQ3 = require("lua-ljsqlite3/init")
        local conn = SQ3.open(self.db_path)
        conn:set_busy_timeout(LibraryDB.BUSY_TIMEOUT_MS)
        self.conn = conn
    end)
    if not ok then
        self:_fail("open", err)
        return nil
    end
    return self.conn
end

function LibraryDB:close()
    if self.conn then
        pcall(function() self.conn:close() end)
        self.conn = nil
    end
end

--- One-time snapshot of the database before the plugin's first write.
--- `VACUUM INTO` gives a consistent copy including the WAL; a plain file copy
--- (plus the -wal file) is the fallback.
function LibraryDB:backupOnce()
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(self.backup_path, "mode") == "file" then return true end
    local conn = self:open()
    if not conn then return false end
    local ok, err = pcall(function()
        conn:exec(string.format("VACUUM INTO '%s'", self.backup_path:gsub("'", "''")))
    end)
    if ok and lfs.attributes(self.backup_path, "mode") == "file" then
        logger.info("PocketBookPlus sync: library database backed up to", self.backup_path)
        return true
    end
    logger.warn("PocketBookPlus sync: VACUUM INTO failed (" .. tostring(err) .. "), copying the file instead")
    local ffiutil = require("ffi/util")
    local cerr = ffiutil.copyFile(self.db_path, self.backup_path)
    if cerr then
        logger.warn("PocketBookPlus sync: database copy failed:", cerr)
        return false
    end
    if lfs.attributes(self.db_path .. "-wal", "mode") == "file" then
        ffiutil.copyFile(self.db_path .. "-wal", self.backup_path .. "-wal")
    end
    return true
end

-- Runs a prepared statement with bound values and returns the first row (or nil).
function LibraryDB:_row(sql, ...)
    local conn = self:open()
    if not conn then return nil, "no connection" end
    local row
    local args = { ... }
    local ok, err = pcall(function()
        local stmt = conn:prepare(sql)
        stmt:reset():bind(unpack(args))
        row = stmt:step()
        stmt:close()
    end)
    if not ok then
        self:_fail("query", err)
        return nil, err
    end
    self.errors = 0
    return row
end

--- The profile id for the current inkview profile, cached; 1 when unknown.
function LibraryDB:profileId()
    if self.profile_id then return self.profile_id end
    local name
    if self.profile_name_func then
        local ok, n = pcall(self.profile_name_func)
        if ok then name = n end
    end
    local id = 1
    if name and name ~= "" then
        local row = self:_row("SELECT id FROM profiles WHERE name = ? LIMIT 1", name)
        if row and row[1] then id = num(row[1]) end
    end
    self.profile_id = id
    return id
end

--- The library's book id for a file, or nil when the library has not indexed it.
--- @param folder string directory without trailing slash
--- @param filename string
function LibraryDB:bookId(folder, filename)
    local row = self:_row([[
        SELECT f.book_id FROM files f JOIN folders d ON d.id = f.folder_id
        JOIN storages s ON s.id = f.storageid
        WHERE s.type = 1 AND rtrim(d.name, '/') = ? AND f.filename = ?
    ]], folder, filename)
    return row and num(row[1])
end

function LibraryDB:indexedPaths()
    local conn = self:open()
    if not conn then return nil end
    local stmt
    local paths = {}
    local ok, err = pcall(function()
        stmt = conn:prepare([[
            SELECT rtrim(d.name, '/') || '/' || f.filename, f.book_id
            FROM files f JOIN folders d ON d.id = f.folder_id
            JOIN storages s ON s.id = f.storageid WHERE s.type = 1
        ]])
        for row in stmt:rows() do
            paths[row[1]] = num(row[2])
        end
    end)
    if stmt then stmt:close() end
    if not ok then
        self:_fail("listing", err)
        return nil
    end
    self.errors = 0
    return paths
end

-- Only records tied to a confirmed local path are removed. A second file
-- (including one in cloud storage) or an account association keeps the book.
function LibraryDB:removeDeletedFiles(paths, is_absent)
    if #paths == 0 then return true, 0 end
    local conn = self:open()
    if not conn or not self:backupOnce() then return false end

    local function exec(sql, ...)
        local stmt = conn:prepare(sql)
        local ok, row = pcall(function(...)
            return stmt:bind(...):step()
        end, ...)
        stmt:close()
        if not ok then error(row, 0) end
        return row
    end

    local dependents = {
        "DELETE FROM books_settings WHERE bookid = ?",
        "DELETE FROM bookshelfs_books WHERE bookid = ?",
        "DELETE FROM booktogenre WHERE bookid = ?",
        "DELETE FROM social WHERE bookid = ?",
        "DELETE FROM books_fast_hashes WHERE book_id = ?",
    }

    local started, removed
    local ok, err = pcall(function()
        conn:exec("BEGIN IMMEDIATE")
        started, removed = true, 0
        for _, path in ipairs(paths) do
            local folder, filename = path:match("^(.*)/([^/]+)$")
            if folder and folder ~= "/mnt/ext1" and folder:sub(1, 10) ~= "/mnt/ext1/" then folder = nil end
            if folder and is_absent(path) then
                local row = exec([[
                    SELECT f.id, f.book_id FROM files f JOIN folders d ON d.id = f.folder_id
                    JOIN storages s ON s.id = f.storageid
                    WHERE s.type = 1 AND rtrim(d.name, '/') = ? AND f.filename = ?
                ]], folder, filename)
                if row then
                    exec("DELETE FROM files WHERE id = ?", row[1])
                    removed = removed + 1
                    local local_orphan = exec([[
                        SELECT id FROM books_impl WHERE id = ? AND coalesce(resource_id, '') = ''
                          AND NOT EXISTS (SELECT 1 FROM files WHERE book_id = books_impl.id)
                          AND NOT EXISTS (SELECT 1 FROM sync_data WHERE b_id = books_impl.id)
                    ]], row[2])
                    if local_orphan then
                        for _, sql in ipairs(dependents) do exec(sql, row[2]) end
                        exec("DELETE FROM books_impl WHERE id = ?", row[2])
                    end
                end
            end
        end
        conn:exec("COMMIT")
    end)
    if not ok then
        if started then pcall(conn.exec, conn, "ROLLBACK") end
        self:_fail("deleting local library entries", err)
        return false
    end
    self.errors = 0
    return true, removed
end

--- The books_settings row for a book, or nil when there is none.
--- @return table|nil { position=, position_ts=, cpage=, npage=, opentime=, completed=, favorite= }
function LibraryDB:readRow(book_id, profile_id)
    local row = self:_row([[
        SELECT position, position_ts, cpage, npage, opentime, completed, favorite, completed_ts
        FROM books_settings WHERE bookid = ? AND profileid = ? LIMIT 1
    ]], book_id, profile_id)
    if not row then return nil end
    return {
        position = row[1],
        position_ts = num(row[2]),
        cpage = num(row[3]),
        npage = num(row[4]),
        opentime = num(row[5]),
        completed = num(row[6]),
        favorite = num(row[7]),
        completed_ts = num(row[8]),
    }
end

--- UPSERT of the progress fields and, when given, the position pair.
--- @param data table { cpage= (0-based), npage=, completed= 0/1, opentime=,
---   position= (full "pbr:/webkit?##epubcfi(...)" string) or nil, position_ts= or nil }
--- @return boolean success
function LibraryDB:writeRow(book_id, profile_id, data, not_newer_than)
    local conn = self:open()
    if not conn then return false end
    local ffi = require("ffi")
    local function I(n) return ffi.new("int64_t", n) end
    local sql, args
    if data.position then
        sql = [[
            INSERT INTO books_settings (bookid, profileid, cpage, npage, completed, opentime, position, position_ts)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(bookid, profileid) DO UPDATE SET
                cpage = excluded.cpage, npage = excluded.npage, completed = excluded.completed,
                completed_ts = CASE WHEN books_settings.completed IS NOT excluded.completed
                    THEN CAST(strftime('%s', 'now') AS INTEGER) ELSE books_settings.completed_ts END,
                opentime = excluded.opentime, position = excluded.position, position_ts = excluded.position_ts
        ]]
        args = { I(book_id), I(profile_id), I(data.cpage), I(data.npage), I(data.completed),
            I(data.opentime), data.position, I(data.position_ts) }
    else
        sql = [[
            INSERT INTO books_settings (bookid, profileid, cpage, npage, completed, opentime)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(bookid, profileid) DO UPDATE SET
                cpage = excluded.cpage, npage = excluded.npage, completed = excluded.completed,
                completed_ts = CASE WHEN books_settings.completed IS NOT excluded.completed
                    THEN CAST(strftime('%s', 'now') AS INTEGER) ELSE books_settings.completed_ts END,
                opentime = excluded.opentime
        ]]
        args = { I(book_id), I(profile_id), I(data.cpage), I(data.npage), I(data.completed), I(data.opentime) }
    end
    if not_newer_than then
        sql = sql .. [[
            WHERE coalesce(books_settings.position_ts, 0) <= ?
              AND coalesce(books_settings.completed_ts, 0) <= ?
        ]]
        args[#args + 1] = I(not_newer_than)
        args[#args + 1] = I(not_newer_than)
    end
    local stmt
    local ok, err = pcall(function()
        stmt = conn:prepare(sql)
        stmt:reset():bind(unpack(args)):step()
    end)
    if stmt then stmt:close() end
    if not ok then
        self:_fail("write", err)
        return false
    end
    self.errors = 0
    return true
end

--- Writes only the position pair (used to repair a row another plugin replaced).
function LibraryDB:writePosition(book_id, profile_id, position, position_ts)
    local conn = self:open()
    if not conn then return false end
    local ffi = require("ffi")
    local ok, err = pcall(function()
        local stmt = conn:prepare([[
            UPDATE books_settings SET position = ?, position_ts = ?
            WHERE bookid = ? AND profileid = ?
        ]])
        stmt:reset():bind(position, ffi.new("int64_t", position_ts),
            ffi.new("int64_t", book_id), ffi.new("int64_t", profile_id)):step()
        stmt:close()
    end)
    if not ok then
        self:_fail("position update", err)
        return false
    end
    self.errors = 0
    return true
end

--- The library's collections (bookshelfs), not deleted, sorted by name.
--- @return table list of { id=, name= }
function LibraryDB:shelves()
    local conn = self:open()
    if not conn then return {} end
    local list = {}
    local ok, err = pcall(function()
        local stmt = conn:prepare("SELECT id, name FROM bookshelfs WHERE is_deleted IS NOT 1 ORDER BY name")
        local row = stmt:step()
        while row do
            table.insert(list, { id = num(row[1]), name = row[2] })
            row = stmt:step()
        end
        stmt:close()
    end)
    if not ok then self:_fail("shelves", err) end
    return list
end

--- Takes a book out of a collection. A no-op when it is not in it.
--- The row is deleted outright, as pocketbooktools does (proven on the
--- device). bookshelfs_books also has is_deleted/ts columns, likely for
--- PocketBook Cloud sync; a synced device may bring a deleted row back.
--- @return boolean success
function LibraryDB:removeFromShelf(book_id, shelf_id)
    local conn = self:open()
    if not conn then return false end
    local ffi = require("ffi")
    local ok, err = pcall(function()
        local stmt = conn:prepare("DELETE FROM bookshelfs_books WHERE bookid = ? AND bookshelfid = ?")
        stmt:reset():bind(ffi.new("int64_t", book_id), ffi.new("int64_t", shelf_id)):step()
        stmt:close()
    end)
    if not ok then
        self:_fail("shelf removal", err)
        return false
    end
    self.errors = 0
    return true
end

return LibraryDB
