-- EbonBuilds: core/Init.lua
-- Responsibility: addon bootstrap, saved-variable initialisation, module wiring.

EbonBuilds = EbonBuilds or {}

local eventFrame = CreateFrame("Frame")

local function OnAddonLoaded(addonName)
    if addonName ~= "EbonBuilds" then return end

    if not ProjectEbonhold then
        return
    end

    EbonBuildsDB = EbonBuildsDB or {
        builds        = {},
        activeBuildId = nil,
        minimapAngle  = 220,
    }
    EbonBuildsDB.minimapAngle = EbonBuildsDB.minimapAngle or 220

    EbonBuilds.Build.Migrate()
    EbonBuilds.Session.Init()
    EbonBuilds.SessionHistory.Init()
    EbonBuilds.Weights.Init()
    EbonBuilds.Toast.Init()
    EbonBuilds.WelcomeView.Init()
    EbonBuilds.BonusView.Init()
    EbonBuilds.MinimapButton.Init()
    EbonBuilds.MainWindow.Init()
    EbonBuilds.Automation.Init()
    -- Expand legacy priorityPool/bucket data to cover all per-class
    -- sibling spellIds. No-op for fresh / already-expanded data.
    if EbonBuilds.PrioritiesView and EbonBuilds.PrioritiesView.MigrateAllBuilds then
        EbonBuilds.PrioritiesView.MigrateAllBuilds()
    end

    -- Force PE's "Auto-show echo choices" to ON every load. User found it
    -- kept unchecking itself across runs; the OptionsService default is
    -- already true but something resets it, so we re-assert here.
    if ProjectEbonholdOptionsService and ProjectEbonholdOptionsService.SetSetting then
        ProjectEbonholdOptionsService:SetSetting("autoShowEchoes", true)
    elseif ProjectEbonholdDB then
        ProjectEbonholdDB.settings = ProjectEbonholdDB.settings or {}
        ProjectEbonholdDB.settings.autoShowEchoes = true
    end
end

eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        OnAddonLoaded(...)
    end
end)
