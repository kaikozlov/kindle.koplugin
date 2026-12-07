local BD = require("ui/bidi")
local BookList = require("ui/widget/booklist")
local ConfirmBox = require("ui/widget/confirmbox")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local KindleLibrary = {}
KindleLibrary.__index = KindleLibrary

function KindleLibrary:new(virtual_library, cache_manager, import_manager)
    return setmetatable({
        virtual_library = virtual_library,
        cache_manager = cache_manager,
        import_manager = import_manager,
        ui = nil,
        browsing = false,
        return_to_library_request = nil,
    }, self)
end

function KindleLibrary:setUI(ui)
    if self.ui ~= ui then
        self:leave()
        self.ui = ui
    end
end

function KindleLibrary:requestReturnToLibrary(origin_path)
    self.return_to_library_request = {
        origin_path = origin_path,
    }
end

function KindleLibrary:takeReturnToLibraryRequest()
    local request = self.return_to_library_request
    self.return_to_library_request = nil
    return request
end

local function showInfo(text, timeout)
    UIManager:show(InfoMessage:new({ text = text, timeout = timeout or 4 }))
end

function KindleLibrary:isBrowsing(file_chooser)
    return self.browsing
        and file_chooser
        and file_chooser.name == "filemanager"
        and file_chooser.ui == self.ui
        and file_chooser.path == self.origin_path
end

-- Stop supplying catalog rows without repainting a FileManager being torn down.
function KindleLibrary:leave()
    self.browsing = false
    self.origin_path = nil
    self.book_count = nil
end

function KindleLibrary:close()
    local was_browsing = self.browsing
    self:leave()
    if was_browsing and self.ui and self.ui.file_chooser then
        self.ui.file_chooser:refreshPath()
        self.ui:updateTitleBarPath()
    end
end

function KindleLibrary:updateTitle(file_chooser)
    if self:isBrowsing(file_chooser) then
        self.ui.title_bar:setSubTitle(T(_("Kindle Library (%1)"), self.book_count or 0))
    end
end

function KindleLibrary:buildEntries(file_chooser, force)
    local files, err, unavailable = self.virtual_library:getBookEntries(file_chooser, force)
    if not files then
        showInfo(_("Failed to build Kindle library:\n") .. (err or _("unknown error")))
        return nil
    end
    -- Keep native collation and item construction, but do not claim that this
    -- catalog is the filesystem contents of FileChooser.path.
    local entries = file_chooser:genItemTable({}, files)
    for _, item in ipairs(unavailable) do
        entries[#entries + 1] = item
    end
    self.book_count = #entries
    table.insert(entries, 1, {
        text = _("Back to file browser"),
        path = self.origin_path,
        is_go_up = true,
        is_kindle_library_return = true,
    })
    return entries
end

local function invalidateBrowserMetadata()
    BookList.book_info_cache = {}
    UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
    UIManager:broadcastEvent(Event:new("InvalidateMetadataCache"))
end

function KindleLibrary:scanImports(books, opts)
    if not self.import_manager then
        return nil
    end
    opts = opts or {}
    if opts.include_skipped and self.import_manager.ensureImportedCacheMetadata then
        local backfilled = self.import_manager:ensureImportedCacheMetadata(books)
        if backfilled and backfilled > 0 then
            invalidateBrowserMetadata()
        end
    end
    local report = self.import_manager:scanImportFolder(books, {
        include_skipped = opts.include_skipped == true,
    })
    self.import_manager:promptForMatches(report, {
        show_summary = opts.show_summary == true,
        on_imported = function(match, dst_path)
            if self.virtual_library and self.virtual_library.books_by_real_path and match.book then
                self.virtual_library.books_by_real_path[dst_path] = match.book
            end
        end,
        on_complete = function(summary)
            if (summary.imported or 0) > 0 then
                invalidateBrowserMetadata()
                if self.ui and self:isBrowsing(self.ui.file_chooser) then
                    self.ui.file_chooser:refreshPath()
                end
            end
        end,
    })
    return report
end

function KindleLibrary:show(ui, force)
    self:setUI(ui or self.ui)
    local file_chooser = self.ui and self.ui.file_chooser
    if not file_chooser then
        return false
    end

    local books, err = self.virtual_library:refresh(force ~= false)
    if not books then
        showInfo(_("Failed to build Kindle library:\n") .. (err or _("unknown error")))
        return false
    end
    if #books == 0 then
        showInfo(_("No Kindle books were found in the Kindle content catalog."))
        return false
    end

    self.origin_path = file_chooser.path
    self.browsing = true
    file_chooser:refreshPath()
    if self.browsing and self.import_manager then
        UIManager:nextTick(function()
            if self.browsing and self.import_manager then
                self:scanImports(books, {
                    include_skipped = false,
                    show_summary = false,
                })
            end
        end)
    end
    return self.browsing
end

function KindleLibrary:openItem(item)
    local book = item and self.virtual_library:getBook(item.kindle_book_id)
    if not book then
        showInfo(_("Book entry is no longer available."))
        return true
    end

    local imported_path = self.virtual_library.getImportedEpubPath and self.virtual_library:getImportedEpubPath(book) or nil
    if imported_path then
        logger.info("KindlePlugin: requesting native open for imported EPUB:", imported_path)
        filemanagerutil.openFile(self.ui, imported_path, function()
            if self.browsing then
                self:requestReturnToLibrary(self.origin_path)
                self:leave()
            end
        end)
        return true
    end

    if book.open_mode == "blocked" then
        showInfo(self.virtual_library:getBlockedReasonText(book))
        return true
    end

    if not book.source_path or item.kindle_unavailable then
        showInfo(self.virtual_library:getBlockedReasonText({ block_reason = "missing_source" }))
        return true
    end

    -- Request the real Kindle source path. open_file_ext resolves convertible
    -- books to their real cached EPUB only after KOReader's optional open
    -- confirmation has been accepted.
    logger.info("KindlePlugin: requesting native open for:", book.source_path)
    filemanagerutil.openFile(self.ui, book.source_path, function()
        -- Confirmation and preparation have succeeded. A cancelled or failed
        -- open must leave the catalog visible and must not schedule a return.
        if self.browsing then
            self:requestReturnToLibrary(self.origin_path)
            self:leave()
        end
    end)
    return true
end

function KindleLibrary:showBookInfo(book)
    if not book then
        return true
    end
    local details = BD.auto(book.display_name or book.title or book.id)
    local imported_path = self.virtual_library.getImportedEpubPath and self.virtual_library:getImportedEpubPath(book) or nil
    if imported_path then
        details = details .. "\n\n" .. _("Imported DRM-free EPUB:") .. "\n" .. BD.filepath(imported_path)
        local meta = self.import_manager and self.import_manager.getImportedMetadata and self.import_manager:getImportedMetadata(book) or nil
        if meta and meta.original_filename then
            details = details .. "\n" .. T(_("Original file: %1"), BD.filename(meta.original_filename))
        end
    end
    details = details .. "\n\n" .. (book.source_path and BD.filepath(book.source_path) or _("Cloud-only Kindle entry"))
    if book.open_mode == "blocked" and not imported_path then
        details = details .. "\n\n" .. self.virtual_library:getBlockedReasonText(book)
    end
    showInfo(details)
    return true
end

function KindleLibrary:fileDialogButtons(file, is_file)
    local book = is_file and self.virtual_library:getBook(file)
    if not book then
        return nil
    end
    local file_chooser = self.ui.file_chooser
    local function closeDialog()
        UIManager:close(file_chooser.file_dialog)
    end
    local imported_path = self.virtual_library.getImportedEpubPath and self.virtual_library:getImportedEpubPath(book) or nil
    local buttons = {
        {
            text = _("Kindle information"),
            callback = function()
                closeDialog()
                self:showBookInfo(book)
            end,
        },
        {
            text = _("Clear Kindle cache"),
            enabled = book.open_mode ~= "direct" and not imported_path,
            callback = function()
                closeDialog()
                local ok, err = self.cache_manager:clearBookCache(book)
                if not ok then
                    showInfo(_("Failed to clear cache:\n") .. (err or _("unknown error")))
                    return
                end
                file_chooser:refreshPath()
            end,
        },
        {
            text = _("Refresh Kindle library"),
            callback = function()
                closeDialog()
                self:show(self.ui, true)
            end,
        },
    }
    if imported_path and self.import_manager then
        table.insert(buttons, {
            text = _("Remove imported EPUB"),
            callback = function()
                closeDialog()
                UIManager:show(ConfirmBox:new({
                    text = T(_("Remove the imported DRM-free EPUB for %1?"), BD.auto(book.display_name or book.title or book.id)),
                    ok_text = _("Remove"),
                    ok_callback = function()
                        local ok, err = self.import_manager:removeImportedEpub(book)
                        if not ok then
                            showInfo(_("Failed to remove imported EPUB:\n") .. (err or _("unknown error")))
                            return
                        end
                        invalidateBrowserMetadata()
                        file_chooser:refreshPath()
                    end,
                }))
            end,
        })
    end
    return buttons
end

return KindleLibrary
