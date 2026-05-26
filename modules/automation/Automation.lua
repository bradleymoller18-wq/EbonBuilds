-- EbonBuilds: modules/automation/Automation.lua
-- Responsibility: evaluate offered echo choices against the active build's
-- automation thresholds and execute the optimal action (banish -> reroll ->
-- freeze -> select). Pre-hooks PerkUI.Show so automation runs before the
-- native UI appears.
--
-- Freeze rules (re-enabled after the game added more freeze charges):
--   - 2+ new priority-1 echoes offered: freeze the lowest-scored, re-eval,
--     repeat until only one new priority-1 remains, then select it.
--   - Frozen carry-over + 1+ new priority echo (priority-1 or priority-2):
--     select the highest-scored new priority; the frozen card carries to
--     the next roll.
--   - If freeze charges are exhausted (or FreezePerk is rejected), fall
--     back to the existing manual-pause behavior so the user picks by hand.

EbonBuilds.Automation = {}

local FAMILY_MAP = {
    Tank = "Tank", Survivability = "Survivability", Healer = "Healer",
    Caster = "Caster", ["Caster DPS"] = "Caster",
    Melee  = "Melee",  ["Melee DPS"]  = "Melee",
    Ranged = "Ranged", ["Ranged DPS"] = "Ranged",
    None   = "No family",
}

local EVAL_DELAY = 0.3  -- seconds before evaluating (lowered for snappier auto-roll)

local evalTimerFrame    = nil
local evalTimerElapsed  = 0
local evalTimerActive   = false
local pendingChoices    = nil
local origPerkUIShow    = nil

------------------------------------------------------------------------
-- Internal helpers
------------------------------------------------------------------------

local function StartEvalTimer()
    if not evalTimerFrame then
        evalTimerFrame = CreateFrame("Frame")
        evalTimerFrame:SetScript("OnUpdate", function(self, dt)
            evalTimerElapsed = evalTimerElapsed + dt
            if evalTimerElapsed >= EVAL_DELAY then
                evalTimerActive = false
                evalTimerFrame:Hide()
                if EbonBuilds.Automation.Evaluate() then
                    pendingChoices = nil
                    return
                end
                -- Automation couldn't act, show the native perk UI
                if pendingChoices and origPerkUIShow then
                    origPerkUIShow(pendingChoices)
                end
                pendingChoices = nil
            end
        end)
    end
    evalTimerElapsed = 0
    evalTimerActive = true
    evalTimerFrame:Show()
end

local function GetRunData()
    if EbonholdPlayerRunData and EbonholdPlayerRunData.remainingBanishes ~= nil then
        return EbonholdPlayerRunData
    end
    if ProjectEbonhold and ProjectEbonhold.PlayerRunService then
        local get = ProjectEbonhold.PlayerRunService.GetCurrentData
        if get then return get() end
    end
    return nil
end

local function ScoreChoice(choice, settings, grantedSet)
    local spellId = choice.spellId
    local name = GetSpellInfo(spellId)
    if not name then return nil end
    local data = ProjectEbonhold.PerkDatabase[spellId]
    if not data then return nil end
    local entry = {
        spellId   = spellId,
        name      = name,
        quality   = choice.quality,
        families  = data.families,
        classMask = data.classMask,
    }
    local weight, source = EbonBuilds.Weights.GetEffective(entry, settings, grantedSet)
    local score  = EbonBuilds.Scoring.Score(entry, weight or 0, settings)
    return {
        index           = 0,
        spellId         = spellId,
        name            = name,
        quality         = choice.quality,
        score           = score,
        entry           = entry,
        data            = data,
        isFrozen        = choice.isFrozen,
        isCarried       = choice.isCarried,
        -- justFrozen is set locally by ProjectEbonhold's freeze-ack handler
        -- on the card we just froze in the current round. The server does
        -- NOT flip isFrozen for same-round freezes, so without reading
        -- justFrozen our re-eval (scheduled below in branch 1.5) would see
        -- the just-frozen card as a fresh priority-1 again and try to
        -- freeze it twice — or pick it when we wanted to pick the other.
        justFrozen      = choice.justFrozen,
        weightSource     = source,
        bucketSatisfied  = (source == "bucket-satisfied"),
        alwaysSatisfied  = (source == "bucket-always-satisfied"),
        isPriority       = (source == "priority"),
        isPriority2      = (source == "priority2"),
    }
end

local function NormFamily(f) return FAMILY_MAP[f] end

local function IsProtected(data, whitelist)
    if not whitelist or next(whitelist) == nil then return false end
    local families = data.families
    if not families or #families == 0 then
        return whitelist["No family"] or false
    end
    for _, fam in ipairs(families) do
        local key = NormFamily(fam) or fam
        if whitelist[key] then return true end
    end
    return false
end

local function ScoreLockedEcho(lockedId, settings, grantedSet)
    local name = GetSpellInfo(lockedId)
    if not name then return 0 end
    local data = ProjectEbonhold.PerkDatabase[lockedId]
    if not data then return 0 end
    local entry = {
        spellId   = lockedId,
        name      = name,
        quality   = data.quality or 0,
        families  = data.families,
        classMask = data.classMask,
    }
    local w = EbonBuilds.Weights.GetEffective(entry, settings, grantedSet) or 0
    return EbonBuilds.Scoring.Score(entry, w, settings)
end

local function UpdateStat(build, key)
    if build and build.stats then
        build.stats[key] = (build.stats[key] or 0) + 1
    end
end

local function LogAndToast(scored, action, targetIndex)
    EbonBuilds.Toast.ShowAutomationResult(scored, action, targetIndex)
    EbonBuilds.Session.LogAction(scored, action, targetIndex)
end

------------------------------------------------------------------------
-- Action attempts (called in priority order)
------------------------------------------------------------------------

local function TrySelect(scored, settings, build)
    local banList = settings.echoBanList or {}
    local nonBanned, all = {}, {}
    for _, s in ipairs(scored) do
        if s.isBanned and s.isProtected then
            -- Ignored: banned but family-protected
        else
            all[#all + 1] = s
            if not banList[s.spellId] then
                nonBanned[#nonBanned + 1] = s
            end
        end
    end
    local candidates = #nonBanned > 0 and nonBanned or all
    if #candidates == 0 then return false, nil end

    table.sort(candidates, function(a, b) return a.score > b.score end)

    local pick
    if #nonBanned == 0 and settings.echoBanAllMode == "random" then
        pick = candidates[math.random(1, #candidates)]
    else
        pick = candidates[1]
    end

    ProjectEbonhold.PerkService.SelectPerk(pick.spellId)
    UpdateStat(build, "picks")
    return true, pick
end

local function AnnotateScored(scored, banList, whitelist, lockedList)
    for _, s in ipairs(scored) do
        s.isBanned    = banList[s.spellId] and true or false
        s.isProtected = IsProtected(s.data, whitelist)
        s.isLocked    = false
        for _, lockedId in ipairs(lockedList) do
            if lockedId and lockedId == s.spellId then
                s.isLocked = true
                break
            end
        end
    end
end

------------------------------------------------------------------------
-- Main evaluation entry point
------------------------------------------------------------------------

function EbonBuilds.Automation.Evaluate()
    local build = EbonBuilds.Build.GetActive()
    if not build or not build.automationEnabled then return false end

    local choices = ProjectEbonhold.PerkService.GetCurrentChoice()
    if not choices or #choices == 0 then return false end

    local settings   = EbonBuilds.Scoring.GetEffectiveSettings()
    local runData    = GetRunData()
    local lockedList = build.lockedEchoes or {}
    local grantedSet = EbonBuilds.Weights.BuildGrantedSet()

    local _, peakScore = EbonBuilds.Scoring.ComputePeak(build.class, settings)
    if not peakScore or peakScore == 0 then peakScore = 1 end

    -- Score all offered choices
    local scored = {}
    for i, choice in ipairs(choices) do
        local s = ScoreChoice(choice, settings, grantedSet)
        if s then
            s.index = i -- 1-based
            scored[#scored + 1] = s
        end
    end
    if #scored == 0 then return false end

    local banList    = settings.echoBanList or {}
    local whitelist  = settings.banishFamilyWhitelist or {}
    AnnotateScored(scored, banList, whitelist, lockedList)

    -- PRE-CHECK: if any offered echo matches a locked echo slot, select it
    for _, s in ipairs(scored) do
        for _, lockedId in ipairs(lockedList) do
            if lockedId and lockedId == s.spellId then
                ProjectEbonhold.PerkService.SelectPerk(s.spellId)
                UpdateStat(build, "picks")
                LogAndToast(scored, "Select (Locked)", s.index)
                return true
            end
        end
    end

    --------------------------------------------------------------------
    -- 1. TRY BANISH — only burn a banish charge when the would-be-picked
    -- echo is itself a dupe (banned or bucket-satisfied). If a priority or
    -- high-weight non-dupe is already in hand, skip banishing and let
    -- select fire — no point paying a banish to clean up cards we wouldn't
    -- pick anyway.
    --------------------------------------------------------------------
    if runData and (runData.remainingBanishes or 0) > 0 then
        local topPick, topScore = nil, nil
        for _, s in ipairs(scored) do
            if not s.isBanned and (topScore == nil or s.score > topScore) then
                topPick = s
                topScore = s.score
            end
        end
        -- alwaysSatisfied counts toward "top pick is a dupe" so we still
        -- gate the banish step (and fall through to reroll afterward), but
        -- alwaysSatisfied members are NOT banishable themselves — banishing
        -- a common/uncommon variant of a rare-only echo (e.g. Brutal Might)
        -- removes the rare from the pool too.
        local topIsDupe = topPick and (banList[topPick.spellId]
            or topPick.bucketSatisfied or topPick.alwaysSatisfied)
        if topIsDupe then
            for _, s in ipairs(scored) do
                if not s.isFrozen and not s.isCarried and (banList[s.spellId] or s.bucketSatisfied) then
                    if not s.isProtected then
                        local ok = ProjectEbonhold.PerkService.BanishPerk(s.index - 1)
                        if ok then
                            UpdateStat(build, "banishesUsed")
                            LogAndToast(scored, s.bucketSatisfied and "Banish (Bucket Dupe)" or "Banish", s.index)
                            return true
                        end
                    end
                end
            end
        end
    end

    -- Restore original display order (left-to-right by index) after the
    -- banish step may have re-sorted by score.
    table.sort(scored, function(a, b) return a.index < b.index end)

    --------------------------------------------------------------------
    -- Bucket priority echoes for the freeze/pick decisions below.
    --   frozenOffered = any flavor of "this card is frozen":
    --                     isFrozen   = newly frozen this round, will carry
    --                     isCarried  = frozen in a prior round, now riding
    --                     justFrozen = locally set by PE's freeze-ack
    --                                  handler on the same-round freeze
    --                                  target (isFrozen stays false because
    --                                  the server doesn't re-parse the
    --                                  choice — see ScoreChoice's note).
    --                   Counting all three keeps branch 1.6 from picking
    --                   the freshly-frozen card by mistake on re-eval.
    --   newPriority1  = freshly-offered, non-banned priority-1 candidates
    --                   (excludes anything already protected — no point
    --                   spending another charge re-freezing them)
    --   newPriority2  = same, for priority-2
    --------------------------------------------------------------------
    local frozenOffered = 0
    local newPriority1, newPriority2 = {}, {}
    for _, s in ipairs(scored) do
        if s.isFrozen or s.isCarried or s.justFrozen then
            frozenOffered = frozenOffered + 1
        elseif not s.isBanned then
            if s.isPriority then
                newPriority1[#newPriority1 + 1] = s
            elseif s.isPriority2 then
                newPriority2[#newPriority2 + 1] = s
            end
        end
    end

    local freezeCharges = (runData and ((runData.totalFreezes or 0) - (runData.usedFreezes or 0))) or 0

    local function ShowNativeUI()
        local fresh = ProjectEbonhold.PerkService.GetCurrentChoice() or pendingChoices
        if origPerkUIShow and fresh then
            origPerkUIShow(fresh)
        end
    end

    local function PauseManual(reason)
        EbonBuilds.Toast.Show("|cffffcc00Auto-select paused:|r " .. reason)
        ShowNativeUI()
    end

    --------------------------------------------------------------------
    -- 1.5. FREEZE EXTRAS ON PRIORITY-1 TIE
    -- 2+ new priority-1 echoes: freeze the lowest-scored so it carries
    -- to the next roll, then return — the UpdateSinglePerk hook will
    -- re-fire Evaluate after the server acks the freeze. The chain
    -- naturally drains the tie:
    --   2 new P1   → freeze 1            → re-eval → branch 1.6 picks the other
    --   3 new P1   → freeze 1 → re-eval  → freeze 1 → re-eval → branch 1.6 picks
    --   frozen + 2 new P1 → freeze 1 new → re-eval → branch 1.6 picks the other
    -- If charges are gone (or FreezePerk is rejected by the server cap
    -- or an in-flight freeze), fall back to manual pause.
    --------------------------------------------------------------------
    if settings.pauseOnPriorityTie ~= false and #newPriority1 >= 2 then
        if freezeCharges > 0 then
            table.sort(newPriority1, function(a, b) return a.score < b.score end)
            local target = newPriority1[1]
            local ok = ProjectEbonhold.PerkService.FreezePerk(target.index - 1)
            if ok then
                UpdateStat(build, "freezesUsed")
                LogAndToast(scored, "Freeze (Priority Tie)", target.index)
                -- Surface the native UI as a safety net (the player at
                -- least sees the frozen card + remaining picks if the
                -- auto-flow below stalls).
                ShowNativeUI()
                -- Restart the eval timer. PE's freeze handler does NOT
                -- re-fire PerkUI.Show or UpdateSinglePerk after the ack —
                -- it only flips justFrozen locally on the choice item.
                -- Without this manual re-arm, nothing ever re-runs
                -- Evaluate, so branch 1.6 never gets a chance to auto-pick
                -- the remaining priority. The 0.3s delay is enough for
                -- the freeze ack to land in practice; if it hasn't, the
                -- re-eval no-ops and the UI stays up for manual pick.
                StartEvalTimer()
                return true
            end
            -- FreezePerk rejected (in-flight / server cap) → fall through to manual pause
        end
        PauseManual("pick one priority echo")
        return true
    end

    --------------------------------------------------------------------
    -- 1.6. FROZEN CARRY-OVER + NEW PRIORITY → AUTO-PICK THE NEW PRIORITY
    -- A frozen card already paid its charge; if a new priority-1 or
    -- priority-2 lands alongside it, grab the new one and let the frozen
    -- card ride to the next roll. Priority-1 beats priority-2 if both
    -- are offered. (Multiple new priority-1s would have been routed
    -- through 1.5 above, so at most 1 new P1 reaches this point.)
    --------------------------------------------------------------------
    if settings.pauseOnFrozenPriority ~= false
       and frozenOffered >= 1 and (#newPriority1 >= 1 or #newPriority2 >= 1) then
        local pool = (#newPriority1 >= 1) and newPriority1 or newPriority2
        table.sort(pool, function(a, b) return a.score > b.score end)
        local pick = pool[1]
        ProjectEbonhold.PerkService.SelectPerk(pick.spellId)
        UpdateStat(build, "picks")
        LogAndToast(scored, "Select (Frozen + Priority)", pick.index)
        return true
    end

    --------------------------------------------------------------------
    -- 1.7. PRIORITY-2 RANDOM PICK
    -- Priority-2 echoes are all interchangeable (e.g. blue-rare Adaptive
    -- power bonuses). When zero priority-1 candidates are offered and 2+
    -- priority-2s are present, pick one at random — score-based selection
    -- would always favor the same one each run.
    --------------------------------------------------------------------
    if #newPriority1 == 0 and #newPriority2 >= 2 then
        local pick = newPriority2[math.random(1, #newPriority2)]
        ProjectEbonhold.PerkService.SelectPerk(pick.spellId)
        UpdateStat(build, "picks")
        LogAndToast(scored, "Select (P2 Random)", pick.index)
        return true
    end

    --------------------------------------------------------------------
    -- 2. TRY REROLL — if the would-be-selected echo (highest-scored non-banned)
    -- is a bucket-satisfied dupe, burn a reroll instead of picking it. Covers
    -- the "all 3 are dupes" case naturally and also "2 dupes + 1 unweighted
    -- echo where the dupe ranks higher on quality bonus".
    --------------------------------------------------------------------
    if runData and (runData.totalRerolls or 0) - (runData.usedRerolls or 0) > 0 then
        local topPick, topScore = nil, nil
        for _, s in ipairs(scored) do
            if not s.isBanned and (topScore == nil or s.score > topScore) then
                topPick = s
                topScore = s.score
            end
        end
        if topPick and (topPick.bucketSatisfied or topPick.alwaysSatisfied) then
            local ok = ProjectEbonhold.PerkService.RequestReroll()
            if ok then
                UpdateStat(build, "rerollsUsed")
                LogAndToast(scored, "Reroll (Top is Dupe)", 0)
                return true
            end
        end
    end

    -- Auto-freeze removed per user preference: freezing is now manual.

    --------------------------------------------------------------------
    -- 4. SELECT (fallback)
    --------------------------------------------------------------------
    local ok, pick = TrySelect(scored, settings, build)
    if ok and pick then
        LogAndToast(scored, "Select", pick.index)
    end
    return ok
end

------------------------------------------------------------------------
-- Hook installation
------------------------------------------------------------------------

function EbonBuilds.Automation.Init()
    if not ProjectEbonhold or not ProjectEbonhold.PerkUI then return end
    if ProjectEbonhold.PerkUI._ebonBuildsHooked then return end

    local PerkUI = ProjectEbonhold.PerkUI

    -- Pre-hook Show: suppress the native UI and start a delayed evaluation.
    -- A timer gives the game time to fully set up the choice data before
    -- automation tries to act on it, preventing race conditions that cause
    -- the perk window to disappear without any action being taken.
    origPerkUIShow = PerkUI.Show
    PerkUI.Show = function(choices)
        pendingChoices = choices
        StartEvalTimer()
    end

    -- Post-hook UpdateSinglePerk if it exists: called after a banish
    -- replacement animates the card. Guarded because ProjectEbonhold doesn't
    -- always assign this method — hooksecurefunc on a nil throws and would
    -- abort the rest of init.
    if type(PerkUI.UpdateSinglePerk) == "function" then
        hooksecurefunc(PerkUI, "UpdateSinglePerk", function()
            StartEvalTimer()
        end)
    end

    PerkUI._ebonBuildsHooked = true
end
