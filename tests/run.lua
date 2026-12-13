-- Unit tests for picker.lua
-- Run from the repository root with any Lua 5.1+ interpreter:
--   lua tests/run.lua

package.path = "./?.lua;" .. package.path
local Picker = require("picker")

local failures = 0
local function check(cond, msg)
    if cond then
        print("ok   - " .. msg)
    else
        failures = failures + 1
        print("FAIL - " .. msg)
    end
end

local function makeFiles(n)
    local files = {}
    for i = 1, n do
        files[i] = string.format("img%03d.png", i)
    end
    return files
end

-- Basics ----------------------------------------------------------------------

check(Picker.weight(nil) == 1, "no stars weighs 1")
check(Picker.weight(0) == 1, "zero stars weighs 1")
check(Picker.weight(3) == 4, "3 stars weighs 4")

check(Picker.pick({}, {}) == nil, "empty collection picks nil")
check(Picker.pick({ "only.png" }, {}) == "only.png", "single image is always picked")
check(Picker.pick({ "a", "b" }, { banned = { a = true, b = true } }) == nil,
    "all banned picks nil")
check(Picker.pick({ "a", "b" }, { banned = { a = true } }) == "b",
    "banned image is never picked")

-- Determinism with a stub rng --------------------------------------------------

local files = { "a", "b", "c", "d" }
-- weights: a=1, b=3, c=1, d=1 (total 6); rng 0 -> first eligible
check(Picker.pick(files, { stars = { b = 2 }, rng = function() return 0 end }) == "a",
    "rng 0 picks the first eligible image")
-- r = 0.99*6 = 5.94 -> last
check(Picker.pick(files, { stars = { b = 2 }, rng = function() return 0.99 end }) == "d",
    "rng near 1 picks the last eligible image")
-- r = 0.3*6 = 1.8 -> past a (1), inside b (1..4)
check(Picker.pick(files, { stars = { b = 2 }, rng = function() return 0.3 end }) == "b",
    "weights shift the pick boundaries")

-- Cooldown: no repeats within the window ---------------------------------------

do
    local n = 20
    local fs = makeFiles(n)
    local history = {}
    math.randomseed(42)
    local ok = true
    local window = math.floor(n * 0.5)
    for i = 1, 500 do
        local pick = Picker.pick(fs, { history = history, cooldown = 0.5 })
        -- check pick not among the last `window` distinct entries
        local seen, count = {}, 0
        for j = #history, 1, -1 do
            if count >= window then break end
            if not seen[history[j]] then
                seen[history[j]] = true
                count = count + 1
            end
        end
        if seen[pick] then
            ok = false
            break
        end
        Picker.pushHistory(history, pick)
    end
    check(ok, "no image repeats within the cooldown window (500 picks, n=20)")
end

-- Cooldown edge: window never eats the whole collection ------------------------

do
    local fs = { "a", "b" }
    local history = { "a", "b", "a" }
    local pick = Picker.pick(fs, { history = history, cooldown = 1.0 })
    check(pick ~= nil, "cooldown 1.0 still leaves one eligible image")
    check(pick ~= "a", "the most recent image is the one excluded")
end

-- Shrunken collection fallback -------------------------------------------------

do
    local fs = { "a" , "b" }
    -- history full of images that no longer exist + both current ones
    local history = { "x", "y", "z", "a", "b" }
    local pick = Picker.pick(fs, { history = history, cooldown = 0.5 })
    check(pick ~= nil, "pick falls back when history covers the whole collection")
end

-- Star weighting: long-run frequencies -----------------------------------------

do
    local fs = makeFiles(10)
    local stars = { ["img001.png"] = 4 } -- weight 5 vs 1 for the rest
    local counts = {}
    local history = {}
    math.randomseed(1234)
    local picks = 20000
    for i = 1, picks do
        local pick = Picker.pick(fs, { stars = stars, history = history, cooldown = 0.3 })
        counts[pick] = (counts[pick] or 0) + 1
        Picker.pushHistory(history, pick)
    end
    local starred = counts["img001.png"] or 0
    -- Uniform share would be 0.1; the weight-scaled cooldown lets the
    -- starred image come around much more often.
    local share = starred / picks
    check(share > 0.2 and share < 0.5,
        string.format("starred image is shown notably more often (share %.3f)", share))
    local total_others = 0
    local min_other, max_other = math.huge, 0
    for i = 2, 10 do
        local c = counts[string.format("img%03d.png", i)] or 0
        total_others = total_others + c
        if c < min_other then min_other = c end
        if c > max_other then max_other = c end
    end
    check(min_other > 0, "every unstarred image still gets shown")
    -- Unstarred images should be roughly uniform among themselves.
    check(max_other < min_other * 1.5,
        string.format("unstarred images are shown about equally (min %d, max %d)", min_other, max_other))
end

-- Weight-scaled cooldown: starred images reappear sooner, never twice in a row --

do
    local fs = makeFiles(10)
    local stars = { ["img001.png"] = 4 } -- weight 5: exclusion span max(1, floor(5/5)) = 1
    local history = {}
    math.randomseed(99)
    local last_seen, min_gap, saw_short_gap = nil, math.huge, false
    local prev
    local ok_consecutive = true
    for i = 1, 2000 do
        local pick = Picker.pick(fs, { stars = stars, history = history, cooldown = 0.5 })
        if pick == prev then
            ok_consecutive = false
        end
        if pick == "img001.png" then
            if last_seen then
                local gap = i - last_seen
                if gap < min_gap then min_gap = gap end
                if gap <= 3 then saw_short_gap = true end
            end
            last_seen = i
        end
        prev = pick
        Picker.pushHistory(history, pick)
    end
    check(ok_consecutive, "no image is ever shown twice in a row")
    check(min_gap >= 2, "starred image never repeats back to back (min gap " .. tostring(min_gap) .. ")")
    check(saw_short_gap,
        "starred image reappears sooner than the plain cooldown window (5) would allow")
end

-- History trimming --------------------------------------------------------------

do
    local h = {}
    for i = 1, 300 do
        Picker.pushHistory(h, "k" .. i, 256)
    end
    check(#h == 256, "history is trimmed to max length")
    check(h[#h] == "k300" and h[1] == "k45", "history keeps the newest entries")
end

-- New-image boost ----------------------------------------------------------------

do
    local now = 1000 * 86400
    local boost = { enabled = true, days = 14, stars = 2 }
    check(Picker.effectiveStars(nil, now - 86400, now, boost) == 2,
        "a new unstarred image gets the boost")
    check(Picker.effectiveStars(3, now - 86400, now, boost) == 5,
        "boost stacks on top of real stars")
    check(Picker.effectiveStars(1, now - 20 * 86400, now, boost) == 1,
        "boost expires after boost.days")
    check(Picker.effectiveStars(1, 0, now, boost) == 1,
        "first_seen 0 (pre-install images) is never boosted")
    check(Picker.effectiveStars(1, now - 86400, now, { enabled = false, days = 14, stars = 2 }) == 1,
        "disabled boost adds nothing")
    check(Picker.effectiveStars(nil, nil, now, boost) == 0,
        "unknown first_seen is never boosted")
end

-- Variant names -------------------------------------------------------------------

do
    local Variants = require("variants")
    local b, v = Variants.parse("pic.jpg")
    check(b == "pic" and v == nil, "original parses to base, no variant")
    b, v = Variants.parse("sub/pic.kosaver-v2.png")
    check(b == "sub/pic" and v == 2, "variant parses to base + number, keeping subdirs")
    b, v = Variants.parse("noext")
    check(b == "noext" and v == nil, "extensionless file is its own base")
    b, v = Variants.parse("a.b/pic.png")
    check(b == "a.b/pic" and v == nil, "dots in directory names don't confuse the parser")
    check(Variants.variantName("sub/pic", 3) == "sub/pic.kosaver-v3.png",
        "variant names round-trip")
    b, v = Variants.parse(Variants.variantName("x/y", 12))
    check(b == "x/y" and v == 12, "parse(variantName()) round-trips")
end

-- Contrast-stretch LUT ---------------------------------------------------------------

do
    local Levels = require("levels")
    -- A washed-out image: only values 100..150 are used.
    local hist = {}
    for i = 1, 256 do hist[i] = 0 end
    for val = 100, 150 do hist[val + 1] = 10 end
    local lut = Levels.computeLUT(hist, { clip = 0.01, strength = 1 })
    check(lut[101] <= 10, "black point is dragged near 0 (got " .. lut[101] .. ")")
    check(lut[151] >= 245, "white point is dragged near 255 (got " .. lut[151] .. ")")
    local monotonic = true
    for i = 2, 256 do
        if lut[i] < lut[i - 1] then monotonic = false break end
    end
    check(monotonic, "LUT is monotonic")
    -- strength 0 = identity
    lut = Levels.computeLUT(hist, { strength = 0 })
    local ident = true
    for i = 1, 256 do
        if lut[i] ~= i - 1 then ident = false break end
    end
    check(ident, "strength 0 gives the identity LUT")
    -- empty histogram = identity, no crash
    lut = Levels.computeLUT({}, {})
    check(lut[1] == 0 and lut[256] == 255, "empty histogram gives the identity LUT")
    -- half strength lands between
    lut = Levels.computeLUT(hist, { clip = 0.01, strength = 0.5 })
    check(lut[101] > 10 and lut[101] < 100, "strength 0.5 moves values halfway")
end

-- Schedules ---------------------------------------------------------------------------

do
    local Sched = require("sched")
    check(not Sched.matches(nil, { min = 0, wday = 1, month = 1 }), "nil schedule never matches")
    check(not Sched.matches({ enabled = false }, { min = 0, wday = 1, month = 1 }),
        "disabled schedule never matches")
    check(Sched.matches({ enabled = true }, { min = 600, wday = 3, month = 6 }),
        "schedule without constraints always matches")
    -- normal window 09:00-17:00
    local day = { enabled = true, from = 540, to = 1020 }
    check(Sched.matches(day, { min = 600, wday = 1, month = 1 }), "inside a normal window")
    check(not Sched.matches(day, { min = 60, wday = 1, month = 1 }), "outside a normal window")
    check(not Sched.matches(day, { min = 1020, wday = 1, month = 1 }), "window end is exclusive")
    -- overnight window 22:00-07:00
    local night = { enabled = true, from = 1320, to = 420 }
    check(Sched.matches(night, { min = 1380, wday = 1, month = 1 }), "overnight window after midnight start")
    check(Sched.matches(night, { min = 120, wday = 1, month = 1 }), "overnight window before morning end")
    check(not Sched.matches(night, { min = 600, wday = 1, month = 1 }), "overnight window excludes daytime")
    -- day + month constraints
    local weekend = { enabled = true, days = { [1] = true, [7] = true } }
    check(Sched.matches(weekend, { min = 0, wday = 7, month = 1 }), "day set matches Saturday")
    check(not Sched.matches(weekend, { min = 0, wday = 3, month = 1 }), "day set excludes Tuesday")
    local winter = { enabled = true, months = { [12] = true, [1] = true, [2] = true } }
    check(Sched.matches(winter, { min = 0, wday = 1, month = 12 }), "month set matches December")
    check(not Sched.matches(winter, { min = 0, wday = 1, month = 7 }), "month set excludes July")
end

-- Result -------------------------------------------------------------------------

print("")
if failures > 0 then
    print(failures .. " test(s) FAILED")
    os.exit(1)
else
    print("all tests passed")
end
