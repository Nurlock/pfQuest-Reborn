-- Audit fix check: REMOVEQ with markup in the title must still purge.
-- Stored titles are sanitized, so the remove path must sanitize before compare.
local mock = require("tests.mock_wow_api")
local env = mock.create_env()

local loadstring = loadstring or load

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
env.pfQuest_config = { ["epochgroupsync"] = "1" }
env.pfQuest_history = {}
env.pfUI = { api = { SanitizePattern = function(s) return s end, emulated = true } }
env.pfQuest = { questlog = {}, collapsedQuestIDs = {}, announcedQuests = {} }

load_file("compat/client.lua")
load_file("party.lua")
load_file("partytooltip.lua")

local epoch = env.pfQuest.partyapi
assert(epoch, "partyapi hooks must be exposed")

print("[TEST] Markup-titled REMOVEQ purges sanitized entries...")
epoch.StorePartyObjective("MarkupFriend", "Defias Bandit", 100, "|cffff0000Defias Hunt|r", "Slain: 3/10", 3, 10)
assert(epoch.partyQuestData["MarkupFriend"] ~= nil, "setup: MarkupFriend data must exist")
epoch.HandlePfqeMessage("MarkupFriend", "REMOVEQ:100:|cffff0000Defias Hunt|r")
assert(epoch.partyQuestData["MarkupFriend"] == nil, "markup REMOVEQ must purge the sanitized entry (no ghost pins)")
print("  PASS: markup REMOVEQ purges")

print("[TEST] Unnumbered/event quest objective state transitions...")
-- Simulate quest 6001 with non-numeric text
local qlog = {}
env.GetNumQuestLogEntries = function() return 1, 1 end
local questDone = false
local questComplete = nil
env.pfQuestCompat.GetQuestLogTitle = function(index)
  return "Body and Heart", 10, nil, nil, nil, questComplete
end
env.GetNumQuestLeaderBoards = function(index) return 1 end
env.GetQuestLogLeaderBoard = function(i, index)
  return "Face Lunaclaw and earn the strength of body and heart it possesses.", "event", questDone
end
env.IsQuestWatched = function(index) return false end
env.pfDatabase = env.pfDatabase or {}
env.pfDatabase.GetQuestIDs = function(self, qlogid) return { 6001 } end

load_file("quest.lua")

-- Initial scan (in-progress, not done)
env.pfQuest:UpdateQuestlog()
assert(env.pfQuest.questlog[6001] ~= nil, "Quest 6001 must be tracked")
local state1 = env.pfQuest.questlog[6001].state

-- Advance objective to done
questDone = true
questComplete = 1
env.pfQuest:UpdateQuestlog()
local state2 = env.pfQuest.questlog[6001].state

assert(state1 ~= state2, "Quest state fingerprint must change when unnumbered objective completes")
-- Check queue had RELOAD
local hasReload = false
for i = 1, (env.pfQuest.queueTail or 1) do
  local entry = env.pfQuest.queue[i]
  if entry and entry[2] == 6001 and entry[4] == "RELOAD" then
    hasReload = true
    break
  end
end
assert(hasReload, "Quest 6001 must be queued for RELOAD when unnumbered objective is finished")
print("  PASS: unnumbered objective state transitions detected")

print("[TEST] Continent view clears province pins and route lines...")
-- Mock WorldMapButton and test pins
env.WorldMapButton = env.CreateFrame("Button", "WorldMapButton")
env.WorldMapButton.GetWidth = function() return 1000 end
env.WorldMapButton.GetHeight = function() return 666 end
env.WorldMapButton.GetFrameLevel = function() return 10 end
env.WorldMapFrame = env.CreateFrame("Frame", "WorldMapFrame")
env.WorldMapFrame.IsShown = function() return true end
env.WorldMapDetailFrame = env.CreateFrame("Frame", "WorldMapDetailFrame")
env.WorldMapDetailFrame.GetScale = function() return 1 end
env.WorldMapButton.GetScale = function() return 1 end

env.pfDB = { minimap = {}, zones = { loc = {} } }
env.GetMapZones = function(c) return "Elwynn Forest", "Westfall" end
env.pfQuest = env.pfQuest or {}
env.pfQuest.tracker = { Reset = function() end }
env.pfQuest.route = { Reset = function() end }
mock.db_door(env)
load_file("compat/client.lua")
load_file("map.lua")

local pin1 = env.CreateFrame("Button", "pfMapPin1", env.WorldMapButton)
local pin2 = env.CreateFrame("Button", "pfMapPin2", env.WorldMapButton)
pin1:Show()
pin2:Show()
env.pfMap.pins = { pin1, pin2 }

-- Simulate UpdateNodes on continent view (GetCurrentMapZone returns 0)
env.GetCurrentMapZone = function() return 0 end
env.GetCurrentMapContinent = function() return 2 end
env.pfMap:UpdateNodes()

assert(not pin1:IsShown(), "Pin 1 must be hidden in continent view")
assert(not pin2:IsShown(), "Pin 2 must be hidden in continent view")
print("  PASS: province pins hidden when UpdateNodes runs in continent view")

-- Test zone change immediately clears pins and bypasses debounce
print("[TEST] Zone transition immediately cleans stale pins...")
local pin3 = env.CreateFrame("Button", "pfMapPin3", env.WorldMapButton)
pin1:Show()
pin2:Show()
pin3:Show()
env.pfMap.pins = { pin1, pin2, pin3 }
env.pfMap.pinCount = 3
env.pfMap.lastUpdateZone = 1 -- Elwynn Forest
env.pfMap.lastUpdateMap = "Elwynn"
env.pfMap.mapJustOpened = true -- Even if mapJustOpened was true

-- Switch to Westfall (mid=2, returns Westfall)
env.GetCurrentMapZone = function() return 2 end
env.GetMapInfo = function() return "Westfall" end
env.pfMap:FireScript("OnEvent", "WORLD_MAP_UPDATE")

assert(env.pfMap.mapJustOpened == nil, "mapJustOpened must be cleared on deliberate zone change")
assert(env.pfMap.queue_update == nil, "queue_update must be nil on deliberate zone change")
assert(not pin1:IsShown() and not pin2:IsShown() and not pin3:IsShown(), "Previous pins must be hidden immediately on zone change")
print("  PASS: deliberate zone change immediately clears pins and mapJustOpened flag")


-- Audit finding 1: an unknown class token (custom/patched client) makes
-- GetBitByClass return nil, BuildStaticRejectSet early-return an empty set,
-- and QuestFilter must not bit.band against a nil pclass.
print("[TEST] Unknown class token: GetBitByClass nil, QuestFilter must not error...")
env.UnitClass = function() return "Monk", "MONK" end
load_file("database-util.lua")
load_file("database-codec.lua")
load_file("database.lua")
load_file("database-search.lua")
load_file("database-quest.lua")
load_file("database-identity.lua")
load_file("database-server.lua")

assert(env.pfDatabase:GetBitByClass("MONK") == nil, "unknown class token must map to nil")

env.pfDB.quests.data[70000] = { class = 1, lvl = 5, min = 1 }
env.pfDB.quests.loc[70000] = { T = "Audit Class Guard" }
env.pfDatabase:BuildStaticRejectSet()
assert(next(env.pfDatabase.staticRejectSet) == nil, "reject set stays empty while pclass is nil")

local pclass = env.pfDatabase:GetBitByClass("MONK")
local ok, res = pcall(env.pfDatabase.QuestFilter, env.pfDatabase, 70000, 10, pclass, 1)
assert(ok, "QuestFilter must not error when pclass is nil: " .. tostring(res))
assert(res == true, "class-restricted quest must pass when player class is unknown")
print("  PASS: nil pclass handled without error")

--------------------------------------------------------------------------------
-- Audit finding 22: first real coverage for pfDatabase:GetQuestIDs.
-- database.lua was loaded above, so its real GetQuestIDs replaced the {6001}
-- stub installed for the quest.lua test; this block verifies that and scopes
-- its own quest-log providers (restored at the end).
print("[TEST] GetQuestIDs: scoring loop, string-key ids, unknown-title fallback...")

local savedGetQuestIDs = env.pfDatabase.GetQuestIDs
assert(type(savedGetQuestIDs) == "function", "setup: real GetQuestIDs must exist after database.lua load")

local savedQuestLogTitle = env.pfQuestCompat.GetQuestLogTitle
local savedQuestText = env.GetQuestLogQuestText

-- Deterministic quest text. database.lua:2700 builds the cache identifier as
-- title .. ":" .. level .. ":" .. objective .. ":" .. text, with objective/text
-- coming from GetQuestLogQuestText (text first, objective second).
local qtext, qobjective = "Audit description text", "Audit objective text"
env.GetQuestLogQuestText = function() return qtext, qobjective end

local function identifier_for(title, level)
  return title .. ":" .. level .. ":" .. qobjective .. ":" .. qtext
end

env.pfQuest_questcache = {}

-- (a) Known numeric id: title present in pfDB.quests.loc + data resolves to
--     that id, and the success path caches the id list under the full-text key.
env.pfDB.quests.loc[9001] = { T = "Audit Known Quest" }
env.pfDB.quests.data[9001] = { lvl = 10, min = 1 }
env.pfDatabase:BuildNameIndex()

env.pfQuestCompat.GetQuestLogTitle = function()
  return "Audit Known Quest", 10, nil, nil
end

local res1 = env.pfDatabase:GetQuestIDs(1)
assert(type(res1) == "table" and res1[1] == 9001 and res1[2] == nil,
  "case a: known title must resolve to id 9001, got " .. tostring(res1 and res1[1]))
local cache1 = env.pfQuest_questcache[identifier_for("Audit Known Quest", 10)]
assert(type(cache1) == "table" and cache1[1] == 9001,
  "case a: pfQuest_questcache must hold the id list under the full-text identifier")
print("  PASS: known numeric id resolves and caches its id list")

-- (b) String-key id: BuildNameIndex inserts loc keys raw (database.lua:662),
--     so a string-keyed quest must flow through scoring and the cache as a
--     STRING id (the mixed number/string quest-id key hazard from AGENTS.md).
env.pfDB.quests.loc["9002"] = { T = "Audit Stringkey Quest" }
env.pfDB.quests.data["9002"] = { lvl = 10, min = 1 }
env.pfDatabase:BuildNameIndex()

env.pfQuestCompat.GetQuestLogTitle = function()
  return "Audit Stringkey Quest", 10, nil, nil
end

local res2 = env.pfDatabase:GetQuestIDs(1)
assert(type(res2) == "table" and res2[1] == "9002",
  "case b: string-keyed quest must resolve to '9002', got " .. tostring(res2 and res2[1]))
assert(type(res2[1]) == "string", "case b: id must keep its string key type")
local cache2 = env.pfQuest_questcache[identifier_for("Audit Stringkey Quest", 10)]
assert(type(cache2) == "table" and cache2[1] == "9002",
  "case b: questcache must store the string id unchanged")
print("  PASS: string-key id resolves without number coercion")

-- (c) Unknown title: levenshtein title fallback finds nothing and the function
--     returns { title }. Assert the RETURN only - deliberately no cache/marker
--     assertion, because no-match marker persistence is being changed
--     concurrently (audit finding 22 instruction).
env.pfQuestCompat.GetQuestLogTitle = function()
  return "Audit Unfindable Quest of Null Matching", 60, nil, nil
end

local res3 = env.pfDatabase:GetQuestIDs(1)
assert(type(res3) == "table" and res3[1] == "Audit Unfindable Quest of Null Matching" and res3[2] == nil,
  "case c: unknown title must fall back to { title }, got " .. tostring(res3 and res3[1]))
print("  PASS: unknown title falls back to { title }")

-- restore scoped overrides
env.pfQuestCompat.GetQuestLogTitle = savedQuestLogTitle
env.GetQuestLogQuestText = savedQuestText
assert(env.pfDatabase.GetQuestIDs == savedGetQuestIDs, "GetQuestIDs must be left untouched")
print("  PASS: GetQuestIDs audit coverage complete")

--------------------------------------------------------------------------------
-- (d) Weak-guess cache threshold, through the real event path. A bare title
--     match with a level mismatch scores 1 (< 9), so the QUEST_LOG_UPDATE scan
--     must not persist that guess: a wrong early guess would stick in the
--     SavedVar forever (database-server.lua cache gate). Case (a) above proves
--     the score-9 strong guess still caches, so together they bracket the gate.
--     Wired via FireScript (event -> OnEvent flag -> OnUpdate scan); a direct
--     GetQuestIDs call would miss that dispatch.
--------------------------------------------------------------------------------
print("[TEST] QUEST_LOG_UPDATE path: weak quest-id guess is never cached...")
env.pfQuest_questcache = {}
env.pfDB.quests.loc[9300] = { T = "Audit Weak Guess Quest" }
env.pfDB.quests.data[9300] = { lvl = 60, min = 1 }
env.pfDatabase:BuildNameIndex()
env.GetNumQuestLogEntries = function() return 1, 1 end
env.GetNumQuestLeaderBoards = function() return 0 end
env.IsQuestWatched = function() return false end
env.pfQuestCompat.GetQuestLogTitle = function()
  return "Audit Weak Guess Quest", 10, nil, nil -- level 10 vs db 60 -> score 1
end

-- OnUpdate harness (same recipe as test_quest_types_coverage test 11)
local savedLocalized = env.pfDatabase.localized
env.pfDatabase.localized = true
env.time = env.time or os.time
env.SetTime(0.5)
local q = env.pfQuest
q.tick, q.lock = nil, nil
for k in pairs(q.queue or {}) do q.queue[k] = nil end
q.queueHead, q.queueTail, q.queueCount = 1, 1, 0

q:FireScript("OnEvent", "QUEST_LOG_UPDATE")
assert(q.updateQuestLog == true, "QUEST_LOG_UPDATE must flag the quest-log scan")
q:FireScript("OnUpdate")

assert(next(env.pfQuest_questcache) == nil,
  "weak guess (score < 9) must not be written to pfQuest_questcache")

-- leave no scan state behind for the later blocks
for k in pairs(q.queue) do q.queue[k] = nil end
q.queueHead, q.queueTail, q.queueCount = 1, 1, 0
q.questlog[9300] = nil
q.updateQuestLog, q.updateQuestGivers = nil, nil
env.pfDatabase.localized = savedLocalized
env.pfQuestCompat.GetQuestLogTitle = savedQuestLogTitle
print("  PASS: weak guess resolves through the event path but is never cached")

--------------------------------------------------------------------------------
-- Phase-0 refactor regression coverage (from the database.lua review).
--------------------------------------------------------------------------------

-- (1) GetRaceMaskByID: starter-faction accumulation. A quest with A and H
--     starters must yield AH=255 (bit.bor accumulates), not just the last
--     starter's faction (the old single-arg bit.bor overwrite bug).
print("[TEST] GetRaceMaskByID: starter factions accumulate across U/O starters...")
env.pfDB.quests.data[9100] = { min = 1 }
env.pfDB.quests.loc[9100] = { T = "Race Mask Accumulate" }
env.pfDB.units.data[10] = { fac = "A" }
env.pfDB.units.data[11] = { fac = "H" }
env.pfDB.objects.data[12] = { fac = "AH" }
env.pfDB.quests.data[9100].start = { U = { 10, 11 }, O = { 12 } }
local rm = env.pfDatabase:GetRaceMaskByID(9100, "quests")
-- Client-agnostic: factionMap differs between classic (A=77,H=178,AH=255) and
-- expansion (A=1101,H=690,AH=1791). Assert accumulation semantics, not a literal:
-- the mask must be the OR of the A and H starter factions, i.e. >= each and == AH.
local maskA = 1101  -- expansion A (mock client > 11200)
local maskH = 690   -- expansion H
assert(rm == env.bit.bor(maskA, maskH),
  "A+H starters must accumulate to bit.bor(A,H)=" .. env.bit.bor(maskA, maskH) .. ", got " .. tostring(rm))
assert(rm ~= maskA and rm ~= maskH, "accumulate must not collapse to a single starter's faction")
print("  PASS: mixed-faction starters accumulate (bit.bor running mask)")

-- (2) GetRaceMaskByID: non-quest entity faction from data[id].fac. The old
--     code read data["fac"] (a top-level key that never exists on an id-keyed
--     table), so units/objects returned 0 and the browser showed no A/H icon.
print("[TEST] GetRaceMaskByID: non-quest entity reads data[id].fac...")
env.pfDB.units.data[20] = { fac = "A" }
local rmu = env.pfDatabase:GetRaceMaskByID(20, "units")
assert(rmu ~= 0 and rmu == 1101, "unit fac=A must map to its expansion raceMask, got " .. tostring(rmu))
env.pfDB.objects.data[21] = { fac = "H" }
local rmo = env.pfDatabase:GetRaceMaskByID(21, "objects")
assert(rmo ~= 0 and rmo == 690, "object fac=H must map to its expansion raceMask, got " .. tostring(rmo))
print("  PASS: entity faction resolved via data[id].fac")

-- (3) Levenshtein cache correctness: the same pair queried under different
--     limits must not let an early-abort bound poison a later exact call.
--     Exercise it through GetQuestIDs' same-title multi-quest scoring path,
--     which calls lev() with limit=24 on objective/description text.
print("[TEST] Levenshtein cache: varying limits return true distance...")
env.pfQuest_questcache = {}
env.pfDB.quests.loc[9200] = { T = "Dup Title Quest", O = "kitten objective text", D = "kitten description" }
env.pfDB.quests.data[9200] = { lvl = 10, min = 1 }
env.pfDB.quests.loc[9201] = { T = "Dup Title Quest", O = "sitting objective text", D = "sitting description" }
env.pfDB.quests.data[9201] = { lvl = 10, min = 1 }
env.pfDatabase:BuildNameIndex()
env.GetQuestLogQuestText = function() return "sitting description", "sitting objective text" end
env.pfQuestCompat.GetQuestLogTitle = function() return "Dup Title Quest", 10, nil, nil end
-- First pass warms the lev cache under whatever limits the scorer uses.
env.pfDatabase:GetQuestIDs(1)
env.pfQuest_questcache = {}
-- Second pass re-queries the same pairs; a poisoned cache would return a
-- bound (e.g. 5) instead of the true distance (e.g. 3) and change the score.
local r1 = env.pfDatabase:GetQuestIDs(1)
assert(type(r1) == "table" and r1[1] ~= nil, "duplicate-title quest must resolve to a concrete id")
-- The matching quest is 9201 (its text matches the log text exactly).
assert(r1[1] == 9201, "duplicate-title resolution must pick the text-matching quest 9201, got " .. tostring(r1[1]))
print("  PASS: lev cache returns true distance across varying limits")

-- (4) ForEachItemSource: reference-loot ("R") sources must expand into their
--     member units/objects. The split once left the refloot guard reading a bare
--     global (always nil), silently skipping every refloot drop.
print("[TEST] ForEachItemSource: refloot sources expand to member units...")
env.pfDB.items.data[9300] = {}
env.pfDB.refloot.data[30] = {}
local it9300 = env.pfDB.items.data[9300]
rawset(it9300, "U", {})
rawset(it9300, "O", {})
rawset(it9300, "R", { [30] = 50 })
local rl30 = env.pfDB.refloot.data[30]
rawset(rl30, "U", { [12] = true })
rawset(rl30, "O", {})
env.pfDatabase.Reload()
local refloot_seen = {}
local savedSearchMob = env.pfDatabase.SearchMobID
local savedSearchObj = env.pfDatabase.SearchObjectID
env.pfDatabase.SearchMobID = function(self, uid, meta, maps)
  refloot_seen[#refloot_seen + 1] = { "U", uid, meta.droprate }
  return maps
end
env.pfDatabase.SearchObjectID = function(self, oid, meta, maps)
  refloot_seen[#refloot_seen + 1] = { "O", oid, meta.droprate }
  return maps
end
env.pfDatabase:SearchItemID(9300, {}, {})
env.pfDatabase.SearchMobID = savedSearchMob
env.pfDatabase.SearchObjectID = savedSearchObj
local refloot_hit = false
for _, s in ipairs(refloot_seen) do
  if s[1] == "U" and s[2] == 12 then refloot_hit = true end
end
assert(refloot_hit, "refloot member unit 12 must be visited (refloot expansion must work)")
print("  PASS: refloot sources expand to member units")

-- restore the quest-log text providers used by this block
env.GetQuestLogQuestText = savedQuestText
env.pfQuestCompat.GetQuestLogTitle = savedQuestLogTitle

--------------------------------------------------------------------------------
-- QuestFilter data-driven title/id hide filters (from the review refactor).
-- Prove the table-driven filters match the original copy-pasted block behavior.
--------------------------------------------------------------------------------
print("[TEST] QuestFilter: data-driven hide filters match original semantics...")
local function qf(id, title, cfg)
  env.pfQuest_config = cfg or {}
  env.pfDB.quests.data[id] = { lvl = 10, min = 1 }
  env.pfDB.quests.loc[id] = { T = title }
  env.pfDatabase:BuildNameIndex()
  return env.pfDatabase:QuestFilter(id, 60, 1024, 32)
end
-- PvP: hides Warsong, but 'Alteraci Shilling' is rescued by the skip pattern.
assert(qf(9301, "Warsong Gulch Supplies", { hidepvpquests = "1" }) == nil, "Warsong must hide under hidepvpquests")
assert(qf(9302, "Alteraci Shilling", { hidepvpquests = "1" }) == true, "Alteraci Shilling must be rescued by skip")
assert(qf(9303, "Warsong Gulch Supplies", {}) == true, "filter off: Warsong must pass")
-- Commission
assert(qf(9304, "Commission for Morgan", { hidecommission = "1" }) == nil, "Commission for must hide")
-- Coin id-range (no title dependency)
assert(qf(26140, "Anything", { hidecoinquests = "1" }) == nil, "coin id in range must hide")
assert(qf(26200, "Anything", { hidecoinquests = "1" }) == true, "coin id out of range must pass")
-- Donation
assert(qf(9305, "A Donation of Wool", { hidedonationquests = "1" }) == nil, "Donation of Wool must hide")
-- Chicken
assert(qf(9306, "CLUCK!", { hidechickenquests = "1" }) == nil, "CLUCK! must hide")
-- Felwood exact-title set
assert(qf(9307, "Corrupted Windblossom", { hidefelwoodflowers = "1" }) == nil, "Corrupted Windblossom must hide")
assert(qf(9308, "Corrupted Windblossoms Extra", { hidefelwoodflowers = "1" }) == true, "Felwood exact set must not substring-match")
env.pfQuest_config = {}
print("  PASS: data-driven QuestFilter hide filters match original behavior")

print("[TEST] Quest log 'Show' button with tagged quest (e.g. Elite)...")
load_file("quest.lua")
env.QuestLogDetailScrollChildFrame = env.CreateFrame("Frame")
local mockTitle = env.CreateFrame("FontString")
mockTitle.GetHeight = function() return 20 end
mockTitle.SetHeight = function() end
mockTitle.SetJustifyV = function() end
env.QuestLogDescriptionTitle = mockTitle
env.pfQuestCompat.QuestLogDescriptionTitle = mockTitle
env.GetQuestLogSelection = function() return 1 end
env.pfDatabase.GetQuestIDs = function(self, qid) return { 101 } end
env.pfQuestCompat.GetQuestLogTitle = function(id)
  -- 1: title, 2: level, 3: tag ("Elite"), 4: header (nil), 5: collapsed, 6: complete
  return "Elite Quest", 60, "Elite", nil, nil, nil
end
local searchedQuestId = nil
env.pfDatabase.SearchQuestID = function(self, id, meta, maps)
  searchedQuestId = id
  return maps
end
env.pfQuest:AddQuestLogIntegration()
assert(env.pfQuest.buttonShow, "buttonShow must exist")
env.pfQuest.buttonShow:GetScript("OnClick")()
assert(searchedQuestId == 101, "buttonShow must map tagged (Elite) quest 101, got " .. tostring(searchedQuestId))
print("  PASS: tagged quest correctly mapped by buttonShow")

print("[TEST] /db mines clean and /db herbs clean clearing nodes...")
env.SlashCmdList = env.SlashCmdList or {}
env.DEFAULT_CHAT_FRAME = env.DEFAULT_CHAT_FRAME or { AddMessage = function() end }
load_file("slashcmd.lua")
local deletedNodes = {}
local origDeleteNode = env.pfMap.DeleteNode
local origTrackMeta = env.pfDatabase.TrackMeta
env.pfMap.DeleteNode = function(self, id) table.insert(deletedNodes, id) end
env.pfDatabase.TrackMeta = function(self, list, state)
  if not state then
    table.insert(deletedNodes, "TRACK_" .. string.upper(list))
    return {}
  end
  error("TrackMeta should receive nil state on clean!")
end
env.SlashCmdList["PFDB"]("mines clean")
env.SlashCmdList["PFDB"]("herbs clean")
env.pfMap.DeleteNode = origDeleteNode
env.pfDatabase.TrackMeta = origTrackMeta
local foundMines, foundHerbs = false, false
for _, n in ipairs(deletedNodes) do
  if n == "TRACK_MINES" then foundMines = true end
  if n == "TRACK_HERBS" then foundHerbs = true end
end
assert(foundMines and foundHerbs, "/db mines clean and /db herbs clean must pass nil state and delete track nodes")
print("  PASS: /db mines clean and herbs clean pass nil state correctly")

print("[TEST] QuestFilter skillmin and lvl <= 0 guards...")
env.pfDB["quests"]["data"][99901] = { ["lvl"] = 10, ["min"] = 5, ["skill"] = 185, ["skillmin"] = 50 }
env.pfDB["quests"]["loc"][99901] = { T = "Test Cooking Quest" }
env.pfDB["quests"]["data"][99902] = { ["lvl"] = 0, ["min"] = 1 }
env.pfDB["quests"]["loc"][99902] = { T = "Test Lvl0 Quest" }
env.pfDB["professions"] = { ["loc"] = { [185] = "Cooking" }, ["enUS"] = { [185] = "Cooking" } }
env.pfDatabase.Reload()
env.GetNumSkillLines = function() return 1 end
env.GetSkillLineInfo = function(i) if i == 1 then return "Cooking", nil, nil, 15 end return nil end
env.pfDatabase:BuildSkillCache()
local pass_under_skilled = env.pfDatabase:QuestFilter(99901, 14, 1024, 32)
assert(pass_under_skilled == nil, "Quest requiring skillmin 50 must be hidden when player has rank 15")
local pass_lvl0 = env.pfDatabase:QuestFilter(99902, 14, 1024, 32)
assert(pass_lvl0 == true, "Quest with lvl 0 must not be hidden as low-level quest")
env.GetSkillLineInfo = function(i) if i == 1 then return "Cooking", nil, nil, 50 end return nil end
env.pfDatabase:BuildSkillCache()
local pass_skilled = env.pfDatabase:QuestFilter(99901, 14, 1024, 32)
assert(pass_skilled == true, "Quest requiring skillmin 50 must show when player has rank 50")
print("  PASS: skillmin and lvl <= 0 guards in QuestFilter work correctly")

print("[TEST] /db vendor matches case-insensitively via partial='LOWER'...")
env.pfQuest = env.pfQuest or {}
env.pfQuest.tracker = { Reset = function() end, ButtonAdd = function() end }
env.pfQuest.route = { Reset = function() end, IsTarget = function() return false end, AddPoint = function() end }
env.pfQuest_colors = env.pfQuest_colors or {}
env.IsInInstance = function() return false end
env.ToggleWorldMap = function() end
env.GetMapContinents = function() return "Kalimdor", "Eastern Kingdoms" end
env.GetMapZones = function(c)
  if c == 2 then return "Elwynn Forest", "Westfall" end
  return "Durotar"
end
env.SetMapZoom = function() end
env.GetCurrentMapContinent = function() return 2 end
env.GetCurrentMapZone = function() return 1 end
env.GetMapInfo = function() return "Elwynn" end
env.GetFramerate = function() return 60 end
env.pfDB["zones"]["loc"] = env.pfDB["zones"]["loc"] or {}
env.pfDB["zones"]["loc"][12] = "Elwynn Forest"
env.pfDB["zones"]["loc"][40] = "Westfall"
-- Ensure mock pins get RegisterForClicks/SetTexture/GetTexture cleanly
local origCreateFrame = env.CreateFrame
env.CreateFrame = function(fType, name, parent, template)
  local fr = origCreateFrame(fType, name, parent, template)
  fr.RegisterForClicks = fr.RegisterForClicks or function() end
  fr.GetTexture = fr.GetTexture or function() return fr._tex end
  fr.SetTexture = fr.SetTexture or function(self, t) fr._tex = t end
  local origCT = fr.CreateTexture
  fr.CreateTexture = function(s, n, l, inh)
    local tx = origCT(s, n, l, inh)
    tx.GetTexture = tx.GetTexture or function(t) return t._tex end
    tx.SetTexture = tx.SetTexture or function(t, v) t._tex = v end
    return tx
  end
  return fr
end
env.pfDB["items"]["loc"][99950] = "Refreshing Spring Water"
env.pfDB["items"]["data"][99950] = { V = { [99951] = 0 } }
env.pfDB["units"]["loc"][99951] = "Innkeeper Farley"
env.pfDB["units"]["data"][99951] = { lvl = 30, coords = { { 40.0, 50.0, 12, 300 } } }
env.pfDatabase.Reload()
env.pfMap.pins = {}
env.pfMap.pinCount = 0
env.pfMap:DeleteNode("PFDB")
env.SlashCmdList["PFDB"]("vendor refreshing spring water")
assert(env.pfMap.nodes["PFDB"] and env.pfMap.nodes["PFDB"][12]
  and env.pfMap.nodes["PFDB"][12]["40|50"],
  "/db vendor lowercase query must map matching vendor pin")
print("  PASS: /db vendor resolves items case-insensitively")

print("[TEST] Continent pins read global mainmap_inversescale and clear highlightdb...")
env.pfQuest_config["epochContinentPins"] = "1"
env.pfQuest_config["continentNodeSize"] = "10"
env.pfQuest_config["minimapnodes"] = "0"
env.pfMap.nodes["PFDB"] = env.pfMap.nodes["PFDB"] or {}
env.pfMap.nodes["PFDB"][12] = env.pfMap.nodes["PFDB"][12] or {}
env.pfMap.nodes["PFDB"][12]["50|50"] = {
  ["Test Vendor"] = { addon = "PFDB", title = "Test Vendor", spawn = "Innkeeper Farley" }
}
env.WorldMapFrame.Show(env.WorldMapFrame)
env.GetCurrentMapContinent = function() return 2 end
env.GetCurrentMapZone = function() return 0 end -- continent view
load_file("continent.lua")
env.mainmap_inversescale = 0.5
env.pfMap:UpdateNodes()
local cpin = env.pfQuestContinentPin1
assert(cpin and cpin:IsShown(), "Continent pin 1 must show on continent view")
assert(cpin:GetWidth() == 5,
  "Continent pin must scale with global mainmap_inversescale (10 * 0.5 = 5), got " .. tostring(cpin:GetWidth()))
assert(env.pfMap.highlightdb[cpin] ~= nil, "Continent pin entered highlightdb while shown")

-- Switch back to a zone map: continent pins hide and must leave highlightdb
env.GetCurrentMapZone = function() return 1 end
env.GetMapInfo = function() return "Elwynn" end
env.pfMap:UpdateNodes()
assert(not cpin:IsShown(), "Continent pin must hide on zone view")
assert(env.pfMap.highlightdb[cpin] == nil, "Hidden continent pin must be removed from highlightdb")
env.CreateFrame = origCreateFrame
print("  PASS: Continent scaling and highlightdb cleanup verified")

print("[TEST] Browser survives stale/missing favorite quest & item IDs and uses pfBrowser.selectState...")
env.pfUI = env.pfUI or { api = {} }
env.pfUI.font_default = "Fonts\\FRIZQT__.TTF"
env.pfUI_config = { global = { font_size = 12 } }
env.pfUI.api.CreateScrollFrame = function(n, p)
  local sf = env.CreateFrame("ScrollFrame", n, p)
  sf.SetScrollChild = function() end
  return sf
end
env.pfUI.api.CreateScrollChild = function(n, p) return env.CreateFrame("Frame", n, p) end
env.pfUI.api.SkinButton = function() end
env.pfUI.api.CreateBackdrop = function() end
env.pfUI.api.SetButtonFontColor = function() end
env.pfQuestTheme = {
  accent = { 0.2, 1, 0.8 },
  SkinPanel = function() end,
  HeaderStrip = function() end,
}
env.UISpecialFrames = env.UISpecialFrames or {}
env.GetMouseFocus = function() return nil end
env.IsControlKeyDown = function() return false end
env.strlower = env.strlower or string.lower
env.strlen = env.strlen or string.len
env.PlaySound = env.PlaySound or function() end
env.GetItemInfo = env.GetItemInfo or function() return nil end
env.GetItemQualityColor = env.GetItemQualityColor or function() return 1, 1, 1, "|cffffffff" end
env.GameTooltip.SetOwner = env.GameTooltip.SetOwner or function() end
env.GameTooltip.AddDoubleLine = env.GameTooltip.AddDoubleLine or function() end
env.GameTooltip.SetText = env.GameTooltip.SetText or function() end
env.CreateFrame = function(fType, name, parent, template)
  local fr = origCreateFrame(fType, name, parent, template)
  fr.SetResizable = fr.SetResizable or function() end
  fr.StartSizing = fr.StartSizing or function() end
  fr.SetFocus = fr.SetFocus or function() end
  fr.SetHitRectInsets = fr.SetHitRectInsets or function() end
  fr.RegisterForClicks = fr.RegisterForClicks or function() end
  fr.GetTexture = fr.GetTexture or function() return fr._tex end
  fr.SetTexture = fr.SetTexture or function(self, t) fr._tex = t end
  fr.GetStringWidth = fr.GetStringWidth or function(s) return #(s._text or "") * 6 end
  local origCT = fr.CreateTexture
  fr.CreateTexture = function(s, n, l, inh)
    local tx = origCT(s, n, l, inh)
    tx.GetTexture = tx.GetTexture or function(t) return t._tex end
    tx.SetTexture = tx.SetTexture or function(t, v) t._tex = v end
    return tx
  end
  local origCFS = fr.CreateFontString
  fr.CreateFontString = function(s, n, l, inh)
    local fs = origCFS(s, n, l, inh)
    fs.GetStringWidth = fs.GetStringWidth or function(t) return #(t._text or "") * 6 end
    return fs
  end
  return fr
end
env.pfDB["refloot"] = env.pfDB["refloot"] or { data = {} }
env.pfDB["objects"] = env.pfDB["objects"] or { data = {}, loc = {} }
env.pfBrowser_fav = {
  units = {},
  objects = {},
  items = { [888888] = "Deleted Favorite Item" },
  quests = { [888889] = "Deleted Favorite Quest" },
}
load_file("browser.lua")
-- Trigger OnShow + OnUpdate search refresh (debounce 0.5s with 0.1s elapsed steps)
env.pfBrowser:FireScript("OnShow")
env.pfBrowser.input:SetText("")
env.pfBrowser.input:FireScript("OnTextChanged")
for _ = 1, 6 do
  env.arg1 = 0.1
  env.pfBrowser:FireScript("OnUpdate")
end
local qbtn = env.pfBrowser.tabs["quests"].buttons[1]
assert(qbtn and qbtn:IsShown(), "Stale favorite quest row must render without error")
local ibtn = env.pfBrowser.tabs["items"].buttons[1]
assert(ibtn and ibtn:IsShown(), "Stale favorite item row must render without error")
local enterSpecial = ibtn["U"]:GetScript("OnEnter")
env.this = ibtn["U"]
enterSpecial()

-- pfBrowser.selectState drives Ctrl multi-select on item source buttons
local searchedMulti = false
local savedSearchItem = env.pfDatabase.SearchItem
env.pfDatabase.SearchItem = function(self, name, meta)
  searchedMulti = (name == "Deleted Favorite Item")
  return {}
end
env.pfBrowser.selectState = "active"
env.this = ibtn["U"]
ibtn["U"]:GetScript("OnClick")()
assert(searchedMulti == true, "Item U button click must read pfBrowser.selectState")
env.pfDatabase.SearchItem = savedSearchItem
print("  PASS: Browser stale favorite guards and selectState fix verified")

--------------------------------------------------------------------------------
-- Registry cardinality: one item feeding two quests must track both.
-- Before the fix the second registration overwrote the first, so the first
-- quest never got its DropQuestEntry on bag changes.
print("[TEST] TrackQuestItemDependency keeps every quest sharing an item...")
env.pfDatabase:TrackQuestItemDependency(42425, 100)
env.pfDatabase:TrackQuestItemDependency(42425, 200)
local set = env.pfDatabase.itemlist.registry[42425]
assert(set and set[100] and set[200], "both quest ids must be registered for the shared item")
-- A quest leaving the log prunes only itself; the other quest keeps tracking.
env.pfQuest.questlog[100] = nil
env.pfQuest.questlog[200] = { title = "Second" }
-- drive the real bag-scan handler; a copied loop would stay green even if
-- the OnUpdate wiring regressed (AGENTS.md: event-path tests)
env.SetTime(env.GetTime() + 1) -- pass the scan deadline set by registration
env.pfDatabase.itemlist:FireScript("OnUpdate")
set = env.pfDatabase.itemlist.registry[42425]
assert(set and not set[100] and set[200], "only the logged-out quest must be pruned")
print("  PASS: shared-item registry tracks and prunes per quest")
