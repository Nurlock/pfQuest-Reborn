-- Unit Test: Config UI Parent-Child Dependencies & Grayout
-- Tests pfQuestConfig:IsEntryActive, SetEntryEnabled, and UpdateDependencies

local mock = require("tests.mock_wow_api")
local env = mock.create_env()

-- Setup WoW & pfUI environment mocks
env.pfUI = {
  font_default = "Fonts\\FRIZQT__.TTF",
  api = {
    SkinButton = function(btn) end,
    CreateBackdrop = function(frame) end,
    CreateScrollFrame = function(name, parent)
      return env.CreateFrame("ScrollFrame", name, parent)
    end,
    CreateScrollChild = function(name, parent)
      return env.CreateFrame("Frame", name, parent)
    end,
    SetButtonFontColor = function(btn, r, g, b, a) end,
  }
}
env.pfUI_config = {
  global = {
    font_size = 12,
  }
}
env.pfQuestCompat = {}
env.pfQuest_Loc = setmetatable({}, {
  __index = function(t, k) return k end
})
env.UISpecialFrames = {}
env.GetAddOnInfo = function(name) return name, name end
env.GetAddOnMetadata = function(name, field) return "1.0" end
env.ReloadUI = function() end
env.StaticPopup_Show = function() end
env.pfQuest = {
  ResetAll = function() end,
}
env.GameFontNormal = {}
env.GameFontWhite = {}
env.YES = "Yes"
env.NO = "No"
env.floor = math.floor

-- Load config.lua inside our simulated environment
local configChunk, err = loadfile("config.lua")
if not configChunk then
  error("Failed to load config.lua: " .. tostring(err))
end
setfenv(configChunk, env)
configChunk()

local pfQuestConfig = env.pfQuestConfig
local pfQuest_config = env.pfQuest_config
local pfQuest_defconfig = env.pfQuest_defconfig

-- Initialize config
pfQuestConfig:LoadConfig()
pfQuestConfig:CreateConfigEntries(pfQuest_defconfig)

print("[TEST] Verifying tab layout: 10 tabs in frequency order...")
local tabKeys = {}
for _, tabInfo in ipairs(pfQuestConfig.tabList) do
  table.insert(tabKeys, tabInfo.key)
end
local expectedTabs = {
  "Quests", "Tracker", "Map & Minimap", "Group Sync & Chat", "Loot Panel",
  "Nameplates", "Automation", "General", "User Data", "Debug",
}
assert(table.getn(tabKeys) == table.getn(expectedTabs),
  "expected " .. table.getn(expectedTabs) .. " tabs, got " .. table.getn(tabKeys))
for i, expected in ipairs(expectedTabs) do
  assert(tabKeys[i] == expected,
    "tab " .. i .. " should be '" .. expected .. "', got '" .. tostring(tabKeys[i]) .. "'")
end
print("  ✓ PASS: Tab order verified (" .. table.concat(tabKeys, " / ") .. ")")

print("[TEST] Verifying subheaders render as non-interactive accent captions...")
local subheaderCount = 0
for _, frame in ipairs(pfQuestConfig.entryFrames) do
  if frame.data and frame.data.type == "subheader" then
    subheaderCount = subheaderCount + 1
    assert(frame.input == nil, "subheader '" .. tostring(frame.data.text) .. "' must have no input control")
    assert(frame.enabled == true, "subheader '" .. tostring(frame.data.text) .. "' must stay enabled")
  end
end
assert(subheaderCount >= 8, "expected at least 8 subheaders, got " .. subheaderCount)
print("  ✓ PASS: " .. subheaderCount .. " subheaders render without inputs and stay enabled")

print("[TEST] Verifying mindropchance moved under Loot Panel...")
local lootTab = nil
for _, tabInfo in ipairs(pfQuestConfig.tabList) do
  if tabInfo.key == "Loot Panel" then lootTab = tabInfo break end
end
assert(lootTab, "Loot Panel tab must exist")
local foundDropChance = false
for _, data in ipairs(lootTab.entries) do
  if data.config == "mindropchance" then foundDropChance = true break end
end
assert(foundDropChance, "mindropchance must live under Loot Panel")
print("  ✓ PASS: mindropchance is under Loot Panel")

print("[TEST] Verifying showloots options under Loot Panel...")
local foundToggle, foundMax = false, false
for _, data in ipairs(lootTab.entries) do
  if data.config == "showloots" then foundToggle = true end
  if data.config == "showlootsMaxLines" then foundMax = true end
end
assert(foundToggle, "showloots toggle must exist under Loot Panel")
assert(foundMax, "showlootsMaxLines must exist under Loot Panel")
print("  PASS: showloots options present")

print("[TEST] Verifying Group Sync gating: children follow epochgroupsync master...")
assert(pfQuest_config["epochgroupsync"] == "1", "epochgroupsync should default to '1'")
assert(pfQuestConfig:IsEntryActive(pfQuestConfig.configMap["epochgroupsync"]) == true, "epochgroupsync master itself must be active")
assert(pfQuestConfig:IsEntryActive(pfQuestConfig.configMap["showpartyobjectives"]) == true, "showpartyobjectives must be active when epochgroupsync=1")
assert(pfQuestConfig:IsEntryActive(pfQuestConfig.configMap["showpartytooltips"]) == true, "showpartytooltips must be active when epochgroupsync=1")

-- questannounce lives under Group Sync & Chat > Announcements (active regardless of experimental)
assert(pfQuestConfig:IsEntryActive(pfQuestConfig.configMap["questannounce"]) == true, "questannounce must be active under Announcements")

-- Helper to find frame by config key
local function GetFrame(configKey)
  for _, frame in ipairs(pfQuestConfig.entryFrames) do
    if frame.data and frame.data.config == configKey then
      return frame
    end
  end
  error("Frame not found for config: " .. tostring(configKey))
end

local syncFrame = GetFrame("epochgroupsync")
local objFrame = GetFrame("showpartyobjectives")
local tooltipFrame = GetFrame("showpartytooltips")

-- Verify children enabled by default (no experimental gate)
local syncChildren = { objFrame, tooltipFrame }
for _, frame in ipairs(syncChildren) do
  assert(frame.enabled == true, "Frame for " .. frame.data.config .. " should be enabled when epochgroupsync=1")
end
print("  ✓ PASS: Both party-sync children enabled when master is on")

print("[TEST] Simulating disabling Group Sync master toggle...")
syncFrame.input:SetChecked(false)
syncFrame.input:FireScript("OnClick")

assert(pfQuest_config["epochgroupsync"] == "0", "epochgroupsync config should now be '0'")
assert(objFrame.enabled == false, "showpartyobjectives should now be disabled")
assert(tooltipFrame.enabled == false, "showpartytooltips should now be disabled")
print("  ✓ PASS: Disabling master switch dynamically disables child options")

print("[TEST] Simulating re-enabling Group Sync master toggle...")
syncFrame.input:SetChecked(true)
syncFrame.input:FireScript("OnClick")
assert(objFrame.enabled == true, "showpartyobjectives should now be enabled")
assert(tooltipFrame.enabled == true, "showpartytooltips should now be enabled")
print("  ✓ PASS: Toggling master switch dynamically enables child options")

print("[TEST] Verifying click prevention on disabled checkbox...")
syncFrame.input:SetChecked(false)
syncFrame.input:FireScript("OnClick")
assert(objFrame.enabled == false, "precondition: child must be disabled")
local savedVal = pfQuest_config["showpartyobjectives"]
objFrame.input:SetChecked(not objFrame.input:GetChecked())
objFrame.input:FireScript("OnClick")
assert(pfQuest_config["showpartyobjectives"] == savedVal, "Disabled checkbox click must not change pfQuest_config")
print("  ✓ PASS: Clicks on disabled controls are ignored")

print("[TEST] Verifying Routes hierarchy & Arrow scale slider grayout...")
local routesFrame = GetFrame("routes")
local arrowFrame = GetFrame("arrow")
local arrowScaleFrame = GetFrame("arrowscale")

assert(routesFrame.enabled == true, "routes master should be enabled")
assert(arrowScaleFrame.enabled == true, "arrowscale slider should be enabled when routes=1 and arrow=1")

-- Disable arrow
arrowFrame.input:SetChecked(false)
arrowFrame.input:FireScript("OnClick")
assert(arrowScaleFrame.enabled == false, "arrowscale slider must be disabled when arrow=0")
assert(arrowScaleFrame.input:IsMouseEnabled() == false, "arrowscale slider mouse must be disabled")

-- Disable all routes
routesFrame.input:SetChecked(false)
routesFrame.input:FireScript("OnClick")
assert(arrowFrame.enabled == true, "arrow must stay enabled when routes=0 (own Navigation category)")
assert(arrowScaleFrame.enabled == false, "arrowscale must remain disabled when arrow=0")
print("  ✓ PASS: Routes hierarchy and slider disabling verified")

print("[TEST] Verifying Debug tab with Generate Debug Log button...")
local debugTab = nil
for _, tabInfo in ipairs(pfQuestConfig.tabList) do
  if tabInfo.key == "Debug" then debugTab = tabInfo break end
end
assert(debugTab, "Debug tab must exist")
local foundButton = false
for _, data in ipairs(debugTab.entries) do
  if data.type == "button" and data.text == "Generate Debug Log" then
    assert(data.func, "Generate Debug Log button must have a func")
    local called = false
    env.pfQuest.GenerateDebugLog = function() called = true end
    data.func()
    assert(called, "button func must call pfQuest:GenerateDebugLog")
    foundButton = true
  end
end
assert(foundButton, "Generate Debug Log button must live under Debug")
print("  PASS: Debug tab button wired to pfQuest:GenerateDebugLog")

print("[TEST] Verifying LinkCollapsedIDs points at the SavedVar (collapse survives /reload)...")
-- Regression for audit finding 5: LinkCollapsedIDs used to link the store to a
-- fresh table on the pfQuestConfig frame, so collapse state vanished on /reload.
local collapseStore = {}
pfQuestConfig:LinkCollapsedIDs(collapseStore)
assert(type(pfQuest_config.collapsedQuestIDs) == "table",
  "LinkCollapsedIDs must attach collapsedQuestIDs to pfQuest_config (the SavedVar)")
collapseStore.collapsedQuestIDs[12345] = "Durotar"
assert(pfQuest_config.collapsedQuestIDs[12345] == "Durotar",
  "writes through store.collapsedQuestIDs must land in pfQuest_config.collapsedQuestIDs")
-- /reload simulation: SavedVars reload as pfQuest_config; a fresh store relinking
-- to the same SavedVar table must still see the collapse state.
local reloadedStore = {}
pfQuestConfig:LinkCollapsedIDs(reloadedStore)
assert(reloadedStore.collapsedQuestIDs[12345] == "Durotar",
  "collapse state must survive re-link after reload")
pfQuest_config.collapsedQuestIDs[12345] = nil
print("  ✓ PASS: collapse state is linked to pfQuest_config and survives reload")

print("[TEST] Verifying Language button label refreshes via UpdateConfigEntries...")
local langFrame = GetFrame("language")
assert(langFrame and langFrame.input and langFrame.input.text, "language button frame must exist")
pfQuest_config.language = "frFR"
pfQuestConfig:UpdateConfigEntries()
assert(langFrame.input.text:GetText() == "Français",
  "language button must reflect saved language after reload/update, got " .. tostring(langFrame.input.text:GetText()))
pfQuest_config.language = "auto"
pfQuestConfig:UpdateConfigEntries()
assert(langFrame.input.text:GetText() == "Auto", "language button must update back to Auto")
print("  ✓ PASS: Language button label dynamically tracks pfQuest_config.language")

print("[TEST] Verifying MigrateHistory safely migrates multiple legacy string keys...")
env.pfDatabase = {
  GetIDByName = function(_, title)
    local db = {
      ["Legacy One"] = { [9101] = "Legacy One" },
      ["Legacy Two"] = { [9102] = "Legacy Two" },
      ["Legacy Three"] = { [9103] = "Legacy Three" },
    }
    return db[title] or {}
  end,
}
env.DEFAULT_CHAT_FRAME = { AddMessage = function() end }
env.pfQuest_history = {
  ["Legacy One"] = true,
  ["Legacy Two"] = true,
  ["Legacy Three"] = true,
  [9104] = true,
}
pfQuestConfig:MigrateHistory()
assert(env.pfQuest_history["Legacy One"] == nil and env.pfQuest_history[9101], "Legacy One must migrate to 9101")
assert(env.pfQuest_history["Legacy Two"] == nil and env.pfQuest_history[9102], "Legacy Two must migrate to 9102")
assert(env.pfQuest_history["Legacy Three"] == nil and env.pfQuest_history[9103], "Legacy Three must migrate to 9103")
assert(type(env.pfQuest_history[9104]) == "table" and env.pfQuest_history[9104][1] == 0,
  "boolean history entry must upgrade to table")
print("  ✓ PASS: MigrateHistory safely converts all string and boolean entries")

print("test_config_dependencies PASSED successfully!")
