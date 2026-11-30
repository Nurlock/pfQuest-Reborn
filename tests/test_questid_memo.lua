-- Test Suite: GetQuestIDs session memo (1.12 lag-spike fix).
-- Without GetQuestLink (1.12), every 1s questlog poll ran the slow path per
-- quest: 2x SelectQuestLogEntry + full-text fetch + multi-KB concat. The memo
-- must serve repeat polls from one cheap title call, re-resolve on slot
-- shifts, keep unknown quests out of the save file, and flush on data loads.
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
env.pfQuest_config = { ["allquestgivers"] = "1", ["currentquestgivers"] = "1", ["trackingmethod"] = 1 }
env.pfQuest_history = {}
env.pfUI = { api = { emulated = true } }
env.pfQuest = { questlog = {}, collapsedQuestIDs = {}, announcedQuests = {} }
env.GetBuildInfo = function() return "1.12.1", "5875", "Jul 14 2006", 11200 end
load_file("compat/client.lua")

load_file("database-util.lua")
load_file("database-codec.lua")
load_file("database.lua")
load_file("database-search.lua")
load_file("database-quest.lua")
load_file("database-identity.lua")
load_file("database-server.lua")

-- 1.12 path: no GetQuestLink, so the slow path is live.
env.GetQuestLink = nil
env.pfQuest_questcache = {}
env.pfDB.quests.loc[7001] = { T = "Memo Test Quest" }
env.pfDB.quests.data[7001] = { lvl = 5, min = 1 }
env.pfDatabase:BuildNameIndex()

env.pfQuestCompat.GetQuestLogTitle = function(qid) return "Memo Test Quest", 5, nil, nil end
env.GetNumQuestLeaderBoards = function(qid) return 1 end
local selects, texts = 0, 0
env.SelectQuestLogEntry = function(i) selects = selects + 1 end
env.GetQuestLogSelection = function() return 1 end
env.GetQuestLogQuestText = function() texts = texts + 1 return "Memo desc", "Memo obj" end

print("[TEST] GetQuestIDs memo: repeat poll skips selection-flip + text fetch...")
local res1 = env.pfDatabase:GetQuestIDs(1)
assert(type(res1) == "table" and res1[1] == 7001, "slow path must resolve 7001, got " .. tostring(res1 and res1[1]))
assert(selects == 2 and texts == 1, "slow path must flip selection twice + fetch text once")
local res2 = env.pfDatabase:GetQuestIDs(1)
assert(res2 == res1, "memo hit must return the same table without re-resolving")
assert(selects == 2 and texts == 1, "memo hit must not touch log selection or quest text")
print("  PASS: repeat poll served from memo")

print("[TEST] GetQuestIDs memo: slot shift re-resolves...")
env.pfQuestCompat.GetQuestLogTitle = function(qid) return "Unknown Shifted Quest", 5, nil, nil end
local res3 = env.pfDatabase:GetQuestIDs(1)
assert(type(res3) == "table" and res3[1] == "Unknown Shifted Quest",
  "shifted slot must re-resolve to the new title")
assert(selects == 4 and texts == 2, "slot shift must run the slow path again")
print("  PASS: slot shift re-resolves")

print("[TEST] GetQuestIDs memo: unknown quest stays out of the save file, flush retries...")
assert(env.pfQuest_questcache["Unknown Shifted Quest:5:Memo obj:Memo desc"] == nil,
  "unknown quest must never poison pfQuest_questcache")
local res4 = env.pfDatabase:GetQuestIDs(1)
assert(res4 == res3, "unknown quest must be session-memoized")
assert(selects == 4 and texts == 2, "unknown memo hit must not re-scan")
env.pfDatabase:FlushQuestIDMemo()
local res5 = env.pfDatabase:GetQuestIDs(1)
assert(res5 ~= res3 and res5[1] == "Unknown Shifted Quest", "flush must force a fresh lookup")
assert(selects == 6 and texts == 3, "flushed slot must run the slow path again")
print("  PASS: save file clean, flush retries")

print("[TEST] GetQuestIDs memo: header slot returns nil and clears memo...")
env.pfQuestCompat.GetQuestLogTitle = function(qid) return "Memo Test Quest", 5, nil, true end
assert(env.pfDatabase:GetQuestIDs(1) == nil, "header slot must return nil")
env.pfQuestCompat.GetQuestLogTitle = function(qid) return "Memo Test Quest", 5, nil, nil end
local res6 = env.pfDatabase:GetQuestIDs(1)
assert(res6[1] == 7001 and selects == 8, "cleared header slot must re-resolve")
print("  PASS: header clears memo")

print("[TEST] GetQuestIDs memo: all cases passed")
