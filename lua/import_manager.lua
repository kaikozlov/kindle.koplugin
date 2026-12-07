-- Manages scanning an import folder for user-supplied DRM-free EPUBs,
-- matching them to preexisting Kindle library entries, prompting the user
-- for confirmation, and moving confirmed EPUBs into plugin-managed storage.

local BD = require("ui/bidi")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local MultiConfirmBox = require("ui/widget/multiconfirmbox")
local UIManager = require("ui/uimanager")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local CacheManager = require("lua/cache_manager")
local EpubMetadata = require("lua/lib/epub_metadata")

local ImportManager = {}
ImportManager.__index = ImportManager

ImportManager.SCAN_CACHE_VERSION = 1
ImportManager.MAX_SCAN_DEPTH = 3

local COPY_CHUNK_BYTES = 64 * 1024

function ImportManager:new(opts)
    opts = opts or {}
    local instance = {
        settings = {},
        inspector = opts.inspector or EpubMetadata.inspect,
        skipped_signatures = {},
        _prompt_active = false,
    }
    setmetatable(instance, self)
    return instance
end

function ImportManager:setSettings(settings)
    self.settings = settings or {}
end

local function sanitizeId(book_id)
    return (book_id or "unknown"):gsub("[^%w%.%-_]", "_")
end

local function trim(text)
    if type(text) ~= "string" then
        return ""
    end
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isPathWithin(path, root)
    if type(path) ~= "string" or type(root) ~= "string" or root == "" then
        return false
    end
    return path == root or path:sub(1, #root + 1) == root .. "/"
end

function ImportManager:getCacheDir()
    local configured = self.settings.cache_dir
    if type(configured) == "string" and configured ~= "" then
        return (configured:gsub("/+$", ""))
    end
    return DataStorage:getFullDataDir() .. "/cache/kindle.koplugin"
end

function ImportManager:getDefaultImportDir()
    return self:getCacheDir() .. "/import"
end

function ImportManager:getImportDir()
    local configured = self.settings.import_dir
    if type(configured) == "string" and configured ~= "" then
        return (configured:gsub("/+$", ""))
    end
    return self:getDefaultImportDir()
end

function ImportManager:getImportedDir()
    return self:getCacheDir()
end

function ImportManager:getScanCachePath()
    return self:getCacheDir() .. "/import_scan_cache.json"
end

function ImportManager:getImportedPaths(book)
    local safe_id = sanitizeId(book and book.id)
    local base = self:getImportedDir() .. "/" .. safe_id
    return base .. ".epub", base .. ".import.json"
end

function ImportManager:isImportedPath(path)
    if type(path) ~= "string" or not path:lower():match("%.epub$") then
        return false
    end
    if not isPathWithin(path, self:getImportedDir()) then
        return false
    end
    local meta_path = path:gsub("%.[Ee][Pp][Uu][Bb]$", ".import.json")
    return lfs.attributes(meta_path, "mode") == "file"
end

function ImportManager:hasImportedEpub(book)
    if not book or not book.id then
        return false, nil, nil
    end
    local epub_path, meta_path = self:getImportedPaths(book)
    local epub_attr = lfs.attributes(epub_path)
    local meta_attr = lfs.attributes(meta_path)
    if epub_attr and epub_attr.mode == "file" and meta_attr and meta_attr.mode == "file" then
        return true, epub_path, meta_path
    end
    return false, epub_path, meta_path
end

function ImportManager:getImportedMetadata(book)
    if not book or not book.id then
        return nil
    end
    local _, meta_path = self:getImportedPaths(book)
    local handle = io.open(meta_path, "rb")
    if not handle then
        return nil
    end
    local raw = handle:read("*a")
    handle:close()
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then
        return nil
    end
    return decoded
end

local function ensureDir(dir_path)
    if type(dir_path) ~= "string" or dir_path == "" then
        return false
    end
    if lfs.attributes(dir_path, "mode") == "directory" then
        return true
    end
    local cmd = util.shell_escape({ "mkdir", "-p", dir_path })
    return os.execute(cmd) == 0
end

function ImportManager:ensureImportDir()
    return ensureDir(self:getImportDir())
end

function ImportManager:ensureImportedDir()
    return ensureDir(self:getImportedDir())
end

local function moveFile(src_path, dst_path)
    local ok = os.rename(src_path, dst_path)
    if ok then
        return true
    end

    -- Fallback for cross-filesystem moves (e.g. EXDEV): stream-copy to a temp
    -- file in the destination directory, atomically rename, then remove source.
    local src, src_err = io.open(src_path, "rb")
    if not src then
        return false, src_err or "cannot read source EPUB"
    end
    local tmp_path = dst_path .. ".tmp." .. tostring(os.time())
    local dst, dst_err = io.open(tmp_path, "wb")
    if not dst then
        src:close()
        return false, dst_err or "cannot create destination EPUB"
    end

    while true do
        local chunk = src:read(COPY_CHUNK_BYTES)
        if not chunk then
            break
        end
        local wrote, write_err = dst:write(chunk)
        if not wrote then
            src:close()
            dst:close()
            os.remove(tmp_path)
            return false, write_err or "failed writing destination EPUB"
        end
    end
    src:close()
    dst:close()

    local renamed, rename_err = os.rename(tmp_path, dst_path)
    if not renamed then
        os.remove(tmp_path)
        return false, rename_err or "failed placing imported EPUB"
    end

    local removed, remove_err = os.remove(src_path)
    if not removed then
        logger.warn("KindlePlugin: imported EPUB copied, but failed to remove original:", src_path, remove_err)
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Text normalization and matching helpers
-- ---------------------------------------------------------------------------

local function normalizeText(text)
    if type(text) ~= "string" then
        return ""
    end
    local s = text
    -- Normalize common UTF-8 curly quotes and dashes before ASCII punctuation cleanup.
    s = s:gsub("\226\128\153", "'")
    s = s:gsub("\226\128\152", "'")
    s = s:gsub("\226\128\156", '"')
    s = s:gsub("\226\128\157", '"')
    s = s:gsub("\226\128\147", " ")
    s = s:gsub("\226\128\148", " ")
    s = s:lower()
    s = s:gsub("&", " and ")
    s = s:gsub("'", "")
    s = s:gsub("[%p%c_]+", " ")
    s = s:gsub("%s+", " ")
    return trim(s)
end

local function baseTitle(text)
    if type(text) ~= "string" then
        return ""
    end
    local s = trim(text)
    -- Strip trailing parenthetical/bracketed series or edition suffixes, e.g.
    -- "Throne of Glass (Throne of Glass, Book 1)" -> "Throne of Glass".
    local changed = true
    while changed do
        changed = false
        local stripped = s:gsub("%s*%b()%s*$", "")
        if stripped ~= s and trim(stripped) ~= "" then
            s = trim(stripped)
            changed = true
        end
        stripped = s:gsub("%s*%b[]%s*$", "")
        if stripped ~= s and trim(stripped) ~= "" then
            s = trim(stripped)
            changed = true
        end
    end

    -- Strip subtitle after colon when the main title before it is meaningful.
    local main_part = s:match("^([^:]+):")
    if main_part and #trim(main_part) >= 2 then
        s = trim(main_part)
    end

    local norm = normalizeText(s)
    local without_article = norm:gsub("^the%s+", ""):gsub("^a%s+", ""):gsub("^an%s+", "")
    return without_article ~= "" and without_article or norm
end

local function normalizeAuthor(name)
    if type(name) ~= "string" then
        return nil
    end
    local cleaned = trim(name)
    if cleaned == "" then
        return nil
    end
    -- Flip "Last, First" into "First Last" when there is a single comma.
    local last_part, first_part = cleaned:match("^([^,]+),%s*([^,]+)$")
    if last_part and first_part then
        cleaned = first_part .. " " .. last_part
    end
    local norm = normalizeText(cleaned)
    if norm == "" then
        return nil
    end
    local tokens = {}
    for token in norm:gmatch("%S+") do
        table.insert(tokens, token)
    end
    return {
        full = norm,
        first = tokens[1],
        last = tokens[#tokens],
    }
end

local function parseAuthorList(authors)
    local parsed = {}
    if type(authors) ~= "table" then
        return parsed
    end
    for _, name in ipairs(authors) do
        local info = normalizeAuthor(name)
        if info then
            table.insert(parsed, info)
        end
    end
    return parsed
end

local function singleAuthorMatches(left, right)
    if left.full == right.full then
        return true
    end
    if not left.last or not right.last or #left.last < 2 or left.last ~= right.last then
        return false
    end
    if left.first == right.first then
        return true
    end
    if left.first and right.first and left.first:sub(1, 1) == right.first:sub(1, 1) and (#left.first == 1 or #right.first == 1) then
        return true
    end
    return false
end

local function authorsMatch(epub_authors, book_authors)
    local left_list = parseAuthorList(epub_authors)
    local right_list = parseAuthorList(book_authors)
    if #left_list == 0 or #right_list == 0 then
        return false
    end
    for _, left in ipairs(left_list) do
        for _, right in ipairs(right_list) do
            if singleAuthorMatches(left, right) then
                return true
            end
        end
    end
    return false
end

local function authorsConflict(epub_authors, book_authors)
    local left_list = parseAuthorList(epub_authors)
    local right_list = parseAuthorList(book_authors)
    if #left_list == 0 or #right_list == 0 then
        return false
    end
    for _, left in ipairs(left_list) do
        for _, right in ipairs(right_list) do
            if left.last and right.last and left.last == right.last then
                return false
            end
        end
    end
    return true
end

local function bookAsinSet(book)
    local set = {}
    if type(book.cde_key) == "string" and book.cde_key ~= "" then
        set[book.cde_key:upper()] = true
    end
    if type(book.source_path) == "string" then
        for _, asin in ipairs(EpubMetadata.extractAsinsFromText(book.source_path)) do
            set[asin:upper()] = true
        end
    end
    return set
end

local function epubTitleCandidates(meta)
    local candidates = {}
    local seen = {}
    local function add(value)
        local cleaned = trim(value)
        if cleaned ~= "" and not seen[cleaned] then
            seen[cleaned] = true
            table.insert(candidates, cleaned)
        end
    end

    if type(meta.titles) == "table" and #meta.titles > 0 then
        for _, t in ipairs(meta.titles) do
            add(t)
        end
    elseif type(meta.title) == "string" then
        add(meta.title)
    end

    -- Fallback to filename stem when OPF has no title.
    if #candidates == 0 and type(meta.filename) == "string" then
        local stem = meta.filename:gsub("%.epub$", ""):gsub("%.EPUB$", "")
        stem = stem:gsub("_[A-Z0-9]+$", "")
        add(stem)
        local before_dash = stem:match("^(.+)%s+%-%s+.+$")
        if before_dash then
            add(before_dash)
        end
    end
    return candidates
end

local function bookTitleCandidates(book)
    local candidates = {}
    local seen = {}
    local function add(field)
        local cleaned = trim(field)
        if cleaned ~= "" and not seen[cleaned] then
            seen[cleaned] = true
            table.insert(candidates, cleaned)
        end
    end
    add(book.title)
    add(book.display_name)
    return candidates
end

local function hasExactTitleMatch(epub_titles, book_titles)
    for _, et in ipairs(epub_titles) do
        local en = normalizeText(et)
        if en ~= "" then
            for _, bt in ipairs(book_titles) do
                if en == normalizeText(bt) then
                    return true
                end
            end
        end
    end
    return false
end

local function hasBaseTitleMatch(epub_titles, book_titles, min_len)
    min_len = min_len or 2
    for _, et in ipairs(epub_titles) do
        local eb = baseTitle(et)
        if #eb >= min_len then
            for _, bt in ipairs(book_titles) do
                if eb == baseTitle(bt) then
                    return true
                end
            end
        end
    end
    return false
end

--- Match a single inspected DRM-free EPUB against a list of Kindle library books.
--- @param meta table: Metadata table from EpubMetadata.inspect.
--- @param books table: List of Kindle library book tables.
--- @return table|nil: Matched book table if unique match found.
--- @return string: Match reason ("ASIN", "Title & Author", "Title", "Title (base)") or "ambiguous"/"unmatched".
--- @return table|nil: Candidate books list when status is "ambiguous".
function ImportManager.matchEpubToBooks(meta, books)
    if type(meta) ~= "table" or type(books) ~= "table" or #books == 0 then
        return nil, "unmatched"
    end

    -- Tier 1: Exact ASIN / cdeKey match.
    if type(meta.asins) == "table" and #meta.asins > 0 then
        local asin_matches = {}
        for _, book in ipairs(books) do
            local book_asins = bookAsinSet(book)
            for _, asin in ipairs(meta.asins) do
                if book_asins[asin:upper()] then
                    table.insert(asin_matches, book)
                    break
                end
            end
        end
        if #asin_matches == 1 then
            return asin_matches[1], "ASIN"
        elseif #asin_matches > 1 then
            return nil, "ambiguous", asin_matches
        end
    end

    local epub_titles = epubTitleCandidates(meta)
    if #epub_titles == 0 then
        return nil, "unmatched"
    end

    -- Tier 2: Exact normalized title + author match.
    local tier2 = {}
    for _, book in ipairs(books) do
        if hasExactTitleMatch(epub_titles, bookTitleCandidates(book)) and authorsMatch(meta.authors, book.authors) then
            table.insert(tier2, book)
        end
    end
    if #tier2 == 1 then
        return tier2[1], "Title & Author"
    elseif #tier2 > 1 then
        return nil, "ambiguous", tier2
    end

    -- Tier 3: Base title (series/subtitle stripped) + author match.
    local tier3 = {}
    for _, book in ipairs(books) do
        if hasBaseTitleMatch(epub_titles, bookTitleCandidates(book), 2) and authorsMatch(meta.authors, book.authors) then
            table.insert(tier3, book)
        end
    end
    if #tier3 == 1 then
        return tier3[1], "Title & Author"
    elseif #tier3 > 1 then
        return nil, "ambiguous", tier3
    end

    -- Tier 4: Unique exact normalized title match.
    local tier4 = {}
    for _, book in ipairs(books) do
        if hasExactTitleMatch(epub_titles, bookTitleCandidates(book)) then
            table.insert(tier4, book)
        end
    end
    if #tier4 == 1 then
        return tier4[1], "Title"
    elseif #tier4 > 1 then
        return nil, "ambiguous", tier4
    end

    -- Tier 5: Unique base title match (length >= 4, no author conflict).
    local tier5 = {}
    for _, book in ipairs(books) do
        if hasBaseTitleMatch(epub_titles, bookTitleCandidates(book), 4) and not authorsConflict(meta.authors, book.authors) then
            table.insert(tier5, book)
        end
    end
    if #tier5 == 1 then
        return tier5[1], "Title (base)"
    elseif #tier5 > 1 then
        return nil, "ambiguous", tier5
    end

    return nil, "unmatched"
end

-- ---------------------------------------------------------------------------
-- Import folder scanning with mtime/size cache
-- ---------------------------------------------------------------------------

function ImportManager:loadScanCache()
    local path = self:getScanCachePath()
    local handle = io.open(path, "rb")
    if not handle then
        return { version = self.SCAN_CACHE_VERSION, files = {} }
    end
    local raw = handle:read("*a")
    handle:close()
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" or decoded.version ~= self.SCAN_CACHE_VERSION or type(decoded.files) ~= "table" then
        return { version = self.SCAN_CACHE_VERSION, files = {} }
    end
    return decoded
end

function ImportManager:saveScanCache(cache)
    if not ensureDir(self:getCacheDir()) then
        return false
    end
    local path = self:getScanCachePath()
    local tmp_path = path .. ".tmp"
    local handle = io.open(tmp_path, "wb")
    if not handle then
        return false
    end
    handle:write(json.encode(cache))
    handle:close()
    local renamed = os.rename(tmp_path, path)
    if not renamed then
        os.remove(tmp_path)
        return false
    end
    return true
end

local function collectEpubFiles(dir_path, depth, max_depth, results)
    if depth > max_depth then
        return
    end
    local ok, iter, dir_obj = pcall(lfs.dir, dir_path)
    if not ok then
        return
    end
    local names = {}
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "." then
            table.insert(names, name)
        end
    end
    table.sort(names)
    for _, name in ipairs(names) do
        local full_path = dir_path .. "/" .. name
        local attr = lfs.attributes(full_path)
        if attr then
            if attr.mode == "file" and name:lower():match("%.epub$") then
                table.insert(results, {
                    path = full_path,
                    mtime = attr.modification or 0,
                    size = attr.size or 0,
                })
            elseif attr.mode == "directory" and not name:lower():match("%.sdr$") then
                collectEpubFiles(full_path, depth + 1, max_depth, results)
            end
        end
    end
end

local function signatureKey(path, mtime, size)
    return tostring(path) .. "|" .. tostring(mtime or 0) .. "|" .. tostring(size or 0)
end

function ImportManager:markSkipped(epub_path, mtime, size)
    self.skipped_signatures[signatureKey(epub_path, mtime, size)] = true
end

function ImportManager:isSkipped(epub_path, mtime, size)
    return self.skipped_signatures[signatureKey(epub_path, mtime, size)] == true
end

function ImportManager:clearSkipped(epub_path)
    local prefix = tostring(epub_path) .. "|"
    for key in pairs(self.skipped_signatures) do
        if key:sub(1, #prefix) == prefix then
            self.skipped_signatures[key] = nil
        end
    end
end

--- Scan the import folder for DRM-free EPUBs and match them against books.
--- Reuses cached metadata when a file's mtime and size are unchanged.
--- @param books table: List of Kindle library book entries.
--- @param opts table|nil: { include_skipped = boolean }
--- @return table: Scan report with matches, unmatched, ambiguous, drm, invalid, skipped.
function ImportManager:scanImportFolder(books, opts)
    opts = opts or {}
    local import_dir = self:getImportDir()
    local report = {
        import_dir = import_dir,
        exists = lfs.attributes(import_dir, "mode") == "directory",
        total_files = 0,
        matches = {},
        unmatched = {},
        ambiguous = {},
        drm = {},
        invalid = {},
        skipped = {},
    }
    if not report.exists then
        return report
    end

    local files = {}
    collectEpubFiles(import_dir, 0, self.MAX_SCAN_DEPTH, files)
    report.total_files = #files

    local cache = self:loadScanCache()
    local cache_dirty = false
    local present_paths = {}

    for _, entry in ipairs(files) do
        present_paths[entry.path] = true
        local cached = cache.files[entry.path]
        local meta
        if cached and cached.mtime == entry.mtime and cached.size == entry.size and type(cached.metadata) == "table" then
            meta = cached.metadata
        else
            meta = self.inspector(entry.path)
            cache.files[entry.path] = {
                mtime = entry.mtime,
                size = entry.size,
                metadata = meta,
            }
            cache_dirty = true
        end

        if not meta or not meta.valid then
            table.insert(report.invalid, {
                epub_path = entry.path,
                filename = meta and meta.filename or entry.path,
                error = meta and meta.error or "invalid EPUB",
            })
        elseif meta.is_drm then
            table.insert(report.drm, {
                epub_path = entry.path,
                filename = meta.filename,
                reason = meta.drm_reason or "DRM-protected EPUB",
            })
        else
            local matched_book, reason, candidates = ImportManager.matchEpubToBooks(meta, books or {})
            if matched_book then
                local item = {
                    epub_path = entry.path,
                    filename = meta.filename,
                    mtime = entry.mtime,
                    size = entry.size,
                    metadata = meta,
                    book = matched_book,
                    match_reason = reason,
                    replaces_existing = self:hasImportedEpub(matched_book),
                }
                if not opts.include_skipped and self:isSkipped(entry.path, entry.mtime, entry.size) then
                    table.insert(report.skipped, item)
                else
                    table.insert(report.matches, item)
                end
            elseif reason == "ambiguous" then
                table.insert(report.ambiguous, {
                    epub_path = entry.path,
                    filename = meta.filename,
                    metadata = meta,
                    candidates = candidates,
                })
            else
                table.insert(report.unmatched, {
                    epub_path = entry.path,
                    filename = meta.filename,
                    metadata = meta,
                })
            end
        end
    end

    -- Prune scan cache entries for files removed or already moved out of import_dir.
    for cached_path in pairs(cache.files) do
        if not present_paths[cached_path] then
            cache.files[cached_path] = nil
            cache_dirty = true
        end
    end
    if cache_dirty then
        self:saveScanCache(cache)
    end

    logger.info(
        "KindlePlugin: scanned import folder",
        import_dir,
        "total:",
        report.total_files,
        "matches:",
        #report.matches,
        "unmatched:",
        #report.unmatched,
        "drm:",
        #report.drm
    )
    return report
end

-- ---------------------------------------------------------------------------
-- Importing (moving) and removing matched EPUBs
-- ---------------------------------------------------------------------------

local function writeCompatibleCacheMeta(epub_path, book)
    local cache_meta_path = epub_path:gsub("%.epub$", ".json")
    local source_mtime, source_size
    if book and type(book.source_path) == "string" and book.source_path ~= "" then
        local attr = lfs.attributes(book.source_path)
        if attr and attr.mode == "file" then
            source_mtime = attr.modification
            source_size = attr.size
        end
    end
    local handle = io.open(cache_meta_path, "wb")
    if not handle then
        return false
    end
    handle:write(json.encode({
        imported = true,
        converter_version = CacheManager.CONVERTER_VERSION,
        source_mtime = source_mtime,
        source_size = source_size,
    }))
    handle:close()
    return true
end

--- Ensure already-imported EPUBs also have a compatible cache metadata .json
--- sidecar so external browsers/shelves (such as bookshelf.koplugin) recognize
--- them as already prepared and do not show a first-time conversion prompt.
function ImportManager:ensureImportedCacheMetadata(books)
    if type(books) ~= "table" then
        return 0
    end
    local updated = 0
    for _, book in ipairs(books) do
        local has_imported, epub_path = self:hasImportedEpub(book)
        if has_imported and epub_path then
            local cache_meta_path = epub_path:gsub("%.epub$", ".json")
            if lfs.attributes(cache_meta_path, "mode") ~= "file" then
                if writeCompatibleCacheMeta(epub_path, book) then
                    updated = updated + 1
                end
            end
        end
    end
    return updated
end

--- Move a confirmed EPUB match into plugin-managed storage for the matched book.
--- @param match table: Entry from scanImportFolder().matches.
--- @return string|nil: Destination EPUB path on success.
--- @return string|nil: Error message on failure.
function ImportManager:importMatch(match)
    if not match or not match.epub_path or not match.book or not match.book.id then
        return nil, "invalid import match"
    end
    if not self:ensureImportedDir() then
        return nil, "failed to create imported books directory"
    end

    local dst_epub, dst_meta = self:getImportedPaths(match.book)
    local moved, move_err = moveFile(match.epub_path, dst_epub)
    if not moved then
        logger.warn("KindlePlugin: failed to move imported EPUB:", match.epub_path, "->", dst_epub, move_err)
        return nil, move_err or "failed to move EPUB"
    end

    local meta_handle = io.open(dst_meta, "wb")
    if meta_handle then
        meta_handle:write(json.encode({
            book_id = match.book.id,
            original_filename = match.filename,
            original_path = match.epub_path,
            epub_title = match.metadata and match.metadata.title or nil,
            epub_authors = match.metadata and match.metadata.authors or {},
            match_reason = match.match_reason,
            imported_at = os.time(),
        }))
        meta_handle:close()
    end

    -- Write a compatible cache metadata sidecar (cc_<uuid>.json) so external
    -- browsers/shelves see this book as already prepared, while removing any
    -- stale KFX .positions.json so old KFX anchors cannot be misapplied.
    writeCompatibleCacheMeta(dst_epub, match.book)
    local stale_positions = dst_epub:gsub("%.epub$", ".positions.json")
    if lfs.attributes(stale_positions, "mode") == "file" then
        os.remove(stale_positions)
    end

    -- Evict moved file from scan cache and skip list.
    self:clearSkipped(match.epub_path)
    local cache = self:loadScanCache()
    if cache.files[match.epub_path] then
        cache.files[match.epub_path] = nil
        self:saveScanCache(cache)
    end

    logger.info("KindlePlugin: imported DRM-free EPUB for", match.book.id, "->", dst_epub)
    return dst_epub
end

--- Remove an imported EPUB and its metadata sidecar for a book.
--- @param book table: Kindle book entry.
--- @return boolean
--- @return string|nil
function ImportManager:removeImportedEpub(book)
    if not book or not book.id then
        return false, "missing book"
    end
    local epub_path, meta_path = self:getImportedPaths(book)
    if lfs.attributes(meta_path, "mode") ~= "file" then
        return true
    end
    local cache_meta_path = epub_path:gsub("%.epub$", ".json")
    for _, path in ipairs({ epub_path, meta_path, cache_meta_path }) do
        if lfs.attributes(path, "mode") == "file" then
            local ok, err = os.remove(path)
            if not ok then
                return false, err or "failed to remove imported EPUB"
            end
        end
    end
    logger.info("KindlePlugin: removed imported EPUB for", book.id)
    return true
end

--- Count imported EPUBs and total disk usage in the managed imported directory.
--- @return table: { count = number, total_size = number }
function ImportManager:getImportedStats()
    local stats = { count = 0, total_size = 0 }
    local dir = self:getImportedDir()
    if lfs.attributes(dir, "mode") ~= "directory" then
        return stats
    end
    local ok, iter, dir_obj = pcall(lfs.dir, dir)
    if not ok then
        return stats
    end
    for name in iter, dir_obj do
        if name ~= "." and name ~= ".." and name:lower():match("%.epub$") then
            local epub_path = dir .. "/" .. name
            local meta_path = epub_path:gsub("%.[Ee][Pp][Uu][Bb]$", ".import.json")
            local attr = lfs.attributes(epub_path)
            if attr and attr.mode == "file" and lfs.attributes(meta_path, "mode") == "file" then
                stats.count = stats.count + 1
                stats.total_size = stats.total_size + (attr.size or 0)
            end
        end
    end
    return stats
end

-- ---------------------------------------------------------------------------
-- Interactive confirmation UI
-- ---------------------------------------------------------------------------

local function formatAuthors(authors)
    if type(authors) ~= "table" or #authors == 0 then
        return nil
    end
    return table.concat(authors, ", ")
end

local function formatMatchPrompt(match, index, total)
    local header = total > 1 and T(_("Import DRM-free EPUB (%1/%2)?"), index, total) or _("Import DRM-free EPUB?")
    local lines = { header, "" }

    table.insert(lines, _("EPUB file:"))
    table.insert(lines, "  " .. BD.filename(match.filename or match.epub_path))
    local epub_title = match.metadata and match.metadata.title
    if epub_title and epub_title ~= "" then
        table.insert(lines, "  " .. T(_("Title: %1"), BD.auto(epub_title)))
    end
    local epub_authors = formatAuthors(match.metadata and match.metadata.authors)
    if epub_authors then
        table.insert(lines, "  " .. T(_("Author: %1"), BD.auto(epub_authors)))
    end

    table.insert(lines, "")
    table.insert(lines, _("Matched Kindle title:"))
    table.insert(lines, "  " .. BD.auto(match.book.display_name or match.book.title or match.book.id))
    local book_authors = formatAuthors(match.book.authors)
    if book_authors then
        table.insert(lines, "  " .. T(_("Author: %1"), BD.auto(book_authors)))
    end
    if match.match_reason then
        table.insert(lines, "  " .. T(_("Matched by: %1"), match.match_reason))
    end

    table.insert(lines, "")
    if match.replaces_existing then
        table.insert(lines, _("Move this EPUB and replace the previously imported copy?"))
    else
        table.insert(lines, _("Move this EPUB into Kindle Library for this book?"))
    end
    return table.concat(lines, "\n")
end

function ImportManager.formatScanSummary(report, summary)
    summary = summary or {}
    local lines = {}
    if (summary.imported or 0) > 0 then
        table.insert(lines, T(_("Imported: %1"), summary.imported))
    end
    if (summary.skipped or 0) > 0 then
        table.insert(lines, T(_("Skipped: %1"), summary.skipped))
    end
    if (summary.failed or 0) > 0 then
        table.insert(lines, T(_("Failed to move: %1"), summary.failed))
    end
    if report and #(report.unmatched or {}) > 0 then
        table.insert(lines, T(_("Unmatched: %1"), #report.unmatched))
    end
    if report and #(report.ambiguous or {}) > 0 then
        table.insert(lines, T(_("Ambiguous (multiple Kindle titles matched): %1"), #report.ambiguous))
    end
    if report and #(report.drm or {}) > 0 then
        table.insert(lines, T(_("DRM-protected (rejected): %1"), #report.drm))
    end
    if report and #(report.invalid or {}) > 0 then
        table.insert(lines, T(_("Invalid EPUBs: %1"), #report.invalid))
    end
    if #lines == 0 then
        return T(_("No EPUBs found in import folder:\n%1"), BD.filepath(report and report.import_dir or ""))
    end
    return table.concat(lines, "\n")
end

--- Prompt the user to review and confirm moving each matched EPUB.
--- @param report table: Report returned by scanImportFolder().
--- @param callbacks table|nil: { on_imported = fn(match, dst), on_complete = fn(summary), show_summary = boolean }
--- @return boolean: True if prompting started (at least one match), false otherwise.
function ImportManager:promptForMatches(report, callbacks)
    callbacks = callbacks or {}
    if self._prompt_active then
        return false
    end
    local matches = report and report.matches or {}
    if #matches == 0 then
        if callbacks.show_summary then
            UIManager:show(InfoMessage:new({
                text = ImportManager.formatScanSummary(report, {}),
                timeout = 5,
            }))
        end
        if callbacks.on_complete then
            callbacks.on_complete({ imported = 0, skipped = 0, failed = 0 })
        end
        return false
    end

    self._prompt_active = true
    local summary = {
        imported = 0,
        skipped = 0,
        failed = 0,
        errors = {},
    }

    local function finish()
        self._prompt_active = false
        if callbacks.on_complete then
            callbacks.on_complete(summary)
        end
        if callbacks.show_summary or summary.failed > 0 then
            local text = ImportManager.formatScanSummary(report, summary)
            if #summary.errors > 0 then
                text = text .. "\n\n" .. summary.errors[1]
            end
            UIManager:show(InfoMessage:new({
                text = text,
                timeout = 5,
            }))
        end
    end

    local function promptAt(index)
        if index > #matches then
            finish()
            return
        end

        local match = matches[index]
        match.replaces_existing = match.replaces_existing or self:hasImportedEpub(match.book)
        local text = formatMatchPrompt(match, index, #matches)

        local function doImport()
            local dst, err = self:importMatch(match)
            if dst then
                summary.imported = summary.imported + 1
                if callbacks.on_imported then
                    callbacks.on_imported(match, dst)
                end
            else
                summary.failed = summary.failed + 1
                table.insert(summary.errors, T(_("%1: %2"), match.filename or match.epub_path, err or _("unknown error")))
            end
            promptAt(index + 1)
        end

        local function doSkip()
            self:markSkipped(match.epub_path, match.mtime, match.size)
            summary.skipped = summary.skipped + 1
            promptAt(index + 1)
        end

        local function doStop()
            for i = index, #matches do
                local remaining = matches[i]
                self:markSkipped(remaining.epub_path, remaining.mtime, remaining.size)
                summary.skipped = summary.skipped + 1
            end
            finish()
        end

        if #matches == 1 then
            UIManager:show(ConfirmBox:new({
                text = text,
                ok_text = _("Import"),
                cancel_text = _("Skip"),
                ok_callback = doImport,
                cancel_callback = doSkip,
            }))
        else
            UIManager:show(MultiConfirmBox:new({
                text = text,
                choice1_text = _("Import"),
                choice1_callback = doImport,
                choice2_text = _("Skip"),
                choice2_callback = doSkip,
                cancel_text = _("Stop"),
                cancel_callback = doStop,
                dismissable = false,
            }))
        end
    end

    promptAt(1)
    return true
end

return ImportManager
