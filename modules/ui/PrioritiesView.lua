-- EbonBuilds: modules/ui/PrioritiesView.lua
-- Responsibility: render the Priorities tab.
-- Two modes (radio-toggle at top): Priority Pool, Buckets.
-- Both modes share the same per-quality-checkbox row layout but bind
-- checkbox clicks to different settings tables.
--
-- Reads/writes BuildForm state.settings so unsaved edits persist across
-- tabs and Cancel reverts them.

EbonBuilds.PrioritiesView = {}

------------------------------------------------------------------------
-- Constants
------------------------------------------------------------------------

local QUALITY_LABELS = { [0]="C", [1]="UC", [2]="R", [3]="E", [4]="L" }
local QUALITY_COLORS = { [0]="ffffff", [1]="19ff19", [2]="0066ff", [3]="cc66ff", [4]="ff8000" }
local QUALITY_FULL   = { [0]="Common", [1]="Uncommon", [2]="Rare", [3]="Epic", [4]="Legendary" }

local CLASS_BITS = {
    WARRIOR = 1, PALADIN = 2, HUNTER = 4, ROGUE = 8, PRIEST = 16,
    DEATHKNIGHT = 32, SHAMAN = 64, MAGE = 128, WARLOCK = 256, DRUID = 1024,
}

local ROW_HEIGHT  = 28
local COL_ICON_W  = 32
local COL_QUAL_W  = 36
local NUM_QUALS   = 5

------------------------------------------------------------------------
-- Module state
------------------------------------------------------------------------

local viewFrame
local headerArea, listArea
local scrollFrame, scrollChild, scrollBar
local rowPool = {}
local echoList     = {}   -- class-filtered list of echo entries (name + qualities + spellIds)
local filteredList = {}   -- after search/quality filter

-- mode = "priority" | "priority2" | "bucket"
local mode = "priority"
local selectedBucketIdx = nil

-- header widgets (rebuilt on mode change)
local headerWidgets = {}

-- filter state (local to PrioritiesView; intentionally NOT shared with Filters.lua)
-- showAllClasses defaults true: the PerkDatabase's class masks are unreliable
-- for some echoes (e.g. Entropic Fusion is offered to Shaman despite the data
-- saying Hunter+Warlock only).
local filterState = { text = "", quality = nil, showAllClasses = true }

------------------------------------------------------------------------
-- Sibling cache — many echoes share a display name across multiple
-- spellIds (per-class variants). Marking one as priority must mark all
-- siblings, otherwise the version your class actually rolls isn't in the
-- pool. The cache maps lowercased base name -> { [quality] = {spellIds} }.
------------------------------------------------------------------------

local _siblingCache = nil

local function StripQualitySuffix(name)
    local out = name
    for _, suf in ipairs({ " %- Common$", " %- Uncommon$", " %- Rare$", " %- Epic$", " %- Legendary$" }) do
        local m = out:match("^(.+)" .. suf)
        if m then return m end
    end
    return out
end

local function GetSiblingCache()
    if _siblingCache then return _siblingCache end
    _siblingCache = {}
    if not ProjectEbonhold or not ProjectEbonhold.PerkDatabase then return _siblingCache end
    for sid, data in pairs(ProjectEbonhold.PerkDatabase) do
        if data.comment and data.comment ~= "" then
            local key = StripQualitySuffix(data.comment):lower()
            local q = data.quality or 0
            _siblingCache[key] = _siblingCache[key] or {}
            _siblingCache[key][q] = _siblingCache[key][q] or {}
            table.insert(_siblingCache[key][q], sid)
        end
    end
    return _siblingCache
end

local function SpellIdsFor(name, quality)
    local c = GetSiblingCache()
    local e = c[(name or ""):lower()]
    return (e and e[quality]) or { }
end

local function ExpandSet(set)
    -- For any spellId in `set`, add all its name+quality siblings too.
    if not set then return end
    local cache = GetSiblingCache()
    local toAdd = {}
    for sid in pairs(set) do
        local data = ProjectEbonhold.PerkDatabase and ProjectEbonhold.PerkDatabase[sid]
        if data and data.comment then
            local key = StripQualitySuffix(data.comment):lower()
            local siblings = cache[key] and cache[key][data.quality or 0]
            if siblings then
                for _, s2 in ipairs(siblings) do toAdd[s2] = true end
            end
        end
    end
    for sid in pairs(toAdd) do set[sid] = true end
end

------------------------------------------------------------------------
-- Settings access
------------------------------------------------------------------------

local function GetSettings()
    return EbonBuilds.BuildForm.GetEditingSettings()
end

local function MigrateMembership()
    -- One-shot pass to normalize legacy data: any spellId already in
    -- priorityPool or a bucket has its name+quality siblings added too,
    -- so the version the player actually rolls is always covered.
    local s = GetSettings()
    if s.priorityPool  then ExpandSet(s.priorityPool)  end
    if s.priorityPool2 then ExpandSet(s.priorityPool2) end
    if s.buckets then
        for _, b in ipairs(s.buckets) do
            if b.spellIds then ExpandSet(b.spellIds) end
        end
    end
end

-- Walk every saved build (not just the editing one) and expand its
-- priorityPool + buckets to cover all per-class sibling spellIds. Safe to
-- call at addon load — uses ProjectEbonhold.PerkDatabase (already loaded
-- by virtue of the addon dependency).
function EbonBuilds.PrioritiesView.MigrateAllBuilds()
    if not EbonBuildsDB or not EbonBuildsDB.builds then return end
    for _, build in pairs(EbonBuildsDB.builds) do
        if build.settings then
            if build.settings.priorityPool  then ExpandSet(build.settings.priorityPool)  end
            if build.settings.priorityPool2 then ExpandSet(build.settings.priorityPool2) end
            if build.settings.buckets then
                for _, b in ipairs(build.settings.buckets) do
                    if b.spellIds then ExpandSet(b.spellIds) end
                end
            end
        end
    end
end

local function GetPriorityPool()
    local s = GetSettings()
    s.priorityPool = s.priorityPool or {}
    return s.priorityPool
end

local function GetPriorityPool2()
    local s = GetSettings()
    s.priorityPool2 = s.priorityPool2 or {}
    return s.priorityPool2
end

local function GetBuckets()
    local s = GetSettings()
    s.buckets = s.buckets or {}
    return s.buckets
end

local function GetSelectedBucket()
    if not selectedBucketIdx then return nil end
    local buckets = GetBuckets()
    return buckets[selectedBucketIdx]
end

-- Returns the membership set the current row checkboxes bind to:
--   priority  mode -> settings.priorityPool
--   priority2 mode -> settings.priorityPool2
--   bucket    mode -> settings.buckets[selectedBucketIdx].spellIds (or nil if no bucket selected)
local function GetTargetSet()
    if mode == "priority"  then return GetPriorityPool()  end
    if mode == "priority2" then return GetPriorityPool2() end
    local bucket = GetSelectedBucket()
    return bucket and bucket.spellIds or nil
end

------------------------------------------------------------------------
-- Class filter
------------------------------------------------------------------------

local function ApplyClassFilter(list)
    -- Database has incomplete classMasks for some echoes (e.g. Entropic Fusion
    -- is listed as Hunter+Warlock but is rollable on Shaman). The "Show all
    -- classes" toggle bypasses this filter so the user can include those echoes.
    if filterState.showAllClasses then return list end
    local token
    if EbonBuilds.BuildForm and EbonBuilds.BuildForm.GetEditingClass then
        token = EbonBuilds.BuildForm.GetEditingClass()
    end
    if not token then
        local build = EbonBuilds.Build.GetActive()
        token = build and build.class
    end
    local bitVal = token and CLASS_BITS[token]
    if not bitVal then return list end
    local out = {}
    for i = 1, #list do
        local e = list[i]
        if not e.classMask or e.classMask == 0 or bit.band(e.classMask, bitVal) ~= 0 then
            out[#out + 1] = e
        end
    end
    return out
end

local function ApplyFilters(list)
    local text = filterState.text or ""
    local q    = filterState.quality
    if text == "" and not q then return list end
    local out = {}
    for i = 1, #list do
        local e = list[i]
        local ok = true
        if text ~= "" and not e.name:lower():find(text, 1, true) then ok = false end
        if ok and q and not (e.qualities and e.qualities[q]) then ok = false end
        if ok then out[#out + 1] = e end
    end
    return out
end

local function RebuildList()
    local raw = EbonBuilds.EchoTableRows.BuildSortedList()
    echoList     = ApplyClassFilter(raw)
    filteredList = ApplyFilters(echoList)
end

------------------------------------------------------------------------
-- Row factory
------------------------------------------------------------------------

local function CreateCheckbox(parent)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetWidth(18)
    btn:SetHeight(18)

    local bg = btn:CreateTexture(nil, "BORDER")
    bg:SetWidth(16)
    bg:SetHeight(16)
    bg:SetPoint("CENTER", btn, "CENTER", 0, 0)
    bg:SetTexture("Interface\\Buttons\\UI-CheckBox-Up")
    bg:SetAlpha(0.85)

    local check = btn:CreateTexture(nil, "ARTWORK")
    check:SetWidth(20)
    check:SetHeight(20)
    check:SetPoint("CENTER", btn, "CENTER", 0, 0)
    check:SetTexture("Interface\\Buttons\\UI-CheckBox-Check")
    check:Hide()
    btn._check = check

    local disabled = btn:CreateTexture(nil, "ARTWORK")
    disabled:SetAllPoints(btn)
    disabled:SetTexture(0, 0, 0, 0.5)
    disabled:Hide()
    btn._disabled = disabled

    -- Locked indicator — a small gold "L" overlay shown on locked-echo qualities.
    local lockLabel = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    lockLabel:SetPoint("CENTER", btn, "CENTER", 0, 0)
    lockLabel:SetText("|cffffcc00L|r")
    lockLabel:Hide()
    btn._lockLabel = lockLabel

    return btn
end

local function CreateRow(parent, index)
    local row = CreateFrame("Frame", nil, parent)
    row:SetHeight(ROW_HEIGHT)
    row:SetPoint("LEFT",  parent, "LEFT",  0, 0)
    row:SetPoint("RIGHT", parent, "RIGHT", 0, 0)

    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(row)
    bg:SetTexture(0, 0, 0, (index % 2 == 0) and 0.18 or 0.06)

    -- Icon
    local iconFrame = CreateFrame("Frame", nil, row)
    iconFrame:SetSize(ROW_HEIGHT - 4, ROW_HEIGHT - 4)
    iconFrame:SetPoint("LEFT", row, "LEFT", 4, 0)
    iconFrame:EnableMouse(true)
    local icon = iconFrame:CreateTexture(nil, "ARTWORK")
    icon:SetAllPoints(iconFrame)
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    iconFrame._icon = icon
    EbonBuilds.EchoTableRows.WireIconTooltip(iconFrame)
    row._iconFrame = iconFrame

    -- Name
    local name = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    name:SetPoint("LEFT", iconFrame, "RIGHT", 8, 0)
    name:SetPoint("RIGHT", row, "RIGHT", -(COL_QUAL_W * NUM_QUALS + 8), 0)
    name:SetJustifyH("LEFT")
    row._nameLabel = name

    -- Quality checkboxes
    row._checks = {}
    for q = 0, 4 do
        local cb = CreateCheckbox(row)
        local offset = (NUM_QUALS - 1 - q) * COL_QUAL_W
        cb:SetPoint("RIGHT", row, "RIGHT", -(offset + (COL_QUAL_W - 18) / 2 + 4), 0)
        cb:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        cb._row = row
        cb._quality = q
        cb:SetScript("OnClick", function(self)
            local entry = self._row._entry
            if not entry then return end
            if self._lockedFlag then
                EbonBuilds.Toast.Show("|cffffcc00Locked echo|r — manage from Overview tab.")
                return
            end
            local clickQ = self._quality
            local spellId = entry.spellIds and entry.spellIds[clickQ]
            if not spellId then return end
            local target = GetTargetSet()
            if not target then
                EbonBuilds.Toast.Show("|cffff8888Select a bucket first|r")
                return
            end
            -- Add/remove ALL class-sibling spellIds for this (name, quality),
            -- not just the one cached on the entry row. Many echoes have
            -- per-class variants under the same display name; missing any
            -- of them means automation won't recognize the version your
            -- class actually rolls.
            local allIds = SpellIdsFor(entry.name, clickQ)
            if #allIds == 0 then allIds = { spellId } end

            -- Determine current membership: "checked" = any sibling is in target.
            local isCurrentlyMember = false
            for _, sid in ipairs(allIds) do
                if target[sid] then isCurrentlyMember = true; break end
            end

            if isCurrentlyMember then
                for _, sid in ipairs(allIds) do target[sid] = nil end
            else
                -- Mutual exclusivity: remove from every membership set that
                -- isn't the current target (priority pool, priority2 pool,
                -- and all buckets except the active one).
                local pool1   = GetPriorityPool()
                local pool2   = GetPriorityPool2()
                local buckets = GetBuckets()
                for _, sid in ipairs(allIds) do
                    if target ~= pool1 then pool1[sid] = nil end
                    if target ~= pool2 then pool2[sid] = nil end
                    for _, b in ipairs(buckets) do
                        if b.spellIds and b.spellIds ~= target then
                            b.spellIds[sid] = nil
                        end
                    end
                    target[sid] = true
                end
            end
            EbonBuilds.PrioritiesView.RefreshRows()
        end)
        row._checks[q] = cb
    end

    row:Hide()
    return row
end

local function PopulateRow(row, yOffset, entry)
    row:ClearAllPoints()
    row:SetPoint("LEFT",  scrollChild, "LEFT",  0, 0)
    row:SetPoint("RIGHT", scrollChild, "RIGHT", 0, 0)
    row:SetPoint("TOP",   scrollChild, "TOP",   0, yOffset)
    row._entry = entry
    row._iconFrame.spellId = entry.spellId
    row._iconFrame._icon:SetTexture(select(3, GetSpellInfo(entry.spellId)))

    local target = GetTargetSet()
    local membershipReadable = (target ~= nil)

    -- Bucket mode: figure out which OTHER buckets already own any quality of
    -- this echo (across ALL class-sibling spellIds), so we can grey the row
    -- and tag it "(1, 3)" etc.
    local foreignSet, foreignList = {}, {}
    if mode == "bucket" then
        local buckets = GetBuckets()
        for q = 0, 4 do
            local siblings = SpellIdsFor(entry.name, q)
            for _, sid in ipairs(siblings) do
                for i, b in ipairs(buckets) do
                    if i ~= selectedBucketIdx and b.spellIds and b.spellIds[sid] then
                        foreignSet[i] = true
                    end
                end
            end
        end
        for i in pairs(foreignSet) do foreignList[#foreignList + 1] = i end
        table.sort(foreignList)
    end

    -- Locked echoes: which qualities of this row are locked on the active build?
    local lockedQualities = {}
    if EbonBuilds.Scoring and EbonBuilds.Scoring.GetEffectiveLockedEchoes then
        local lockedSet = {}
        local lockedList = EbonBuilds.Scoring.GetEffectiveLockedEchoes() or {}
        for _, lid in ipairs(lockedList) do
            if lid then lockedSet[lid] = true end
        end
        for q = 0, 4 do
            local siblings = SpellIdsFor(entry.name, q)
            for _, sid in ipairs(siblings) do
                if lockedSet[sid] then lockedQualities[q] = true; break end
            end
        end
    end
    local hasAnyLock = false
    for _ in pairs(lockedQualities) do hasAnyLock = true; break end

    local tagParts = {}
    if hasAnyLock then tagParts[#tagParts + 1] = "|cffffcc00[L]|r" end
    if #foreignList > 0 then
        tagParts[#tagParts + 1] = "|cff888888(" .. table.concat(foreignList, ", ") .. ")|r"
    end
    if #tagParts > 0 then
        row._nameLabel:SetText(entry.name .. "  " .. table.concat(tagParts, " "))
    else
        row._nameLabel:SetText(entry.name)
    end

    local greyAlpha = (#foreignList > 0) and 0.45 or 1.0
    row._iconFrame:SetAlpha(greyAlpha)

    for q = 0, 4 do
        local cb = row._checks[q]
        local spellId = entry.spellIds and entry.spellIds[q]
        if not spellId then
            cb:Hide()
        else
            cb:Show()
            local isLocked = lockedQualities[q] or false
            cb._lockedFlag = isLocked
            -- Check membership via ANY sibling spellId (per-class variants
            -- share the same display name).
            local isMember = false
            if membershipReadable then
                local siblings = SpellIdsFor(entry.name, q)
                if #siblings == 0 then siblings = { spellId } end
                for _, sid in ipairs(siblings) do
                    if target[sid] then isMember = true; break end
                end
            end
            -- Locked qualities show an "L" instead of a check, and don't accept
            -- clicks (handled in OnClick via _lockedFlag).
            if isLocked then
                cb._check:Hide()
                cb._lockLabel:Show()
                cb._disabled:Hide()
            else
                cb._lockLabel:Hide()
                if isMember then cb._check:Show() else cb._check:Hide() end
                if not membershipReadable then
                    cb._disabled:Show()
                else
                    cb._disabled:Hide()
                end
            end
            cb:SetAlpha(isLocked and 0.9 or greyAlpha)
        end
    end
    row:Show()
end

local function GetVisibleCount()
    if not scrollFrame then return 0 end
    return math.ceil(scrollFrame:GetHeight() / ROW_HEIGHT) + 1
end

local function UpdateScrollRange()
    if not scrollBar then return end
    local sfHeight = scrollFrame:GetHeight() or 0
    local maxOffset = math.max(0, #filteredList * ROW_HEIGHT - sfHeight + ROW_HEIGHT)
    scrollBar:SetMinMaxValues(0, maxOffset)
    if scrollBar:GetValue() > maxOffset then scrollBar:SetValue(maxOffset) end
end

function EbonBuilds.PrioritiesView.RefreshRows()
    if not scrollBar then return end
    local scrollOffset = math.floor(scrollBar:GetValue() / ROW_HEIGHT + 0.5)
    local visibleCount = GetVisibleCount()
    for poolIdx = 1, visibleCount do
        if not rowPool[poolIdx] then
            rowPool[poolIdx] = CreateRow(scrollChild, poolIdx)
        end
        local listIdx = scrollOffset + poolIdx
        local entry   = filteredList[listIdx]
        if entry then
            local yOffset = -(poolIdx - 1) * ROW_HEIGHT
            PopulateRow(rowPool[poolIdx], yOffset, entry)
        else
            rowPool[poolIdx]:Hide()
        end
    end
end

local function Rebuild()
    RebuildList()
    UpdateScrollRange()
    EbonBuilds.PrioritiesView.RefreshRows()
end

------------------------------------------------------------------------
-- Column headers
------------------------------------------------------------------------

local function BuildColumnHeaders(parent, top)
    local nameHdr = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    nameHdr:SetPoint("TOPLEFT", parent, "TOPLEFT", COL_ICON_W + 12, top)
    nameHdr:SetText("Echo")

    for q = 0, 4 do
        local hdr = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        local offset = (NUM_QUALS - 1 - q) * COL_QUAL_W
        hdr:SetPoint("RIGHT", parent, "RIGHT", -(offset + (COL_QUAL_W - 18) / 2 + 4 - 9), top)
        hdr:SetText(string.format("|cff%s%s|r", QUALITY_COLORS[q], QUALITY_LABELS[q]))
    end
end

------------------------------------------------------------------------
-- Number entry helper
------------------------------------------------------------------------

local function CreateNumberBox(parent, width)
    local c = CreateFrame("Frame", nil, parent)
    c:SetSize(width, 22)
    c:SetBackdrop({
        bgFile   = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    c:SetBackdropColor(0, 0, 0, 0.6)
    c:SetBackdropBorderColor(0.4, 0.4, 0.4, 1)

    local box = CreateFrame("EditBox", nil, c)
    box:SetPoint("TOPLEFT",     c, "TOPLEFT",     4, -4)
    box:SetPoint("BOTTOMRIGHT", c, "BOTTOMRIGHT", -4, 4)
    box:SetFont("Fonts\\FRIZQT__.TTF", 12, "")
    box:SetTextColor(1, 1, 1, 1)
    box:SetJustifyH("CENTER")
    box:SetAutoFocus(false)
    box:SetMaxLetters(7)
    box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    box:SetScript("OnChar", function(self, char)
        if not char:match("%d") then
            local pos  = self:GetCursorPosition()
            local text = self:GetText()
            self:SetText(text:sub(1, pos - 1) .. text:sub(pos + 1))
            self:SetCursorPosition(pos - 1)
        end
    end)
    box._container = c
    return box
end

------------------------------------------------------------------------
-- Mode toggle
------------------------------------------------------------------------

local modeBtnPriority, modeBtnPriority2, modeBtnBucket

local function RefreshModeButtons()
    if not modeBtnPriority then return end
    modeBtnPriority:UnlockHighlight()
    modeBtnPriority2:UnlockHighlight()
    modeBtnBucket:UnlockHighlight()
    if mode == "priority" then
        modeBtnPriority:LockHighlight()
    elseif mode == "priority2" then
        modeBtnPriority2:LockHighlight()
    else
        modeBtnBucket:LockHighlight()
    end
end

local function SwitchMode(newMode)
    if mode == newMode then return end
    mode = newMode
    if mode == "bucket" and not selectedBucketIdx then
        local buckets = GetBuckets()
        if #buckets > 0 then selectedBucketIdx = 1 end
    end
    RefreshModeButtons()
    EbonBuilds.PrioritiesView.RefreshHeader()
    EbonBuilds.PrioritiesView.RefreshRows()
end

------------------------------------------------------------------------
-- Search + quality filter row
------------------------------------------------------------------------

local searchBox, qualityDropdown

local function BuildFilterRow(parent, x, y)
    local lbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    lbl:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    lbl:SetText("Search:")

    local container = CreateFrame("Frame", nil, parent)
    container:SetSize(140, 22)
    container:SetPoint("LEFT", lbl, "RIGHT", 4, 0)
    container:SetBackdrop({
        bgFile   = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    container:SetBackdropColor(0, 0, 0, 0.6)
    container:SetBackdropBorderColor(0.4, 0.4, 0.4, 1)

    searchBox = CreateFrame("EditBox", nil, container)
    searchBox:SetSize(134, 18)
    searchBox:SetPoint("CENTER", container, "CENTER", 0, 0)
    searchBox:SetFont("Fonts\\FRIZQT__.TTF", 11, "")
    searchBox:SetTextColor(1, 1, 1, 1)
    searchBox:SetAutoFocus(false)
    searchBox:SetMaxLetters(60)
    searchBox:SetScript("OnTextChanged", function(self)
        filterState.text = self:GetText():lower()
        Rebuild()
    end)
    searchBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)

    -- Quality dropdown
    local qLbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    qLbl:SetPoint("LEFT", container, "RIGHT", 12, 0)
    qLbl:SetText("Quality:")

    qualityDropdown = CreateFrame("Frame", "EbonBuildsPrioritiesQualityDD", parent, "UIDropDownMenuTemplate")
    qualityDropdown:SetPoint("LEFT", qLbl, "RIGHT", -10, -2)
    UIDropDownMenu_SetWidth(qualityDropdown, 90)
    UIDropDownMenu_SetText(qualityDropdown, "All")

    local QUALITY_OPTS = { "All", "Common", "Uncommon", "Rare", "Epic", "Legendary" }
    UIDropDownMenu_Initialize(qualityDropdown, function()
        for index, name in ipairs(QUALITY_OPTS) do
            local info = UIDropDownMenu_CreateInfo()
            info.text = name
            info.func = function()
                if index == 1 then filterState.quality = nil
                else filterState.quality = index - 2 end
                UIDropDownMenu_SetText(qualityDropdown, name)
                Rebuild()
            end
            UIDropDownMenu_AddButton(info)
        end
    end)

    -- "Show all classes" toggle — bypass the class filter for echoes whose
    -- classMask is wrong (some are rollable cross-class despite the data).
    local showAllBtn = CreateFrame("Button", nil, parent)
    showAllBtn:SetWidth(18)
    showAllBtn:SetHeight(18)
    showAllBtn:SetPoint("LEFT", qualityDropdown, "RIGHT", 8, 2)

    local sBg = showAllBtn:CreateTexture(nil, "BORDER")
    sBg:SetWidth(14); sBg:SetHeight(14)
    sBg:SetPoint("LEFT", showAllBtn, "LEFT", 1, 0)
    sBg:SetTexture("Interface\\Buttons\\UI-CheckBox-Up")
    sBg:SetAlpha(0.85)

    local sCheck = showAllBtn:CreateTexture(nil, "ARTWORK")
    sCheck:SetWidth(14); sCheck:SetHeight(14)
    sCheck:SetPoint("LEFT", showAllBtn, "LEFT", 2, 0)
    sCheck:SetTexture("Interface\\Buttons\\UI-CheckBox-Check")
    if filterState.showAllClasses then sCheck:Show() else sCheck:Hide() end

    showAllBtn:SetScript("OnClick", function()
        filterState.showAllClasses = not filterState.showAllClasses
        if filterState.showAllClasses then sCheck:Show() else sCheck:Hide() end
        Rebuild()
    end)

    local sLbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    sLbl:SetPoint("LEFT", showAllBtn, "RIGHT", 4, 0)
    sLbl:SetText("Show all classes")
end

------------------------------------------------------------------------
-- Header (rebuilt on mode change)
------------------------------------------------------------------------

local function ClearHeader()
    for _, w in ipairs(headerWidgets) do
        if w.Hide then w:Hide() end
    end
    -- Persistent named widgets (bucket dropdown) are tracked separately
    -- and just hidden here; they get re-shown by the next BuildXHeader call.
    if headerWidgets._bucketDropdown then headerWidgets._bucketDropdown:Hide() end
    headerWidgets = {}
end

local function AddHeaderWidget(w)
    headerWidgets[#headerWidgets + 1] = w
end

local function BuildPriorityHeader(parent, y)
    local lbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    lbl:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y)
    lbl:SetText("Priority Weight:")
    AddHeaderWidget(lbl)

    local box = CreateNumberBox(parent, 60)
    box._container:SetPoint("TOPLEFT", parent, "TOPLEFT", 110, y + 4)
    box:SetText(tostring(GetSettings().priorityWeight or 1000))
    local function commit()
        local v = tonumber(box:GetText()) or 1000
        if v < 0 then v = 0 end
        GetSettings().priorityWeight = math.floor(v)
        box:SetText(tostring(math.floor(v)))
    end
    box:SetScript("OnEnterPressed", function(self) commit(); self:ClearFocus() end)
    box:SetScript("OnEditFocusLost", commit)
    box:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    AddHeaderWidget(box._container)

    local pasteBtn = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    pasteBtn:SetSize(90, 22)
    pasteBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 180, y + 4)
    pasteBtn:SetText("Paste list")
    pasteBtn:SetScript("OnClick", function()
        EbonBuilds.PrioritiesView.ShowPasteDialog("priority")
    end)
    AddHeaderWidget(pasteBtn)

    local hint = parent:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y - 22)
    hint:SetWidth(500)
    hint:SetJustifyH("LEFT")
    hint:SetText("Echoes checked here all score at the Priority Weight (plus quality/family bonus).")
    AddHeaderWidget(hint)
end

local function BuildPriority2Header(parent, y)
    local lbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    lbl:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y)
    lbl:SetText("Priority 2 Weight:")
    AddHeaderWidget(lbl)

    local box = CreateNumberBox(parent, 60)
    box._container:SetPoint("TOPLEFT", parent, "TOPLEFT", 130, y + 4)
    box:SetText(tostring(GetSettings().priority2Weight or 750))
    local function commit()
        local v = tonumber(box:GetText()) or 750
        if v < 0 then v = 0 end
        GetSettings().priority2Weight = math.floor(v)
        box:SetText(tostring(math.floor(v)))
    end
    box:SetScript("OnEnterPressed", function(self) commit(); self:ClearFocus() end)
    box:SetScript("OnEditFocusLost", commit)
    box:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    AddHeaderWidget(box._container)

    local pasteBtn = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    pasteBtn:SetSize(90, 22)
    pasteBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 200, y + 4)
    pasteBtn:SetText("Paste list")
    pasteBtn:SetScript("OnClick", function()
        EbonBuilds.PrioritiesView.ShowPasteDialog("priority2")
    end)
    AddHeaderWidget(pasteBtn)

    local hint = parent:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y - 22)
    hint:SetWidth(500)
    hint:SetJustifyH("LEFT")
    hint:SetText("Ranks above buckets, below Priority 1. Auto-roll picks one at random when 2+ are offered.")
    AddHeaderWidget(hint)
end

------------------------------------------------------------------------
-- Scrollable bucket selector
-- Blizzard's UIDropDownMenuTemplate doesn't scroll on 3.3.5, so a build
-- with 50+ buckets overflows off the bottom of the screen. This is a
-- minimal toggleable popup with a vertical scroll bar.
------------------------------------------------------------------------

local BUCKET_ROW_H = 18
local BUCKET_POPUP_MAX_H = 280

local function GetOrCreateBucketSelector(parent)
    local sel = _G["EbonBuildsPrioritiesBucketSel"]
    if sel then return sel end

    sel = CreateFrame("Button", "EbonBuildsPrioritiesBucketSel", parent, "UIPanelButtonTemplate")
    sel:SetSize(140, 22)

    -- Full-screen overlay catches outside-clicks to close the popup.
    local overlay = CreateFrame("Button", "EbonBuildsPrioritiesBucketOverlay", UIParent)
    overlay:SetAllPoints(UIParent)
    overlay:SetFrameStrata("FULLSCREEN_DIALOG")
    overlay:EnableMouse(true)
    overlay:Hide()
    overlay:SetScript("OnClick", function(self) self:Hide() end)
    sel._overlay = overlay

    local popup = CreateFrame("Frame", "EbonBuildsPrioritiesBucketPopup", overlay)
    popup:SetSize(160, 240)
    popup:SetBackdrop({
        bgFile   = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    popup:SetBackdropColor(0, 0, 0, 0.95)
    popup:SetBackdropBorderColor(0.5, 0.5, 0.5, 1)
    popup:EnableMouse(true)
    sel._popup = popup

    local sf = CreateFrame("ScrollFrame", nil, popup)
    sf:SetPoint("TOPLEFT",     popup, "TOPLEFT",      6, -6)
    sf:SetPoint("BOTTOMRIGHT", popup, "BOTTOMRIGHT", -22,  6)
    sel._sf = sf

    local content = CreateFrame("Frame", nil, sf)
    content:SetSize(1, 1)
    sf:SetScrollChild(content)
    sel._content = content
    sel._rowButtons = {}

    local bar = CreateFrame("Slider", nil, sf, "UIPanelScrollBarTemplate")
    bar:SetPoint("TOPRIGHT",    sf, "TOPRIGHT",    16, -16)
    bar:SetPoint("BOTTOMRIGHT", sf, "BOTTOMRIGHT", 16,  16)
    bar:SetMinMaxValues(0, 0)
    bar:SetValueStep(BUCKET_ROW_H)
    bar:SetValue(0)
    bar:SetScript("OnValueChanged", function(self, value) sf:SetVerticalScroll(value) end)
    sel._bar = bar

    sf:EnableMouseWheel(true)
    sf:SetScript("OnMouseWheel", function(self, delta)
        local cur = bar:GetValue()
        local mn, mx = bar:GetMinMaxValues()
        bar:SetValue(math.max(mn, math.min(mx, cur - delta * BUCKET_ROW_H * 2)))
    end)

    return sel
end

local function PopulateBucketSelectorRows(sel, buckets, onPick)
    local content = sel._content
    for i, b in ipairs(buckets) do
        local btn = sel._rowButtons[i]
        if not btn then
            btn = CreateFrame("Button", nil, content)
            local txt = btn:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            txt:SetPoint("LEFT",  btn, "LEFT",   6, 0)
            txt:SetPoint("RIGHT", btn, "RIGHT", -6, 0)
            txt:SetJustifyH("LEFT")
            btn:SetFontString(txt)
            local hl = btn:CreateTexture(nil, "HIGHLIGHT")
            hl:SetAllPoints()
            hl:SetTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
            hl:SetBlendMode("ADD")
            sel._rowButtons[i] = btn
        end
        btn._index = i
        btn:SetText(b.name or ("Bucket " .. i))
        btn:ClearAllPoints()
        btn:SetPoint("TOPLEFT",  content, "TOPLEFT",  0, -(i - 1) * BUCKET_ROW_H)
        btn:SetPoint("TOPRIGHT", content, "TOPRIGHT", 0, -(i - 1) * BUCKET_ROW_H)
        btn:SetHeight(BUCKET_ROW_H)
        btn:Show()
        btn:SetScript("OnClick", function(self)
            sel._overlay:Hide()
            onPick(self._index)
        end)
    end
    for i = #buckets + 1, #sel._rowButtons do
        sel._rowButtons[i]:Hide()
    end
end

local function BuildBucketHeader(parent, y)
    -- Open weight
    local openLbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    openLbl:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y)
    openLbl:SetText("Open:")
    AddHeaderWidget(openLbl)

    local openBox = CreateNumberBox(parent, 50)
    openBox._container:SetPoint("TOPLEFT", parent, "TOPLEFT", 50, y + 4)
    openBox:SetText(tostring(GetSettings().bucketOpenWeight or 100))
    local function commitOpen()
        local v = tonumber(openBox:GetText()) or 100
        if v < 0 then v = 0 end
        GetSettings().bucketOpenWeight = math.floor(v)
        openBox:SetText(tostring(math.floor(v)))
    end
    openBox:SetScript("OnEnterPressed", function(self) commitOpen(); self:ClearFocus() end)
    openBox:SetScript("OnEditFocusLost", commitOpen)
    openBox:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    AddHeaderWidget(openBox._container)

    -- Satisfied weight
    local satLbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    satLbl:SetPoint("TOPLEFT", parent, "TOPLEFT", 110, y)
    satLbl:SetText("Satisfied:")
    AddHeaderWidget(satLbl)

    local satBox = CreateNumberBox(parent, 50)
    satBox._container:SetPoint("TOPLEFT", parent, "TOPLEFT", 175, y + 4)
    satBox:SetText(tostring(GetSettings().bucketSatisfiedWeight or 1))
    local function commitSat()
        local v = tonumber(satBox:GetText()) or 1
        if v < 0 then v = 0 end
        GetSettings().bucketSatisfiedWeight = math.floor(v)
        satBox:SetText(tostring(math.floor(v)))
    end
    satBox:SetScript("OnEnterPressed", function(self) commitSat(); self:ClearFocus() end)
    satBox:SetScript("OnEditFocusLost", commitSat)
    satBox:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    AddHeaderWidget(satBox._container)

    -- Add bucket
    local addBtn = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    addBtn:SetSize(100, 22)
    addBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 240, y + 4)
    addBtn:SetText("+ Add Bucket")
    addBtn:SetScript("OnClick", function()
        local buckets = GetBuckets()
        local newIdx = #buckets + 1
        buckets[newIdx] = { name = "Bucket " .. newIdx, spellIds = {}, alwaysSatisfied = false }
        selectedBucketIdx = newIdx
        EbonBuilds.PrioritiesView.RefreshHeader()
        EbonBuilds.PrioritiesView.RefreshRows()
    end)
    AddHeaderWidget(addBtn)

    -- Second header row: bucket selector, name editor, delete, paste
    local y2 = y - 30
    local buckets = GetBuckets()
    if #buckets == 0 then
        local empty = parent:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        empty:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y2)
        empty:SetText("No buckets yet. Click + Add Bucket to begin.")
        AddHeaderWidget(empty)
        return
    end

    if not selectedBucketIdx or not buckets[selectedBucketIdx] then
        selectedBucketIdx = 1
    end
    local current = buckets[selectedBucketIdx]

    -- "Bucket:" label was overlapping with the dropdown's left chrome; the
    -- selected-name text inside the dropdown is enough on its own.

    -- Custom scrollable selector (see GetOrCreateBucketSelector). Reused
    -- across mode/header rebuilds; reparent + reposition each build.
    local dropdown = GetOrCreateBucketSelector(parent)
    dropdown:SetParent(parent)
    dropdown:ClearAllPoints()
    dropdown:SetPoint("TOPLEFT", parent, "TOPLEFT", 26, y2 + 4)
    dropdown:SetText(current.name or ("Bucket " .. selectedBucketIdx))
    dropdown:Show()

    PopulateBucketSelectorRows(dropdown, buckets, function(i)
        selectedBucketIdx = i
        EbonBuilds.PrioritiesView.RefreshHeader()
        EbonBuilds.PrioritiesView.RefreshRows()
    end)

    dropdown:SetScript("OnClick", function(self)
        local overlay = self._overlay
        if overlay:IsShown() then overlay:Hide(); return end

        local popup = self._popup
        local count = #buckets
        local listH = math.min(count * BUCKET_ROW_H + 12, BUCKET_POPUP_MAX_H)
        popup:SetSize(self:GetWidth() + 26, listH)
        popup:ClearAllPoints()
        popup:SetPoint("TOPLEFT", self, "BOTTOMLEFT", 0, -2)

        local sfW = popup:GetWidth() - 28
        self._content:SetWidth(sfW)
        self._content:SetHeight(count * BUCKET_ROW_H)

        local visible = listH - 12
        local maxScroll = math.max(0, count * BUCKET_ROW_H - visible)
        self._bar:SetMinMaxValues(0, maxScroll)
        self._bar:SetValue(0)
        self._sf:SetVerticalScroll(0)

        overlay:Show()
    end)
    headerWidgets._bucketDropdown = dropdown

    -- Name editor — clear of the dropdown's right chrome (dropdown anchor 26 +
    -- inner width 110 + ~26 chrome ≈ 162, so start at 170 for breathing room).
    local nameC = CreateFrame("Frame", nil, parent)
    nameC:SetSize(150, 22)
    nameC:SetPoint("TOPLEFT", parent, "TOPLEFT", 170, y2 + 4)
    nameC:SetBackdrop({
        bgFile   = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    nameC:SetBackdropColor(0, 0, 0, 0.6)
    nameC:SetBackdropBorderColor(0.4, 0.4, 0.4, 1)
    local nameBox = CreateFrame("EditBox", nil, nameC)
    nameBox:SetPoint("TOPLEFT",     nameC, "TOPLEFT",     4, -4)
    nameBox:SetPoint("BOTTOMRIGHT", nameC, "BOTTOMRIGHT", -4, 4)
    nameBox:SetFont("Fonts\\FRIZQT__.TTF", 12, "")
    nameBox:SetTextColor(1, 1, 1, 1)
    nameBox:SetAutoFocus(false)
    nameBox:SetMaxLetters(30)
    nameBox:SetText(current.name or "")
    nameBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    local function commitName()
        local b = GetSelectedBucket()
        if b then
            b.name = nameBox:GetText() or b.name
            dropdown:SetText(b.name)
            PopulateBucketSelectorRows(dropdown, GetBuckets(), function(i)
                selectedBucketIdx = i
                EbonBuilds.PrioritiesView.RefreshHeader()
                EbonBuilds.PrioritiesView.RefreshRows()
            end)
        end
    end
    nameBox:SetScript("OnEnterPressed", function(self) commitName(); self:ClearFocus() end)
    nameBox:SetScript("OnEditFocusLost", commitName)
    AddHeaderWidget(nameC)

    -- Delete
    local delBtn = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    delBtn:SetSize(70, 22)
    delBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 325, y2 + 4)
    delBtn:SetText("Delete")
    delBtn:SetScript("OnClick", function()
        if not selectedBucketIdx then return end
        StaticPopupDialogs["EBONBUILDS_DELETE_BUCKET"] = {
            text = "Delete bucket \"" .. (current.name or "") .. "\"?",
            button1 = "Delete", button2 = "Cancel",
            OnAccept = function()
                table.remove(GetBuckets(), selectedBucketIdx)
                local n = #GetBuckets()
                selectedBucketIdx = (n > 0) and math.min(selectedBucketIdx, n) or nil
                EbonBuilds.PrioritiesView.RefreshHeader()
                EbonBuilds.PrioritiesView.RefreshRows()
            end,
            timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
        }
        StaticPopup_Show("EBONBUILDS_DELETE_BUCKET")
    end)
    AddHeaderWidget(delBtn)

    -- Paste
    local pasteBtn = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    pasteBtn:SetSize(90, 22)
    pasteBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 400, y2 + 4)
    pasteBtn:SetText("Paste list")
    pasteBtn:SetScript("OnClick", function()
        EbonBuilds.PrioritiesView.ShowPasteDialog("bucket")
    end)
    AddHeaderWidget(pasteBtn)

    -- Third header row: "Always treat as satisfied" checkbox for this bucket
    local y3 = y2 - 24
    local satBtn = CreateFrame("Button", nil, parent)
    satBtn:SetWidth(18); satBtn:SetHeight(18)
    satBtn:SetPoint("TOPLEFT", parent, "TOPLEFT", 10, y3)

    local satBg = satBtn:CreateTexture(nil, "BORDER")
    satBg:SetWidth(14); satBg:SetHeight(14)
    satBg:SetPoint("LEFT", satBtn, "LEFT", 1, 0)
    satBg:SetTexture("Interface\\Buttons\\UI-CheckBox-Up")
    satBg:SetAlpha(0.85)

    local satCheck = satBtn:CreateTexture(nil, "ARTWORK")
    satCheck:SetWidth(14); satCheck:SetHeight(14)
    satCheck:SetPoint("LEFT", satBtn, "LEFT", 2, 0)
    satCheck:SetTexture("Interface\\Buttons\\UI-CheckBox-Check")
    if current.alwaysSatisfied then satCheck:Show() else satCheck:Hide() end

    satBtn:SetScript("OnClick", function()
        local b = GetSelectedBucket()
        if not b then return end
        b.alwaysSatisfied = not b.alwaysSatisfied
        if b.alwaysSatisfied then satCheck:Show() else satCheck:Hide() end
    end)
    AddHeaderWidget(satBtn)

    local satLbl = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    satLbl:SetPoint("LEFT", satBtn, "RIGHT", 6, 0)
    satLbl:SetText("Always deprioritize (treat as already-owned dupes)")
    AddHeaderWidget(satLbl)
end

function EbonBuilds.PrioritiesView.RefreshHeader()
    ClearHeader()
    if not headerArea then return end
    if mode == "priority" then
        BuildPriorityHeader(headerArea, -4)
    elseif mode == "priority2" then
        BuildPriority2Header(headerArea, -4)
    else
        BuildBucketHeader(headerArea, -4)
    end
end

------------------------------------------------------------------------
-- Frame construction
------------------------------------------------------------------------

local function BuildViewFrame(parent)
    local f = CreateFrame("Frame", nil, parent)

    local header = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    header:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -8)
    header:SetText("Priorities & Buckets")

    -- Mode toggle buttons
    modeBtnPriority = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    modeBtnPriority:SetSize(110, 22)
    modeBtnPriority:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -28)
    modeBtnPriority:SetText("Priority 1")
    modeBtnPriority:SetScript("OnClick", function() SwitchMode("priority") end)

    modeBtnPriority2 = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    modeBtnPriority2:SetSize(110, 22)
    modeBtnPriority2:SetPoint("LEFT", modeBtnPriority, "RIGHT", 4, 0)
    modeBtnPriority2:SetText("Priority 2")
    modeBtnPriority2:SetScript("OnClick", function() SwitchMode("priority2") end)

    modeBtnBucket = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    modeBtnBucket:SetSize(110, 22)
    modeBtnBucket:SetPoint("LEFT", modeBtnPriority2, "RIGHT", 4, 0)
    modeBtnBucket:SetText("Buckets")
    modeBtnBucket:SetScript("OnClick", function() SwitchMode("bucket") end)

    -- Header area (rebuilds on mode change)
    headerArea = CreateFrame("Frame", nil, f)
    headerArea:SetPoint("TOPLEFT",  f, "TOPLEFT",  0, -56)
    headerArea:SetPoint("TOPRIGHT", f, "TOPRIGHT", 0, -56)
    headerArea:SetHeight(80)

    -- Filter row (below the header area)
    local filterRow = CreateFrame("Frame", nil, f)
    filterRow:SetPoint("TOPLEFT",  headerArea, "BOTTOMLEFT",  0, -4)
    filterRow:SetPoint("TOPRIGHT", headerArea, "BOTTOMRIGHT", 0, -4)
    filterRow:SetHeight(26)
    BuildFilterRow(filterRow, 10, -4)

    -- Column headers — extents must match the row's LEFT/RIGHT (which equal
    -- the scrollFrame's extent) so checkbox columns line up under headers.
    local colHeaderRow = CreateFrame("Frame", nil, f)
    colHeaderRow:SetPoint("TOPLEFT",  filterRow, "BOTTOMLEFT",  10, -4)
    colHeaderRow:SetPoint("TOPRIGHT", filterRow, "BOTTOMRIGHT", -22, -4)
    colHeaderRow:SetHeight(20)
    BuildColumnHeaders(colHeaderRow, -2)

    -- List area
    listArea = CreateFrame("Frame", nil, f)
    listArea:SetPoint("TOPLEFT",     colHeaderRow, "BOTTOMLEFT",  0, -2)
    listArea:SetPoint("BOTTOMRIGHT", f,            "BOTTOMRIGHT", 0,  6)

    scrollFrame = CreateFrame("ScrollFrame", nil, listArea)
    scrollFrame:SetPoint("TOPLEFT",     listArea, "TOPLEFT",     0, 0)
    -- -22 gutter matches the scrollbar's +18 anchor offset; keeps the scrollbar
    -- inside the viewFrame so it's actually clickable. Also makes row.RIGHT
    -- match colHeaderRow.RIGHT exactly for clean column alignment.
    scrollFrame:SetPoint("BOTTOMRIGHT", listArea, "BOTTOMRIGHT", -22, 4)

    scrollChild = CreateFrame("Frame", nil, scrollFrame)
    scrollChild:SetSize(1, 1)
    scrollFrame:SetScrollChild(scrollChild)

    scrollBar = CreateFrame("Slider", nil, scrollFrame, "UIPanelScrollBarTemplate")
    scrollBar:SetPoint("TOPRIGHT",    scrollFrame, "TOPRIGHT",    18, -16)
    scrollBar:SetPoint("BOTTOMRIGHT", scrollFrame, "BOTTOMRIGHT", 18,  16)
    scrollBar:SetMinMaxValues(0, 0)
    scrollBar:SetValueStep(ROW_HEIGHT)
    scrollBar:SetValue(0)
    scrollBar:SetScript("OnValueChanged", function() EbonBuilds.PrioritiesView.RefreshRows() end)

    scrollFrame:EnableMouseWheel(true)
    scrollFrame:SetScript("OnMouseWheel", function(self, delta)
        local cur = scrollBar:GetValue()
        local min, max = scrollBar:GetMinMaxValues()
        scrollBar:SetValue(math.max(min, math.min(max, cur - delta * ROW_HEIGHT)))
    end)
    scrollFrame:SetScript("OnSizeChanged", function()
        if scrollFrame:GetWidth() > 0 then scrollChild:SetWidth(scrollFrame:GetWidth()) end
        UpdateScrollRange()
        EbonBuilds.PrioritiesView.RefreshRows()
    end)

    return f
end

------------------------------------------------------------------------
-- Paste-list dialog (task 7)
-- Lines: "Echo Name" or "Echo Name @ rare" (c/uc/r/e/l aliases accepted).
-- Resolves against PerkDatabase.comment (case-insensitive trimmed).
------------------------------------------------------------------------

local QUALITY_ALIAS = {
    c = 0, common = 0,
    uc = 1, u = 1, uncommon = 1,
    r = 2, rare = 2,
    e = 3, epic = 3,
    l = 4, legendary = 4,
}

local function ResolvePasteLine(line)
    -- Returns list of { spellId, quality, name } resolved, or nil + error.
    -- Uses the SiblingCache so all per-class variants of a name+quality are
    -- added (previously only one was, breaking multi-class echoes like
    -- Unstable Infusion or Agility Boost).
    local s = line:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    local name, qual = s, nil
    local at = s:find("@")
    if at then
        name = s:sub(1, at - 1):gsub("%s+$", "")
        qual = s:sub(at + 1):gsub("^%s+", ""):gsub("%s+$", ""):lower()
    end
    local cache = GetSiblingCache()
    local entry = cache[name:lower()]
    if not entry then return nil, "not found: " .. name end

    local results = {}
    if qual then
        local q = QUALITY_ALIAS[qual]
        if q == nil then return nil, "unknown quality '" .. qual .. "' on line: " .. line end
        local ids = entry[q]
        if not ids or #ids == 0 then return nil, "quality " .. qual .. " not available for " .. name end
        for _, sid in ipairs(ids) do
            results[#results + 1] = { spellId = sid, quality = q, name = name }
        end
    else
        for q, ids in pairs(entry) do
            for _, sid in ipairs(ids) do
                results[#results + 1] = { spellId = sid, quality = q, name = name }
            end
        end
    end
    return results
end

local pasteDialog

local function CreatePasteDialog()
    local f = CreateFrame("Frame", "EbonBuildsPrioritiesPasteDialog", UIParent)
    f:SetSize(560, 420)
    f:SetPoint("CENTER")
    f:SetBackdrop({
        bgFile   = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    f:SetBackdropColor(0, 0, 0, 0.9)
    f:SetFrameStrata("FULLSCREEN_DIALOG")
    f:SetToplevel(true)
    f:EnableMouse(true)
    f:SetMovable(true)
    f:SetScript("OnMouseDown", function(self, btn)
        if btn == "LeftButton" then self:StartMoving() end
    end)
    f:SetScript("OnMouseUp", function(self) self:StopMovingOrSizing() end)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetPoint("TOP", f, "TOP", 0, -12)
    title:SetText("Paste Echo List")
    f._title = title

    local hint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", f, "TOPLEFT", 16, -36)
    hint:SetPoint("TOPRIGHT", f, "TOPRIGHT", -16, -36)
    hint:SetJustifyH("LEFT")
    hint:SetText("One echo per line. Add '@rare' or '@uc' etc. to target a specific rarity. Plain name adds all available rarities.")

    local applyBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    applyBtn:SetSize(90, 22)
    applyBtn:SetPoint("BOTTOM", f, "BOTTOM", -50, 12)
    applyBtn:SetText("Apply")

    local cancelBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    cancelBtn:SetSize(90, 22)
    cancelBtn:SetPoint("BOTTOM", f, "BOTTOM", 50, 12)
    cancelBtn:SetText("Close")
    cancelBtn:SetScript("OnClick", function() f:Hide() end)

    local scroll = CreateFrame("ScrollFrame", "EbonBuildsPrioritiesPasteSF", f, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT",     hint,     "BOTTOMLEFT", 0, -8)
    scroll:SetPoint("BOTTOMRIGHT", applyBtn, "TOPRIGHT",  120, 64)

    local box = CreateFrame("EditBox", nil, scroll)
    box:SetMultiLine(true)
    box:SetMaxLetters(0)
    box:SetFont("Fonts\\FRIZQT__.TTF", 11, "")
    box:SetWidth(500)
    box:SetAutoFocus(false)
    box:SetScript("OnEscapePressed", function() f:Hide() end)
    scroll:SetScrollChild(box)
    f._editBox = box

    local report = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    report:SetPoint("BOTTOMLEFT",  applyBtn, "TOPLEFT", -90, 6)
    report:SetPoint("BOTTOMRIGHT", cancelBtn, "TOPRIGHT", 90, 6)
    report:SetHeight(48)
    report:SetJustifyH("LEFT")
    report:SetJustifyV("TOP")
    report:SetText("")
    f._report = report

    applyBtn:SetScript("OnClick", function()
        local text = box:GetText() or ""
        local target
        if f._targetMode == "priority" then
            target = GetPriorityPool()
        elseif f._targetMode == "priority2" then
            target = GetPriorityPool2()
        else
            local bucket = GetSelectedBucket()
            if not bucket then
                report:SetText("|cffff8888No bucket selected.|r")
                return
            end
            bucket.spellIds = bucket.spellIds or {}
            target = bucket.spellIds
        end

        local added, unmatched = 0, {}
        for line in (text .. "\n"):gmatch("([^\n]*)\n") do
            local results, err = ResolvePasteLine(line)
            if results then
                for _, r in ipairs(results) do
                    if not target[r.spellId] then
                        target[r.spellId] = true
                        added = added + 1
                    end
                end
            elseif err then
                unmatched[#unmatched + 1] = err
            end
        end

        local msg = string.format("|cff44ff44Added %d|r", added)
        if #unmatched > 0 then
            msg = msg .. "  |cffff8888Unmatched (" .. #unmatched .. "):|r " .. table.concat(unmatched, "; ")
        end
        report:SetText(msg)
        EbonBuilds.PrioritiesView.RefreshRows()
    end)

    f:Hide()
    pasteDialog = f
end

function EbonBuilds.PrioritiesView.ShowPasteDialog(targetMode)
    if not pasteDialog then CreatePasteDialog() end
    pasteDialog._targetMode = targetMode
    if targetMode == "priority" then
        pasteDialog._title:SetText("Paste Echoes -> Priority 1")
    elseif targetMode == "priority2" then
        pasteDialog._title:SetText("Paste Echoes -> Priority 2")
    else
        pasteDialog._title:SetText("Paste Echoes -> Bucket: "
            .. ((GetSelectedBucket() and GetSelectedBucket().name) or "(none)"))
    end
    pasteDialog._editBox:SetText("")
    pasteDialog._report:SetText("")
    pasteDialog:Show()
    pasteDialog._editBox:SetFocus()
end

------------------------------------------------------------------------
-- Mount / Unmount
------------------------------------------------------------------------

local function EnsureBuilt(container)
    if viewFrame then return end
    viewFrame = BuildViewFrame(container)
end

function EbonBuilds.PrioritiesView.Mount(container)
    EnsureBuilt(container)
    viewFrame:SetParent(container)
    viewFrame:ClearAllPoints()
    viewFrame:SetAllPoints(container)
    -- Normalize legacy membership: expand each spellId to its name+quality
    -- siblings (no-op when already complete).
    MigrateMembership()
    -- Drop a stale bucket selection (e.g. after switching builds).
    local buckets = GetBuckets()
    if selectedBucketIdx and not buckets[selectedBucketIdx] then
        selectedBucketIdx = (#buckets > 0) and 1 or nil
    end
    RefreshModeButtons()
    EbonBuilds.PrioritiesView.RefreshHeader()
    Rebuild()
    viewFrame:Show()
end

function EbonBuilds.PrioritiesView.Unmount()
    if viewFrame then viewFrame:Hide() end
end

function EbonBuilds.PrioritiesView.Init()
    if EbonBuilds.BuildForm and EbonBuilds.BuildForm.OnClassChanged then
        EbonBuilds.BuildForm.OnClassChanged(function()
            if viewFrame and viewFrame:IsShown() then Rebuild() end
        end)
    end
    if EbonBuilds.Build and EbonBuilds.Build.OnActiveChanged then
        EbonBuilds.Build.OnActiveChanged(function()
            if viewFrame and viewFrame:IsShown() then
                EbonBuilds.PrioritiesView.RefreshHeader()
                Rebuild()
            end
        end)
    end
end
