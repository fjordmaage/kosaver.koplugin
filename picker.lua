--[[--
Pure-Lua weighted image picker for KOSaver.

The algorithm, in one breath: every image has a weight of 1 + its stars.
Recently shown images sit in a cooldown window (a fraction of the whole
collection), but each image's own exclusion shrinks with its weight:
an unstarred image is excluded for the full window, a 4-star image for a
fifth of it (never less than one pick). The next image is drawn at
random from the eligible rest, proportionally to weight.

That gives:
  - unstarred images never repeat until a good chunk of the collection
    has been shown (what makes a rotation *feel* random),
  - starred images may come around sooner AND are drawn more often, so
    stars genuinely raise frequency even in large collections — but no
    image is ever shown twice in a row,
  - unstarred images still appear, with weight 1,
  - O(n) work per pick with no persistent shuffle state to corrupt.

This module has no KOReader dependencies so it can be unit-tested with
any plain Lua interpreter.
]]

local Picker = {}

--- Weight of an image with a given star count.
function Picker.weight(stars)
    return 1 + (stars or 0)
end

--- Stars with the new-image boost applied: an image first seen less
--- than boost.days ago counts as having boost.stars extra stars, so new
--- wallpapers show up quickly instead of waiting to win the lottery.
-- A first_seen of 0 or nil means "not new" (images present when the
-- plugin was first installed are recorded that way).
function Picker.effectiveStars(stars, first_seen, now, boost)
    local s = stars or 0
    if boost and boost.enabled and first_seen and first_seen > 0
        and (now - first_seen) < (boost.days or 14) * 86400 then
        s = s + (boost.stars or 2)
    end
    return s
end

--- Choose the next image key.
-- @param files array of image keys (any unique strings), may be empty
-- @param opts table:
--   stars    map key -> star count (absent = 0)
--   banned   map key -> true for images never to show
--   history  array of previously shown keys, oldest first
--   cooldown fraction (0..1) of the collection excluded as "recently
--            shown", measured against the most recent history entries
--            (default 0.5)
--   rng      function() -> [0,1) (default math.random)
-- @return the chosen key, or nil when nothing is eligible
function Picker.pick(files, opts)
    opts = opts or {}
    local stars = opts.stars or {}
    local banned = opts.banned or {}
    local history = opts.history or {}
    local rng = opts.rng or math.random

    local active = {}
    for _, f in ipairs(files) do
        if not banned[f] then
            active[#active + 1] = f
        end
    end
    local n = #active
    if n == 0 then
        return nil
    end
    if n == 1 then
        return active[1]
    end

    -- Cooldown window: how many of the most recently shown *distinct*
    -- images are ineligible. Each image's own exclusion span shrinks with
    -- its weight (minimum 1: nothing ever repeats back to back).
    local cooldown = opts.cooldown
    if cooldown == nil then
        cooldown = 0.5
    end
    local window = math.floor(n * cooldown)
    if window > n - 1 then
        window = n - 1 -- always leave at least one eligible image
    end
    -- Rank the recent distinct keys: 1 = most recent.
    local rank = {}
    local ranked = 0
    local scan = window > 1 and window or 1
    for i = #history, 1, -1 do
        if ranked >= scan then
            break
        end
        local k = history[i]
        if not rank[k] then
            ranked = ranked + 1
            rank[k] = ranked
        end
    end

    local eligible, total = {}, 0
    for _, f in ipairs(active) do
        local w = Picker.weight(stars[f])
        local span = math.floor(window / w)
        if span < 1 then
            span = 1
        end
        local rk = rank[f]
        if not rk or rk > span then
            total = total + w
            eligible[#eligible + 1] = { key = f, weight = w }
        end
    end
    if #eligible == 0 then
        -- Collection shrank below the stored history: fall back to all
        -- active images rather than showing nothing.
        for _, f in ipairs(active) do
            local w = Picker.weight(stars[f])
            total = total + w
            eligible[#eligible + 1] = { key = f, weight = w }
        end
    end

    local r = rng() * total
    local acc = 0
    for _, e in ipairs(eligible) do
        acc = acc + e.weight
        if r < acc then
            return e.key
        end
    end
    return eligible[#eligible].key -- floating-point edge
end

--- Append a shown key to the history, trimming old entries.
-- @return the same history table, for convenience
function Picker.pushHistory(history, key, max_len)
    history[#history + 1] = key
    max_len = max_len or 256
    while #history > max_len do
        table.remove(history, 1)
    end
    return history
end

return Picker
