require("busted.runner")()
local helper = require("spec/test_helper")

describe("ImportManager", function()
    local CacheManager
    local ImportManager
    local UIManager
    local ffiUtil
    local lfs
    local temp_dirs = {}

    setup(function()
        helper.setup_complete()
        UIManager = require("ui/uimanager")
        ffiUtil = require("ffi/util")
        lfs = require("libs/libkoreader-lfs")
    end)

    before_each(function()
        helper.before_each()
        package.loaded["lua/import_manager"] = nil
        package.loaded["lua/cache_manager"] = nil
        ImportManager = require("lua/import_manager")
        CacheManager = require("lua/cache_manager")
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

    local function writeFile(path, content)
        local fh = assert(io.open(path, "wb"))
        fh:write(content or "epub bytes")
        fh:close()
    end

    describe("paths and defaults", function()
        it("defaults import folder under cache_dir/import and stores imported EPUBs at cc_<uuid>.epub in cache_dir", function()
            local root = makeTempDir()
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(cache_dir))

            local im = ImportManager:new()
            im:setSettings({ cache_dir = cache_dir })

            assert.equals(cache_dir .. "/import", im:getImportDir())
            assert.equals(cache_dir, im:getImportedDir())

            local imported_epub = cache_dir .. "/cc_123.epub"
            local converted_epub = cache_dir .. "/cc_456.epub"
            writeFile(imported_epub, "imported")
            writeFile(cache_dir .. "/cc_123.import.json", "{}")
            writeFile(converted_epub, "converted")

            assert.is_true(im:isImportedPath(imported_epub))
            assert.is_false(im:isImportedPath(converted_epub))
        end)

        it("honors a configured import_dir override", function()
            local im = ImportManager:new()
            im:setSettings({ import_dir = "/custom/import/" })

            assert.equals("/custom/import", im:getImportDir())
        end)
    end)

    describe("matchEpubToBooks", function()
        local books = {
            {
                id = "cc:1",
                title = "Throne of Glass (Throne of Glass, Book 1)",
                display_name = "Throne of Glass (Throne of Glass, Book 1)",
                authors = { "Sarah J. Maas" },
                cde_key = "B007N6JEII",
                source_path = "/mnt/us/documents/Throne of Glass_B007N6JEII.kfx",
            },
            {
                id = "cc:2",
                title = "Dune: A Novel",
                display_name = "Dune: A Novel",
                authors = { "Frank Herbert" },
                cde_key = "B00B7NPRY8",
                source_path = "/mnt/us/documents/Dune_B00B7NPRY8.kfx",
            },
            {
                id = "cc:3",
                title = "Pride & Prejudice",
                display_name = "Pride & Prejudice",
                authors = { "Jane Austen" },
                cde_key = "B000JML7EC",
            },
            {
                id = "cc:4",
                title = "The Awakening",
                display_name = "The Awakening",
                authors = { "Kate Chopin" },
                cde_key = "B000000004",
            },
            {
                id = "cc:5",
                title = "The Awakening",
                display_name = "The Awakening",
                authors = { "Nora Roberts" },
                cde_key = "B000000005",
            },
        }

        it("matches by ASIN with highest priority", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Completely Different Edition Title",
                authors = {},
                asins = { "B007N6JEII" },
            }, books)

            assert.equals("cc:1", book.id)
            assert.equals("ASIN", reason)
        end)

        it("matches base title with Amazon series suffix stripped plus inverted author name", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Throne of Glass",
                authors = { "Maas, Sarah J." },
                asins = {},
            }, books)

            assert.equals("cc:1", book.id)
            assert.equals("Title & Author", reason)
        end)

        it("matches author initials against full author names", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Dune",
                authors = { "F. Herbert" },
                asins = {},
            }, books)

            assert.equals("cc:2", book.id)
            assert.equals("Title & Author", reason)
        end)

        it("normalizes ampersands and punctuation for exact title matches", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Pride and Prejudice",
                authors = {},
                asins = {},
            }, books)

            assert.equals("cc:3", book.id)
            assert.equals("Title", reason)
        end)

        it("disambiguates identical titles using author", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "The Awakening",
                authors = { "Nora Roberts" },
                asins = {},
            }, books)

            assert.equals("cc:5", book.id)
            assert.equals("Title & Author", reason)
        end)

        it("reports ambiguous when multiple Kindle books share a title without a distinguishing author", function()
            local book, reason, candidates = ImportManager.matchEpubToBooks({
                title = "The Awakening",
                authors = {},
                asins = {},
            }, books)

            assert.is_nil(book)
            assert.equals("ambiguous", reason)
            assert.equals(2, #candidates)
        end)

        it("does not match a base title when authors clearly conflict", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Dune",
                authors = { "Completely Different Author" },
                asins = {},
            }, books)

            assert.is_nil(book)
            assert.equals("unmatched", reason)
        end)

        it("falls back to filename stem when OPF has no title", function()
            local book, reason = ImportManager.matchEpubToBooks({
                filename = "Pride and Prejudice.epub",
                title = nil,
                titles = {},
                authors = {},
                asins = {},
            }, books)

            assert.equals("cc:3", book.id)
            assert.equals("Title", reason)
        end)
    end)

    describe("scanImportFolder caching and classification", function()
        it("caches inspection by mtime and size, ignores dotfiles, and walks nested folders", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            assert(lfs.mkdir(import_dir .. "/Author"))
            assert(lfs.mkdir(import_dir .. "/ignored.sdr"))

            local good_path = import_dir .. "/Author/Dune.epub"
            local drm_path = import_dir .. "/Locked.epub"
            local bad_path = import_dir .. "/Broken.epub"
            local dot_path = import_dir .. "/._Dune.epub"
            local sdr_path = import_dir .. "/ignored.sdr/Inside.epub"

            writeFile(good_path, "valid epub")
            writeFile(drm_path, "drm epub")
            writeFile(bad_path, "broken epub")
            writeFile(dot_path, "appledouble")
            writeFile(sdr_path, "inside sdr")

            local inspect_calls = 0
            local im = ImportManager:new({
                inspector = function(path)
                    inspect_calls = inspect_calls + 1
                    if path == good_path then
                        return {
                            path = path,
                            filename = "Dune.epub",
                            valid = true,
                            is_drm = false,
                            title = "Dune",
                            authors = { "Frank Herbert" },
                            asins = {},
                        }
                    elseif path == drm_path then
                        return {
                            path = path,
                            filename = "Locked.epub",
                            valid = true,
                            is_drm = true,
                            drm_reason = "Adobe DRM (rights.xml)",
                        }
                    end
                    return {
                        path = path,
                        filename = "Broken.epub",
                        valid = false,
                        error = "invalid ZIP",
                    }
                end,
            })
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })

            local books = {
                { id = "cc:dune", title = "Dune", authors = { "Frank Herbert" } },
            }

            local report1 = im:scanImportFolder(books)
            assert.is_true(report1.exists)
            assert.equals(3, report1.total_files)
            assert.equals(3, inspect_calls)
            assert.equals(1, #report1.matches)
            assert.equals("cc:dune", report1.matches[1].book.id)
            assert.equals(1, #report1.drm)
            assert.equals(1, #report1.invalid)

            -- Second scan with unchanged mtime/size must reuse cached metadata.
            local report2 = im:scanImportFolder(books)
            assert.equals(3, inspect_calls)
            assert.equals(1, #report2.matches)

            -- Changing file size invalidates the cached metadata for that file.
            writeFile(good_path, "updated epub content with different length")
            im:scanImportFolder(books)
            assert.equals(4, inspect_calls)
        end)
    end)

    describe("confirmation prompt, move, removal, and cache isolation", function()
        it("prompts with matched details, moves confirmed EPUB, and survives Clear Kindle Cache", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            assert(lfs.mkdir(cache_dir))

            local epub_path = import_dir .. "/Throne of Glass.epub"
            writeFile(epub_path, "drm-free epub payload")

            local im = ImportManager:new({
                inspector = function(path)
                    return {
                        path = path,
                        filename = "Throne of Glass.epub",
                        valid = true,
                        is_drm = false,
                        title = "Throne of Glass",
                        authors = { "Sarah J. Maas" },
                        asins = {},
                    }
                end,
            })
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })

            local book = {
                id = "cc:tog",
                title = "Throne of Glass (Book 1)",
                display_name = "Throne of Glass (Book 1)",
                authors = { "Sarah J. Maas" },
            }
            local report = im:scanImportFolder({ book })
            assert.equals(1, #report.matches)

            -- Pre-existing KFX conversion sidecars for this book: stale .positions.json
            -- must be removed while cc_tog.json is rewritten with imported metadata.
            writeFile(cache_dir .. "/cc_tog.json", '{"converter_version":"2"}')
            writeFile(cache_dir .. "/cc_tog.positions.json", '{"version":1}')

            local imported_dst
            local completed_summary
            UIManager:_reset()
            local started = im:promptForMatches(report, {
                show_summary = true,
                on_imported = function(_, dst)
                    imported_dst = dst
                end,
                on_complete = function(summary)
                    completed_summary = summary
                end,
            })
            assert.is_true(started)

            local confirm = UIManager._shown_widgets[#UIManager._shown_widgets]
            assert.is_truthy(confirm)
            assert.is_truthy(confirm.text:find("Throne of Glass.epub", 1, true))
            assert.is_truthy(confirm.text:find("Throne of Glass (Book 1)", 1, true))
            assert.is_truthy(confirm.text:find("Title & Author", 1, true))

            confirm.ok_callback()

            assert.equals(cache_dir .. "/cc_tog.epub", imported_dst)
            assert.equals(1, completed_summary.imported)
            -- Original file was moved out of import_dir.
            assert.is_nil(lfs.attributes(epub_path))
            -- Stale KFX position map was removed, and a fresh compatible cache .json was written.
            assert.is_nil(lfs.attributes(cache_dir .. "/cc_tog.positions.json"))
            local cm = CacheManager:new({})
            cm:setSettings({ cache_dir = cache_dir })
            local cache_meta = cm:readMetadata(cache_dir .. "/cc_tog.json")
            assert.is_truthy(cache_meta)
            assert.is_true(cache_meta.imported)
            assert.equals(CacheManager.CONVERTER_VERSION, cache_meta.converter_version)
            assert.is_true(cm:isFresh(book))

            -- Managed copy exists and metadata sidecar was recorded.
            local has_imported, stored_path = im:hasImportedEpub(book)
            assert.is_true(has_imported)
            assert.equals(imported_dst, stored_path)
            local meta = im:getImportedMetadata(book)
            assert.equals("Throne of Glass.epub", meta.original_filename)
            assert.equals("Title & Author", meta.match_reason)

            local stats = im:getImportedStats()
            assert.equals(1, stats.count)
            assert.equals(#"drm-free epub payload", stats.total_size)

            -- Clear Kindle Cache must delete converted EPUBs while preserving imported EPUBs
            -- and their compatible .json/.import.json sidecars, and getCacheStats must exclude imported EPUBs.
            writeFile(cache_dir .. "/cc_other.epub", "converted cache")
            assert.equals(1, cm:getCacheStats().count)
            assert.is_true(cm:clearAllCache())
            assert.is_nil(lfs.attributes(cache_dir .. "/cc_other.epub"))
            assert.is_true(im:hasImportedEpub(book))
            assert.equals("file", lfs.attributes(cache_dir .. "/cc_tog.json", "mode"))
            assert.equals(0, cm:getCacheStats().count)

            -- clearBookCache must also leave imported EPUBs and their cache metadata untouched.
            assert.is_true(cm:clearBookCache(book))
            assert.is_true(im:hasImportedEpub(book))
            assert.equals("file", lfs.attributes(cache_dir .. "/cc_tog.json", "mode"))

            -- Backfill recreates missing compatible .json metadata for already-imported EPUBs.
            assert.is_true(os.remove(cache_dir .. "/cc_tog.json"))
            assert.equals(1, im:ensureImportedCacheMetadata({ book }))
            assert.equals("file", lfs.attributes(cache_dir .. "/cc_tog.json", "mode"))

            -- Explicit removal deletes the imported EPUB and both sidecars.
            assert.is_true(im:removeImportedEpub(book))
            assert.is_false(im:hasImportedEpub(book))
            assert.is_nil(lfs.attributes(cache_dir .. "/cc_tog.json"))
            assert.equals(0, im:getImportedStats().count)
        end)

        it("remembers skipped files during auto-scan and re-offers them on manual scan", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            local epub_path = import_dir .. "/Dune.epub"
            writeFile(epub_path, "dune bytes")

            local im = ImportManager:new({
                inspector = function(path)
                    return {
                        path = path,
                        filename = "Dune.epub",
                        valid = true,
                        is_drm = false,
                        title = "Dune",
                        authors = { "Frank Herbert" },
                        asins = {},
                    }
                end,
            })
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })
            local books = { { id = "cc:dune", title = "Dune", authors = { "Frank Herbert" } } }

            local report = im:scanImportFolder(books)
            UIManager:_reset()
            im:promptForMatches(report)
            local confirm = UIManager._shown_widgets[#UIManager._shown_widgets]
            confirm.cancel_callback()

            -- File stays in import folder.
            assert.equals("file", lfs.attributes(epub_path, "mode"))
            -- Auto-scan skips it.
            local auto_report = im:scanImportFolder(books, { include_skipped = false })
            assert.equals(0, #auto_report.matches)
            assert.equals(1, #auto_report.skipped)
            -- Manual scan re-offers it.
            local manual_report = im:scanImportFolder(books, { include_skipped = true })
            assert.equals(1, #manual_report.matches)
        end)

        it("steps through multiple matches using MultiConfirmBox and supports Stop", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            local epub1 = import_dir .. "/Book1.epub"
            local epub2 = import_dir .. "/Book2.epub"
            writeFile(epub1, "one")
            writeFile(epub2, "two")

            local im = ImportManager:new({
                inspector = function(path)
                    if path == epub1 then
                        return { path = path, filename = "Book1.epub", valid = true, is_drm = false, title = "Book One", authors = {}, asins = {} }
                    end
                    return { path = path, filename = "Book2.epub", valid = true, is_drm = false, title = "Book Two", authors = {}, asins = {} }
                end,
            })
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })
            local books = {
                { id = "cc:1", title = "Book One", authors = {} },
                { id = "cc:2", title = "Book Two", authors = {} },
            }

            local report = im:scanImportFolder(books)
            assert.equals(2, #report.matches)

            local summary
            UIManager:_reset()
            im:promptForMatches(report, {
                on_complete = function(res)
                    summary = res
                end,
            })

            local first = UIManager._shown_widgets[#UIManager._shown_widgets]
            assert.is_truthy(first.text:find("(1/2)", 1, true))
            first.choice1_callback() -- Import Book 1

            local second = UIManager._shown_widgets[#UIManager._shown_widgets]
            assert.is_truthy(second.text:find("(2/2)", 1, true))
            second.cancel_callback() -- Stop on Book 2

            assert.equals(1, summary.imported)
            assert.equals(1, summary.skipped)
            assert.is_true(im:hasImportedEpub(books[1]))
            assert.is_false(im:hasImportedEpub(books[2]))
            assert.equals("file", lfs.attributes(epub2, "mode"))
        end)

        it("matches books that only populate display_name when title is nil", function()
            local book, reason = ImportManager.matchEpubToBooks({
                title = "Display Only Title",
                authors = {},
                asins = {},
            }, {
                { id = "cc:disp", title = nil, display_name = "Display Only Title" },
            })

            assert.is_truthy(book)
            assert.equals("cc:disp", book.id)
            assert.equals("Title", reason)
        end)

        it("falls back to stream-copy move when os.rename fails across filesystems", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            assert(lfs.mkdir(cache_dir))

            local src_epub = import_dir .. "/CrossFs.epub"
            writeFile(src_epub, "cross-filesystem payload bytes")

            local im = ImportManager:new()
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })
            local book = { id = "cc:xdev", title = "CrossFs" }

            local original_rename = os.rename
            local rename_calls = 0
            rawset(os, "rename", function(from, to)
                rename_calls = rename_calls + 1
                if from == src_epub then
                    return nil, "Invalid cross-device link"
                end
                return original_rename(from, to)
            end)
            local dst, err = im:importMatch({
                epub_path = src_epub,
                filename = "CrossFs.epub",
                book = book,
                match_reason = "Title",
                metadata = { title = "CrossFs", authors = {} },
            })
            rawset(os, "rename", original_rename)

            assert.is_nil(err)
            assert.equals(cache_dir .. "/cc_xdev.epub", dst)
            assert.is_true(rename_calls >= 2)
            assert.is_nil(lfs.attributes(src_epub))
            local fh = assert(io.open(dst, "rb"))
            assert.equals("cross-filesystem payload bytes", fh:read("*a"))
            fh:close()
        end)

        it("notes replacement when re-importing over an existing imported EPUB and guards re-entrant prompts", function()
            local root = makeTempDir()
            local import_dir = root .. "/import"
            local cache_dir = root .. "/cache"
            assert(lfs.mkdir(import_dir))
            assert(lfs.mkdir(cache_dir))

            local book = { id = "cc:dup", title = "Dune", authors = { "Frank Herbert" } }
            writeFile(cache_dir .. "/cc_dup.epub", "old copy")
            writeFile(cache_dir .. "/cc_dup.import.json", '{"original_filename":"Old.epub"}')

            local replacement = import_dir .. "/Dune New.epub"
            writeFile(replacement, "new copy")

            local im = ImportManager:new({
                inspector = function(path)
                    return {
                        path = path,
                        filename = "Dune New.epub",
                        valid = true,
                        is_drm = false,
                        title = "Dune",
                        authors = { "Frank Herbert" },
                        asins = {},
                    }
                end,
            })
            im:setSettings({ import_dir = import_dir, cache_dir = cache_dir })

            local report = im:scanImportFolder({ book })
            assert.equals(1, #report.matches)
            assert.is_true(report.matches[1].replaces_existing)

            UIManager:_reset()
            assert.is_true(im:promptForMatches(report))
            -- Re-entrant prompt while one is already active must be ignored.
            assert.is_false(im:promptForMatches(report))

            local confirm = UIManager._shown_widgets[#UIManager._shown_widgets]
            assert.is_truthy(confirm.text:find("replace the previously imported copy", 1, true))
            confirm.ok_callback()

            local fh = assert(io.open(cache_dir .. "/cc_dup.epub", "rb"))
            assert.equals("new copy", fh:read("*a"))
            fh:close()
        end)

        it("formats scan summary with all non-zero categories", function()
            local text = ImportManager.formatScanSummary({
                import_dir = "/cache/import",
                unmatched = { {} },
                ambiguous = { {}, {} },
                drm = { {} },
                invalid = { {} },
            }, {
                imported = 3,
                skipped = 1,
                failed = 1,
            })
            assert.is_truthy(text:find("Imported: 3", 1, true))
            assert.is_truthy(text:find("Skipped: 1", 1, true))
            assert.is_truthy(text:find("Failed to move: 1", 1, true))
            assert.is_truthy(text:find("Unmatched: 1", 1, true))
            assert.is_truthy(text:find("Ambiguous", 1, true))
            assert.is_truthy(text:find("DRM-protected (rejected): 1", 1, true))
            assert.is_truthy(text:find("Invalid EPUBs: 1", 1, true))
        end)
    end)
end)
