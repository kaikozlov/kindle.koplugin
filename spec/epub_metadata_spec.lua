require("busted.runner")()
local helper = require("spec/test_helper")

describe("EpubMetadata", function()
    local EpubMetadata
    local ffiUtil
    local lfs
    local temp_dirs = {}

    setup(function()
        helper.setup_complete()
        ffiUtil = require("ffi/util")
        lfs = require("libs/libkoreader-lfs")
    end)

    before_each(function()
        helper.before_each()
        package.loaded["lua/lib/epub_metadata"] = nil
        EpubMetadata = require("lua/lib/epub_metadata")
        temp_dirs = {}
    end)

    after_each(function()
        for _, dir in ipairs(temp_dirs) do
            ffiUtil.purgeDir(dir)
        end
    end)

    local function makeTempDir()
        local dir = os.tmpname()
        os.remove(dir)
        assert(lfs.mkdir(dir))
        table.insert(temp_dirs, dir)
        return dir
    end

    local function uint16le(n)
        return string.char(n % 256, math.floor(n / 256) % 256)
    end

    local function uint32le(n)
        return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
    end

    local function crc32(data)
        local crc = 0xFFFFFFFF
        for i = 1, #data do
            local byte = data:byte(i)
            crc = bit.bxor(crc, byte)
            for _ = 1, 8 do
                if bit.band(crc, 1) ~= 0 then
                    crc = bit.bxor(bit.rshift(crc, 1), 0xEDB88320)
                else
                    crc = bit.rshift(crc, 1)
                end
            end
        end
        crc = bit.bxor(crc, 0xFFFFFFFF)
        if crc < 0 then
            crc = crc + 4294967296
        end
        return crc
    end

    -- Build a real valid stored ZIP (EPUB) archive on disk.
    local function writeStoredZip(path, files)
        local local_parts = {}
        local cd_parts = {}
        local offset = 0

        for _, entry in ipairs(files) do
            local name = entry.name
            local content = entry.content or ""
            local checksum = crc32(content)
            local local_header = "PK\003\004"
                .. uint16le(20)
                .. uint16le(0)
                .. uint16le(0) -- stored
                .. uint16le(0)
                .. uint16le(0)
                .. uint32le(checksum)
                .. uint32le(#content)
                .. uint32le(#content)
                .. uint16le(#name)
                .. uint16le(0)
                .. name
            table.insert(local_parts, local_header)
            table.insert(local_parts, content)

            local cd_header = "PK\001\002"
                .. uint16le(20)
                .. uint16le(20)
                .. uint16le(0)
                .. uint16le(0) -- stored
                .. uint16le(0)
                .. uint16le(0)
                .. uint32le(checksum)
                .. uint32le(#content)
                .. uint32le(#content)
                .. uint16le(#name)
                .. uint16le(0)
                .. uint16le(0)
                .. uint16le(0)
                .. uint16le(0)
                .. uint32le(0)
                .. uint32le(offset)
                .. name
            table.insert(cd_parts, cd_header)
            offset = offset + #local_header + #content
        end

        local cd_blob = table.concat(cd_parts)
        local eocd = "PK\005\006"
            .. uint16le(0)
            .. uint16le(0)
            .. uint16le(#files)
            .. uint16le(#files)
            .. uint32le(#cd_blob)
            .. uint32le(offset)
            .. uint16le(0)

        local fh = assert(io.open(path, "wb"))
        fh:write(table.concat(local_parts))
        fh:write(cd_blob)
        fh:write(eocd)
        fh:close()
    end

    describe("decodeXmlEntities", function()
        it("decodes named, decimal, and hex UTF-8 entities", function()
            assert.equals("Pride & Prejudice", EpubMetadata.decodeXmlEntities("Pride &amp; Prejudice"))
            assert.equals("Ender's Game", EpubMetadata.decodeXmlEntities("Ender&apos;s Game"))
            assert.equals("Ender\226\128\153s Game", EpubMetadata.decodeXmlEntities("Ender&#x2019;s Game"))
            assert.equals("A\226\128\148B", EpubMetadata.decodeXmlEntities("A&#8212;B"))
        end)
    end)

    describe("parseContainerXml", function()
        it("extracts and URL-decodes the rootfile OPF path", function()
            local xml = [[
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                    <rootfiles>
                        <rootfile full-path="OEBPS/My%20Book.opf" media-type="application/oebps-package+xml"/>
                    </rootfiles>
                </container>
            ]]
            assert.equals("OEBPS/My Book.opf", EpubMetadata.parseContainerXml(xml))
        end)
    end)

    describe("parseEncryptionXml", function()
        it("treats IDPF and Adobe font obfuscation as DRM-free", function()
            local xml = [[
                <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                            xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
                    <enc:EncryptedData>
                        <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
                        <enc:CipherData><enc:CipherReference URI="OEBPS/Fonts/serif.ttf"/></enc:CipherData>
                    </enc:EncryptedData>
                    <enc:EncryptedData>
                        <enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
                        <enc:CipherData><enc:CipherReference URI="OEBPS/Fonts/sans.otf"/></enc:CipherData>
                    </enc:EncryptedData>
                </encryption>
            ]]
            local is_drm = EpubMetadata.parseEncryptionXml(xml)
            assert.is_false(is_drm)
        end)

        it("flags AES content encryption as DRM-protected", function()
            local xml = [[
                <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                            xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
                    <enc:EncryptedData>
                        <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
                        <enc:CipherData><enc:CipherReference URI="OEBPS/Text/chapter1.xhtml"/></enc:CipherData>
                    </enc:EncryptedData>
                </encryption>
            ]]
            local is_drm, reason = EpubMetadata.parseEncryptionXml(xml)
            assert.is_true(is_drm)
            assert.is_truthy(reason:find("aes128", 1, true))
        end)
    end)

    describe("parseOpf and ASIN extraction", function()
        it("parses title, authors, and Kindle ASIN identifiers", function()
            local opf = [[
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
                    <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
                        <dc:title>Throne of Glass &amp; Crown</dc:title>
                        <dc:creator opf:role="aut">Sarah J. Maas</dc:creator>
                        <dc:identifier opf:scheme="MOBI-ASIN">B007N6JEII</dc:identifier>
                        <dc:identifier>urn:isbn:9781619630345</dc:identifier>
                    </metadata>
                </package>
            ]]
            local meta = EpubMetadata.parseOpf(opf)
            assert.equals("Throne of Glass & Crown", meta.title)
            assert.same({ "Sarah J. Maas" }, meta.authors)
            assert.same({ "B007N6JEII" }, meta.asins)
        end)

        it("extracts ASINs and 32-char PDOC hashes from identifiers and filenames", function()
            assert.same({ "B007N6JEII" }, EpubMetadata.extractAsinsFromText("amazon:B007N6JEII"))
            assert.same({ "B007N6JEII" }, EpubMetadata.extractAsinsFromText("Throne of Glass_B007N6JEII.epub"))
            assert.same({ "B007N6JEII" }, EpubMetadata.extractAsinsFromText("B007N6JEII.epub"))
            local pdoc = "5AFAFAA13FFE43ECBE78F0FF3761814C"
            assert.same({ pdoc }, EpubMetadata.extractAsinsFromText("My Doc_" .. pdoc .. ".epub"))
            assert.same({ pdoc }, EpubMetadata.extractAsinsFromText(pdoc))
        end)
    end)

    describe("inspect on real EPUB archives", function()
        it("reads metadata from a DRM-free EPUB with obfuscated fonts", function()
            local dir = makeTempDir()
            local epub_path = dir .. "/Throne of Glass.epub"
            writeStoredZip(epub_path, {
                { name = "mimetype", content = "application/epub+zip" },
                {
                    name = "META-INF/container.xml",
                    content = [[<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>]],
                },
                {
                    name = "META-INF/encryption.xml",
                    content = "<encryption><EncryptedData>"
                        .. '<EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>'
                        .. "</EncryptedData></encryption>",
                },
                {
                    name = "OEBPS/content.opf",
                    content = [[<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                        <dc:title>Throne of Glass</dc:title>
                        <dc:creator>Sarah J. Maas</dc:creator>
                    </metadata></package>]],
                },
            })

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_false(meta.is_drm)
            assert.equals("Throne of Glass", meta.title)
            assert.same({ "Sarah J. Maas" }, meta.authors)
        end)

        it("detects Adobe DRM via META-INF/rights.xml", function()
            local dir = makeTempDir()
            local epub_path = dir .. "/drm.epub"
            writeStoredZip(epub_path, {
                { name = "mimetype", content = "application/epub+zip" },
                { name = "META-INF/rights.xml", content = "<rights/>" },
                { name = "OEBPS/content.opf", content = "<package><metadata><dc:title>Locked</dc:title></metadata></package>" },
            })

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_true(meta.is_drm)
            assert.is_truthy(meta.drm_reason:find("rights.xml", 1, true))
        end)

        it("detects Readium LCP DRM via META-INF/license.lcpl", function()
            local dir = makeTempDir()
            local epub_path = dir .. "/lcp.epub"
            writeStoredZip(epub_path, {
                { name = "mimetype", content = "application/epub+zip" },
                { name = "META-INF/license.lcpl", content = "{}" },
                { name = "OEBPS/content.opf", content = "<package><metadata><dc:title>LCP</dc:title></metadata></package>" },
            })

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_true(meta.is_drm)
            assert.is_truthy(meta.drm_reason:find("license.lcpl", 1, true))
        end)

        it("detects AES-encrypted content in META-INF/encryption.xml inside an EPUB archive", function()
            local dir = makeTempDir()
            local epub_path = dir .. "/aes-drm.epub"
            writeStoredZip(epub_path, {
                { name = "mimetype", content = "application/epub+zip" },
                {
                    name = "META-INF/encryption.xml",
                    content = "<encryption><EncryptedData>"
                        .. '<EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>'
                        .. "</EncryptedData></encryption>",
                },
                { name = "OEBPS/content.opf", content = "<package><metadata><dc:title>Encrypted</dc:title></metadata></package>" },
            })

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_true(meta.is_drm)
            assert.is_truthy(meta.drm_reason:find("aes128", 1, true))
        end)

        it("falls back to the first OPF entry when META-INF/container.xml is absent", function()
            local dir = makeTempDir()
            local epub_path = dir .. "/fallback-opf.epub"
            writeStoredZip(epub_path, {
                { name = "mimetype", content = "application/epub+zip" },
                {
                    name = "content.opf",
                    content = [[<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                        <dc:title>Fallback Title</dc:title>
                        <dc:creator>Fallback Author</dc:creator>
                    </metadata></package>]],
                },
            })

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_false(meta.is_drm)
            assert.equals("Fallback Title", meta.title)
            assert.same({ "Fallback Author" }, meta.authors)
        end)

        it("reads metadata from a deflated EPUB archive when zip is available", function()
            local dir = makeTempDir()
            local stage = dir .. "/stage"
            assert(lfs.mkdir(stage))
            assert(lfs.mkdir(stage .. "/META-INF"))
            assert(lfs.mkdir(stage .. "/OEBPS"))
            local function writeStage(rel, content)
                local fh = assert(io.open(stage .. "/" .. rel, "wb"))
                fh:write(content)
                fh:close()
            end
            writeStage("mimetype", "application/epub+zip")
            writeStage("META-INF/container.xml", [[<container><rootfiles><rootfile full-path="OEBPS/package.opf"/></rootfiles></container>]])
            writeStage(
                "OEBPS/package.opf",
                [[<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Compressed Novel</dc:title>
                    <dc:creator>Ada Lovelace</dc:creator>
                    <dc:identifier>amazon:B099999999</dc:identifier>
                </metadata></package>]]
            )

            local epub_path = dir .. "/compressed.epub"
            local util = require("util")
            local zip_ok = os.execute("cd " .. util.shell_escape({ stage }) .. " && zip -q -r " .. util.shell_escape({ epub_path, "." })) == 0
            if not zip_ok then
                return
            end

            local meta = EpubMetadata.inspect(epub_path)
            assert.is_true(meta.valid)
            assert.is_false(meta.is_drm)
            assert.equals("Compressed Novel", meta.title)
            assert.same({ "Ada Lovelace" }, meta.authors)
            assert.same({ "B099999999" }, meta.asins)
        end)

        it("rejects valid ZIP archives that contain no OPF package document", function()
            local dir = makeTempDir()
            local no_opf = dir .. "/not-an-epub.epub"
            writeStoredZip(no_opf, {
                { name = "readme.txt", content = "just a zip" },
            })

            local meta = EpubMetadata.inspect(no_opf)
            assert.is_false(meta.valid)
            assert.is_truthy(meta.error:find("%.opf"))
        end)

        it("marks corrupt non-ZIP files as invalid", function()
            local dir = makeTempDir()
            local bad_path = dir .. "/broken.epub"
            local fh = assert(io.open(bad_path, "wb"))
            fh:write("not a zip file at all")
            fh:close()

            local meta = EpubMetadata.inspect(bad_path)
            assert.is_false(meta.valid)
            assert.is_truthy(meta.error)
        end)
    end)
end)
