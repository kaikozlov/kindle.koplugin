require("busted.runner")()
local helper = require("spec/test_helper")

describe("KindlePlugin", function()
    local LibraryIndex
    local VirtualLibrary
    local UIManager
    local instances
    local original_library_get_books
    local original_virtual_library_refresh

    setup(function()
        helper.setup_complete()
        UIManager = require("ui/uimanager")
        LibraryIndex = require("lua/library_index")
        VirtualLibrary = require("lua/virtual_library")
        original_library_get_books = LibraryIndex.getBooks
        original_virtual_library_refresh = VirtualLibrary.refresh
    end)

    before_each(function()
        helper.before_each()
        UIManager:_reset()
        package.loaded["main"] = nil
        instances = {}
    end)

    after_each(function()
        for _, instance in ipairs(instances) do
            pcall(function()
                instance:stopPlugin()
            end)
        end
        LibraryIndex.getBooks = original_library_get_books
        VirtualLibrary.refresh = original_virtual_library_refresh
    end)

    local function newPlugin(settings, ui)
        if settings then
            G_reader_settings:saveSetting("kindle_plugin", settings)
        end
        local KindlePlugin = require("main")
        local instance = KindlePlugin:new({
            ui = ui or {
                menu = { registerToMainMenu = function() end },
            },
        })
        table.insert(instances, instance)
        return instance
    end

    it("does not patch KOReader document/filesystem/reader APIs at module load", function()
        local lfs = require("libs/libkoreader-lfs")
        local DocumentRegistry = require("document/documentregistry")
        local ReaderUI = require("apps/reader/readerui")
        local attrs = lfs.attributes
        local open_document = DocumentRegistry.openDocument
        local show_reader = ReaderUI.showReader

        require("main")

        assert.equals(attrs, lfs.attributes)
        assert.equals(open_document, DocumentRegistry.openDocument)
        assert.equals(show_reader, ReaderUI.showReader)
    end)

    it("loads defaults while preserving explicit settings", function()
        local instance = newPlugin({
            enable_virtual_library = false,
            custom_setting = "preserved",
        })
        assert.is_false(instance.settings.enable_virtual_library)
        assert.equals("preserved", instance.settings.custom_setting)
        assert.is_not_nil(instance.settings.cache_dir)
    end)

    it("repairs the obsolete virtual HOME URI", function()
        G_reader_settings:saveSetting("home_dir", "KINDLE_VIRTUAL://")
        newPlugin({ enable_virtual_library = true })
        assert.not_equals("KINDLE_VIRTUAL://", G_reader_settings:readSetting("home_dir"))
    end)

    it("registers its menu and can be live-stopped", function()
        local registered = false
        local instance = newPlugin(nil, {
            menu = {
                registerToMainMenu = function()
                    registered = true
                end,
            },
        })
        assert.is_true(registered)
        assert.is_true(instance:stopPlugin())
    end)

    it("clears book keys only after confirmation", function()
        local cache_dir = os.tmpname()
        os.remove(cache_dir)
        assert.equals(0, os.execute("mkdir -p " .. cache_dir))
        local keys_path = cache_dir .. "/drm_keys.json"
        local keys_file = assert(io.open(keys_path, "wb"))
        keys_file:write("{}")
        keys_file:close()

        local instance = newPlugin({ cache_dir = cache_dir })
        local menu_item = instance:createClearKeysMenuItem()
        UIManager:_reset()
        menu_item.callback()

        local confirm = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(confirm)
        assert.is_function(confirm.ok_callback)
        confirm.ok_callback()

        assert.is_nil(io.open(keys_path, "rb"))
        local info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info.text:match("Book keys cleared"))
        os.execute("rm -rf " .. cache_dir)
    end)

    it("reports a book-key removal failure", function()
        local cache_dir = os.tmpname()
        os.remove(cache_dir)
        assert.equals(0, os.execute("mkdir -p " .. cache_dir))
        local keys_path = cache_dir .. "/drm_keys.json"
        local keys_file = assert(io.open(keys_path, "wb"))
        keys_file:write("{}")
        keys_file:close()

        local instance = newPlugin({ cache_dir = cache_dir })
        local menu_item = instance:createClearKeysMenuItem()
        UIManager:_reset()
        menu_item.callback()
        local confirm = UIManager._shown_widgets[#UIManager._shown_widgets]

        local original_remove = os.remove
        rawset(os, "remove", function(path)
            if path == keys_path then
                return nil, "permission denied"
            end
            return original_remove(path)
        end)
        confirm.ok_callback()
        rawset(os, "remove", original_remove)

        local still_there = assert(io.open(keys_path, "rb"))
        still_there:close()
        local info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info.text:match("Failed to clear book keys"))
        assert.is_truthy(info.text:match("permission denied"))
        os.execute("rm -rf " .. cache_dir)
    end)

    it("opens About Kindle Library without shadowing gettext", function()
        LibraryIndex.getBooks = function()
            return {
                { open_mode = "convert" },
                { open_mode = "direct" },
                { open_mode = "blocked" },
            }
        end

        local instance = newPlugin()
        UIManager:_reset()
        instance:createAboutMenuItem().callback()

        local info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info)
        assert.is_truthy(info.text:match("Kindle Virtual Library"))
        assert.is_truthy(info.text:match("Total books: 3"))
    end)

    it("refreshes the Kindle index without shadowing gettext", function()
        local instance = newPlugin()

        VirtualLibrary.refresh = function()
            return {}, nil
        end
        UIManager:_reset()
        instance:createRefreshLibraryMenuItem().callback()
        local info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info.text:match("Kindle library refreshed"))

        VirtualLibrary.refresh = function()
            return nil, "refresh failed"
        end
        UIManager:_reset()
        instance:createRefreshLibraryMenuItem().callback()
        info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info.text:match("Failed to refresh Kindle library"))
        assert.is_truthy(info.text:match("refresh failed"))
    end)

    it("keeps the menu available while the library view is disabled", function()
        local instance = newPlugin({ enable_virtual_library = false })
        instance.ui = { document = nil }
        local menu_items = {}
        instance:addToMainMenu(menu_items)
        assert.is_truthy(menu_items.kindle_plugin)
        assert.is_false(menu_items.kindle_plugin.sub_item_table[1].enabled_func())
        assert.is_false(menu_items.kindle_plugin.sub_item_table[2].enabled_func())
    end)

    it("keeps safe menu actions reachable inside ReaderUI and gates live-state hazards", function()
        local instance = newPlugin({ sync_reading_state = true }, {
            document = { file = "/tmp/book.epub" },
            doc_settings = {},
            menu = { registerToMainMenu = function() end },
        })
        local menu_items = {}
        instance:addToMainMenu(menu_items)
        assert.is_truthy(menu_items.kindle_plugin)
        local items = assert(menu_items.kindle_plugin.sub_item_table)

        -- Browsing is safe because its handler performs normal ReaderUI
        -- teardown first. Read-only/index and settings actions stay available.
        assert.is_true(items[1].enabled_func()) -- Browse Kindle Library
        assert.is_true(items[2].enabled_func()) -- Refresh Kindle Index
        assert.is_nil(items[3].enabled_func) -- Clear Book Keys
        assert.is_true(items[7].checked_func()) -- Sync reading state with Kindle
        assert.is_true(items[9].enabled_func()) -- Sync behavior

        -- These operate on persisted cache/DocSettings state and must not race
        -- the live document.
        assert.is_false(items[4].enabled_func()) -- Clear Kindle Cache
        assert.is_false(items[8].enabled_func()) -- Sync all books now

        items[1].callback()
        local info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(info.text:match("file browser"))
    end)

    it("exposes DRM-free EPUB import menu actions and gates manual scan while reading", function()
        local instance = newPlugin({ sync_reading_state = false }, {
            document = { file = "/tmp/book.epub" },
            doc_settings = {},
            menu = { registerToMainMenu = function() end },
        })
        local menu_items = {}
        instance:addToMainMenu(menu_items)
        assert.equals("search", menu_items.kindle_plugin.sorting_hint)
        local items = assert(menu_items.kindle_plugin.sub_item_table)

        local import_menu
        for _, item in ipairs(items) do
            if item.text == "Import DRM-free EPUBs" then
                import_menu = item
                break
            end
        end
        assert.is_truthy(import_menu)
        assert.is_truthy(import_menu.sub_item_table)
        assert.equals("Scan Import Folder", import_menu.sub_item_table[1].text)
        assert.is_false(import_menu.sub_item_table[1].enabled_func())
        assert.equals("Import Folder Status", import_menu.sub_item_table[2].text)

        -- In FileManager (no open document), Scan Import Folder is enabled.
        instance.ui.document = nil
        assert.is_true(import_menu.sub_item_table[1].enabled_func())

        -- Import Folder Status reports the configured folder and stats without error.
        LibraryIndex.getBooks = function()
            return {}
        end
        UIManager:_reset()
        import_menu.sub_item_table[2].callback()
        local status_info = UIManager._shown_widgets[#UIManager._shown_widgets]
        assert.is_truthy(status_info)
        assert.is_truthy(status_info.text:find("DRM-free EPUB Import Status", 1, true))

        -- Reset Import Folder to Default restores the cache/kindle.koplugin/import path.
        instance.settings.import_dir = "/custom/import/path"
        import_menu.sub_item_table[4].callback()
        assert.is_truthy(instance.settings.import_dir:match("cache/kindle%.koplugin/import$"))
    end)

    it("migrates unused legacy plugins/kindle.koplugin/import setting to cache/kindle.koplugin/import", function()
        local DataStorage = require("datastorage")
        local legacy_dir = DataStorage:getFullDataDir() .. "/plugins/kindle.koplugin/import"
        local instance = newPlugin({
            enable_virtual_library = false,
            import_dir = legacy_dir,
        })
        assert.equals(DataStorage:getFullDataDir() .. "/cache/kindle.koplugin/import", instance.settings.import_dir)
    end)

    it("does not arm an unreconciled close push when sync is enabled mid-book", function()
        local instance = newPlugin({ sync_reading_state = false }, {
            document = { file = "/tmp/book.epub" },
            doc_settings = {},
            menu = { registerToMainMenu = function() end },
        })

        instance:createSyncToggleMenuItem().callback()
        assert.is_true(instance.settings.sync_reading_state)
        assert.is_nil(instance._automatic_sync_open_document)

        instance:onCloseDocument()
        assert.is_nil(instance._pending_close_sync)
    end)
end)
