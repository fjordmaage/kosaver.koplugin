--[[--
Collection schedule matching for KOSaver.

A collection can carry a schedule: a daily time window (which may wrap
past midnight), a set of weekdays, and a set of months. When schedules
are in use, the sleep image is drawn from every collection whose
schedule matches "now"; a constraint that is absent (nil or empty)
matches everything.

Pure Lua, no KOReader dependencies.
]]

local Sched = {}

--- Does this schedule match the given moment?
-- @param s schedule table or nil:
--   enabled boolean
--   from, to minutes since midnight (0..1439); equal/absent = all day;
--            from > to means an overnight window (e.g. 22:00-07:00)
--   days    set {[wday]=true} with os.date wday (1 = Sunday), or nil
--   months  set {[month]=true}, or nil
-- @param now {min=minutes since midnight, wday=1..7, month=1..12}
function Sched.matches(s, now)
    if not s or not s.enabled then
        return false
    end
    if s.months and next(s.months) and not s.months[now.month] then
        return false
    end
    if s.days and next(s.days) and not s.days[now.wday] then
        return false
    end
    local from, to = s.from, s.to
    if from and to and from ~= to then
        local t = now.min
        if from < to then
            if t < from or t >= to then
                return false
            end
        else -- overnight window
            if t < from and t >= to then
                return false
            end
        end
    end
    return true
end

--- Build the "now" table from a timestamp (defaults to the present).
function Sched.nowTable(t)
    local d = os.date("*t", t)
    return { min = d.hour * 60 + d.min, wday = d.wday, month = d.month }
end

return Sched
