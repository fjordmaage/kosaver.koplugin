--[[--
KOSaver: better sleep-screen image rotation.

KOReader's stock "random image" screensaver reseeds the random generator
with os.time() on every pick, which has one-second resolution — quick
suspend/wake cycles produce the repetitive, "doesn't feel random"
patterns. KOSaver replaces just the pick:

- a weighted shuffle with a cooldown window (picker.lua);
- star ratings per image: more stars = shown more often and back sooner;
- a new-image boost, so fresh wallpapers show up quickly;
- collections (multiple folders) with optional time/day/month schedules;
- e-ink optimization: contrast-stretched, screen-sized crop variants of
  an image, with only one variant per image in the shuffle at a time;
- an import scanner that finds newly received images on the device;
- statistics, ratings export/import, and a gesture-bindable quick panel.

Everything else (cover mode, messages, fallbacks) stays KOReader's own:
the plugin only swaps which file the "random image" mode shows.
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
local Sched = require("sched")
local Variants = require("variants")

local DEFAULT_COLLECTION = "Default"
local HISTORY_MAX = 256
local VARIETY_COOLDOWN = {
    low = 0.25,
    medium = 0.5,
    high = 0.75,
}

-- Module-local state shared by all plugin instances (reader & file
-- manager) and by the Screensaver hook, which runs without an instance.
local state

local function migrate(s)
    local schema = s:readSetting("schema") or 1
    if schema < 2 then
        -- v1 keys were extension-bearing paths relative to the
        -- screensaver dir; v2 keys are "<collection>::<base>" group keys.
        local function newKey(old)
            return DEFAULT_COLLECTION .. "::" .. (Variants.parse(old))
        end
        for _k, name in ipairs({ "stars", "banned", "shown_count" }) do
            local old = s:readSetting(name)
            if old then
                local new = {}
                for k, v in pairs(old) do
                    new[k:find("::", 1, true) and k or newKey(k)] = v
                end
                s:saveSetting(name, new)
            end
        end
        local hist = s:readSetting("history")
        if hist then
            for i, k in ipairs(hist) do
                if not k:find("::", 1, true) then
                    hist[i] = newKey(k)
                end
            end
            s:saveSetting("history", hist)
        end
        local last = s:readSetting("last_shown")
        if last and not last:find("::", 1, true) then
            s:saveSetting("last_shown", newKey(last))
        end
        s:saveSetting("schema", 2)
        s:flush()
    end
end

local function getState()
    if not state then
        state = LuaSettings:open(DataStorage:getSettingsDir() .. "/kosaver.lua")
        migrate(state)
    end
    return state
end

local function setSetting(key, value)
    local s = getState()
    s:saveSetting(key, value)
    s:flush()
end

local rng_seeded = false
local function seedOnce()
    if not rng_seeded then
        rng_seeded = true
        -- One good seed per KOReader run; never reseeded afterwards, so
        -- consecutive picks come from one healthy random stream (the
        -- stock picker reseeds with os.time() on every pick, which is
        -- where the repetitive patterns come from).
        math.randomseed(os.time() + (os.clock() * 100000) % 100000)
        math.random(); math.random(); math.random() -- warm up
    end
end

local function getScreensaverDir(prefix)
    return (prefix and prefix ~= "" and G_reader_settings:readSetting(prefix .. "screensaver_dir"))
        or G_reader_settings:readSetting("screensaver_dir")
end

-- Same filter and cap as KOReader's own screensaver scan.
local function listImagesIn(dir)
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

-- Collections -----------------------------------------------------------------

local function getCollections()
    local colls = getState():readSetting("collections")
    if not colls or #colls == 0 then
        -- The implicit default follows KOReader's own screensaver folder.
        colls = { { name = DEFAULT_COLLECTION } }
    end
    return colls
end

local function saveCollections(colls)
    setSetting("collections", colls)
end

local function resolveDir(coll, prefix)
    local dir = coll.dir or getScreensaverDir(prefix)
    if dir then
        dir = dir:gsub("/+$", "")
    end
    return dir
end

local function activeCollection()
    local colls = getCollections()
    local name = getState():readSetting("active_collection")
    for _k, c in ipairs(colls) do
        if c.name == name then
            return c
        end
    end
    return colls[1]
end

--- Collections to draw the next image from.
local function pickColls()
    local colls = getCollections()
    if getState():isTrue("use_schedules") then
        local now = Sched.nowTable()
        local matching = {}
        for _k, c in ipairs(colls) do
            if Sched.matches(c.schedule, now) then
                matching[#matching + 1] = c
            end
        end
        if #matching > 0 then
            return matching
        end
    end
    return { activeCollection() }
end

-- Groups ------------------------------------------------------------------------
-- A group is one image plus its processed variants; stars, history and
-- bans are kept per group, and exactly one file per group is "active".

local function scanGroups(colls, prefix)
    local s = getState()
    local active_variant = s:readSetting("active_variant") or {}
    local order, map = {}, {}
    for _k, coll in ipairs(colls) do
        local dir = resolveDir(coll, prefix)
        if dir then
            for _j, path in ipairs(listImagesIn(dir)) do
                local rel = path:sub(#dir + 2)
                local base, v = Variants.parse(rel)
                local key = coll.name .. "::" .. base
                local g = map[key]
                if not g then
                    g = { key = key, coll = coll, dir = dir, base = base, variants = {} }
                    map[key] = g
                    order[#order + 1] = g
                end
                local mtime = lfs.attributes(path, "modification") or 0
                if not g.mtime or mtime > g.mtime then
                    g.mtime = mtime
                end
                if v then
                    g.variants[#g.variants + 1] = { v = v, path = path, rel = rel }
                else
                    g.original = { path = path, rel = rel }
                end
            end
        end
    end
    for _k, g in ipairs(order) do
        table.sort(g.variants, function(a, b) return a.v < b.v end)
        local want = active_variant[g.key]
        local chosen
        if want == "original" then
            chosen = g.original
        elseif want then
            for _j, vv in ipairs(g.variants) do
                if vv.rel == want then
                    chosen = vv
                    break
                end
            end
        end
        -- Default: the newest variant if any (you optimized it to be
        -- shown), otherwise the original.
        g.active = chosen or g.variants[#g.variants] or g.original
    end
    return order, map
end

--- Record when each group was first seen (for the new-image boost).
-- On the very first scan everything is marked "not new" (0), so a fresh
-- install doesn't boost the whole collection at once.
local function noteFirstSeen(order)
    local s = getState()
    local fs = s:readSetting("first_seen")
    local changed = false
    if not fs then
        fs = {}
        for _k, g in ipairs(order) do
            fs[g.key] = 0
        end
        changed = true
    else
        local now = os.time()
        for _k, g in ipairs(order) do
            if not fs[g.key] then
                fs[g.key] = now
                changed = true
            end
        end
    end
    if changed then
        s:saveSetting("first_seen", fs)
        s:flush()
    end
    return fs
end

local function getBoost()
    local s = getState()
    return {
        enabled = s:nilOrTrue("boost_enabled"),
        days = s:readSetting("boost_days") or 14,
        stars = s:readSetting("boost_stars") or 2,
    }
end

local function getCooldown()
    local variety = getState():readSetting("variety") or "medium"
    return VARIETY_COOLDOWN[variety] or VARIETY_COOLDOWN.medium
end

local function displayName(key)
    local base = key:match("::(.*)$") or key
    return base:match("([^/]+)$") or base
end

-- The pick --------------------------------------------------------------------

--- Choose the image for the next sleep screen, record it as shown, and
--- hand its path to the screensaver.
local function pickNext(prefix)
    local s = getState()
    if not s:nilOrTrue("enabled") then
        return -- plugin disabled: keep KOReader's own pick
    end
    local order, map = scanGroups(pickColls(), prefix)
    if #order == 0 then
        return
    end
    local first_seen = noteFirstSeen(order)
    local boost = getBoost()
    local base_stars = s:readSetting("stars") or {}
    local now = os.time()
    local keys, eff_stars = {}, {}
    for i, g in ipairs(order) do
        keys[i] = g.key
        eff_stars[g.key] = Picker.effectiveStars(base_stars[g.key], first_seen[g.key], now, boost)
    end
    seedOnce()
    local chosen = Picker.pick(keys, {
        stars = eff_stars,
        banned = s:readSetting("banned") or {},
        history = s:readSetting("history") or {},
        cooldown = getCooldown(),
        rng = math.random,
    })
    local g = chosen and map[chosen]
    if not g or not g.active then
        return
    end
    local history = s:readSetting("history") or {}
    Picker.pushHistory(history, chosen, HISTORY_MAX)
    s:saveSetting("history", history)
    s:saveSetting("last_shown", chosen)
    local counts = s:readSetting("shown_count") or {}
    counts[chosen] = (counts[chosen] or 0) + 1
    s:saveSetting("shown_count", counts)
    s:saveSetting("total_shown", (s:readSetting("total_shown") or 0) + 1)
    s:flush()
    return g.active.path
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

-- Small helpers ------------------------------------------------------------------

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

local function previewImage(path)
    local ImageViewer = require("ui/widget/imageviewer")
    UIManager:show(ImageViewer:new{
        file = path,
        fullscreen = true,
        with_title_bar = false,
    })
end

local function copyFile(src, dst)
    local fin = io.open(src, "rb")
    if not fin then
        return nil, "cannot read " .. src
    end
    local fout = io.open(dst, "wb")
    if not fout then
        fin:close()
        return nil, "cannot write " .. dst
    end
    while true do
        local chunk = fin:read(65536)
        if not chunk then
            break
        end
        fout:write(chunk)
    end
    fin:close()
    fout:close()
    return true
end

local function minToStr(min)
    return string.format("%02d:%02d", math.floor(min / 60), min % 60)
end

-- The plugin ----------------------------------------------------------------------

local KoSaver = WidgetContainer:extend{
    name = "kosaver",
    is_doc_only = false,
}

function KoSaver:onDispatcherRegisterActions()
    local actions = {
        { "kosaver_star_last", "KoSaverStarLast", _("Star last sleep image (KOSaver)") },
        { "kosaver_ban_last", "KoSaverBanLast", _("Hide last sleep image (KOSaver)") },
        { "kosaver_quick_panel", "KoSaverQuickPanel", _("KOSaver quick panel") },
        { "kosaver_history", "KoSaverHistory", _("Recent sleep images (KOSaver)") },
        { "kosaver_manager", "KoSaverManager", _("Manage sleep images (KOSaver)") },
        { "kosaver_next_collection", "KoSaverNextCollection", _("Next sleep image collection (KOSaver)") },
    }
    for _k, a in ipairs(actions) do
        Dispatcher:registerAction(a[1], {
            category = "none",
            event = a[2],
            title = a[3],
            general = true,
        })
    end
end

function KoSaver:init()
    ensurePatched()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

-- Stars, bans ---------------------------------------------------------------------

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

function KoSaver:isBanned(key)
    local tbl = getState():readSetting("banned") or {}
    return tbl[key] == true
end

function KoSaver:setBanned(key, banned)
    local s = getState()
    local tbl = s:readSetting("banned") or {}
    tbl[key] = banned or nil
    s:saveSetting("banned", tbl)
    s:flush()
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
        text = T(_("★ %1\nnow %2 star(s) — shown more often"), displayName(key), n),
        timeout = 2,
    })
    return true
end

function KoSaver:onKoSaverBanLast()
    local key = getState():readSetting("last_shown")
    if not key then
        UIManager:show(InfoMessage:new{
            text = _("KOSaver: no sleep image has been shown yet."),
            timeout = 2,
        })
        return true
    end
    self:setBanned(key, true)
    UIManager:show(InfoMessage:new{
        text = T(_("✕ %1\nhidden from rotation — undo under Manage images"), displayName(key)),
        timeout = 3,
    })
    return true
end

function KoSaver:onKoSaverNextCollection()
    local colls = getCollections()
    if #colls < 2 then
        UIManager:show(InfoMessage:new{
            text = _("Only one collection is set up."),
            timeout = 2,
        })
        return true
    end
    local current = activeCollection()
    local idx = 1
    for i, c in ipairs(colls) do
        if c.name == current.name then
            idx = i
            break
        end
    end
    local next_coll = colls[idx % #colls + 1]
    setSetting("active_collection", next_coll.name)
    UIManager:show(InfoMessage:new{
        text = T(_("Sleep images now from: %1"), next_coll.name),
        timeout = 2,
    })
    return true
end

-- Quick panel ---------------------------------------------------------------------

function KoSaver:onKoSaverQuickPanel()
    local s = getState()
    local last = s:readSetting("last_shown")
    local dialog
    dialog = ButtonDialog:new{
        title = last and T(_("KOSaver — last shown: %1 %2"),
                displayName(last), starLabel(self:getStarCount(last), false))
            or _("KOSaver"),
        title_align = "center",
        buttons = {
            {
                {
                    text = _("★ Star last"),
                    enabled = last ~= nil,
                    callback = function()
                        UIManager:close(dialog)
                        self:onKoSaverStarLast()
                    end,
                },
                {
                    text = _("✕ Hide last"),
                    enabled = last ~= nil,
                    callback = function()
                        UIManager:close(dialog)
                        self:onKoSaverBanLast()
                    end,
                },
            },
            {
                {
                    text = _("Recently shown"),
                    callback = function()
                        UIManager:close(dialog)
                        self:showHistory()
                    end,
                },
                {
                    text = _("Manage images"),
                    callback = function()
                        UIManager:close(dialog)
                        self:showManager()
                    end,
                },
            },
            {
                {
                    text = T(_("Collection: %1 ▸"), activeCollection().name),
                    callback = function()
                        UIManager:close(dialog)
                        self:onKoSaverNextCollection()
                    end,
                },
                {
                    text = s:isTrue("use_schedules") and _("Schedules: on") or _("Schedules: off"),
                    callback = function()
                        UIManager:close(dialog)
                        setSetting("use_schedules", not s:isTrue("use_schedules"))
                        self:onKoSaverQuickPanel()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    return true
end

-- Manager UI ---------------------------------------------------------------------

local SORT_MODES = { "name", "stars", "shown", "newest" }
local SORT_LABEL = {
    name = _("by name"),
    stars = _("by stars"),
    shown = _("by times shown"),
    newest = _("newest first"),
}

function KoSaver:sortGroups(order)
    local mode = getState():readSetting("manager_sort") or "name"
    local stars = getState():readSetting("stars") or {}
    local counts = getState():readSetting("shown_count") or {}
    local cmp
    if mode == "stars" then
        cmp = function(a, b)
            local sa, sb = stars[a.key] or 0, stars[b.key] or 0
            if sa ~= sb then return sa > sb end
            return a.base < b.base
        end
    elseif mode == "shown" then
        cmp = function(a, b)
            local ca, cb = counts[a.key] or 0, counts[b.key] or 0
            if ca ~= cb then return ca > cb end
            return a.base < b.base
        end
    elseif mode == "newest" then
        cmp = function(a, b)
            if (a.mtime or 0) ~= (b.mtime or 0) then return (a.mtime or 0) > (b.mtime or 0) end
            return a.base < b.base
        end
    else
        cmp = function(a, b) return a.base < b.base end
    end
    table.sort(order, cmp)
    return order
end

function KoSaver:buildManagerItems(on_change)
    local coll = activeCollection()
    local order = scanGroups({ coll })
    self:sortGroups(order)
    local mode = getState():readSetting("manager_sort") or "name"
    local items = {
        {
            text = T(_("Sort: %1 ▾ (tap to change · hold an image to preview)"), SORT_LABEL[mode]),
            callback = function()
                local idx = 1
                for i, m in ipairs(SORT_MODES) do
                    if m == mode then idx = i break end
                end
                setSetting("manager_sort", SORT_MODES[idx % #SORT_MODES + 1])
                on_change()
            end,
        },
    }
    local counts = getState():readSetting("shown_count") or {}
    for _k, g in ipairs(order) do
        local n = self:getStarCount(g.key)
        local banned = self:isBanned(g.key)
        local suffix = ""
        if #g.variants > 0 then
            suffix = T(_(" (%1 variant(s))"), #g.variants)
        end
        local shown = counts[g.key]
        if shown and shown > 0 then
            suffix = suffix .. "  · " .. shown .. "×"
        end
        table.insert(items, {
            text = starLabel(n, banned) .. "  " .. g.base .. suffix,
            dim = banned,
            callback = function()
                self:showImageDialog(g, on_change)
            end,
            hold_cb = function()
                if g.active then
                    previewImage(g.active.path)
                end
            end,
        })
    end
    return items
end

function KoSaver:showManager()
    local coll = activeCollection()
    local dir = resolveDir(coll)
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then
        UIManager:show(InfoMessage:new{
            text = _("No image folder is set for this collection.\n\nFor the default collection, set one in KOReader: Settings → Screen → Sleep screen → Wallpaper → Random image from folder."),
        })
        return
    end
    local Menu = require("ui/widget/menu")
    local menu
    local function refresh()
        menu:switchItemTable(nil, self:buildManagerItems(refresh))
    end
    menu = Menu:new{
        title = T(_("KOSaver: %1"), coll.name),
        subtitle = dir,
        item_table = self:buildManagerItems(refresh),
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
    }
    menu.onMenuHold = function(_menu, item)
        if item.hold_cb then
            item.hold_cb()
        end
        return true
    end
    UIManager:show(menu)
end

function KoSaver:onKoSaverManager()
    self:showManager()
    return true
end

function KoSaver:showImageDialog(g, on_change)
    local n = self:getStarCount(g.key)
    local banned = self:isBanned(g.key)
    local counts = getState():readSetting("shown_count") or {}
    local active_label = g.active and g.active.rel or _("missing file")
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("%1\n%2 star(s) · shown %3× · in rotation: %4%5"),
            displayName(g.key), n, counts[g.key] or 0, active_label,
            banned and "\n" .. _("(hidden from rotation)") or ""),
        title_align = "center",
        buttons = {
            {
                {
                    text = _("+1 ★"),
                    callback = function()
                        UIManager:close(dialog)
                        self:addStars(g.key, 1)
                        on_change()
                    end,
                },
                {
                    text = _("−1 ★"),
                    enabled = n > 0,
                    callback = function()
                        UIManager:close(dialog)
                        self:addStars(g.key, -1)
                        on_change()
                    end,
                },
            },
            {
                {
                    text = _("Preview"),
                    enabled = g.active ~= nil,
                    callback = function()
                        previewImage(g.active.path)
                    end,
                },
                {
                    text = banned and _("Show in rotation again") or _("Hide from rotation"),
                    callback = function()
                        UIManager:close(dialog)
                        self:setBanned(g.key, not banned)
                        on_change()
                    end,
                },
            },
            {
                {
                    text = T(_("Variants (%1)"), #g.variants + (g.original and 1 or 0)),
                    callback = function()
                        UIManager:close(dialog)
                        self:showVariantsDialog(g, on_change)
                    end,
                },
                {
                    text = _("Optimize for e-ink…"),
                    enabled = g.original ~= nil,
                    callback = function()
                        UIManager:close(dialog)
                        self:showOptimizeDialog(g, on_change)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

-- Variants -------------------------------------------------------------------------

function KoSaver:setActiveVariant(key, rel_or_original)
    local s = getState()
    local av = s:readSetting("active_variant") or {}
    av[key] = rel_or_original
    s:saveSetting("active_variant", av)
    s:flush()
end

function KoSaver:showVariantsDialog(g, on_change)
    local dialog
    local buttons = {}
    local function addRow(label, entry, is_original)
        local is_active = g.active and g.active.rel == entry.rel
        local row = {
            {
                text = (is_active and "✓ " or "") .. label,
                callback = function()
                    UIManager:close(dialog)
                    self:setActiveVariant(g.key, is_original and "original" or entry.rel)
                    on_change()
                end,
            },
            {
                text = _("Preview"),
                callback = function()
                    previewImage(entry.path)
                end,
            },
        }
        if not is_original then
            row[#row + 1] = {
                text = _("Delete"),
                callback = function()
                    UIManager:close(dialog)
                    os.remove(entry.path)
                    local s = getState()
                    local av = s:readSetting("active_variant") or {}
                    if av[g.key] == entry.rel then
                        av[g.key] = nil
                        s:saveSetting("active_variant", av)
                        s:flush()
                    end
                    on_change()
                end,
            }
        end
        buttons[#buttons + 1] = row
    end
    if g.original then
        addRow(_("Original"), g.original, true)
    end
    for _k, vv in ipairs(g.variants) do
        addRow(T(_("Variant %1"), vv.v), vv, false)
    end
    dialog = ButtonDialog:new{
        title = T(_("%1 — choose which file is in the shuffle\n(the others are kept on disk)"), displayName(g.key)),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- E-ink optimization -----------------------------------------------------------------

function KoSaver:getProcSettings()
    local s = getState()
    local contrast = s:readSetting("proc_contrast") or "full"
    local strength = (contrast == "off" and 0) or (contrast == "soft" and 0.5) or 1
    return {
        mode = s:readSetting("proc_mode") or "fill",
        strength = strength,
        contrast = contrast,
    }
end

--- Create a processed variant of a group. Returns the new rel name, or
--- nil + error. The new variant becomes the active one.
function KoSaver:createVariant(g, align, mode)
    local ok_req, ImageProc = pcall(require, "imageproc")
    if not ok_req then
        return nil, "imageproc unavailable: " .. tostring(ImageProc)
    end
    local src = g.original and g.original.path
    if not src then
        return nil, "no original image to process"
    end
    local Device = require("device")
    local Screen = Device.screen
    local proc = self:getProcSettings()
    local next_v = (#g.variants > 0) and (g.variants[#g.variants].v + 1) or 1
    local rel = Variants.variantName(g.base, next_v, "png")
    local out = g.dir .. "/" .. rel
    local ok, err = ImageProc.process(src, out, {
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        mode = mode or proc.mode,
        align = align or "center",
        strength = proc.strength,
    })
    if not ok then
        return nil, err
    end
    self:setActiveVariant(g.key, rel)
    return rel
end

function KoSaver:processOne(g, align, mode, on_change)
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        Trapper:info(T(_("Processing %1…"), displayName(g.key)))
        local rel, err = self:createVariant(g, align, mode)
        Trapper:reset()
        if rel then
            UIManager:show(InfoMessage:new{
                text = T(_("Created %1 — now the active file for this image."), rel),
                timeout = 3,
            })
        else
            UIManager:show(InfoMessage:new{
                text = T(_("Could not process image: %1"), tostring(err)),
            })
        end
        if on_change then
            on_change()
        end
    end)
end

function KoSaver:showOptimizeDialog(g, on_change)
    local Device = require("device")
    local Screen = Device.screen
    local proc = self:getProcSettings()
    local dialog
    local function mk(label, align, mode)
        return {
            text = label,
            callback = function()
                UIManager:close(dialog)
                self:processOne(g, align, mode, on_change)
            end,
        }
    end
    dialog = ButtonDialog:new{
        title = T(_("Optimize %1 for e-ink\nOutput: %2×%3 grayscale PNG · contrast stretch: %4\nThe original file is kept, so you can make more crop variations later."),
            displayName(g.key), Screen:getWidth(), Screen:getHeight(), proc.contrast),
        title_align = "center",
        buttons = {
            {
                mk(_("Fill · center crop"), "center", "fill"),
                mk(_("Fill · top"), "top", "fill"),
            },
            {
                mk(_("Fill · bottom"), "bottom", "fill"),
                mk(_("Fill · left"), "left", "fill"),
            },
            {
                mk(_("Fill · right"), "right", "fill"),
                mk(_("Fit (white borders)"), "center", "fit"),
            },
            {
                mk(_("Stretch (ignore aspect)"), "center", "stretch"),
            },
        },
    }
    UIManager:show(dialog)
end

function KoSaver:optimizeAll()
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local coll = activeCollection()
        local order = scanGroups({ coll })
        local todo = {}
        for _k, g in ipairs(order) do
            if g.original and #g.variants == 0 then
                todo[#todo + 1] = g
            end
        end
        if #todo == 0 then
            Trapper:reset()
            UIManager:show(InfoMessage:new{
                text = _("Nothing to do: every image in this collection already has a variant."),
            })
            return
        end
        local done, failed = 0, 0
        for i, g in ipairs(todo) do
            local go_on = Trapper:info(T(_("Optimizing %1 of %2…\n%3\n\n(tap to stop)"),
                i, #todo, displayName(g.key)))
            if not go_on then
                break
            end
            local rel, err = self:createVariant(g)
            if rel then
                done = done + 1
            else
                failed = failed + 1
                logger.warn("KOSaver: optimize failed for", g.key, err)
            end
        end
        Trapper:reset()
        UIManager:show(InfoMessage:new{
            text = T(_("E-ink optimization finished: %1 image(s) processed%2."),
                done, failed > 0 and T(_(", %1 failed"), failed) or ""),
        })
    end)
end

-- History ---------------------------------------------------------------------------

function KoSaver:showHistory()
    local s = getState()
    local history = s:readSetting("history") or {}
    if #history == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No sleep images have been shown yet."),
            timeout = 2,
        })
        return
    end
    local _order, map = scanGroups(getCollections())
    local stars = s:readSetting("stars") or {}
    local Menu = require("ui/widget/menu")
    local menu
    local function refresh()
        -- rebuilding the whole history view is cheap enough
        UIManager:close(menu)
        self:showHistory()
    end
    local items = {}
    local shown = 0
    for i = #history, 1, -1 do
        shown = shown + 1
        if shown > 50 then
            break
        end
        local key = history[i]
        local g = map[key]
        table.insert(items, {
            text = T("%1.  %2  %3", shown, starLabel(stars[key] or 0, self:isBanned(key)), displayName(key)),
            dim = g == nil,
            callback = function()
                if g then
                    self:showImageDialog(g, refresh)
                else
                    UIManager:show(InfoMessage:new{
                        text = _("This image is no longer in any collection."),
                        timeout = 2,
                    })
                end
            end,
        })
    end
    menu = Menu:new{
        title = _("Recently shown (newest first)"),
        item_table = items,
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
    }
    UIManager:show(menu)
end

function KoSaver:onKoSaverHistory()
    self:showHistory()
    return true
end

-- Statistics -------------------------------------------------------------------------

function KoSaver:showStats()
    local s = getState()
    local counts = s:readSetting("shown_count") or {}
    local stars = s:readSetting("stars") or {}
    local arr = {}
    for k, c in pairs(counts) do
        arr[#arr + 1] = { key = k, c = c }
    end
    table.sort(arr, function(a, b)
        if a.c ~= b.c then return a.c > b.c end
        return a.key < b.key
    end)
    local items = {
        {
            text = T(_("Total sleep images shown: %1 · distinct: %2"),
                s:readSetting("total_shown") or 0, #arr),
        },
    }
    for i = 1, math.min(#arr, 100) do
        local e = arr[i]
        table.insert(items, {
            text = T("%1×  %2  %3", e.c, starLabel(stars[e.key] or 0, self:isBanned(e.key)), displayName(e.key)),
        })
    end
    local Menu = require("ui/widget/menu")
    UIManager:show(Menu:new{
        title = _("KOSaver statistics (most shown first)"),
        item_table = items,
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
    })
end

function KoSaver:resetStats()
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _("Reset the shown-counts and total statistics?\nStars, hidden images and the no-repeat history are kept."),
        ok_text = _("Reset"),
        ok_callback = function()
            local s = getState()
            s:saveSetting("shown_count", {})
            s:saveSetting("total_shown", 0)
            s:flush()
        end,
    })
end

-- Ratings export / import --------------------------------------------------------------

local RATINGS_FILE = "kosaver_ratings.lua"

function KoSaver:exportRatings()
    local coll = activeCollection()
    local dir = resolveDir(coll)
    if not dir then
        UIManager:show(InfoMessage:new{ text = _("This collection has no folder.") })
        return
    end
    local s = getState()
    local out = { stars = {}, banned = {} }
    local prefix = coll.name .. "::"
    for k, v in pairs(s:readSetting("stars") or {}) do
        if k:sub(1, #prefix) == prefix then
            out.stars[k:sub(#prefix + 1)] = v
        end
    end
    for k, v in pairs(s:readSetting("banned") or {}) do
        if v and k:sub(1, #prefix) == prefix then
            out.banned[k:sub(#prefix + 1)] = true
        end
    end
    local dump = require("dump")
    local path = dir .. "/" .. RATINGS_FILE
    local f, err = io.open(path, "w")
    if not f then
        UIManager:show(InfoMessage:new{ text = T(_("Could not write %1: %2"), path, tostring(err)) })
        return
    end
    f:write("-- KOSaver ratings export, keep next to the images\nreturn ", dump(out), "\n")
    f:close()
    UIManager:show(InfoMessage:new{
        text = T(_("Ratings for \"%1\" exported to:\n%2"), coll.name, path),
    })
end

function KoSaver:importRatings()
    local coll = activeCollection()
    local dir = resolveDir(coll)
    local path = dir and dir .. "/" .. RATINGS_FILE
    if not path or lfs.attributes(path, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{
            text = T(_("No %1 found in this collection's folder."), RATINGS_FILE),
        })
        return
    end
    local chunk, err = loadfile(path)
    local ok, tbl = false, nil
    if chunk then
        ok, tbl = pcall(chunk)
    end
    if not ok or type(tbl) ~= "table" then
        UIManager:show(InfoMessage:new{
            text = T(_("Could not read %1: %2"), path, tostring(err or tbl)),
        })
        return
    end
    local s = getState()
    local stars = s:readSetting("stars") or {}
    local banned = s:readSetting("banned") or {}
    local prefix = coll.name .. "::"
    local n = 0
    for k, v in pairs(tbl.stars or {}) do
        if type(k) == "string" and type(v) == "number" and v > 0 then
            stars[prefix .. k] = math.floor(v)
            n = n + 1
        end
    end
    for k, v in pairs(tbl.banned or {}) do
        if type(k) == "string" and v then
            banned[prefix .. k] = true
            n = n + 1
        end
    end
    s:saveSetting("stars", stars)
    s:saveSetting("banned", banned)
    s:flush()
    UIManager:show(InfoMessage:new{
        text = T(_("Imported %1 rating(s) into \"%2\"."), n, coll.name),
    })
end

-- Import scanner (new images on the device) ---------------------------------------------

function KoSaver:importInto(src_path, move)
    local coll = activeCollection()
    local dir = resolveDir(coll)
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then
        UIManager:show(InfoMessage:new{ text = _("The active collection has no folder to import into.") })
        return
    end
    local name = src_path:match("([^/]+)$")
    local dest = dir .. "/" .. name
    if lfs.attributes(dest, "mode") then
        local stem, ext = name:match("^(.*)%.([^.]+)$")
        local i = 1
        repeat
            dest = dir .. "/" .. (stem or name) .. "-" .. i .. (ext and ("." .. ext) or "")
            i = i + 1
        until not lfs.attributes(dest, "mode")
    end
    local ok, err
    if move then
        ok = os.rename(src_path, dest)
        if not ok then -- cross-filesystem move
            ok, err = copyFile(src_path, dest)
            if ok then
                os.remove(src_path)
            end
        end
    else
        ok, err = copyFile(src_path, dest)
    end
    if ok then
        UIManager:show(InfoMessage:new{
            text = T(_("%1 %2 into \"%3\" — the new-image boost will surface it soon."),
                move and _("Moved") or _("Copied"), name, coll.name),
            timeout = 3,
        })
    else
        UIManager:show(InfoMessage:new{ text = T(_("Import failed: %1"), tostring(err)) })
    end
end

function KoSaver:scanNewImages(all)
    local s = getState()
    local dirs = s:readSetting("import_dirs") or {}
    if #dirs == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No watch folders set.\nAdd the folder your transfer tool (LocalSend, USB, browser downloads, …) saves images to, under Import new images → Add watch folder."),
        })
        return
    end
    local since = all and 0 or (s:readSetting("last_import_scan") or (os.time() - 7 * 86400))
    -- Exclude anything already inside a collection folder.
    local cdirs = {}
    for _k, c in ipairs(getCollections()) do
        local d = resolveDir(c)
        if d then
            cdirs[#cdirs + 1] = d .. "/"
        end
    end
    local found = {}
    for _k, d in ipairs(dirs) do
        if lfs.attributes(d, "mode") == "directory" then
            util.findFiles(d, function(path)
                if DocumentRegistry:isImageFile(path)
                    and not util.stringStartsWith(ffiUtil.basename(path), "._") then
                    for _j, cd in ipairs(cdirs) do
                        if path:sub(1, #cd) == cd then
                            return
                        end
                    end
                    local mtime = lfs.attributes(path, "modification") or 0
                    if mtime > since then
                        found[#found + 1] = { path = path, mtime = mtime }
                    end
                end
            end, true, 500)
        end
    end
    s:saveSetting("last_import_scan", os.time())
    s:flush()
    table.sort(found, function(a, b) return a.mtime > b.mtime end)
    if #found == 0 then
        UIManager:show(InfoMessage:new{
            text = all and _("No images found in the watch folders.")
                or _("No new images since the last scan.\n(\"List all images in watch folders\" ignores the date.)"),
        })
        return
    end
    local items = {}
    local coll_name = activeCollection().name
    for i = 1, math.min(#found, 100) do
        local e = found[i]
        local name = e.path:match("([^/]+)$")
        items[#items + 1] = {
            text = name .. "  ·  " .. os.date("%Y-%m-%d %H:%M", e.mtime),
            callback = function()
                local dialog
                dialog = ButtonDialog:new{
                    title = e.path,
                    title_align = "center",
                    buttons = {
                        {
                            {
                                text = _("Preview"),
                                callback = function()
                                    previewImage(e.path)
                                end,
                            },
                        },
                        {
                            {
                                text = T(_("Copy into \"%1\""), coll_name),
                                callback = function()
                                    UIManager:close(dialog)
                                    self:importInto(e.path, false)
                                end,
                            },
                            {
                                text = T(_("Move into \"%1\""), coll_name),
                                callback = function()
                                    UIManager:close(dialog)
                                    self:importInto(e.path, true)
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dialog)
            end,
        }
    end
    local Menu = require("ui/widget/menu")
    UIManager:show(Menu:new{
        title = T(_("Found %1 image(s) — tap to import"), #found),
        item_table = items,
        is_popout = false,
        is_borderless = true,
        title_bar_fm_style = true,
    })
end

function KoSaver:addWatchFolder()
    local PathChooser = require("ui/widget/pathchooser")
    UIManager:show(PathChooser:new{
        title = _("Choose a folder to watch for new images"),
        select_directory = true,
        select_file = false,
        path = lfs.currentdir(),
        onConfirm = function(dir_path)
            local s = getState()
            local dirs = s:readSetting("import_dirs") or {}
            for _k, d in ipairs(dirs) do
                if d == dir_path then
                    return
                end
            end
            dirs[#dirs + 1] = dir_path
            s:saveSetting("import_dirs", dirs)
            s:flush()
        end,
    })
end

-- Collections UI --------------------------------------------------------------------

local function scheduleSummary(coll)
    local sch = coll.schedule
    if not sch or not sch.enabled then
        return ""
    end
    local parts = {}
    if sch.from and sch.to and sch.from ~= sch.to then
        parts[#parts + 1] = minToStr(sch.from) .. "–" .. minToStr(sch.to)
    end
    if sch.days and next(sch.days) then
        parts[#parts + 1] = _("some days")
    end
    if sch.months and next(sch.months) then
        parts[#parts + 1] = _("some months")
    end
    if #parts == 0 then
        parts[#parts + 1] = _("always")
    end
    return "  ⏰ " .. table.concat(parts, ", ")
end

function KoSaver:addCollection()
    local PathChooser = require("ui/widget/pathchooser")
    UIManager:show(PathChooser:new{
        title = _("Choose the new collection's image folder"),
        select_directory = true,
        select_file = false,
        path = getScreensaverDir() or lfs.currentdir(),
        onConfirm = function(dir_path)
            local colls = getCollections()
            local base = dir_path:match("([^/]+)/*$") or dir_path
            local name, i = base, 1
            local function taken(nm)
                for _k, c in ipairs(colls) do
                    if c.name == nm then
                        return true
                    end
                end
            end
            while taken(name) do
                i = i + 1
                name = base .. " " .. i
            end
            colls[#colls + 1] = { name = name, dir = dir_path }
            saveCollections(colls)
            UIManager:show(InfoMessage:new{
                text = T(_("Collection \"%1\" added."), name),
                timeout = 2,
            })
        end,
    })
end

function KoSaver:showCollectionDialog(coll)
    local colls = getCollections()
    local sch = coll.schedule or {}
    local dialog
    local function reopen()
        UIManager:close(dialog)
        -- re-read: the stored table may have been replaced
        for _k, c in ipairs(getCollections()) do
            if c.name == coll.name then
                self:showCollectionDialog(c)
                return
            end
        end
    end
    local function saveSchedule(changes)
        local cs = getCollections()
        for _k, c in ipairs(cs) do
            if c.name == coll.name then
                c.schedule = c.schedule or {}
                for k, v in pairs(changes) do
                    c.schedule[k] = v
                end
            end
        end
        saveCollections(cs)
    end
    local function pickTime(which, current)
        local DateTimeWidget = require("ui/widget/datetimewidget")
        UIManager:show(DateTimeWidget:new{
            title_text = which == "from" and _("Schedule: active from") or _("Schedule: active until"),
            hour = math.floor((current or 0) / 60),
            min = (current or 0) % 60,
            ok_text = _("Set"),
            callback = function(time)
                saveSchedule({ [which] = time.hour * 60 + time.min })
                reopen()
            end,
        })
    end
    dialog = ButtonDialog:new{
        title = T("%1\n%2%3", coll.name, resolveDir(coll) or _("(follows KOReader's screensaver folder)"),
            scheduleSummary(coll)),
        title_align = "center",
        buttons = {
            {
                {
                    text = activeCollection().name == coll.name
                        and _("✓ Active collection") or _("Set as active collection"),
                    callback = function()
                        UIManager:close(dialog)
                        setSetting("active_collection", coll.name)
                    end,
                },
            },
            {
                {
                    text = sch.enabled and _("Schedule: on") or _("Schedule: off"),
                    callback = function()
                        saveSchedule({ enabled = not sch.enabled })
                        reopen()
                    end,
                },
                {
                    text = T(_("From %1"), sch.from and minToStr(sch.from) or "--:--"),
                    callback = function()
                        pickTime("from", sch.from)
                    end,
                },
                {
                    text = T(_("Until %1"), sch.to and minToStr(sch.to) or "--:--"),
                    callback = function()
                        pickTime("to", sch.to)
                    end,
                },
            },
            {
                {
                    text = _("Days…"),
                    callback = function()
                        UIManager:close(dialog)
                        self:showSetDialog(coll, "days")
                    end,
                },
                {
                    text = _("Months…"),
                    callback = function()
                        UIManager:close(dialog)
                        self:showSetDialog(coll, "months")
                    end,
                },
            },
            {
                {
                    text = _("Remove collection"),
                    enabled = #colls > 1,
                    callback = function()
                        UIManager:close(dialog)
                        local ConfirmBox = require("ui/widget/confirmbox")
                        UIManager:show(ConfirmBox:new{
                            text = T(_("Remove collection \"%1\" from KOSaver?\nNo image files are deleted."), coll.name),
                            ok_text = _("Remove"),
                            ok_callback = function()
                                local cs = getCollections()
                                for i, c in ipairs(cs) do
                                    if c.name == coll.name then
                                        table.remove(cs, i)
                                        break
                                    end
                                end
                                saveCollections(cs)
                                if getState():readSetting("active_collection") == coll.name then
                                    setSetting("active_collection", cs[1] and cs[1].name or nil)
                                end
                            end,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

local DAY_NAMES = { _("Sun"), _("Mon"), _("Tue"), _("Wed"), _("Thu"), _("Fri"), _("Sat") }
local MONTH_NAMES = { _("Jan"), _("Feb"), _("Mar"), _("Apr"), _("May"), _("Jun"),
    _("Jul"), _("Aug"), _("Sep"), _("Oct"), _("Nov"), _("Dec") }

--- Toggle dialog for a schedule's day or month set. An empty set means
--- "no restriction".
function KoSaver:showSetDialog(coll, which)
    local names = which == "days" and DAY_NAMES or MONTH_NAMES
    local dialog
    local function current()
        for _k, c in ipairs(getCollections()) do
            if c.name == coll.name then
                return (c.schedule or {})[which] or {}
            end
        end
        return {}
    end
    local function toggle(i)
        local cs = getCollections()
        for _k, c in ipairs(cs) do
            if c.name == coll.name then
                c.schedule = c.schedule or {}
                c.schedule[which] = c.schedule[which] or {}
                c.schedule[which][i] = not c.schedule[which][i] or nil
                if not next(c.schedule[which]) then
                    c.schedule[which] = nil
                end
            end
        end
        saveCollections(cs)
        UIManager:close(dialog)
        self:showSetDialog(coll, which)
    end
    local set = current()
    local buttons = {}
    local row = {}
    for i, name in ipairs(names) do
        row[#row + 1] = {
            text = (set[i] and "✓ " or "") .. name,
            callback = function()
                toggle(i)
            end,
        }
        if #row == 4 then
            buttons[#buttons + 1] = row
            row = {}
        end
    end
    if #row > 0 then
        buttons[#buttons + 1] = row
    end
    buttons[#buttons + 1] = {
        {
            text = _("Done"),
            callback = function()
                UIManager:close(dialog)
                self:showCollectionDialog(coll)
            end,
        },
    }
    dialog = ButtonDialog:new{
        title = T("%1 — %2\n%3", coll.name,
            which == "days" and _("active on these days") or _("active in these months"),
            _("none selected = no restriction")),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- Main menu ------------------------------------------------------------------------

local function radioItem(text, key, value, default)
    return {
        text = text,
        checked_func = function()
            return (getState():readSetting(key) or default) == value
        end,
        callback = function()
            setSetting(key, value)
        end,
        radio = true,
    }
end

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
                        displayName(key), self:getStarCount(key))
                end,
                enabled_func = function()
                    return getState():readSetting("last_shown") ~= nil
                end,
                keep_menu_open = true,
                callback = function()
                    self:onKoSaverStarLast()
                end,
            },
            {
                text = _("Hide last sleep image"),
                enabled_func = function()
                    return getState():readSetting("last_shown") ~= nil
                end,
                keep_menu_open = true,
                callback = function()
                    self:onKoSaverBanLast()
                end,
            },
            {
                text = _("Quick panel"),
                callback = function()
                    self:onKoSaverQuickPanel()
                end,
                separator = true,
            },
            {
                text = _("Weighted rotation (KOSaver picks the image)"),
                checked_func = function()
                    return getState():nilOrTrue("enabled")
                end,
                callback = function()
                    setSetting("enabled", not getState():nilOrTrue("enabled"))
                end,
            },
            {
                text = _("Variety"),
                sub_item_table = {
                    radioItem(_("Low — favorites return quickly"), "variety", "low", "medium"),
                    radioItem(_("Medium (default)"), "variety", "medium", "medium"),
                    radioItem(_("High — longest wait before a repeat"), "variety", "high", "medium"),
                },
            },
            {
                text = _("New-image boost"),
                sub_item_table = {
                    {
                        text = _("Boost recently added images"),
                        checked_func = function()
                            return getState():nilOrTrue("boost_enabled")
                        end,
                        callback = function()
                            setSetting("boost_enabled", not getState():nilOrTrue("boost_enabled"))
                        end,
                        separator = true,
                    },
                    radioItem(_("Extra weight: +1 star"), "boost_stars", 1, 2),
                    radioItem(_("Extra weight: +2 stars (default)"), "boost_stars", 2, 2),
                    radioItem(_("Extra weight: +4 stars"), "boost_stars", 4, 2),
                    radioItem(_("Counts as new for 7 days"), "boost_days", 7, 14),
                    radioItem(_("Counts as new for 14 days (default)"), "boost_days", 14, 14),
                    radioItem(_("Counts as new for 30 days"), "boost_days", 30, 14),
                },
                separator = true,
            },
            {
                text_func = function()
                    return T(_("Collections (active: %1)"), activeCollection().name)
                end,
                sub_item_table_func = function()
                    local items = {
                        {
                            text = _("Use schedules (time/day/month per collection)"),
                            checked_func = function()
                                return getState():isTrue("use_schedules")
                            end,
                            callback = function()
                                setSetting("use_schedules", not getState():isTrue("use_schedules"))
                            end,
                            help_text = _("When on, the sleep image is drawn from every collection whose schedule matches the current time; when none matches, the active collection is used."),
                            separator = true,
                        },
                    }
                    for _k, coll in ipairs(getCollections()) do
                        local c = coll
                        table.insert(items, {
                            text_func = function()
                                return c.name .. scheduleSummary(c)
                                    .. (activeCollection().name == c.name and "  ✓" or "")
                            end,
                            keep_menu_open = true,
                            callback = function()
                                self:showCollectionDialog(c)
                            end,
                        })
                    end
                    table.insert(items, {
                        text = _("Add collection…"),
                        keep_menu_open = true,
                        callback = function()
                            self:addCollection()
                        end,
                    })
                    return items
                end,
            },
            {
                text = _("Manage images (stars, variants, hide)"),
                callback = function()
                    self:showManager()
                end,
            },
            {
                text = _("Recently shown"),
                callback = function()
                    self:showHistory()
                end,
                separator = true,
            },
            {
                text = _("E-ink optimization"),
                sub_item_table = {
                    radioItem(_("Contrast stretch: full (default)"), "proc_contrast", "full", "full"),
                    radioItem(_("Contrast stretch: soft"), "proc_contrast", "soft", "full"),
                    radioItem(_("Contrast stretch: off"), "proc_contrast", "off", "full"),
                    radioItem(_("Scale: fill screen, crop overflow (default)"), "proc_mode", "fill", "fill"),
                    radioItem(_("Scale: fit, white borders"), "proc_mode", "fit", "fill"),
                    radioItem(_("Scale: stretch"), "proc_mode", "stretch", "fill"),
                    {
                        text = _("Optimize all images in active collection"),
                        callback = function()
                            self:optimizeAll()
                        end,
                        help_text = _("Creates a screen-sized, contrast-stretched variant for every image that has none yet. Originals are kept. Run it with the screen in the orientation your sleep screen uses."),
                    },
                },
            },
            {
                text = _("Import new images"),
                sub_item_table_func = function()
                    local s = getState()
                    local items = {
                        {
                            text = _("Scan for new images"),
                            callback = function()
                                self:scanNewImages(false)
                            end,
                        },
                        {
                            text = _("List all images in watch folders"),
                            callback = function()
                                self:scanNewImages(true)
                            end,
                            separator = true,
                        },
                    }
                    for _k, d in ipairs(s:readSetting("import_dirs") or {}) do
                        local dir = d
                        table.insert(items, {
                            text = T(_("Watching: %1"), dir),
                            keep_menu_open = true,
                            callback = function()
                                local ConfirmBox = require("ui/widget/confirmbox")
                                UIManager:show(ConfirmBox:new{
                                    text = T(_("Stop watching %1?"), dir),
                                    ok_text = _("Stop watching"),
                                    ok_callback = function()
                                        local dirs = getState():readSetting("import_dirs") or {}
                                        for i, dd in ipairs(dirs) do
                                            if dd == dir then
                                                table.remove(dirs, i)
                                                break
                                            end
                                        end
                                        setSetting("import_dirs", dirs)
                                    end,
                                })
                            end,
                        })
                    end
                    table.insert(items, {
                        text = _("Add watch folder…"),
                        keep_menu_open = true,
                        callback = function()
                            self:addWatchFolder()
                        end,
                    })
                    return items
                end,
                separator = true,
            },
            {
                text = _("Statistics"),
                sub_item_table = {
                    {
                        text = _("Show statistics"),
                        callback = function()
                            self:showStats()
                        end,
                    },
                    {
                        text = _("Reset statistics"),
                        keep_menu_open = true,
                        callback = function()
                            self:resetStats()
                        end,
                    },
                },
            },
            {
                text = _("Ratings backup"),
                sub_item_table = {
                    {
                        text_func = function()
                            return T(_("Export ratings of \"%1\" to its folder"), activeCollection().name)
                        end,
                        keep_menu_open = true,
                        callback = function()
                            self:exportRatings()
                        end,
                    },
                    {
                        text_func = function()
                            return T(_("Import ratings into \"%1\" from its folder"), activeCollection().name)
                        end,
                        keep_menu_open = true,
                        callback = function()
                            self:importRatings()
                        end,
                    },
                },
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

• No repetitive patterns: images don't repeat until a good part of the collection has been shown, never twice in a row.

• Stars: give an image stars and it is shown more often and comes back sooner. Right after waking the device: menu → "Star last sleep image" (or bind a gesture: Gesture manager → General).

• New-image boost: freshly added images are temporarily treated as starred, so they show up quickly.

• Collections: several folders, each with its own stars, switchable in one tap; optional schedules pick collections by time of day, weekday or month.

• E-ink optimization: creates a screen-sized grayscale variant with the contrast range stretched (black/white points dragged out, so none of the panel's limited range is wasted). The original is kept, so you can cut crop variations — only one file per image is in the shuffle at a time (choose under Manage images → Variants). Dithering is left to KOReader at display time.

• Import: scans your watch folders (e.g. where LocalSend or your browser drops files) for new images and copies/moves them into a collection.

• The quick panel bundles all of this one tap away — bind "KOSaver quick panel" to a gesture. KOReader's bottom status bar cannot take plugin items, so a gesture is the fastest route.

• Hold an image in Manage images for an instant full-screen preview.]]) .. extra,
                    })
                end,
            },
        },
    }
end

return KoSaver
