-- EbonBuilds: modules/weights/Weights.lua
-- Responsibility: read/write echo weights stored on the active build,
-- plus the effective-weight resolver that layers priorityPool + buckets
-- on top of the per-name weight table.

EbonBuilds.Weights = {}

function EbonBuilds.Weights.Init()
    -- Storage now lives on each build; nothing to pre-allocate globally.
end

-- Returns the weight for the named echo on the active build, or 0.
function EbonBuilds.Weights.Get(echoName)
    local weights = EbonBuilds.Build.GetActiveWeights()
    if not weights then return 0 end
    return weights[echoName] or 0
end

-- Persists a weight value. value must be an integer >= 0; invalid input is ignored.
-- No-op if there is no active build.
function EbonBuilds.Weights.Set(echoName, value)
    if type(value) ~= "number" then return end
    local intVal = math.floor(value)
    if intVal < 0 then return end
    local weights = EbonBuilds.Build.GetActiveWeights()
    if not weights then return end
    weights[echoName] = intVal
end

------------------------------------------------------------------------
-- Live granted-echo inventory (from ProjectEbonhold.PerkService)
------------------------------------------------------------------------

-- Returns a set { [spellId] = true } of echoes the player currently owns
-- (granted + locked). Wrapped in pcall — failure returns an empty set so
-- buckets behave as "open" rather than crashing automation.
function EbonBuilds.Weights.BuildGrantedSet()
    local set = {}
    if not ProjectEbonhold or not ProjectEbonhold.PerkService then return set end
    local svc = ProjectEbonhold.PerkService

    if svc.GetGrantedPerks then
        local ok, granted = pcall(svc.GetGrantedPerks)
        if ok and type(granted) == "table" then
            for _, entries in pairs(granted) do
                if type(entries) == "table" then
                    for _, e in ipairs(entries) do
                        if e and e.spellId then set[e.spellId] = true end
                    end
                end
            end
        end
    end

    if svc.GetLockedPerks then
        local ok, locked = pcall(svc.GetLockedPerks)
        if ok and type(locked) == "table" then
            for _, e in ipairs(locked) do
                if e and e.spellId then set[e.spellId] = true end
            end
        end
    end

    return set
end

------------------------------------------------------------------------
-- Effective-weight resolver
-- Resolution order:
--   1. spellId in settings.priorityPool       -> priorityWeight   ("priority")
--   2. spellId in settings.priorityPool2      -> priority2Weight  ("priority2")
--   3. spellId in any bucket in settings.buckets:
--        any bucket member in grantedSet      -> bucketSatisfiedWeight ("bucket-satisfied")
--        otherwise                            -> bucketOpenWeight  ("bucket-open")
--   4. fallback                               -> name-keyed weight ("name")
-- grantedSet may be nil/empty for peak computation (treat all buckets as open).
------------------------------------------------------------------------

function EbonBuilds.Weights.GetEffective(entry, settings, grantedSet)
    if not entry then return 0, "name" end
    settings = settings or {}
    grantedSet = grantedSet or {}
    local spellId = entry.spellId

    if spellId and settings.priorityPool and settings.priorityPool[spellId] then
        return settings.priorityWeight or 0, "priority"
    end

    if spellId and settings.priorityPool2 and settings.priorityPool2[spellId] then
        return settings.priority2Weight or 0, "priority2"
    end

    if spellId and settings.buckets then
        for i = 1, #settings.buckets do
            local bucket = settings.buckets[i]
            if bucket and bucket.spellIds and bucket.spellIds[spellId] then
                -- "bucket-always-satisfied" vs "bucket-satisfied" are
                -- intentionally separate sources even though they return the
                -- same weight: the banish step in Automation.lua treats
                -- naturally-satisfied bucket members as real dupes (safe to
                -- banish) but must NOT banish always-satisfied members
                -- because the server's pool linkage means banishing the
                -- common/uncommon variant removes the rare from the pool.
                if bucket.alwaysSatisfied then
                    return settings.bucketSatisfiedWeight or 1, "bucket-always-satisfied"
                end
                for memberId in pairs(bucket.spellIds) do
                    if grantedSet[memberId] then
                        return settings.bucketSatisfiedWeight or 1, "bucket-satisfied"
                    end
                end
                return settings.bucketOpenWeight or 0, "bucket-open"
            end
        end
    end

    return EbonBuilds.Weights.Get(entry.name) or 0, "name"
end
