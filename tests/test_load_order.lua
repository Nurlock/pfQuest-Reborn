-- Load order follows init/addon.xml (util/codec, database, split files), because
-- the split reads pfDatabase._util/_d at load time. Guards against reorders.
local mock = require("tests.mock_wow_api")
local env = mock.create_env()

local function load_file(path)
  local f = io.open(path, "r")
  assert(f, "Could not open " .. path)
  local fn, err = (loadstring or load)(f:read("*a"), path)
  assert(fn, err)
  setfenv(fn, env)
  return fn()
end

env.pfQuestConfig = env.CreateFrame("Frame", "pfQuestConfig")
env.pfQuestConfig.path = "Interface\\AddOns\\pfQuest"
env.pfQuest_config = { ["trackingmethod"] = 1 }
env.pfQuest_history = {}
env.pfQuest = { questlog = {}, collapsedQuestIDs = {}, announcedQuests = {} }

local xml = assert(io.open("init/addon.xml", "r")):read("*a")
local order, pos = {}, {}
for inc in string.gmatch(xml, '<Include%s+file%s*=%s*"([^"]+)"') do
  table.insert(order, (string.gsub(inc, "\\", "/")))
  pos[order[#order]] = #order
end

local function mustBefore(a, b, why)
  assert(pos[a] and pos[b] and pos[a] < pos[b], a .. " must load before " .. b .. ": " .. why)
end
mustBefore("../database-util.lua", "../database.lua", "split files read _util at load time")
mustBefore("../database-codec.lua", "../database.lua", "Reload binds codec metatables")
mustBefore("../database.lua", "../database-search.lua", "search reads _d from Reload")
mustBefore("../database.lua", "../database-quest.lua", "quest reads _d from Reload")
mustBefore("../database.lua", "../database-identity.lua", "identity reads _d at call time")
mustBefore("../database.lua", "../database-server.lua", "server reads _d at call time")
print("  PASS: addon.xml orders util/codec, database, then the split files")

load_file("compat/client.lua")
for _, f in ipairs(order) do
  local leaf = string.match(f, "([^/]+)$")
  if string.find(leaf, "^database") or leaf == "map.lua" then load_file(leaf) end
  if f == "../map.lua" then break end
end
assert(env.pfDatabase and env.pfDatabase._d, "Reload must have built pfDatabase._d")
assert(env.pfDatabase.SearchMobID and env.pfDatabase.SearchQuestID
  and env.pfDatabase.GetLocName and env.pfDatabase.GetIDByName, "split files must register")
print("  PASS: addon.xml order loads and registers every database method")

env.pfDB.units.data[10] = { coords = { { 10.0, 10.0, 1, 0 } }, fac = "A" }
env.pfDB.units.loc[10] = "Order Mob"
local maps = env.pfDatabase:SearchMobID(10, {})
assert(maps and maps[1], "SearchMobID must return the fixture zone")
assert(env.pfDatabase:GetLocName("units", 10) == "Order Mob", "GetLocName must read the fixture")
print("  PASS: search works when files load in addon.xml order")
print("  ALL LOAD ORDER TESTS PASSED")
