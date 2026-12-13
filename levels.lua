--[[--
Contrast-stretch (auto levels) for KOSaver's e-ink optimization.

E-ink panels have a narrow contrast range; an image that only uses gray
values 60..200 wastes a good part of it. This computes a 256-entry
lookup table that drags the image's effective black and white points to
0 and 255, clipping a small percentile at each end so single stray
pixels don't defeat the stretch.

Pure Lua, no KOReader dependencies, so it can be unit-tested.
]]

local Levels = {}

--- Compute a LUT from a grayscale histogram.
-- @param hist array of 256 counts, hist[v+1] = number of pixels with value v
-- @param opts table:
--   clip     fraction of pixels to clip at each end (default 0.005)
--   strength 0..1, how far to move each value toward the stretched one
--            (1 = full stretch, 0 = identity; default 1)
-- @return lut array of 256 output values, lut[v+1] for input v
function Levels.computeLUT(hist, opts)
    opts = opts or {}
    local clip = opts.clip or 0.005
    local strength = opts.strength
    if strength == nil then
        strength = 1
    end

    local lut = {}
    local function identity()
        for i = 1, 256 do
            lut[i] = i - 1
        end
        return lut
    end

    local total = 0
    for i = 1, 256 do
        total = total + (hist[i] or 0)
    end
    if total == 0 or strength <= 0 then
        return identity()
    end

    local target = total * clip
    local lo, hi = 0, 255
    local acc = 0
    for i = 1, 256 do
        acc = acc + (hist[i] or 0)
        if acc > target then
            lo = i - 1
            break
        end
    end
    acc = 0
    for i = 256, 1, -1 do
        acc = acc + (hist[i] or 0)
        if acc > target then
            hi = i - 1
            break
        end
    end
    if hi <= lo then
        return identity()
    end

    for i = 1, 256 do
        local v = i - 1
        local m = (v - lo) * 255 / (hi - lo)
        if m < 0 then
            m = 0
        elseif m > 255 then
            m = 255
        end
        lut[i] = math.floor(v + (m - v) * strength + 0.5)
    end
    return lut
end

return Levels
