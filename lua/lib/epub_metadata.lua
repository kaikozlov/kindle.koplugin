-- Pure-Lua EPUB metadata reader and DRM-free validator.
--
-- Inspects an EPUB archive without invoking the Python helper or opening a full
-- CREngine document. Uses KOReader's native ffi/archiver (libarchive) when
-- available, with an in-process ZIP central-directory reader for stored entries
-- and an unzip fallback for compressed entries.

local logger = require("logger")
local util = require("util")

local EpubMetadata = {}

local MAX_METADATA_BYTES = 512 * 1024

local FONT_OBFUSCATION_ALGORITHMS = {
    ["http://www.idpf.org/2008/embedding"] = true,
    ["http://ns.adobe.com/pdf/enc#rc"] = true,
}

local function trim(text)
    if type(text) ~= "string" then
        return ""
    end
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function codepointToUtf8(codepoint)
    if not codepoint or codepoint < 0 or codepoint > 0x10FFFF then
        return ""
    end
    if codepoint <= 0x7F then
        return string.char(codepoint)
    elseif codepoint <= 0x7FF then
        return string.char(0xC0 + math.floor(codepoint / 64), 0x80 + (codepoint % 64))
    elseif codepoint <= 0xFFFF then
        return string.char(0xE0 + math.floor(codepoint / 4096), 0x80 + (math.floor(codepoint / 64) % 64), 0x80 + (codepoint % 64))
    else
        return string.char(
            0xF0 + math.floor(codepoint / 262144),
            0x80 + (math.floor(codepoint / 4096) % 64),
            0x80 + (math.floor(codepoint / 64) % 64),
            0x80 + (codepoint % 64)
        )
    end
end

function EpubMetadata.decodeXmlEntities(text)
    if type(text) ~= "string" then
        return ""
    end
    local named = {
        amp = "&",
        lt = "<",
        gt = ">",
        quot = '"',
        apos = "'",
        nbsp = " ",
    }
    return (
        text:gsub("&(#?[xX]?[%w]+);", function(entity)
            if named[entity] then
                return named[entity]
            end
            local hex = entity:match("^#[xX](%x+)$")
            if hex then
                return codepointToUtf8(tonumber(hex, 16))
            end
            local dec = entity:match("^#(%d+)$")
            if dec then
                return codepointToUtf8(tonumber(dec, 10))
            end
            return "&" .. entity .. ";"
        end)
    )
end

local function stripXmlTags(text)
    if type(text) ~= "string" then
        return ""
    end
    local cleaned = text:gsub("<!%[CDATA%[(.-)%]%]>", "%1")
    cleaned = cleaned:gsub("<[^>]+>", " ")
    cleaned = EpubMetadata.decodeXmlEntities(cleaned)
    cleaned = cleaned:gsub("%s+", " ")
    return trim(cleaned)
end

local function urlDecode(path)
    if type(path) ~= "string" then
        return ""
    end
    return (path:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function normalizeZipPath(path)
    if type(path) ~= "string" then
        return ""
    end
    local normalized = path:gsub("\\", "/"):gsub("^%./+", ""):gsub("^/+", "")
    return normalized
end

local function readUint16LE(data, pos)
    local b1, b2 = data:byte(pos, pos + 1)
    if not b2 then
        return nil
    end
    return b1 + b2 * 256
end

local function readUint32LE(data, pos)
    local b1, b2, b3, b4 = data:byte(pos, pos + 3)
    if not b4 then
        return nil
    end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local function listZipEntriesPure(epub_path)
    local handle = io.open(epub_path, "rb")
    if not handle then
        return nil, "cannot open EPUB file"
    end
    local file_size = handle:seek("end")
    if not file_size or file_size < 22 then
        handle:close()
        return nil, "file is too small to be a ZIP archive"
    end

    local tail_size = math.min(file_size, 65557)
    handle:seek("set", file_size - tail_size)
    local tail = handle:read(tail_size)
    if not tail then
        handle:close()
        return nil, "failed to read ZIP trailer"
    end

    local eocd_pos
    for i = #tail - 21, 1, -1 do
        if tail:sub(i, i + 3) == "PK\005\006" then
            local comment_len = readUint16LE(tail, i + 20)
            if comment_len and i + 21 + comment_len == #tail then
                eocd_pos = i
                break
            end
        end
    end
    if not eocd_pos then
        handle:close()
        return nil, "invalid ZIP archive (missing EOCD)"
    end

    local total_entries = readUint16LE(tail, eocd_pos + 10)
    local cd_size = readUint32LE(tail, eocd_pos + 12)
    local cd_offset = readUint32LE(tail, eocd_pos + 16)
    if not total_entries or not cd_size or not cd_offset or cd_offset + cd_size > file_size then
        handle:close()
        return nil, "invalid ZIP central directory"
    end

    handle:seek("set", cd_offset)
    local cd_data = handle:read(cd_size)
    handle:close()
    if not cd_data or #cd_data < cd_size then
        return nil, "failed to read ZIP central directory"
    end

    local entries = {}
    local pos = 1
    local index = 0
    while pos + 45 <= #cd_data do
        if cd_data:sub(pos, pos + 3) ~= "PK\001\002" then
            break
        end
        local method = readUint16LE(cd_data, pos + 10)
        local comp_size = readUint32LE(cd_data, pos + 20)
        local uncomp_size = readUint32LE(cd_data, pos + 24)
        local name_len = readUint16LE(cd_data, pos + 28)
        local extra_len = readUint16LE(cd_data, pos + 30)
        local comment_len = readUint16LE(cd_data, pos + 32)
        local local_offset = readUint32LE(cd_data, pos + 42)
        if not name_len or pos + 45 + name_len > #cd_data then
            break
        end
        local name = cd_data:sub(pos + 46, pos + 45 + name_len)
        index = index + 1
        table.insert(entries, {
            index = index,
            path = normalizeZipPath(name),
            raw_path = name,
            method = method,
            compressed_size = comp_size,
            size = uncomp_size,
            local_offset = local_offset,
            mode = name:sub(-1) == "/" and "directory" or "file",
        })
        pos = pos + 46 + name_len + (extra_len or 0) + (comment_len or 0)
    end
    return entries
end

local function extractStoredEntryPure(epub_path, entry)
    if entry.method ~= 0 or not entry.local_offset then
        return nil
    end
    if entry.size and entry.size > MAX_METADATA_BYTES then
        return nil, "metadata entry exceeds size limit"
    end
    local handle = io.open(epub_path, "rb")
    if not handle then
        return nil
    end
    handle:seek("set", entry.local_offset)
    local header = handle:read(30)
    if not header or #header < 30 or header:sub(1, 4) ~= "PK\003\004" then
        handle:close()
        return nil
    end
    local name_len = readUint16LE(header, 27) or 0
    local extra_len = readUint16LE(header, 29) or 0
    handle:seek("set", entry.local_offset + 30 + name_len + extra_len)
    local content = handle:read(entry.compressed_size or entry.size or 0)
    handle:close()
    return content
end

local function extractViaUnzip(epub_path, entry_path)
    local cmd = util.shell_escape({ "unzip", "-p", epub_path, entry_path }) .. " 2>/dev/null"
    local handle = io.popen(cmd, "r")
    if not handle then
        return nil
    end
    local content = handle:read(MAX_METADATA_BYTES + 1)
    handle:close()
    if type(content) ~= "string" or content == "" or #content > MAX_METADATA_BYTES then
        return nil
    end
    return content
end

local function getArchiverModule()
    local ok, mod = pcall(require, "ffi/archiver")
    if ok and type(mod) == "table" and mod.Reader then
        return mod
    end
    return nil
end

local function extractViaArchiver(Archiver, epub_path, entry)
    if not Archiver then
        return nil
    end
    local ok_read, data = pcall(function()
        local reader = Archiver.Reader:new()
        if not reader:open(epub_path) then
            return nil
        end
        local content
        if type(entry.index) == "number" then
            local ok_idx, res = pcall(reader.extractToMemory, reader, entry.index)
            if ok_idx and type(res) == "string" then
                content = res
            end
        end
        if not content then
            local ok_path, res = pcall(reader.extractToMemory, reader, entry.raw_path or entry.path)
            if ok_path and type(res) == "string" then
                content = res
            end
        end
        pcall(reader.close, reader)
        return content
    end)
    if ok_read and type(data) == "string" and #data > 0 then
        return data
    end
    return nil
end

local function openArchiveReader(epub_path)
    local Archiver = getArchiverModule()

    -- Prefer O(1) ZIP central-directory lookup first: libarchive streams the
    -- entire archive sequentially on each open, which can take 10+ seconds per
    -- large EPUB on an e-reader.
    local pure_entries, err = listZipEntriesPure(epub_path)
    if pure_entries and #pure_entries > 0 then
        return {
            entries = pure_entries,
            extract = function(entry)
                if entry.size and entry.size > MAX_METADATA_BYTES then
                    return nil
                end
                local stored = extractStoredEntryPure(epub_path, entry)
                if stored ~= nil then
                    return stored
                end
                local unzipped = extractViaUnzip(epub_path, entry.raw_path or entry.path)
                if unzipped ~= nil then
                    return unzipped
                end
                return extractViaArchiver(Archiver, epub_path, entry)
            end,
        }
    end

    if Archiver then
        local ok_list, entries = pcall(function()
            local reader = Archiver.Reader:new()
            if not reader:open(epub_path) then
                return nil
            end
            local collected = {}
            local idx = 0
            for entry in reader:iterate() do
                idx = idx + 1
                table.insert(collected, {
                    index = entry.index or idx,
                    path = normalizeZipPath(entry.path or ""),
                    raw_path = entry.path or "",
                    size = entry.size,
                    mode = entry.mode or "file",
                })
            end
            pcall(reader.close, reader)
            return collected
        end)
        if ok_list and type(entries) == "table" and #entries > 0 then
            return {
                entries = entries,
                extract = function(entry)
                    if entry.size and entry.size > MAX_METADATA_BYTES then
                        return nil
                    end
                    local data = extractViaArchiver(Archiver, epub_path, entry)
                    if data ~= nil then
                        return data
                    end
                    return extractViaUnzip(epub_path, entry.raw_path or entry.path)
                end,
            }
        end
    end

    return nil, err or "cannot read EPUB archive"
end

function EpubMetadata.parseContainerXml(xml)
    if type(xml) ~= "string" then
        return nil
    end
    for tag in xml:gmatch("<[^%s/>]*rootfile%s+([^>]+)>") do
        local full_path = tag:match('full%-path%s*=%s*"([^"]+)"') or tag:match("full%-path%s*=%s*'([^']+)'")
        if full_path and full_path ~= "" then
            return normalizeZipPath(urlDecode(EpubMetadata.decodeXmlEntities(full_path)))
        end
    end
    return nil
end

--- Inspect META-INF/encryption.xml to distinguish DRM from font obfuscation.
--- Returns (is_drm, reason).
function EpubMetadata.parseEncryptionXml(xml)
    if type(xml) ~= "string" or trim(xml) == "" then
        return true, "unreadable encryption.xml"
    end

    local found_block = false
    for block in xml:gmatch("<[%w_%-]*:?EncryptedData[^>]*>(.-)</[%w_%-]*:?EncryptedData>") do
        found_block = true
        local algorithm = block:match('Algorithm%s*=%s*"([^"]+)"') or block:match("Algorithm%s*=%s*'([^']+)'")
        if not algorithm then
            return true, "encrypted content without recognized font obfuscation"
        end
        if not FONT_OBFUSCATION_ALGORITHMS[algorithm:lower()] then
            return true, "encrypted content (" .. algorithm .. ")"
        end
    end

    if not found_block and xml:find("EncryptedData", 1, true) then
        return true, "malformed encryption.xml"
    end
    return false, nil
end

local function appendUnique(list, seen, value)
    if not value or value == "" then
        return
    end
    local key = value:upper()
    if not seen[key] then
        seen[key] = true
        table.insert(list, value)
    end
end

--- Extract Amazon ASINs or Kindle PDOC content keys from an identifier or filename.
function EpubMetadata.extractAsinsFromText(text)
    local asins = {}
    local seen = {}
    if type(text) ~= "string" or text == "" then
        return asins
    end

    -- Explicit Kindle / Amazon identifier prefixes (e.g. amazon:B007N6JEII, mobi-asin:B007N6JEII)
    for prefix_asin in text:gmatch("[Aa][Mm][Aa][Zz][Oo][Nn]:([A-Za-z0-9]+)") do
        if #prefix_asin == 10 or #prefix_asin == 32 then
            appendUnique(asins, seen, prefix_asin:upper())
        end
    end
    for prefix_asin in text:gmatch("[Aa][Ss][Ii][Nn]:([A-Za-z0-9]+)") do
        if #prefix_asin == 10 or #prefix_asin == 32 then
            appendUnique(asins, seen, prefix_asin:upper())
        end
    end

    -- Bare standard Kindle ASIN (B followed by 9 uppercase alphanumerics) or bare ASIN filename (e.g. B007N6JEII.epub)
    local trimmed = trim(text)
    local stem = trimmed:gsub("%.epub$", ""):gsub("%.EPUB$", "")
    if stem:match("^B[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]$") then
        appendUnique(asins, seen, stem)
    end

    -- Suffix pattern used in Kindle filenames: Title_B007N6JEII.epub or Title_<32-hex>.epub
    local suffix_key = text:match("_([A-Z0-9]+)%.%w+$")
    if suffix_key and ((#suffix_key == 10 and suffix_key:match("^B[A-Z0-9]+$")) or (#suffix_key == 32 and suffix_key:match("^[A-F0-9]+$"))) then
        appendUnique(asins, seen, suffix_key)
    end

    -- Bare 32-char uppercase hex PDOC key (or <32-hex>.epub)
    if stem:match("^[A-F0-9]+$") and #stem == 32 then
        appendUnique(asins, seen, stem)
    end

    return asins
end

function EpubMetadata.parseOpf(xml)
    local result = {
        title = nil,
        titles = {},
        authors = {},
        identifiers = {},
        asins = {},
    }
    if type(xml) ~= "string" then
        return result
    end

    -- Restrict to <metadata>...</metadata> if present so spine/guide tags cannot confuse parsing.
    local metadata_block = xml:match("<[%w_%-]*:?metadata[^>]*>(.-)</[%w_%-]*:?metadata>") or xml

    local seen_titles = {}
    for inner in metadata_block:gmatch("<[%w_%-]*:?title[^>]*>(.-)</[%w_%-]*:?title>") do
        local cleaned = stripXmlTags(inner)
        if cleaned ~= "" and not seen_titles[cleaned] then
            seen_titles[cleaned] = true
            table.insert(result.titles, cleaned)
        end
    end
    result.title = result.titles[1]

    local seen_authors = {}
    for inner in metadata_block:gmatch("<[%w_%-]*:?creator[^>]*>(.-)</[%w_%-]*:?creator>") do
        local cleaned = stripXmlTags(inner)
        if cleaned ~= "" and not seen_authors[cleaned] then
            seen_authors[cleaned] = true
            table.insert(result.authors, cleaned)
        end
    end

    local seen_asins = {}
    for attrs, inner in metadata_block:gmatch("<[%w_%-]*:?identifier([^>]*)>(.-)</[%w_%-]*:?identifier>") do
        local cleaned = stripXmlTags(inner)
        if cleaned ~= "" then
            table.insert(result.identifiers, cleaned)
            local scheme = attrs:match('scheme%s*=%s*"([^"]+)"') or attrs:match("scheme%s*=%s*'([^']+)'") or ""
            local scheme_lower = scheme:lower()
            if scheme_lower:find("asin", 1, true) or scheme_lower == "amazon" then
                local candidate = cleaned:gsub("^.*:", ""):upper()
                if #candidate == 10 or #candidate == 32 then
                    appendUnique(result.asins, seen_asins, candidate)
                end
            end
            for _, asin in ipairs(EpubMetadata.extractAsinsFromText(cleaned)) do
                appendUnique(result.asins, seen_asins, asin)
            end
        end
    end

    return result
end

--- Inspect an EPUB file and extract its metadata and DRM status.
--- @param epub_path string: Path to the .epub file.
--- @param reader_override table|nil: Optional { entries = {...}, extract = fn(entry) } for tests.
--- @return table: Metadata table with valid, is_drm, title, authors, asins, filename, etc.
function EpubMetadata.inspect(epub_path, reader_override)
    local _, filename = util.splitFilePathName(epub_path or "")
    local base = {
        path = epub_path,
        filename = filename ~= "" and filename or epub_path,
        valid = false,
        is_drm = false,
        drm_reason = nil,
        title = nil,
        titles = {},
        authors = {},
        identifiers = {},
        asins = {},
    }
    if type(epub_path) ~= "string" or epub_path == "" then
        base.error = "missing EPUB path"
        return base
    end

    local archive, err
    if reader_override then
        archive = reader_override
    else
        archive, err = openArchiveReader(epub_path)
    end
    if not archive then
        base.error = err or "cannot read EPUB archive"
        return base
    end

    local entries_by_lower = {}
    local first_opf
    for _, entry in ipairs(archive.entries or {}) do
        if entry.mode ~= "directory" and type(entry.path) == "string" then
            local lower = entry.path:lower()
            entries_by_lower[lower] = entry
            if not first_opf and lower:match("%.opf$") then
                first_opf = entry
            end
        end
    end

    -- Check DRM indicators first.
    if entries_by_lower["meta-inf/license.lcpl"] then
        base.valid = true
        base.is_drm = true
        base.drm_reason = "Readium LCP DRM (license.lcpl)"
        return base
    end
    if entries_by_lower["meta-inf/rights.xml"] then
        base.valid = true
        base.is_drm = true
        base.drm_reason = "Adobe DRM (rights.xml)"
        return base
    end
    local encryption_entry = entries_by_lower["meta-inf/encryption.xml"]
    if encryption_entry then
        local enc_xml = archive.extract(encryption_entry)
        local is_drm, drm_reason = EpubMetadata.parseEncryptionXml(enc_xml)
        if is_drm then
            base.valid = true
            base.is_drm = true
            base.drm_reason = drm_reason or "encrypted content (encryption.xml)"
            return base
        end
    end

    -- Locate OPF package document via container.xml, falling back to first *.opf.
    local opf_entry
    local container_entry = entries_by_lower["meta-inf/container.xml"]
    if container_entry then
        local container_xml = archive.extract(container_entry)
        local opf_path = EpubMetadata.parseContainerXml(container_xml)
        if opf_path then
            opf_entry = entries_by_lower[opf_path:lower()]
        end
    end
    opf_entry = opf_entry or first_opf

    if not opf_entry then
        base.error = "missing EPUB package document (.opf)"
        return base
    end

    local opf_xml = archive.extract(opf_entry)
    if type(opf_xml) ~= "string" or opf_xml == "" then
        base.error = "cannot read EPUB package document (.opf)"
        return base
    end

    local parsed = EpubMetadata.parseOpf(opf_xml)
    base.valid = true
    base.title = parsed.title
    base.titles = parsed.titles
    base.authors = parsed.authors
    base.identifiers = parsed.identifiers

    local seen_asins = {}
    for _, asin in ipairs(parsed.asins) do
        appendUnique(base.asins, seen_asins, asin)
    end
    for _, asin in ipairs(EpubMetadata.extractAsinsFromText(base.filename)) do
        appendUnique(base.asins, seen_asins, asin)
    end

    logger.dbg("KindlePlugin: inspected EPUB", base.filename, "title:", base.title or "(none)", "asins:", #base.asins)
    return base
end

return EpubMetadata
