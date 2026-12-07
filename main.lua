---
--- Kindle Plugin Entry Point.
--- Provides access to Kindle native library books in KOReader.

local BD = require("ui/bidi")
local DataStorage = require("datastorage")
local Device = require("device")
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local logger = require("logger")
local T = require("ffi/util").template
local util = require("util")

local CacheManager = require("lua/cache_manager")
local FileChooserExt = require("lua/filechooser_ext")
local HelperClient = require("lua/helper_client")
local ImportManager = require("lua/import_manager")
local KindleLibrary = require("lua/kindle_library")
local LibraryIndex = require("lua/library_index")
local OpenFileExt = require("lua/open_file_ext")
local ReadingStateSync = require("lua/reading_state_sync")
local SyncDecisionMaker = require("lua/lib/sync_decision_maker")
local VirtualLibrary = require("lua/virtual_library")

local SYNC_DIRECTION = {
    PROMPT = 1,
    SILENT = 2,
    NEVER = 3,
}

--- Dispatcher action key for opening the Kindle Library from any
--- Dispatcher-driven surface (gestures, profiles, launcher buttons).
local KINDLE_LIBRARY_ACTION = "kindle_library"

--- Gets localized name for a sync direction.
--- @param direction number: SYNC_DIRECTION constant.
--- @return string: Localized direction name.
local function getNameDirection(direction)
    if direction == SYNC_DIRECTION.PROMPT then
        return _("Prompt")
    end
    if direction == SYNC_DIRECTION.SILENT then
        return _("Silent")
    end
    return _("Never")
end

local default_settings = {
    enable_virtual_library = true,
    virtual_library_cover_path = "",
    cache_dir = DataStorage:getFullDataDir() .. "/cache/kindle.koplugin",
    import_dir = DataStorage:getFullDataDir() .. "/cache/kindle.koplugin/import",
    index_ttl_seconds = 300,
    sync_reading_state = false,
    enable_auto_sync = true,
    enable_sync_from_kindle = false,
    enable_sync_to_kindle = true,
    sync_from_kindle_newer = SYNC_DIRECTION.PROMPT,
    sync_from_kindle_older = SYNC_DIRECTION.NEVER,
    sync_to_kindle_newer = SYNC_DIRECTION.SILENT,
    sync_to_kindle_older = SYNC_DIRECTION.NEVER,
}

local helper_client = HelperClient:new()
local library_index = LibraryIndex:new()
local virtual_library = VirtualLibrary:new(library_index)
local cache_manager = CacheManager:new(helper_client)
local import_manager = ImportManager:new()
local reading_state_sync = ReadingStateSync:new(helper_client)
local kindle_library = KindleLibrary:new(virtual_library, cache_manager, import_manager)
virtual_library:setCacheManager(cache_manager)
virtual_library:setImportManager(import_manager)
reading_state_sync:setVirtualLibrary(virtual_library)

local KindlePlugin = WidgetContainer:extend({
    name = "kindle_plugin",
    settings_key = "kindle_plugin",
    is_doc_only = false,
    default_settings = default_settings,
})

local function getMappedBook(document)
    local path = document and document.file
    return path and virtual_library:getBook(path) or nil
end

local function getBookCdeKey(book, doc_settings)
    if not book then
        return nil
    end
    return book.cde_key or reading_state_sync:extractCdeKey(book.source_path, doc_settings) or reading_state_sync:extractCdeKey(nil, doc_settings)
end

--- Initializes the plugin and registers only the minimal runtime integration
--- needed by the current KOReader context.
function KindlePlugin:init()
    self:loadSettings()
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()

    reading_state_sync:setPlugin(self, SYNC_DIRECTION)
    reading_state_sync:setEnabled(self.settings.sync_reading_state == true)

    -- ReaderUI lifecycle events are consumable: an earlier module may return
    -- true and prevent later plugins from seeing DocSettingsLoad or ReaderReady.
    -- Keep those native events as the preferred path, but register one direct
    -- post-ReaderReady callback that backstops both open reconciliation and the
    -- exact-position readback/receipt acknowledgement.
    if self.ui and self.ui.document and self.ui.doc_settings and self.ui.registerPostReaderReadyCallback then
        local document = self.ui.document
        local doc_settings = self.ui.doc_settings
        self.ui:registerPostReaderReadyCallback(function()
            self:recoverMissedDocSettingsLoad(doc_settings, document)
            if self.ui and self.ui.document == document then
                reading_state_sync:verifyOpenedKOReaderPosition(self.ui, document.file)
            end
        end)
    end

    -- FileManager creates/recreates its FileChooser after plugin initialization.
    -- Supply catalog rows there without replacing its renderer or filesystem
    -- identity. PathChooser and document/provider lifecycles stay native.
    if self.settings.enable_virtual_library ~= false or self.settings.sync_reading_state then
        OpenFileExt:init(virtual_library, cache_manager)
        OpenFileExt:apply()
    end
    if self.settings.enable_virtual_library ~= false then
        if self.ui and not self.ui.document then
            kindle_library:setUI(self.ui)
            local FileChooser = require("ui/widget/filechooser")
            FileChooserExt:init(virtual_library, kindle_library)
            FileChooserExt:apply(FileChooser)
            local return_request = kindle_library:takeReturnToLibraryRequest()
            if return_request then
                local filemanager_ui = self.ui
                filemanager_ui:registerPostInitCallback(function()
                    local origin_path = return_request["origin_path"]
                    if type(origin_path) == "string" and filemanager_ui.file_chooser and filemanager_ui.file_chooser.changeToPath then
                        filemanager_ui.file_chooser:changeToPath(origin_path)
                    end
                    UIManager:nextTick(function()
                        local FileManager = require("apps/filemanager/filemanager")
                        if FileManager.instance ~= filemanager_ui then
                            return
                        end
                        logger.info("KindlePlugin: returning to native Kindle Library")
                        kindle_library:setUI(filemanager_ui)
                        kindle_library:show(filemanager_ui, false)
                    end)
                end)
            end
        end
    end
end

local function stagePagingPercent(ui, doc_settings, percent)
    local paging = ui and ui.paging
    local pages = paging and tonumber(paging.number_of_pages)
    if not pages or pages <= 0 or type(percent) ~= "number" then
        return false
    end
    local page = math.floor(pages * percent)
    if page < 1 then
        page = 1
    end
    if page > pages then
        page = pages
    end
    doc_settings:saveSetting("last_page", page)
    return true
end

local function configuredDirection(settings, is_pull_from_kindle, is_newer)
    if is_pull_from_kindle then
        return is_newer and settings.sync_from_kindle_newer or settings.sync_from_kindle_older
    end
    return is_newer and settings.sync_to_kindle_newer or settings.sync_to_kindle_older
end

local function applyPullToLiveReader(plugin, document, doc_settings, sync_fn)
    local before_xpointer = doc_settings:readSetting("last_xpointer")
    local before_percent = doc_settings:readSetting("percent_finished") or 0
    sync_fn()
    local after_xpointer = doc_settings:readSetting("last_xpointer")
    local after_percent = doc_settings:readSetting("percent_finished") or 0
    local reader_is_active = plugin.ui and plugin.ui.document == document

    if reader_is_active and plugin.ui.rolling then
        if after_xpointer and after_xpointer ~= before_xpointer and plugin.ui.rolling.onGotoXPointer then
            plugin.ui.rolling:onGotoXPointer(after_xpointer)
        elseif after_percent ~= before_percent and plugin.ui.rolling.onGotoPercent then
            plugin.ui.rolling:onGotoPercent(after_percent * 100)
        end
        reading_state_sync:verifyOpenedKOReaderPosition(plugin.ui, document.file)
    elseif reader_is_active and plugin.ui.paging and after_percent ~= before_percent and plugin.ui.paging.onGotoPercent then
        plugin.ui.paging:onGotoPercent(after_percent * 100)
    else
        -- The choice may outlive a quickly closed reader. Preserve the accepted
        -- state, but do not acknowledge an exact pull without live readback.
        stagePagingPercent(plugin.ui, doc_settings, after_percent)
        doc_settings:flush()
        reading_state_sync:discardOpenPositionVerification(document.file)
    end
end

--- KOReader emits DocSettingsLoad after all reader plugins are instantiated and
--- before ReadSettings. Silent pulls therefore update the settings ReaderRolling
--- is about to consume. PROMPT pulls must be asynchronous: blocking/yielding here
--- would let ReadSettings continue before the user's answer. Their callback
--- applies the accepted state to the already-live ReaderUI instead.
function KindlePlugin:onDocSettingsLoad(doc_settings, document)
    self._doc_settings_load_document = document and document.file or nil

    -- A close-time automatic push is only safe when this reader session was
    -- already participating in automatic sync at open. Enabling sync (or
    -- automatic sync) halfway through a book must not turn the eventual close
    -- into a first-time, unreconciled write to Kindle.
    self._automatic_sync_open_document = nil
    self._automatic_sync_open_session = nil
    if not self.settings.sync_reading_state or not reading_state_sync:isAutomaticSyncEnabled() then
        return
    end

    local book = getMappedBook(document)
    if not book or not book.source_path then
        return
    end

    local cde_key = getBookCdeKey(book, doc_settings)
    self._automatic_sync_open_document = document.file
    self._automatic_sync_open_session = {
        cde_key = cde_key,
        source_path = book.source_path,
        epub_path = document.file,
    }

    local before_sync_percent = doc_settings:readSetting("percent_finished") or 0
    local approval_handler = function(plugin, sync_direction, is_pull_from_kindle, is_newer, sync_fn, sync_details)
        local setting = configuredDirection(self.settings, is_pull_from_kindle, is_newer)
        if setting ~= SYNC_DIRECTION.PROMPT then
            return SyncDecisionMaker.syncIfApproved(plugin, sync_direction, is_pull_from_kindle, is_newer, sync_fn, sync_details)
        end

        UIManager:nextTick(function()
            SyncDecisionMaker.syncIfApproved(plugin, sync_direction, is_pull_from_kindle, is_newer, function()
                applyPullToLiveReader(self, document, doc_settings, sync_fn)
            end, sync_details, true)
        end)
        return true
    end
    local conflict_handler = function(details, use_kindle_fn, use_koreader_fn)
        UIManager:nextTick(function()
            SyncDecisionMaker.promptForConflict(details, function()
                applyPullToLiveReader(self, document, doc_settings, use_kindle_fn)
            end, use_koreader_fn, true)
        end)
        return true
    end

    reading_state_sync:syncFromKindleAutomatic(cde_key, book.source_path, doc_settings, document.file, approval_handler, conflict_handler)

    -- ReaderPaging restores last_page, not percent_finished. Silent pulls run
    -- before ReadSettings, so stage the equivalent page using the same floor +
    -- clamp semantics as ReaderPaging:onGotoPercent().
    local after_sync_percent = doc_settings:readSetting("percent_finished") or 0
    if after_sync_percent ~= before_sync_percent then
        stagePagingPercent(self.ui, doc_settings, after_sync_percent)
    end
end

--- Recover a DocSettingsLoad event consumed by an earlier ReaderUI module.
--- At this direct post-ReaderReady boundary the document is already rendered,
--- so state changed by the normal pre-load handler must also be applied to the
--- live renderer before exact-position acknowledgement.
function KindlePlugin:recoverMissedDocSettingsLoad(doc_settings, document)
    if not document or self._automatic_sync_open_document == document.file then
        return
    end

    if self._doc_settings_load_document == document.file then
        logger.info("KindlePlugin: open sync was not armed during DocSettingsLoad; retrying after ReaderReady")
    else
        logger.info("KindlePlugin: DocSettingsLoad was consumed; reconciling after ReaderReady")
    end
    local before_xpointer = doc_settings:readSetting("last_xpointer")
    local before_percent = doc_settings:readSetting("percent_finished") or 0

    self:onDocSettingsLoad(doc_settings, document)
    if self._automatic_sync_open_document ~= document.file or not self.ui or self.ui.document ~= document then
        return
    end

    local after_xpointer = doc_settings:readSetting("last_xpointer")
    local after_percent = doc_settings:readSetting("percent_finished") or 0
    if self.ui.rolling then
        if after_xpointer and after_xpointer ~= before_xpointer and self.ui.rolling.onGotoXPointer then
            self.ui.rolling:onGotoXPointer(after_xpointer)
        elseif after_percent ~= before_percent and self.ui.rolling.onGotoPercent then
            self.ui.rolling:onGotoPercent(after_percent * 100)
        end
    elseif self.ui.paging and after_percent ~= before_percent and self.ui.paging.onGotoPercent then
        self.ui.paging:onGotoPercent(after_percent * 100)
    end
end

--- ReaderReady runs after ReaderRolling has restored and rendered last_xpointer.
--- This is the earliest native lifecycle point where an automatic exact pull can
--- be acknowledged without confusing "requested" with "actually displayed".
function KindlePlugin:onReaderReady()
    if self.ui and self.ui.document then
        reading_state_sync:verifyOpenedKOReaderPosition(self.ui, self.ui.document.file)
    end
end

local function runPendingCloseSync(pending)
    local approval_handler = function(plugin, sync_direction, is_pull_from_kindle, is_newer, sync_fn, sync_details)
        local is_prompt = configuredDirection(plugin.settings, is_pull_from_kindle, is_newer) == SYNC_DIRECTION.PROMPT
        if is_prompt then
            UIManager:nextTick(function()
                SyncDecisionMaker.syncIfApproved(plugin, sync_direction, is_pull_from_kindle, is_newer, sync_fn, sync_details, true)
            end)
            return true
        end
        return SyncDecisionMaker.syncIfApproved(plugin, sync_direction, is_pull_from_kindle, is_newer, sync_fn, sync_details)
    end
    local conflict_handler = function(details, use_kindle_fn, use_koreader_fn)
        UIManager:nextTick(function()
            SyncDecisionMaker.promptForConflict(details, use_kindle_fn, use_koreader_fn, true)
        end)
        return true
    end

    -- Close sync is fully in-process (position map + KRDS sidecar codec),
    -- so it runs to completion without spawning the bundled helper.
    local ok, err = pcall(function()
        reading_state_sync:syncToKindleAutomatic(
            pending.cde_key,
            pending.source_path,
            pending.doc_settings,
            pending.epub_path,
            approval_handler,
            conflict_handler
        )
    end)
    if not ok then
        logger.warn("KindlePlugin: close sync failed:", err)
    end
end

function KindlePlugin:capturePendingCloseSync()
    if self._pending_close_sync then
        return true
    end
    local session = self._automatic_sync_open_session
    if not session or not self.ui or not self.ui.doc_settings then
        return false
    end
    self._pending_close_sync = {
        cde_key = session.cde_key,
        source_path = session.source_path,
        doc_settings = self.ui.doc_settings,
        epub_path = session.epub_path,
    }
    return true
end

function KindlePlugin:syncPendingClose()
    local pending = self._pending_close_sync
    if not pending then
        return
    end
    self._pending_close_sync = nil
    self._automatic_sync_open_document = nil
    self._automatic_sync_open_session = nil

    -- This is called only after ReaderRolling/ReaderPaging has saved the final
    -- position on the normal top-level ReaderUI path, or from CloseDocument on
    -- the alternate path where ReaderUI already saved first. Finish the
    -- in-process KRDS write synchronously: scheduling beyond this boundary can
    -- let UIManager remove its last widget and discard the pending task.
    runPendingCloseSync(pending)
end

--- CloseDocument happens before the final UIManager-driven SaveSettings in the
--- normal ReaderUI teardown. Capture identity here, then push from onSaveSettings
--- after ReaderRolling has written its final XPointer/percent. In the uncommon
--- ReaderUI path that saves before CloseDocument, push immediately instead.
function KindlePlugin:onCloseDocument()
    if
        not self.settings.sync_reading_state
        or not reading_state_sync:isAutomaticSyncEnabled()
        or not self.ui
        or not self.ui.document
        or not self.ui.doc_settings
        or self._automatic_sync_open_document ~= self.ui.document.file
    then
        return
    end

    if not self:capturePendingCloseSync() then
        return
    end

    if self.ui.dialog ~= self.ui then
        self:syncPendingClose()
    end
end

--- ReaderRolling is registered before plugins, so its onSaveSettings handler has
--- already captured the final reading position when this plugin sees the event.
--- If CloseDocument was consumed before reaching us on the normal top-level
--- path, ReaderUI has already cleared ui.document by this point; reconstruct the
--- pending close from the identity captured at open.
function KindlePlugin:onSaveSettings()
    if not self._pending_close_sync and self.ui and not self.ui.document then
        self:capturePendingCloseSync()
    end
    self:syncPendingClose()
end

--- Final recovery boundary for consumable ReaderUI lifecycle events. UIManager
--- sends CloseWidget only after FlushSettings has completed, so ReaderRolling's
--- final persisted position is available here even if an earlier plugin swallowed
--- CloseDocument or SaveSettings. A normal close has already cleared the session
--- in syncPendingClose(), making this a no-op.
function KindlePlugin:onCloseWidget()
    if not self._pending_close_sync then
        self:capturePendingCloseSync()
    end
    self:syncPendingClose()
end

--- Registers the "Kindle Library" dispatcher action so gestures, profiles,
--- quick menus, and launcher integrations (e.g. ZenOS custom buttons) can
--- open the library from any context. KOReader rebroadcasts
--- "DispatcherRegisterActions" after Dispatcher:init(); registering from
--- init() as well covers contexts where that broadcast already ran, and
--- registerAction() is idempotent.
function KindlePlugin:onDispatcherRegisterActions()
    Dispatcher:registerAction(KINDLE_LIBRARY_ACTION, {
        category = "none",
        event = "ShowKindleLibrary",
        title = _("Kindle Library"),
        general = true,
    })
end

--- Opens the native Kindle Library from any KOReader context.
---
--- Backs both the "Browse Kindle Library" menu item and the
--- "ShowKindleLibrary" dispatcher action. With a book open, exits through
--- the normal ReaderUI teardown (final SaveSettings still runs, so the
--- reading-state push to the Kindle shelf fires as usual) and reopens the
--- file browser at the book's folder before showing the library.
--- @return boolean: true when the library view was shown.
function KindlePlugin:onShowKindleLibrary()
    if self.settings.enable_virtual_library == false then
        self:showInfo(_("The Kindle library is disabled in the Kindle Library menu."))
        return false
    end

    local FileManager = require("apps/filemanager/filemanager")
    if not FileManager.instance then
        local ReaderUI = require("apps/reader/readerui")
        local reader = ReaderUI.instance
        if reader then
            local file = reader.document and reader.document.file
            -- A pending return-to-library request is superseded by this
            -- explicit open; consume it so the fresh FileManager does not
            -- re-show the library a tick later.
            kindle_library:takeReturnToLibraryRequest()
            reader:onClose()
            reader:showFileManager(file)
        end
    end

    local filemanager = FileManager.instance
    if not filemanager then
        self:showInfo(_("Open the file browser to access Kindle Library."))
        return false
    end

    kindle_library:setUI(filemanager)
    return kindle_library:show(filemanager, true)
end

function KindlePlugin:stopPlugin()
    local FileChooser = require("ui/widget/filechooser")
    FileChooserExt:unapply(FileChooser)
    OpenFileExt:unapply()
    Dispatcher:removeAction(KINDLE_LIBRARY_ACTION)
    kindle_library:takeReturnToLibraryRequest()
    if self.ui and self.ui.file_chooser and self.ui.file_chooser.refreshPath then
        self.ui.file_chooser:refreshPath()
    end
    return true
end

--- Loads plugin settings from persistent storage.
function KindlePlugin:loadSettings()
    self.settings = G_reader_settings:readSetting(self.settings_key) or {}

    -- v0.0.4 and earlier could persist the legacy synthetic URI as KOReader's
    -- HOME. It is not a filesystem path, so repair that setting.
    local home_dir = G_reader_settings:readSetting("home_dir")
    if type(home_dir) == "string" and home_dir:sub(1, 17) == "KINDLE_VIRTUAL://" then
        G_reader_settings:saveSetting("home_dir", Device.home_dir)
    end

    for key, value in pairs(self.default_settings) do
        if self.settings[key] == nil then
            self.settings[key] = value
        end
    end

    -- Migrate earlier dev default (plugins/kindle.koplugin/import) when unused.
    local legacy_import_dir = DataStorage:getFullDataDir() .. "/plugins/kindle.koplugin/import"
    if self.settings.import_dir == legacy_import_dir then
        local lfs = require("libs/libkoreader-lfs")
        if lfs.attributes(legacy_import_dir, "mode") ~= "directory" then
            self.settings.import_dir = self.default_settings.import_dir
        end
    end

    helper_client:setSettings(self.settings)
    library_index:setSettings(self.settings)
    virtual_library:setSettings(self.settings)
    cache_manager:setSettings(self.settings)
    import_manager:setSettings(self.settings)
end

--- Saves plugin settings to persistent storage.
function KindlePlugin:saveSettings()
    G_reader_settings:saveSetting(self.settings_key, self.settings)
end

--- Shows an InfoMessage to the user.
--- @param text string: Message text.
--- @param timeout number|nil: Auto-dismiss timeout in seconds.
function KindlePlugin:showInfo(text, timeout)
    UIManager:show(InfoMessage:new({
        text = text,
        timeout = timeout,
    }))
end

-- ---------------------------------------------------------------------------
-- Menu item builders (extracted methods, matching kobo.koplugin pattern)
-- ---------------------------------------------------------------------------

--- Creates virtual library enable/disable menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createVirtualLibraryToggleMenuItem()
    return {
        text = _("Virtual Library Enabled"),
        checked_func = function()
            return self.settings.enable_virtual_library ~= false
        end,
        callback = function()
            self.settings.enable_virtual_library = self.settings.enable_virtual_library == false
            self:saveSettings()
            UIManager:askForRestart()
        end,
        separator = true,
    }
end

--- Creates virtual library cover path configuration menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createVirtualLibraryCoverMenuItem()
    return {
        text = _("Virtual Library Folder Cover"),
        help_text = _(
            "Select a custom cover image for the virtual library folder. "
                .. "Used by CoverBrowser plugin. "
                .. "If not set, no cover will be shown (falls back to generated covers)."
        ),
        enabled_func = function()
            return self.settings.enable_virtual_library ~= false
        end,
        callback = function()
            local path_chooser = PathChooser:new({
                select_file = true,
                select_directory = false,
                path = self.settings.virtual_library_cover_path ~= "" and util.splitFilePathName(self.settings.virtual_library_cover_path)
                    or Device.home_dir
                    or "/mnt/us",
                onConfirm = function(file_path)
                    self.settings.virtual_library_cover_path = file_path
                    self:saveSettings()
                    self:showInfo(T(_("Cover set to: %1"), file_path), 2)
                end,
            })
            UIManager:show(path_chooser)
        end,
    }
end

--- Creates sync enable/disable menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createSyncToggleMenuItem()
    return {
        text = _("Sync reading state with Kindle"),
        checked_func = function()
            return self.settings.sync_reading_state == true
        end,
        callback = function()
            local enabled = not self.settings.sync_reading_state
            self.settings.sync_reading_state = enabled
            reading_state_sync:setEnabled(enabled)
            self:saveSettings()

            local message
            if enabled then
                message = _("Reading state sync enabled\n\nKOReader and Kindle reading positions will be synced.")
                if self.ui and self.ui.document and getMappedBook(self.ui.document) then
                    message = message
                        .. _(
                            "\n\nFor the current Kindle book, sync will start the next time you open it so this session cannot write back without first reconciling its opening state."
                        )
                end
            else
                message = _("Reading state sync disabled")
            end
            self:showInfo(message, 4)
        end,
        separator = true,
    }
end

--- Creates manual sync menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createManualSyncMenuItem()
    return {
        text = _("Sync all books now"),
        help_text = _("Bulk sync uses persisted book settings. Close the current book first so it cannot race with KOReader's live reading state."),
        enabled_func = function()
            return self.settings.sync_reading_state == true and not (self.ui and self.ui.document)
        end,
        callback = function()
            if not reading_state_sync:isEnabled() then
                self:showInfo(_("Reading progress sync is not enabled."))
                return
            end
            reading_state_sync:syncAllBooksManual()
        end,
        separator = true,
    }
end

--- Creates sync direction choice submenu.
--- @param direction_key string: Settings key ('sync_from_kindle_newer', etc.).
--- @param label string: Menu label (may contain %1 for current direction name).
--- @param help_text string|nil: Help text.
--- @return table: Menu item configuration.
function KindlePlugin:createSyncDirectionChoiceMenu(direction_key, label, help_text)
    return {
        text_func = function()
            return T(label, getNameDirection(self.settings[direction_key]))
        end,
        help_text = help_text,
        sub_item_table = {
            {
                text = _("Always sync"),
                checked_func = function()
                    return self.settings[direction_key] == SYNC_DIRECTION.SILENT
                end,
                callback = function()
                    self.settings[direction_key] = SYNC_DIRECTION.SILENT
                    self:saveSettings()
                end,
            },
            {
                text = _("Ask me"),
                checked_func = function()
                    return self.settings[direction_key] == SYNC_DIRECTION.PROMPT
                end,
                callback = function()
                    self.settings[direction_key] = SYNC_DIRECTION.PROMPT
                    self:saveSettings()
                end,
            },
            {
                text = _("Never"),
                checked_func = function()
                    return self.settings[direction_key] == SYNC_DIRECTION.NEVER
                end,
                callback = function()
                    self.settings[direction_key] = SYNC_DIRECTION.NEVER
                    self:saveSettings()
                end,
            },
        },
    }
end

--- Creates FROM Kindle sync settings submenu.
--- @return table: Menu item configuration.
function KindlePlugin:createFromKindleSyncSettingsMenu()
    return {
        text = _("FROM Kindle sync settings"),
        enabled_func = function()
            return self.settings.enable_sync_from_kindle == true
        end,
        sub_item_table = {
            self:createSyncDirectionChoiceMenu(
                "sync_from_kindle_newer",
                _("Sync to a newer state (%1)"),
                _("What to do when Kindle has newer progress than KOReader.")
            ),
            self:createSyncDirectionChoiceMenu(
                "sync_from_kindle_older",
                _("Sync to an older state (%1)"),
                _("What to do when Kindle has older progress than KOReader.")
            ),
        },
    }
end

--- Creates TO Kindle sync settings submenu.
--- @return table: Menu item configuration.
function KindlePlugin:createToKindleSyncSettingsMenu()
    return {
        text = _("TO Kindle sync settings"),
        enabled_func = function()
            return self.settings.enable_sync_to_kindle == true
        end,
        sub_item_table = {
            self:createSyncDirectionChoiceMenu(
                "sync_to_kindle_newer",
                _("Sync to a newer state (%1)"),
                _("What to do when KOReader has newer progress than Kindle.")
            ),
            self:createSyncDirectionChoiceMenu(
                "sync_to_kindle_older",
                _("Sync to an older state (%1)"),
                _("What to do when KOReader has older progress than Kindle.")
            ),
        },
    }
end

--- Creates sync behavior menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createSyncBehaviorMenuItem()
    return {
        text = _("Sync behavior"),
        enabled_func = function()
            return self.settings.sync_reading_state == true
        end,
        sub_item_table = {
            {
                text = _("Automatic sync on book open and close"),
                checked_func = function()
                    return self.settings.enable_auto_sync == true
                end,
                callback = function()
                    self.settings.enable_auto_sync = not self.settings.enable_auto_sync
                    self:saveSettings()
                end,
                separator = true,
            },
            {
                text = _("Enable sync FROM Kindle TO KOReader"),
                checked_func = function()
                    return self.settings.enable_sync_from_kindle == true
                end,
                callback = function()
                    self.settings.enable_sync_from_kindle = not self.settings.enable_sync_from_kindle
                    self:saveSettings()
                end,
            },
            {
                text = _("Enable sync FROM KOReader TO Kindle"),
                checked_func = function()
                    return self.settings.enable_sync_to_kindle == true
                end,
                callback = function()
                    self.settings.enable_sync_to_kindle = not self.settings.enable_sync_to_kindle
                    self:saveSettings()
                end,
                separator = true,
            },
            self:createFromKindleSyncSettingsMenu(),
            self:createToKindleSyncSettingsMenu(),
        },
        separator = true,
    }
end

--- Creates clear book keys menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createClearKeysMenuItem()
    return {
        text = _("Clear Book Keys"),
        help_text = _("Removes cached book access keys. Required keys will be extracted again when a book is next opened."),
        callback = function()
            local keys_path = cache_manager:getDrmKeysPath()
            local f = io.open(keys_path, "rb")
            if not f then
                self:showInfo(_("No book keys found."), 2)
                return
            end
            f:close()

            UIManager:show(ConfirmBox:new({
                text = _("Clear all cached book keys? Required keys will be extracted again when a book is next opened."),
                ok_text = _("Clear keys"),
                ok_callback = function()
                    local ok, err = os.remove(keys_path)
                    if not ok then
                        self:showInfo(_("Failed to clear book keys:\n") .. (err or _("unknown error")))
                        return
                    end
                    self:showInfo(_("Book keys cleared."), 2)
                end,
            }))
        end,
    }
end

--- Creates clear cache menu item with stats confirmation.
--- @return table: Menu item configuration.
function KindlePlugin:createClearCacheMenuItem()
    return {
        text = _("Clear Kindle Cache"),
        help_text = _(
            "Removes cached converted EPUBs and position metadata. Book access keys are preserved. "
                .. "Books will be re-converted on next access. Close the current book before clearing the cache."
        ),
        enabled_func = function()
            return not (self.ui and self.ui.document)
        end,
        callback = function()
            local stats = cache_manager:getCacheStats()

            if stats.count == 0 then
                self:showInfo(_("Cache is already empty."), 2)
                return
            end

            UIManager:show(ConfirmBox:new({
                text = T(_("Clear %1 cached books (%2)?"), stats.count, util.getFriendlySize(stats.total_size)),
                ok_text = _("Clear cache"),
                ok_callback = function()
                    local ok, err = cache_manager:clearAllCache()
                    if not ok then
                        self:showInfo(_("Failed to clear cache:\n") .. (err or _("unknown error")))
                        return
                    end
                    if self.ui and kindle_library:isBrowsing(self.ui.file_chooser) then
                        self.ui.file_chooser:refreshPath()
                    end
                    self:showInfo(T(_("Cleared %1 books from cache."), stats.count), 3)
                end,
            }))
        end,
    }
end

--- Creates cache directory info menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createCacheInfoMenuItem()
    return {
        text_func = function()
            return T(_("Cache: %1"), self.settings.cache_dir or default_settings.cache_dir)
        end,
        enabled_func = function()
            return false
        end,
        separator = true,
    }
end

--- Creates DRM-free EPUB import submenu (scan, status, folder configuration).
--- @return table: Menu item configuration.
function KindlePlugin:createImportMenuItem()
    return {
        text = _("Import DRM-free EPUBs"),
        help_text = _(
            "Drop DRM-free EPUB files into the import folder to match them to preexisting titles in your Kindle library. "
                .. "You will be prompted to confirm each match before the file is moved."
        ),
        sub_item_table = {
            {
                text = _("Scan Import Folder"),
                help_text = _("Scans the import folder for DRM-free EPUBs and prompts to match and move each book. Close the current book first."),
                enabled_func = function()
                    return not (self.ui and self.ui.document)
                end,
                callback = function()
                    import_manager:ensureImportDir()
                    local books, err = virtual_library:refresh(true)
                    if not books then
                        self:showInfo(_("Failed to scan Kindle library:\n") .. (err or _("unknown error")))
                        return
                    end
                    kindle_library:scanImports(books, {
                        include_skipped = true,
                        show_summary = true,
                    })
                end,
            },
            {
                text = _("Import Folder Status"),
                callback = function()
                    local import_dir = import_manager:getImportDir()
                    local imported_stats = import_manager:getImportedStats()
                    local books = library_index:getBooks(false) or {}
                    local report = import_manager:scanImportFolder(books, { include_skipped = true })
                    local lines = {
                        _("DRM-free EPUB Import Status"),
                        "",
                        T(_("Import folder: %1"), BD.filepath(import_dir)),
                        report.exists and T(_("Pending EPUB files: %1"), report.total_files) or _("Import folder does not exist yet."),
                    }
                    if report.total_files > 0 then
                        table.insert(lines, T(_("  Ready to match: %1"), #report.matches))
                        if #report.unmatched > 0 then
                            table.insert(lines, T(_("  Unmatched: %1"), #report.unmatched))
                        end
                        if #report.ambiguous > 0 then
                            table.insert(lines, T(_("  Ambiguous: %1"), #report.ambiguous))
                        end
                        if #report.drm > 0 then
                            table.insert(lines, T(_("  DRM-protected (rejected): %1"), #report.drm))
                        end
                        if #report.invalid > 0 then
                            table.insert(lines, T(_("  Invalid EPUBs: %1"), #report.invalid))
                        end
                    end
                    table.insert(lines, "")
                    table.insert(lines, T(_("Imported EPUBs: %1 (%2)"), imported_stats.count, util.getFriendlySize(imported_stats.total_size)))
                    self:showInfo(table.concat(lines, "\n"))
                end,
                separator = true,
            },
            {
                text = _("Choose Import Folder"),
                callback = function()
                    local current = import_manager:getImportDir()
                    local parent = util.splitFilePathName(current)
                    local start_path = current
                    local lfs = require("libs/libkoreader-lfs")
                    if lfs.attributes(start_path, "mode") ~= "directory" then
                        if parent and parent ~= "" and lfs.attributes(parent, "mode") == "directory" then
                            start_path = parent
                        else
                            start_path = Device.home_dir or "/mnt/us"
                        end
                    end
                    local path_chooser = PathChooser:new({
                        select_file = false,
                        select_directory = true,
                        path = start_path,
                        onConfirm = function(dir_path)
                            self.settings.import_dir = dir_path
                            import_manager:setSettings(self.settings)
                            self:saveSettings()
                            self:showInfo(T(_("Import folder set to:\n%1"), BD.filepath(dir_path)), 3)
                        end,
                    })
                    UIManager:show(path_chooser)
                end,
            },
            {
                text = _("Reset Import Folder to Default"),
                callback = function()
                    self.settings.import_dir = default_settings.import_dir
                    import_manager:setSettings(self.settings)
                    self:saveSettings()
                    self:showInfo(T(_("Import folder reset to:\n%1"), BD.filepath(self.settings.import_dir)), 3)
                end,
            },
        },
        separator = true,
    }
end

--- Creates about menu item showing library statistics.
--- @return table: Menu item configuration.
function KindlePlugin:createAboutMenuItem()
    return {
        text = _("About Kindle Library"),
        callback = function()
            local books = library_index:getBooks(false)
            local total = books and #books or 0
            local convert_count = 0
            local direct_count = 0
            local blocked_count = 0

            if books then
                for _, book in ipairs(books) do
                    if virtual_library:getImportedEpubPath(book) then
                        direct_count = direct_count + 1
                    elseif book.open_mode == "convert" then
                        convert_count = convert_count + 1
                    elseif book.open_mode == "direct" then
                        direct_count = direct_count + 1
                    elseif book.open_mode == "blocked" then
                        blocked_count = blocked_count + 1
                    end
                end
            end

            local cache_stats = cache_manager:getCacheStats()
            local imported_stats = import_manager:getImportedStats()

            local msg = string.format(
                _([[Kindle Virtual Library

Total books: %d
  Convertible: %d
  Direct open: %d
  Blocked: %d

Cached EPUBs: %d (%s)
Imported EPUBs: %d (%s)
Cache: %s
Import folder: %s]]),
                total,
                convert_count,
                direct_count,
                blocked_count,
                cache_stats.count,
                util.getFriendlySize(cache_stats.total_size),
                imported_stats.count,
                util.getFriendlySize(imported_stats.total_size),
                self.settings.cache_dir or default_settings.cache_dir,
                import_manager:getImportDir()
            )

            UIManager:show(InfoMessage:new({ text = msg }))
        end,
    }
end

--- Creates refresh library menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createRefreshLibraryMenuItem()
    return {
        text = _("Refresh Kindle Index"),
        enabled_func = function()
            return self.settings.enable_virtual_library ~= false
        end,
        callback = function()
            local books, err = virtual_library:refresh(true)
            if not books then
                self:showInfo(_("Failed to refresh Kindle library:\n") .. (err or _("unknown error")))
                return
            end
            if self.ui and kindle_library:isBrowsing(self.ui.file_chooser) then
                self.ui.file_chooser:refreshPath()
            end
            local prompted = false
            if #books > 0 and not (self.ui and self.ui.document) then
                local report = kindle_library:scanImports(books, {
                    include_skipped = false,
                    show_summary = false,
                })
                prompted = report ~= nil and #(report.matches or {}) > 0
            end
            if not prompted then
                self:showInfo(_("Kindle library refreshed."), 2)
            end
        end,
    }
end

--- Creates browse virtual library menu item.
--- @return table: Menu item configuration.
function KindlePlugin:createBrowseLibraryMenuItem()
    return {
        text = _("Browse Kindle Library"),
        enabled_func = function()
            return self.settings.enable_virtual_library ~= false
        end,
        callback = function()
            self:onShowKindleLibrary()
        end,
    }
end

-- ---------------------------------------------------------------------------
-- Main menu registration
-- ---------------------------------------------------------------------------

--- Adds plugin menu items to the main menu (file manager and reader).
--- Settings and sync controls stay reachable while a book is open;
--- browsing exits the book through the dispatcher handler so it works
--- from either context.
--- @param menu_items table: Main menu items table to populate.
function KindlePlugin:addToMainMenu(menu_items)
    local sub_item_table = {
        self:createBrowseLibraryMenuItem(),
        self:createRefreshLibraryMenuItem(),
        self:createClearKeysMenuItem(),
        self:createClearCacheMenuItem(),
        self:createVirtualLibraryToggleMenuItem(),
        self:createVirtualLibraryCoverMenuItem(),
        self:createSyncToggleMenuItem(),
        self:createManualSyncMenuItem(),
        self:createSyncBehaviorMenuItem(),
        self:createCacheInfoMenuItem(),
        self:createImportMenuItem(),
        self:createAboutMenuItem(),
    }

    menu_items.kindle_plugin = {
        text = _("Kindle Library"),
        sorting_hint = "search",
        separator = true,
        sub_item_table = sub_item_table,
    }
end

--- Called when settings need to be flushed.
function KindlePlugin:onFlushSettings()
    self:saveSettings()
end

if Device.isKindle ~= nil and Device:isKindle() == false then
    logger.info("KindlePlugin: running on a non-Kindle device")
end

return KindlePlugin
