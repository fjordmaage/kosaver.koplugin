--[[--
Variant-name handling for KOSaver.

A "variant" is a processed version of an image (e-ink optimized, cropped
differently, ...) living next to the original as
    <base>.kosaver-v<N>.<ext>
Variants of one image form a group; only one file per group is in the
shuffle at a time, and stars/history are kept per group, so re-cropping
an image never loses its rating.

Pure Lua, no KOReader dependencies.
]]

local Variants = {}

--- Split a (relative) path into its group base and variant number.
-- "sub/pic.jpg"            -> "sub/pic", nil   (an original)
-- "sub/pic.kosaver-v2.png" -> "sub/pic", 2
-- "noext"                  -> "noext",   nil
function Variants.parse(relpath)
    local stem = relpath:gsub("%.[^./]+$", "") -- strip the extension, if any
    local base, v = stem:match("^(.*)%.kosaver%-v(%d+)$")
    if base then
        return base, tonumber(v)
    end
    return stem, nil
end

--- File name for variant number v of a group base.
function Variants.variantName(base, v, ext)
    return base .. ".kosaver-v" .. v .. "." .. (ext or "png")
end

return Variants
