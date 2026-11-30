-- pfQuest-Reborn database codec: pure decoders for the compact packed format
-- shipped by pfquest-db, plus the lazy metatables that decode on first access
-- and cache in-place. Split out of database.lua (util + codec) to keep the core
-- focused on search/quest logic. The decoders are separated from the lazy-access
-- wrappers so they are independently readable and testable.

-- Decoders run once per entity (lazy, then cached in-place via rawset), so no
-- global-localization micro-optimization here -- call the builtins directly.

local EPL_ZONE = pfDatabase._util.EPL_ZONE
local correctEPL = pfDatabase._util.correctEPL

local function DecodeCoordinates(packed)
  local out = {}
  if type(packed) == "string" and packed ~= "" then
    for tuple in string.gmatch(packed, "[^;]+") do
      local tup, i = {}, 0
      for num in string.gmatch(tuple, "[^,]+") do
        i = i + 1
        tup[i] = tonumber(num)
      end
      if tup[3] == EPL_ZONE then
        correctEPL(tup)
      end
      out[#out + 1] = tup
    end
  end
  return out
end

-- returns the loot map, or nil when the packed field is absent (not empty)
local function DecodeLoot(packed)
  if type(packed) ~= "string" then return nil end
  local m = {}
  if packed ~= "" then
    for pair in string.gmatch(packed, "[^,]+") do
      local id, chance = string.match(pair, "^(%-?%d+):(.+)$")
      if id then m[tonumber(id)] = tonumber(chance) end
    end
  end
  return m
end

-- returns { ["U"]={ids}, ["O"]={ids}, ... } from a packed "U:1,2;O:3" string
local function DecodeQuestRelations(packed)
  if not packed or packed == "" then return nil end
  local m = {}
  for entry in string.gmatch(packed, "[^;]+") do
    local typ, id_list = string.match(entry, "^([^:]+):(.*)$")
    if typ and id_list then
      local ids = {}
      for id in string.gmatch(id_list, "[^,]+") do
        table.insert(ids, tonumber(id))
      end
      m[typ] = ids
    end
  end
  return m
end

-- returns a flat {ids} list from a packed "1,2,3" string
local function DecodeIdList(packed)
  if not packed or packed == "" then return nil end
  local ids = {}
  for id in string.gmatch(packed, "[^,]+") do
    table.insert(ids, tonumber(id))
  end
  return ids
end

local coordMeta = {
  __index = function(t, k)
    if k ~= "coords" then return nil end
    local out = DecodeCoordinates(rawget(t, "__c"))
    rawset(t, "coords", out)
    return out
  end,
}

local lootMeta = {
  __index = function(t, k)
    if k ~= "U" and k ~= "O" and k ~= "V" and k ~= "R" then return nil end
    local m = DecodeLoot(rawget(t, "__" .. k))
    if m == nil then return nil end
    rawset(t, k, m)
    return m
  end,
}

local questMeta = {
  __index = function(t, k)
    if k == "start" or k == "end" or k == "obj" then
      local raw_key = "__" .. (k == "start" and "s" or (k == "end" and "e" or "o"))
      local m = DecodeQuestRelations(rawget(t, raw_key))
      if m == nil then return nil end
      rawset(t, k, m)
      return m
    elseif k == "pre" or k == "close" then
      local raw_key = "__" .. (k == "pre" and "p" or "c")
      local ids = DecodeIdList(rawget(t, raw_key))
      if ids == nil then return nil end
      rawset(t, k, ids)
      return ids
    end
    return nil
  end,
}

-- Registry mapping each database to its lazy metatable. coordMeta binds only on
-- rows carrying packed coords ("__c"), so those entries are marked guarded.
local databaseMetaRegistry = {
  { db = "units", mt = coordMeta, guarded = true },
  { db = "objects", mt = coordMeta, guarded = true },
  { db = "areatrigger", mt = coordMeta, guarded = true },
  { db = "items", mt = lootMeta },
  { db = "refloot", mt = lootMeta },
  { db = "quests", mt = questMeta },
}

pfDatabase = pfDatabase or {}
pfDatabase._codec = {
  DecodeCoordinates = DecodeCoordinates,
  DecodeLoot = DecodeLoot,
  DecodeQuestRelations = DecodeQuestRelations,
  DecodeIdList = DecodeIdList,
  coordMeta = coordMeta,
  lootMeta = lootMeta,
  questMeta = questMeta,
  databaseMetaRegistry = databaseMetaRegistry,
}
