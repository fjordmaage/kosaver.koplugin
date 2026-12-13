--[[--
KOSaver: better sleep-screen image rotation.

KOReader's stock "random image" screensaver reseeds the random generator
with os.time() on every pick, which has one-second resolution — quick
suspend/wake cycles and similar timestamps produce the repetitive,
"doesn't feel random" patterns. KOSaver replaces just the pick:

- a weighted shuffle with a cooldown window, so images don't repeat
  until a good part of the collection has been shown;
- star ratings per image: more stars = shown more often (stars both
  raise the draw weight and let the image come back around sooner);
  unstarred images still appear, just less often than starred ones;
- a quick "star the last sleep image" action, so right after waking the
  device you can bump the image you just liked from the menu (or bind
  it to a gesture);
- images can be hidden from the rotation without deleting the files.

Everything else (the screensaver folder, covers, messages, fallbacks)
stays KOReader's own: the plugin only swaps which file the "random
image" mode shows.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local DocumentRegistry = require("document/documentregistry")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local Screensaver = require("ui/screensaver")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = ffiUtil.template

local Picker = require("picker")

local VARIETY_COOLDOWN = {
    low = 0.25,
    medium = 0.5,
    high = 0.75,
}
local HISTORY_MAX = 256

-- Module-local state shared by all plugin instances (reader & file manager)
-- and by the Screensaver hook, which runs without a plugin instance.
local state
local function getState()
    if not state then
        state = LuaSettings:open(DataStorage:getSettingsDir() .. "/kosaver.lua")
    end
    return state
end

local rng_seeded = false
local function seedOnce()
    if not rng_seeded then
        rng_seeded = true
        -- One good seed per KOReader run; never reseeded afterwards, so
        -- consecutive picks come from one healthy random stream (the stock
        -- picker reseeds with os.time() on every pick, which is where the
        -- repetitive patterns come from).
        math.randomseed(os.time() + (os.clock() * 100000) % 100000)
        math.random(); math.random(); math.random() -- warm up
    end
end

-- Keys: stars/history entries are stored relative to the screensaver
-- folder when possible, so ratings survive the folder moving.
local function toKey(dir, path)
    if dir and dir ~= "" and path:sub(1, #dir) == dir then
        local rel = path:sub(#dir + 1):gsub("^/+", "")
        if rel ~= "" then
            return rel
        end
    end
    return path
end

local function toPath(dir, key)
    if key:sub(1, 1) == "/" then
        return key
    end
    return (dir or ""):gsub("/+$", "") .. "/" .. key
end

local function getScreensaverDir(prefix)
    return (prefix and prefix ~= "" and G_reader_settings:readSetting(prefix .. "screensaver_dir"))
        or G_reader_settings:readSetting("screensaver_dir")
end

-- Same filter and cap as KOReader's own screensaver scan.
local function listImages(dir)
    local files = {}
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then
        return files
    end
    local max_files = G_reader_settings:readSetting("screensaver_max_files") or 256
    util.findFiles(dir, function(path)
        if not util.stringStartsWith(ffiUtil.basename(path), "._")
            and DocumentRegistry:isImageFile(path) then
            files[#files + 1] = path
        end
    end, false, max_files)
    table.sort(files)
    return files
end

local function getCooldown()
    local variety = getState():readSetting("variety") or "medium"
    return VARIETY_COOLDOWN[variety] or VARIETY_COOLDOWN.medium
end

--- The heart of the plugin: pick the image for the next sleep screen,
--- record it as shown, and hand its path to the screensaver.
local function pickNext(prefix)
    local s = getState()
    if not s:nilOrTrue("enabled") then
        return -- plugin disabled: keep KOReader's own pick
    end
    local dir = getScreensaverDir(prefix)
    local paths = listImages(dir)
    if #paths == 0 then
        return
    end
    local keys = {}
    for i, p in ipairs(paths) do
        keys[i] = toKey(dir, p)
    end
    seedOnce()
    local chosen = Picker.pick(keys, {
        stars = s:readSetting("stars") or {},
        banned = s:readSetting("banned") or {},
        history = s:readSetting("history") or {},
        cooldown = getCooldown(),
        rng = math.random,
    })
    if not chosen then
        return
    end
    local history = s:readSetting("history") or {}
    Picker.pushHistory(history, chosen, HISTORY_MAX)
    s:saveSetting("history", history)
    s:saveSetting("last_shown", chosen)
    s:flush()
    return toPath(dir, chosen)
end

-- Hook: let KOReader's setup run (folder resolution, cover fallbacks,
-- poweroff/reboot prefixes, ...), then swap in our pick whenever it
-- landed in "random_image" mode.
local function ensurePatched()
    if Screensaver._kosaver_orig_setup then
        return
    end
    Screensaver._kosaver_orig_setup = Screensaver.setup
    Screensaver.setup = function(ss, ...)
        ss._kosaver_orig_setup(ss, ...)
        if ss.screensaver_type == "random_image" then
            local ok, picked = pcall(pickNext, ss.prefix)
            if ok and picked then
                ss.image_file = picked
            elseif not ok then
                logger.warn("KOSaver: pick failed:", picked)
            end
        end
    end
end

local KoSaver = WidgetContainer:extend{
    name = "kosaver",
    is_doc_only = false,
}

function KoSaver:onDispatcherRegisterActions()
    Dispatcher:registerAction("kosaver_star_last", {
        category = "none",
        event = "KoSaverStarLast",
        title = _("Star last sleep image (KOSaver)"),
        general = true,
    })
end

function KoSaver:init()
    ensurePatched()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

-- Stars ------------------------------------------------------------------------

function KoSaver:getStarCount(key)
    local stars = getState():readSetting("stars") or {}
    return stars[key] or 0
end

function KoSaver:addStars(key, delta)
    local s = getState()
    local stars = s:readSetting("stars") or {}
    local n = math.max(0, (stars[key] or 0) + delta)
    stars[key] = n > 0 and n or nil
    s:saveSetting("stars", stars)
    s:flush()
    return n
end

function KoSaver:setBanned(key, banned)
    local s = getState()
    local tbl = s:readSetting("banned") or {}
    tbl[key] = banned or nil
    s:saveSetting("banned", tbl)
    s:flush()
end

function KoSaver:isBanned(key)
    local tbl = getState():readSetting("banned") or {}
    return tbl[key] == true
end

function KoSaver:onKoSaverStarLast()
    local key = getState():readSetting("last_shown")
    if not key then
        UIManager:show(InfoMessage:new{
            text = _("KOSaver: no sleep image has been shown yet."),
            timeout = 2,
        })
        return true
    end
    local n = self:addStars(key, 1)
    UIManager:show(InfoMessage:new{
        text = T(_("★ %1\nnow %2 star(s) — shown more often"), ffiUtil.basename(key), n),
        timeout = 2,
    })
    return true
end

-- Manager UI ---------------------------------------------------------------------

local function starLabel(n, banned)
    if banned then
        return "✕"
    end
    if n == 0 then
        return "—"
    elseif n <= 5 then
        return ("★"):rep(n)
    else
        return "★×" .. n
    end
end

function KoSaver:buildManagerItems(dir, on_change)
    local items = {}
    for _i, path in ipairs(listImages(dir)) do
        local key = toKey(dir, path)
        local n = self:getStarCount(key)
        local banned = self:isBanned(key)
        table.insert(items, {
            text = starLabel(n, banned) .. "  " .. key,
            dim = banned,
            callback = function()
                self:showImageDialog(dir, key, path, on_change)
            end,
        })
    end
    return items
end

function KoSaver:showImageDialog(dir, key, path, on_change)
    local n = self:getStarCount(key)
    local banned = self:isBanned(key)
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("%1\n%2 star(s)%3"), ffiUtil.basename(key), n,
            banned and " — " .. _("hidden from rotation") or ""),
        title_align = "center",
        buttons = {
            {
                {
                    text = _("+1 ★"),
                    callback = function()
                        UIManager:close(dialog)
                        self:addStars(key, 1)
                        on_change()
                    end,
                },
                {
                    text = _("−1 ★"),
                    enabled = n > 0,
                    callback = function()
                        UIManager:close(dialog)
                        self:addStars(key, -1)
                        on_change()
                    end,
                },
            },
            {
                {
                    text = _("Preview"),
                    callback = function()
                        local ImageViewer = require("ui/widget/imageviewer")
                        UIManager:show(ImageViewer:new{
                            file = path,
                            fullscreen = true,
                            with_title_bar = false,
                        })
                    end,
                },
                {
                    text = banned and _("Show in rotation again") or _("Hide from rotation"),
                    callback = function()
                        UIManager:close(dialog)
                        self:setBanned(key, not banned)
                        on_change()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function KoSaver:showManager()
    local dir = getScreensaverDir()
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then
        UIManager:show(InfoMessage:new{
            text = _("No screensaver folder is set.\n\nSet one first: Settings → Screen → Sleep screen → Wallpaper → Random image from folder."),
        })
        return
    end
    local Menu = require("ui/widget/menu")
    local menu
    local function refresh()
        menu:switchItemTable(nil, self:buildManagerItems(dir, refresh))
    end
    menu = Menu:new{
        title = _("KOSaver: sleep images"),
        subtitle = dir,
        item_table = self:buildManagerItems(dir, refresh),
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
    }
    UIManager:show(menu)
end

-- Main menu ------------------------------------------------------------------------

function KoSaver:addToMainMenu(menu_items)
    menu_items.kosaver = {
        text = _("KOSaver: sleep image rotation"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text_func = function()
                    local key = getState():readSetting("last_shown")
                    if not key then
                        return _("Star last sleep image")
                    end
                    return T(_("Star last sleep image: %1 (%2★)"),
                        ffiUtil.basename(key), self:getStarCount(key))
                end,
                enabled_func = function()
                    return getState():readSetting("last_shown") ~= nil
                end,
                keep_menu_open = true,
                callback = function()
                    self:onKoSaverStarLast()
                end,
                separator = true,
            },
            {
                text = _("Weighted rotation (KOSaver picks the image)"),
                checked_func = function()
                    return getState():nilOrTrue("enabled")
                end,
                callback = function()
                    local s = getState()
                    s:saveSetting("enabled", not s:nilOrTrue("enabled"))
                    s:flush()
                end,
            },
            {
                text = _("Variety"),
                sub_item_table = {
                    {
                        text = _("Low — favorites return quickly"),
                        checked_func = function()
                            return (getState():readSetting("variety") or "medium") == "low"
                        end,
                        callback = function()
                            local s = getState()
                            s:saveSetting("variety", "low")
                            s:flush()
                        end,
                    },
                    {
                        text = _("Medium (default)"),
                        checked_func = function()
                            return (getState():readSetting("variety") or "medium") == "medium"
                        end,
                        callback = function()
                            local s = getState()
                            s:saveSetting("variety", "medium")
                            s:flush()
                        end,
                    },
                    {
                        text = _("High — longest wait before a repeat"),
                        checked_func = function()
                            return (getState():readSetting("variety") or "medium") == "high"
                        end,
                        callback = function()
                            local s = getState()
                            s:saveSetting("variety", "high")
                            s:flush()
                        end,
                    },
                },
            },
            {
                text = _("Manage images (stars, preview, hide)"),
                callback = function()
                    self:showManager()
                end,
                separator = true,
            },
            {
                text_func = function()
                    if G_reader_settings:readSetting("screensaver_type") == "random_image" then
                        return _("Help")
                    end
                    return _("Help (⚠ sleep screen is not set to random image)")
                end,
                keep_menu_open = true,
                callback = function()
                    local extra = ""
                    if G_reader_settings:readSetting("screensaver_type") ~= "random_image" then
                        extra = "\n\n" .. _("⚠ KOReader's sleep screen is currently not set to \"random image\", so KOSaver is idle. Enable it under: Settings → Screen → Sleep screen → Wallpaper → Random image from folder.")
                    end
                    UIManager:show(InfoMessage:new{
                        text = _([[KOSaver improves the "random image" sleep screen:

• No repetitive patterns: images don't repeat until a good part of your collection has been shown, and never twice in a row.

• Stars: give an image stars and it is shown more often (and comes back around sooner). Unstarred images still appear, just less often. The quickest way to rate: right after waking the device, open the menu and tap "Star last sleep image".

• Manage images: preview, adjust stars, or hide an image from the rotation without deleting the file.

A gesture can be bound to the star action via Gesture manager → General → "Star last sleep image (KOSaver)".]]) .. extra,
                    })
                end,
            },
        },
    }
end

return KoSaver
