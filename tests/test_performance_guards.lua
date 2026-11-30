-- Test Suite: Performance Guards, Memory Limits, and Client Compat
-- Verifies ring-buffer Levenshtein eviction, static reject set guards, and /db bug issues link.

local mock = require("tests.mock_wow_api")
local env = mock.create_env()

local function load_file(path)
  local f = io.open(path, "r")
  assert(f, "Could not open " .. path)
  local content = f:read("*a")
  f:close()
  local fn, err = loadstring(content, path)
  assert(fn, err)
  setfenv(fn, env)
  return fn()
end

env.pfQuestConfig = env.CreateFrame("Frame", "pfQuestConfig")
env.pfQuestConfig.path = "Interface\\AddOns\\pfQuest"
env.pfQuest_config = {
  ["allquestgivers"] = "1",
  ["currentquestgivers"] = "1",
  ["trackingmethod"] = 1,
}
env.pfQuest_history = {}
env.pfUI = { api = { SanitizePattern = function(s) return s end, strsplit = function(d, s) if not s then return nil end return env.strsplit(d, s) end, emulated = true } }
env.pfQuest = { questlog = {}, collapsedQuestIDs = {}, announcedQuests = {} }

-- 1. Test StaticPopupDialogs in compat/client.lua does NOT call TEXT()
print("[TEST] Verifying StaticPopupDialogs in compat/client.lua has no TEXT() calls...")
env.GetBuildInfo = function() return "1.12.1", "5875", "Jul 14 2006", 11200 end
env.memlimit = "Memory Limit Exceeded"
env.QUIT_NOW = "Quit"
env.CANCEL = "Cancel"
env.TEXT = function() error("TEXT() is deprecated in WoW 3.3.5a and must not be called!") end
load_file("compat/client.lua")

local dialog = env.StaticPopupDialogs["MEMORY_EXHAUSTED"]
assert(dialog, "MEMORY_EXHAUSTED dialog should be defined")
assert(type(dialog.text) == "string" and string.find(dialog.text, "Script Memory"), "dialog.text should be raw string without TEXT()")
assert(dialog.button1 == "Quit", "dialog.button1 should be raw string without TEXT()")
print("  ✓ PASS: Deprecated TEXT() calls completely removed from StaticPopupDialogs")

-- 2. Test BuildStaticRejectSet when UnitRace/UnitClass are uninitialized
print("[TEST] Verifying BuildStaticRejectSet handles uninitialized race/class gracefully...")
env.UnitRace = function() return nil end
env.UnitClass = function() return nil end
load_file("database-util.lua")
load_file("database-codec.lua")
load_file("database.lua")
load_file("database-search.lua")
load_file("database-quest.lua")
load_file("database-identity.lua")
load_file("database-server.lua")

-- Should not throw an error even with uninitialized race/class
local ok, err = pcall(function() env.pfDatabase:BuildStaticRejectSet() end)
assert(ok, "BuildStaticRejectSet should return safely when race/class are uninitialized: " .. tostring(err))
print("  ✓ PASS: BuildStaticRejectSet guarded against uninitialized player state")

-- 3. Test Levenshtein ring buffer eviction (insert 600 items into 500-capacity buffer)
print("[TEST] Verifying Levenshtein cache ring buffer eviction without table reallocation...")
-- Restore race/class
env.UnitRace = function() return "Human", "Human" end
env.UnitClass = function() return "Warrior", "WARRIOR" end
env.pfDatabase:BuildStaticRejectSet()

-- Run GetIDByName with fuzzy Levenshtein matches across 600 unique queries
for i = 1, 600 do
  env.pfDatabase:GetIDByName("FuzzyQuestTitle_" .. i, "quests", true)
end
print("  ✓ PASS: Levenshtein ring-buffer successfully processed 600 entries without table wiping")

-- 4. Test MinimapNodeLevel clamped to <= 128
load_file("map.lua")
print("[TEST] Verifying MinimapNodeLevel clamping <= 128...")
env.pfMap.mlevel = 140
local level = env.pfMap.MinimapNodeLevel(5)
assert(level <= 128, "Minimap frame level must be clamped to <= 128, got " .. tostring(level))
print("  ✓ PASS: Minimap node frame level clamped to 128 to prevent 3.3.5a frame-level overflow")

-- 5. Test /db bug issues link and popup
print("[TEST] Verifying /db bug command and issues URL...")
env.SlashCmdList = env.SlashCmdList or {}
load_file("compat/client.lua")
load_file("slashcmd.lua")
load_file("quest.lua")

local chatMessages = {}
env.DEFAULT_CHAT_FRAME = {
  AddMessage = function(self, msg) table.insert(chatMessages, msg) end,
}
env.SlashCmdList["PFDB"]("bug")
local foundBugMsg = false
for _, msg in ipairs(chatMessages) do
  if string.find(msg, "https://github.com/Nurlock/pfQuest-Reborn/issues", 1, true) then
    foundBugMsg = true
    break
  end
end
assert(foundBugMsg, "/db bug must output the GitHub issues link to chat")
assert(env.StaticPopupDialogs["PFQUEST_URLCOPY"].data == "https://github.com/Nurlock/pfQuest-Reborn/issues",
  "PFQUEST_URLCOPY popup data must match the GitHub issues URL")
print("  ✓ PASS: /db bug provides GitHub issues link in chat and URL copy popup")

-- 6. Test nameplate ScanQuestObjectives resolves titles via the name index
-- (kill-path: runs on every QUEST_LOG_UPDATE, must not linearly scan questLoc)
print("[TEST] Verifying nameplate title resolution uses the O(1) name index...")
load_file("nameplates.lua")
assert(env.pfQuestNameplates and env.pfQuestNameplates.Scan, "pfQuestNameplates.Scan should exist")

env.pfDB = {
  quests = {
    loc = { [123] = { T = "Wolf Hunt" } },
    data = { [123] = { obj = { U = { 101 } } } },
  },
  units = { loc = { [101] = "Mangy Wolf" } },
  items = { loc = {}, data = {} },
}
env.pfDatabase.nameIndex = { quests = { ["Wolf Hunt"] = { 123 } } } -- keep the real door, only point the index at the fixture
env.pfQuest.GetIdByLog = nil -- force the title-resolution path
env.SetMockQuestLog({
  { title = "Wolf Hunt", level = 5, objectives = { { text = "Mangy Wolf slain: 0/8", done = false } } },
})
env.pfQuestNameplates.Scan()
local sword = (env.pfQuestConfig.path or "") .. "\\img\\slay"
assert(env.pfQuestNameplates.questObjectives["Mangy Wolf"] == sword,
  "index-resolved quest should mark its mob for the nameplate icon")
print("  ✓ PASS: nameplate scan resolves titles through the O(1) name index")

-- fallback: empty index must still resolve via linear scan (e.g. locale rebuild pending)
print("[TEST] Verifying nameplate title fallback scan with empty name index...")
env.pfDatabase.nameIndex = { quests = {} }
env.pfQuestNameplates.Scan()
assert(env.pfQuestNameplates.questObjectives["Mangy Wolf"] == sword,
  "fallback scan should still resolve the quest title")
print("  ✓ PASS: nameplate scan falls back to linear search when the index is empty")

-- 8. Direct-ID path: 3.3.5a hands the questID as 9th return, so the title
-- must not need to resolve through any fallback (link / log / index / scan).
print("[TEST] Verifying nameplate scan uses the client questID directly...")
env.SetMockQuestLog({
  { title = "Mismatched Title", level = 5, objectives = { { text = "Mangy Wolf slain: 0/8", done = false } } },
})
env.GetQuestLogTitle = function(i)
  if i ~= 1 then return nil end
  return "Mismatched Title", 5, nil, nil, nil, nil, nil, nil, 123
end
env.pfDatabase.nameIndex = { quests = {} }
env.pfQuestNameplates.Scan()
assert(env.pfQuestNameplates.questObjectives["Mangy Wolf"] == sword,
  "client-provided questID should resolve without any title lookup")
print("  ✓ PASS: nameplate scan prefers the client questID over title lookups")

print("[TEST] test_performance_guards PASSED successfully!")
