-- Race/class/faction helpers plus the quest tooltip texts. Holds the race and
-- class bit tables, the faction-to-race-mask lookup, and one description text
-- per map-node kind (QTYPE: starter, ender, objective...). Split out of
-- database.lua. Data tables are read at call time through pfDatabase._d
-- (filled in by pfDatabase.Reload).

local ipairs = ipairs
local pairs = pairs
local format = format or string.format
local UNKNOWN = UNKNOWN

-- factionMap for GetRaceMaskByID (avoid recreation per call)
local factionMap = { ["A"] = 77, ["H"] = 178, ["AH"] = 255, ["HA"] = 255 }

local bitraces = {
  [1] = "Human",
  [2] = "Orc",
  [4] = "Dwarf",
  [8] = "NightElf",
  [16] = "Scourge",
  [32] = "Tauren",
  [64] = "Gnome",
  [128] = "Troll",
}

-- append with playable races by expansion
if pfQuestCompat.client > 11200 then
  bitraces[512] = "BloodElf"
  bitraces[1024] = "Draenei"
  factionMap["A"] = 77 + 1024
  factionMap["H"] = 178 + 512
  factionMap["AH"] = 255 + 512 + 1024
  factionMap["HA"] = 255 + 512 + 1024
end

-- make it public for extensions
pfDB.bitraces = bitraces

local bitclasses = {
  [1] = "WARRIOR",
  [2] = "PALADIN",
  [4] = "HUNTER",
  [8] = "ROGUE",
  [16] = "PRIEST",
  [32] = "DEATHKNIGHT",
  [64] = "SHAMAN",
  [128] = "MAGE",
  [256] = "WARLOCK",
  [1024] = "DRUID",
}

-- make it public for extensions
pfDB.bitclasses = bitclasses

function pfDatabase:IsFriendly(id)
  local units = pfDatabase._d and pfDatabase._d.units
  if id and units and units[id] and units[id].fac then
    local faction = string.lower(UnitFactionGroup("player") or "")
    faction = faction == "horde" and "H" or faction == "alliance" and "A" or "UNKNOWN"

    if string.find(units[id].fac, faction) then
      return true
    end
  end

  return false
end

-- QTYPE -> description builder. Each entry returns the tooltip line for that
-- node kind, so adding a new QTYPE is one table entry instead of a new branch.
local DESC_BUILDERS = {
  NPC_START = function(m)
    return format("Speak with |cff33ffcc%s|r to obtain |cffffcc00[!]|cff33ffcc %s|r", (m.spawn or UNKNOWN), (m.quest or UNKNOWN))
  end,
  OBJECT_START = function(m)
    return format("Interact with |cff33ffcc%s|r to obtain |cffffcc00[!]|cff33ffcc %s|r", (m.spawn or UNKNOWN), (m.quest or UNKNOWN))
  end,
  NPC_END = function(m)
    return format("Speak with |cff33ffcc%s|r to complete |cffffcc00[?]|cff33ffcc %s|r", (m.spawn or UNKNOWN), (m.quest or UNKNOWN))
  end,
  OBJECT_END = function(m)
    return format("Interact with |cff33ffcc%s|r to complete |cffffcc00[?]|cff33ffcc %s|r", (m.spawn or UNKNOWN), (m.quest or UNKNOWN))
  end,
  ITEM_START = function(m)
    if m.dropsources and m.dropsources ~= "" then
      return format("Loot |cff33ffcc[%s]|r from |cff33ffcc%s|r to obtain |cffffcc00[!]|cff33ffcc %s|r", (m.spawn or UNKNOWN), m.dropsources, (m.quest or UNKNOWN))
    end
    return format("Loot |cff33ffcc[%s]|r to obtain |cffffcc00[!]|cff33ffcc %s|r", (m.spawn or UNKNOWN), (m.quest or UNKNOWN))
  end,
  UNIT_OBJECTIVE = function(m)
    if pfDatabase:IsFriendly(m.spawnid) then
      return format("Talk to |cff33ffcc%s|r", (m.spawn or UNKNOWN))
    end
    return format("Kill |cff33ffcc%s|r", (m.spawn or UNKNOWN))
  end,
  UNIT_OBJECTIVE_ITEMREQ = function(m)
    return format("Use |cff33ffcc%s|r on |cff33ffcc%s|r", (m.itemreq or UNKNOWN), (m.spawn or UNKNOWN))
  end,
  OBJECT_OBJECTIVE = function(m)
    return format("Interact with |cff33ffcc%s|r", (m.spawn or UNKNOWN))
  end,
  OBJECT_OBJECTIVE_ITEMREQ = function(m)
    return format("Use |cff33ffcc%s|r at |cff33ffcc%s|r", (m.itemreq or UNKNOWN), (m.spawn or UNKNOWN))
  end,
  ITEM_OBJECTIVE_LOOT = function(m)
    return format("Loot |cff33ffcc[%s]|r from |cff33ffcc%s|r", (m.item or UNKNOWN), (m.spawn or UNKNOWN))
  end,
  ITEM_OBJECTIVE_USE = function(m)
    return format("Loot and/or Use |cff33ffcc[%s]|r from |cff33ffcc%s|r", (m.item or UNKNOWN), (m.spawn or UNKNOWN))
  end,
  AREATRIGGER_OBJECTIVE = function(m)
    return format("Explore |cff33ffcc%s|r", (m.spawn or UNKNOWN))
  end,
  ZONE_OBJECTIVE = function(m)
    return format("Use Quest Item at |cff33ffcc%s|r", (m.spawn or UNKNOWN))
  end,
}

function pfDatabase:BuildQuestDescription(meta)
  if not meta.title or not meta.quest or not meta.QTYPE then
    return meta.description
  end
  local build = DESC_BUILDERS[meta.QTYPE]
  if build then
    return build(meta)
  end
end

function pfDatabase:GetPlayerSkill(skill)
  local professions = pfDatabase._d and pfDatabase._d.professions
  if not professions or not professions[skill] then
    return false
  end

  for i = 0, GetNumSkillLines() do
    local skillName, _, _, skillRank = GetSkillLineInfo(i)
    if skillName == professions[skill] then
      return skillRank
    end
  end

  return false
end

-- Bit value for a race name ("Human" -> 1, "Orc" -> 2, ...). Used to test
-- quest race requirements. Unknown names fall back to the player's faction mask.
function pfDatabase:GetBitByRace(model)
  -- known races first
  for bit, v in pairs(bitraces) do
    if model == v then
      return bit
    end
  end

  -- unknown race (e.g. a new race on a custom server): allow the player's faction
  local maskA = pfQuestCompat.client > 11200 and 1101 or 77
  local maskH = pfQuestCompat.client > 11200 and 690 or 178
  return UnitFactionGroup("player") == "Alliance" and maskA or maskH
end

-- Bit value for a class name ("WARRIOR" -> 1, ...). Returns nil for unknown
-- names so unplayable classes never match.
function pfDatabase:GetBitByClass(class)
  for bit, v in pairs(bitclasses) do
    if class == v then
      return bit
    end
  end
end

-- Quest-level color as a chat-style hex string ("|cffff5555"). With force,
-- a quest above the player's level always shows red.
function pfDatabase:GetHexDifficultyColor(level, force)
  if force and UnitLevel("player") < level then
    return "|cffff5555"
  else
    local c = pfQuestCompat.GetDifficultyColor(level)
    return string.format("|cff%02x%02x%02x", c.r * 255, c.g * 255, c.b * 255)
  end
end

-- Which faction(s) can take this entry, as a race bitmask. Quests: the stored
-- mask, or the factions of whoever starts it when the quest stores none.
function pfDatabase:GetRaceMaskByID(id, db)
  -- faction letter -> race bits: A(lliance)=77, H(orde)=178, both=255
  local d = pfDatabase._d
  local quests = d and d.quests
  local units = d and d.units
  local objects = d and d.objects
  local raceMask = 0

  if db == "quests" and quests and quests[id] then
    raceMask = quests[id]["race"] or raceMask

    if quests[id]["start"] then
      local questStartRaceMask = 0

      -- merge every starter's faction: a quest started by both sides is open
      -- to both (bit.bor of A and H gives 255 = both)
      if quests[id]["start"]["U"] then
        for _, startUnitId in ipairs(quests[id]["start"]["U"]) do
          if units and units[startUnitId] and units[startUnitId]["fac"] and factionMap[units[startUnitId]["fac"]] then
            questStartRaceMask = bit.bor(questStartRaceMask, factionMap[units[startUnitId]["fac"]])
          end
        end
      end

      -- same merge for object starters, folded into the mask above
      if quests[id]["start"]["O"] then
        for _, startObjectId in ipairs(quests[id]["start"]["O"]) do
          if objects and objects[startObjectId] and objects[startObjectId]["fac"] and factionMap[objects[startObjectId]["fac"]] then
            questStartRaceMask = bit.bor(questStartRaceMask, factionMap[objects[startObjectId]["fac"]])
          end
        end
      end

      -- no stored mask: the starters' factions decide
      if raceMask == 0 and questStartRaceMask > 0 and questStartRaceMask ~= raceMask then
        raceMask = questStartRaceMask
      end
    end
  elseif pfDB[db] and pfDB[db]["data"] and pfDB[db]["data"][id] and pfDB[db]["data"][id]["fac"] then
    -- non-quest entities (units/objects): the entity's own faction drives the
    -- browser A/H icons. data is id-keyed, so read data[id].fac (not data.fac).
    raceMask = factionMap[pfDB[db]["data"][id]["fac"]] or raceMask
  end

  return raceMask
end
