--[[--
E-ink image optimization for KOSaver.

Takes a source image and produces a grayscale PNG sized exactly for the
device's screen, with the contrast range stretched so the image uses the
panel's full (and limited) dynamic range: the black point and white
point are dragged out with a small percentile clip, so no contrast is
wasted on values the image never reaches.

Scaling modes:
  fill    scale to cover the screen and crop the overflow (default);
          the crop position is chosen with `align`, so several variants
          of the same image can be made from different crops
  fit     scale to fit entirely, white borders on the short side
  stretch ignore aspect ratio

Dithering is deliberately NOT applied here: KOReader/the e-ink driver
dithers at display time, and pre-dithered pixels would be dithered
twice. The output is clean 8-bit grayscale.

This module needs KOReader (BlitBuffer, RenderImage); the LUT math
lives in levels.lua, which is pure and unit-tested.
]]

local Blitbuffer = require("ffi/blitbuffer")
local RenderImage = require("ui/renderimage")

local Levels = require("levels")

local ImageProc = {}

--- Process one image.
-- @param src path of the source image
-- @param out path of the PNG to write
-- @param opts table:
--   width, height target size in pixels (required)
--   mode  "fill" | "fit" | "stretch" (default "fill")
--   align crop position for "fill": "center" (default), "top",
--         "bottom", "left", "right"
--   clip     percentile clipped at each end for the contrast stretch
--            (default 0.005)
--   strength contrast stretch strength 0..1 (default 1; 0 disables)
-- @return true, or nil + error message
function ImageProc.process(src, out, opts)
    local tw, th = opts.width, opts.height
    if not tw or not th or tw < 1 or th < 1 then
        return nil, "no target size"
    end
    local bb = RenderImage:renderImageFile(src, false)
    if not bb then
        return nil, "could not decode image"
    end
    local sw, sh = bb:getWidth(), bb:getHeight()
    if sw < 1 or sh < 1 then
        bb:free()
        return nil, "empty image"
    end

    -- Scale (fill/fit keep aspect ratio; stretch does not).
    local mode = opts.mode or "fill"
    local scaled_w, scaled_h
    if mode == "stretch" then
        scaled_w, scaled_h = tw, th
    else
        local sx, sy = tw / sw, th / sh
        local sc = (mode == "fit") and math.min(sx, sy) or math.max(sx, sy)
        scaled_w = math.max(1, math.floor(sw * sc + 0.5))
        scaled_h = math.max(1, math.floor(sh * sc + 0.5))
    end
    bb = RenderImage:scaleBlitBuffer(bb, scaled_w, scaled_h) -- frees the original

    -- Compose into a grayscale target of exactly the screen size.
    local target = Blitbuffer.new(tw, th, Blitbuffer.TYPE_BB8)
    target:fill(Blitbuffer.COLOR_WHITE)
    local align = opts.align or "center"
    local function place(scaled, t)
        -- offsets for one axis: where to read from (source) / write to (target)
        if scaled > t then
            local over = scaled - t
            local o
            if align == "top" or align == "left" then
                o = 0
            elseif align == "bottom" or align == "right" then
                o = over
            else
                o = math.floor(over / 2)
            end
            return o, 0, t
        else
            return 0, math.floor((t - scaled) / 2), scaled
        end
    end
    local ox, dx, w = place(scaled_w, tw)
    local oy, dy, h = place(scaled_h, th)
    target:blitFrom(bb, dx, dy, ox, oy, w, h)
    bb:free()

    -- Contrast stretch via a histogram + LUT.
    local strength = opts.strength
    if strength == nil then
        strength = 1
    end
    if strength > 0 then
        local hist = {}
        for i = 1, 256 do
            hist[i] = 0
        end
        -- Sample every other pixel on big images: plenty for a histogram.
        local step = (tw * th > 600000) and 2 or 1
        for y = 0, th - 1, step do
            for x = 0, tw - 1, step do
                local v = target:getPixel(x, y):getColor8().a
                hist[v + 1] = hist[v + 1] + 1
            end
        end
        local lut = Levels.computeLUT(hist, { clip = opts.clip or 0.005, strength = strength })
        local is_identity = true
        for i = 1, 256 do
            if lut[i] ~= i - 1 then
                is_identity = false
                break
            end
        end
        if not is_identity then
            local Color8 = Blitbuffer.Color8
            for y = 0, th - 1 do
                for x = 0, tw - 1 do
                    local v = target:getPixel(x, y):getColor8().a
                    target:setPixel(x, y, Color8(lut[v + 1]))
                end
            end
        end
    end

    local ok, err = pcall(function()
        target:writePNG(out)
    end)
    target:free()
    if not ok then
        os.remove(out)
        return nil, tostring(err)
    end
    return true
end

return ImageProc
