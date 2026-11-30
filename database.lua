-- multi api compat
local compat = pfQuestCompat

-- Performance: cache frequently-used globals
local pairs, ipairs, next = pairs, ipairs, next
local strfind, strlower, strlen = strfind or string.find, strlower or string.lower, strlen or string.len
local format = format or string.format
local min, max = math.min, math.max
local floor = floor or math.floor
local getn, insert = table.getn, table.insert
local tostring, tonumber, type = tostring, tonumber, type
local unpack = unpack or table.unpack
local GetTime = GetTime
local UnitLevel, UnitRace, UnitClass = UnitLevel, UnitRace, UnitClass
local UnitFactionGroup, UnitName, UnitSex = UnitFactionGroup, UnitName, UnitSex

-- Config owns pfQuestConfig init (config.lua); just ensure the path lazily.
if pfQuestConfig and pfQuestConfig.EnsurePath then pfQuestConfig:EnsurePath() end

pfDB = pfDB or {
  ["areatrigger"] = {},
  ["items"] = {},
  ["meta"] = {},
  ["minimap"] = {},
  ["objects"] = {},
  ["professions"] = {},
  ["quests"] = {},
  ["quests-itemreq"] = {},
  ["refloot"] = {},
  ["units"] = {},
  ["zones"] = {},
}

local loc = GetLocale and GetLocale() or "enUS"
local noloc = { items = true, quests = true, objects = true, units = true }

local dbs =
  { "items", "quests", "quests-itemreq", "objects", "units", "zones", "professions", "areatrigger", "refloot" }

for _, db in ipairs(dbs) do
  pfDB[db] = pfDB[db] or {}
  pfDB[db]["data"] = pfDB[db]["data"] or {}
  pfDB[db]["loc"] = pfDB[db][loc] or pfDB[db]["enUS"] or pfDB[db]["loc"] or {}
end

pfDB.locales = {
  ["enUS"] = "English",
  ["koKR"] = "Korean",
  ["frFR"] = "French",
  ["deDE"] = "German",
  ["zhCN"] = "Chinese (Simplified)",
  ["zhTW"] = "Chinese (Traditional)",
  ["esES"] = "Spanish",
  ["ruRU"] = "Russian",
  ["ptBR"] = "Portuguese",
}

pfDatabase = pfDatabase or { icons = {} }
pfDatabase.icons = pfDatabase.icons or {}

-- Pure helpers (lev, getcluster, isempty, correctEPL) live in database-util.lua
-- and are consumed here through pfDatabase._util (local aliases keep hot paths fast).
local getcluster = pfDatabase._util.getcluster
local isempty = pfDatabase._util.isempty
pfDatabase.CorrectEPLCoord = pfDatabase._util.correctEPL
local lev = pfDatabase._util.lev

-- Reborn: Pure Vanilla database - expansion overlay loop omitted.

-- Reforged: Eastern Plaguelands (zone 139) coordinate correction.
--
-- Blizzard rescaled the Eastern Plaguelands world map during Wrath, and
-- pfQuest's data is still on the 1.12 rectangle, so every EPL node -- herbs,
-- chests, rares, quest givers, objectives, all of it -- sat about 7.9% of the
-- map away from where it really is (issue #18). Same class of bug as the
-- Stormwind one db/objects-wotlk-sw335.lua already corrects, and it is the ONLY
-- other zone affected: comparing every zone's fitted model against the
-- WorldMapArea rectangle, then arbitrating each disagreement with GatherMate's
-- independent extraction, EPL is the one case where pfQuest is the wrong side.
--
-- Both rectangles are { width, height, left, top } in world yards. The 1.12 one
-- was recovered by fitting pfQuest's own EPL coordinates against the server's
-- spawn positions; it agrees with pfDB.minimap's shipped 1.12 size for the zone
-- to 0.05%, which is what says the recovery is right. Converting is percent ->
-- world through the old rectangle and back through the new one. Measured on the
-- 63 entities that have exactly one EPL coordinate and one server spawn, this
-- moves the median error from 7.86% to 0.04%. db/minimap-wotlk335.lua carries
-- the matching zone size, without which the minimap would undo it.
--
-- THIS MUST RUN BEFORE THE tracking335 MERGE BELOW, and it must not be folded
-- into PackCoords. The tracking335 overlay already stores its Eastern
-- Plaguelands nodes on the 3.3.5a rectangle, so correcting after it merges
-- converts those a second time and lands every one of them about 7.2% out --
-- which is exactly what shipping it inside the packing walk did.
--
-- Only ["data"] is walked. patchtable copies entry REFERENCES, so the -tbc and
-- -wotlk overlay tables hold the same tables that are already in ["data"];
-- walking them too would correct those entries twice.
-- Eastern Plaguelands correction lives in database-util.lua (pfDatabase._util).

-- detect localized databases helper
pfDatabase.dbstring = ""

-- Single owner of locale selection + the dbstring label. Three call sites
-- (Reload, and the two locale-check fallback paths) previously duplicated this
-- with drifting rules; now they delegate here.
--   mode "reload": pfDB[db][locale] or pfDB[db].enUS or pfDB[db].loc or {}
--   mode "enus":   force pfDB[db].enUS
--   mode "noloc":  noloc DBs (items/quests/objects/units) use enUS regardless
local function ResolveDatabaseLocale(db, locale, mode)
  if mode == "enus" then
    return "enUS", pfDB[db]["enUS"] or {}
  end
  if mode == "noloc" then
    if noloc[db] then return "enUS", pfDB[db]["enUS"] or {} end
    return locale, pfDB[db][locale] or pfDB[db]["loc"] or {}
  end
  -- reload
  if pfDB[db][locale] then return locale, pfDB[db][locale] end
  if pfDB[db]["enUS"] then return "enUS", pfDB[db]["enUS"] end
  return locale, pfDB[db]["loc"] or {}
end

local function ApplyDatabaseLocale(mode, locale)
  local labels = {}
  for _, db in ipairs(dbs) do
    local chosen, tbl = ResolveDatabaseLocale(db, locale, mode)
    pfDB[db]["loc"] = tbl
    labels[#labels + 1] = " |cffcccccc[|cffffffff" .. db .. "|cffcccccc:|cff33ffcc" .. chosen .. "|cffcccccc]"
  end
  pfDatabase.dbstring = table.concat(labels)
end

function pfDatabase:UpdateDBString()
  ApplyDatabaseLocale("reload", GetLocale and GetLocale() or "enUS")
end

-- track all previous meta selections on login
pfDatabase.tracking = CreateFrame("Frame", "pfDatabaseMetaTracking", UIParent)
pfDatabase.tracking:RegisterEvent("PLAYER_ENTERING_WORLD")
pfDatabase.tracking:SetScript("OnEvent", function()
  -- build static reject set now that all addon Lua is loaded and
  -- UnitRace/UnitClass/GetBitByRace are all available
  pfDatabase:BuildStaticRejectSet()

  -- break on empty config
  if not pfQuest_track then
    this:UnregisterAllEvents()
    return
  end

  -- enable all tracked
  for name, data in pairs(pfQuest_track) do
    pfDatabase:SearchMetaRelation(data[1], data[2])
  end

  -- remove events
  this:UnregisterAllEvents()
end)

-- track questitems to maintain object requirements
pfDatabase.itemlist = CreateFrame("Frame", "pfDatabaseQuestItemTracker", UIParent)
pfDatabase.itemlist.update = 0
pfDatabase.itemlist.db = {}
pfDatabase.itemlist.db_tmp = {}
pfDatabase.itemlist.registry = {}
pfDatabase.TrackQuestItemDependency = function(self, item, qid)
  self.itemlist.registry[item] = qid
  -- only set the deadline if a scan isn't already pending
  if not self.itemlist.pending then
    self.itemlist.update = GetTime() + 0.5
    self.itemlist.pending = true
    self.itemlist:Show()
  end
end

pfDatabase.itemlist:RegisterEvent("BAG_UPDATE")
pfDatabase.itemlist:RegisterEvent("PLAYER_ENTERING_WORLD")
pfDatabase.itemlist:SetScript("OnEvent", function()
  -- only set the deadline on the first event in a burst
  if not this.pending then
    this.update = GetTime() + 0.5
    this.pending = true
    this:Show()
  end
end)

pfDatabase.itemlist:SetScript("OnUpdate", function()
  if GetTime() < this.update then
    return
  end

  -- clear pending flag so the next BAG_UPDATE burst can schedule a new scan
  this.pending = false

  -- remove obsolete registry entries
  for item, qid in pairs(this.registry) do
    if not pfQuest.questlog[qid] then
      this.registry[item] = nil
    end
  end

  -- swap db and db_tmp: db_tmp becomes the new db, old db becomes previous
  local previous = this.db
  this.db = this.db_tmp
  this.db_tmp = previous

  -- clear the new db in-place (avoids table allocation)
  for k in pairs(this.db) do
    this.db[k] = nil
  end

  -- fill new item db with bag items
  for bag = 4, 0, -1 do
    for slot = 1, GetContainerNumSlots(bag) do
      local link = GetContainerItemLink(bag, slot)
      local _, _, parse = strfind((link or ""), "(%d+):")
      if parse then
        local item_id = tonumber(parse)
        if item_id then
          this.db[item_id] = true
        end
        local item = GetItemInfo(parse)
        if item then
          this.db[item] = true
        end
      end
    end
  end

  -- fill new item db with equipped items
  for i = 1, 19 do
    local invLink = GetInventoryItemLink("player", i)
    if invLink then
      local _, _, link = string.find(invLink, "(item:%d+:%d+:%d+:%d+)")
      local _, _, item_id = string.find(invLink, "item:(%d+)")
      if item_id then
        this.db[tonumber(item_id)] = true
      end
      local item = GetItemInfo(link or invLink)
      if item then
        this.db[item] = true
      end
    end
  end

  -- find new items
  for item in pairs(this.db) do
    if not previous[item] and this.registry[item] then
      pfQuest:DropQuestEntry(this.registry[item])
    end
  end

  -- find removed items
  for item in pairs(previous) do
    if not this.db[item] and this.registry[item] then
      pfQuest:DropQuestEntry(this.registry[item])
    end
  end

  this:Hide()
end)

-- check for unlocalized servers and fallback to enUS databases when the server
-- returns item names that are different to the database ones. (check via. Hearthstone)
CreateFrame("Frame", "pfQuestLocaleCheck", UIParent):SetScript("OnUpdate", function()
  -- throttle to to one item per second
  if (this.tick or 0) > GetTime() then
    return
  else
    this.tick = GetTime() + 0.1
  end

  if not this.dryrun then
    -- give the server one iteration to return the itemname.
    -- this is required for clients that use a clean wdb folder.
    ItemRefTooltip:SetOwner(UIParent, "ANCHOR_PRESERVE")
    ItemRefTooltip:SetHyperlink("item:6948:0:0:0")
    ItemRefTooltip:Hide()
    this.dryrun = true
    return
  end

  -- try to load hearthstone into tooltip
  ItemRefTooltip:SetOwner(UIParent, "ANCHOR_PRESERVE")
  ItemRefTooltip:SetHyperlink("item:6948:0:0:0")

  -- check tooltip for results
  if ItemRefTooltip:IsShown() and ItemRefTooltipTextLeft1 and ItemRefTooltipTextLeft1:IsVisible() then
    -- once the tooltip shows up, read the name and hide it
    local name = ItemRefTooltipTextLeft1:GetText()
    ItemRefTooltip:Hide()

    -- if the localized database table is missing entirely, fall back to enUS immediately
    if not (pfDB["items"][loc] and pfDB["items"][loc][6948]) then
      ApplyDatabaseLocale("enus", loc)
      pfDatabase.localized = true
      pfDatabase:BuildNameIndex()
      pfDatabase:BuildStaticRejectSet()
      this:Hide()
      return
    end

    -- check for noloc
    if name and name ~= "" and pfDB["items"][loc] and pfDB["items"][loc][6948] then
      if not strfind(name, pfDB["items"][loc][6948], 1) then
        -- assign existing locale (noloc DBs stay enUS) and update dbstring
        ApplyDatabaseLocale("noloc", loc)
      end

      pfDatabase.localized = true
      pfDatabase:BuildNameIndex()
      pfDatabase:BuildStaticRejectSet()
      this:Hide()
    end
  end

  -- set a detection timeout to 15 seconds
  -- Reforged: GetTime() is session uptime, not time-since-login, so upstream's
  -- absolute `GetTime() > 15` is already true for anyone logged in longer than
  -- 15s -- it fired on the second tick and abandoned locale detection before a
  -- clean-WDB client could populate the item tooltip (the exact case the grace
  -- window at the top of this handler exists for). Capture a relative deadline.
  this.timeout = this.timeout or (GetTime() + 15)
  if GetTime() > this.timeout then
    pfDatabase.localized = true
    pfDatabase:BuildNameIndex()
    pfDatabase:BuildStaticRejectSet()
    this:Hide()
  end
end)

-- sanity check the databases
if isempty(pfDB["quests"]["loc"]) then
  CreateFrame("Frame"):SetScript("OnUpdate", function()
    this.started = this.started or GetTime()
    if GetTime() < this.started + 3 then
      return
    end
    if not isempty(pfDB["quests"]["loc"]) then
      this:Hide()
      return
    end
    DEFAULT_CHAT_FRAME:AddMessage(
      "|cffff5555 !! |cffffaaaaNo database loaded in |cff33ffccpf|cffffffffQuest|cffffaaaa [Reborn].|cffff5555 !!"
    )
    DEFAULT_CHAT_FRAME:AddMessage("|cffffccccPlease ensure database files are present in pfQuest-Reborn/db/.|r")
    this:Hide()
  end)
end

-- Reborn Zero-Overhead Metatable Architecture (codec lives in database-codec.lua).
-- Packed data decodes lazily on first access and caches in-place; the decoders
-- and lazy metatables live in the codec, and the registry carries each one.
local databaseMetaRegistry = pfDatabase._codec.databaseMetaRegistry

-- Add database shortcuts and attach lazy metatables
local items, units, objects, quests, zones, refloot, itemreq, areatrigger, professions, qrel

pfDatabase.Reload = function()
  -- assign .loc + rebuild dbstring via the single locale owner
  pfDatabase:UpdateDBString()

  items = pfDB["items"]["data"]
  units = pfDB["units"]["data"]
  objects = pfDB["objects"]["data"]
  quests = pfDB["quests"]["data"]
  zones = pfDB["zones"]["data"]
  refloot = pfDB["refloot"] and pfDB["refloot"]["data"] or {}
  itemreq = pfDB["quests-itemreq"] and pfDB["quests-itemreq"]["data"] or {}
  areatrigger = pfDB["areatrigger"] and pfDB["areatrigger"]["data"] or {}
  professions = pfDB["professions"]["loc"] or pfDB["professions"]["enUS"] or {}
  qrel = pfDB["quests"]["relations"] or {}

  -- Bind metatables (sub-millisecond pointer binding, zero table allocations).
  -- One registry-driven pass instead of three near-identical loops; coordMeta
  -- binds only on rows that actually carry packed coords ("__c").
  for _, reg in ipairs(databaseMetaRegistry) do
    local d = pfDB[reg.db] and pfDB[reg.db]["data"]
    if type(d) == "table" then
      for _, entry in pairs(d) do
        if not reg.guarded or rawget(entry, "__c") ~= nil then
          setmetatable(entry, reg.mt)
        end
      end
    end
  end
end

pfDatabase.Reload()

-- Inverted quest title index: maps title → {id, id, ...} for instant O(1) questlog lookups.
pfDatabase.nameIndex = {}
pfDatabase.lastQuestGiversSet = {}

-- Single writers for the giver-diff set (quest.lua invalidates through these).
function pfDatabase:InvalidateGiver(id)
  self.lastQuestGiversSet[id] = nil
end

function pfDatabase:ClearGiverSet()
  for id in pairs(self.lastQuestGiversSet) do self.lastQuestGiversSet[id] = nil end
end

-- Pre-computed set of quest IDs that will never pass QuestFilter for this character.
pfDatabase.staticRejectSet = {}

function pfDatabase:BuildNameIndex()
  local idx = self.nameIndex
  for db in pairs(idx) do
    for name in pairs(idx[db]) do
      idx[db][name] = nil
    end
    idx[db] = nil
  end

  idx["quests"] = {}
  for id, loc in pairs(pfDB["quests"]["loc"]) do
    local title = loc and loc.T
    if title then
      if not idx["quests"][title] then
        idx["quests"][title] = {}
      end
      insert(idx["quests"][title], id)
    end
  end

  for id in pairs(self.lastQuestGiversSet) do
    self.lastQuestGiversSet[id] = nil
  end
end

-- BuildStaticRejectSet
-- Pre-computes the set of quest IDs that can never pass QuestFilter for this
-- character, independent of level, questlog, history, config, or skills.
-- Called from PLAYER_ENTERING_WORLD (guaranteed after all Lua is loaded)
-- and from the locale-detection OnUpdate (covers locale swaps).
-- Checks: wrong race bitmask, wrong class bitmask, missing loc name.
function pfDatabase:BuildStaticRejectSet()
  local reject = self.staticRejectSet
  for id in pairs(reject) do
    reject[id] = nil
  end

  -- UnitRace/UnitClass may return nil before PLAYER_ENTERING_WORLD.
  -- In that case skip race/class checks; BuildNameIndex is called again
  -- from the locale-detection OnUpdate after login, which will populate them.
  local _, race = UnitRace("player")
  local _, class = UnitClass("player")
  local prace = race and pfDatabase:GetBitByRace(race) or nil
  local pclass = class and pfDatabase:GetBitByClass(class) or nil

  if not prace or not pclass then
    return
  end

  for id in pairs(quests) do
    -- missing loc name
    if not pfDB.quests.loc[id] or not pfDB.quests.loc[id].T then
      reject[id] = true

    -- wrong race (only when prace is known)
    elseif prace and quests[id]["race"] and not (bit.band(quests[id]["race"], prace) == prace) then
      reject[id] = true

    -- wrong class (only when pclass is known)
    elseif pclass and quests[id]["class"] and not (bit.band(quests[id]["class"], pclass) == pclass) then
      reject[id] = true
    end
  end
end

pfDatabase:BuildNameIndex()

-- Reusable parse_obj table (cleared and reused each SearchQuestID call)
local parse_obj = { ["U"] = {}, ["O"] = {}, ["I"] = {} }
-- Parsed required counts for item objectives (same lifecycle as parse_obj).
-- Lets the item branch tell a held single-use item (no more farming needed)
-- apart from a partially farmed multi-count one (sources must stay).
local parse_need = {}
local function clear_parse_obj()
  for k in pairs(parse_obj["U"]) do
    parse_obj["U"][k] = nil
  end
  for k in pairs(parse_obj["O"]) do
    parse_obj["O"][k] = nil
  end
  for k in pairs(parse_obj["I"]) do
    parse_obj["I"][k] = nil
  end
  for k in pairs(parse_need) do
    parse_need[k] = nil
  end
end

-- Pre-defined vertex color tables (avoid creating new tables each quest)
local VERTEX_BLACK = { 0, 0, 0 }
local VERTEX_RED = { 1, 0.6, 0.6 }
local VERTEX_WHITE = { 1, 1, 1 }
local VERTEX_BLUE = { 0.2, 0.8, 1 }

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
  if id and units[id] and units[id].fac then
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

-- ShowExtendedTooltip
-- Draws quest informations into a tooltip
function pfDatabase:ShowExtendedTooltip(id, tooltip, parent, anchor, offx, offy)
  local tooltip = tooltip or GameTooltip
  local parent = parent or this
  local anchor = anchor or "ANCHOR_LEFT"

  tooltip:SetOwner(parent, anchor, offx, offy)

  local locales = pfDB["quests"]["loc"][id]
  local data = pfDB["quests"]["data"][id]

  if locales then
    tooltip:SetText((locales["T"] or UNKNOWN), 0.3, 1, 0.8)
    tooltip:AddLine(" ")
  else
    tooltip:SetText(UNKNOWN, 0.3, 1, 0.8)
  end

  if data then
    -- scan for active quests
    local queststate = pfQuest_history[id] and 2 or 0
    queststate = pfQuest.questlog[id] and 1 or queststate

    if queststate == 0 then
      tooltip:AddLine("You don't have this quest." .. "\n\n", 1, 0.5, 0.5)
    elseif queststate == 1 then
      tooltip:AddLine("You are on this quest." .. "\n\n", 1, 1, 0.5)
    elseif queststate == 2 then
      tooltip:AddLine("You already did this quest." .. "\n\n", 0.5, 1, 0.5)
    end

    -- quest start
    if data["start"] then
      for key, db in pairs({ ["U"] = "units", ["O"] = "objects", ["I"] = "items" }) do
        if data["start"][key] then
          local entries = ""
          for _, id in pairs(data["start"][key]) do
            entries = entries .. (entries == "" and "" or ", ") .. (pfDB[db]["loc"][id] or UNKNOWN)
          end

          tooltip:AddDoubleLine("Quest Start" .. ":", entries, 1, 1, 1, 1, 1, 0.8)
        end
      end
    end

    -- quest end
    if data["end"] then
      for key, db in pairs({ ["U"] = "units", ["O"] = "objects" }) do
        if data["end"][key] then
          local entries = ""
          for _, id in ipairs(data["end"][key]) do
            entries = entries .. (entries == "" and "" or ", ") .. (pfDB[db]["loc"][id] or UNKNOWN)
          end

          tooltip:AddDoubleLine("Quest End" .. ":", entries, 1, 1, 1, 1, 1, 0.8)
        end
      end
    end
  end

  if locales then
    -- obectives
    if locales["O"] and locales["O"] ~= "" then
      tooltip:AddLine(" ")
      tooltip:AddLine(pfDatabase:FormatQuestText(locales["O"]), 1, 1, 1, true)
    end

    -- details
    if locales["D"] and locales["D"] ~= "" then
      tooltip:AddLine(" ")
      tooltip:AddLine(pfDatabase:FormatQuestText(locales["D"]), 0.6, 0.6, 0.6, true)
    end
  end

  -- add levels
  if data then
    if data["lvl"] or data["min"] then
      tooltip:AddLine(" ")
    end
    if data["lvl"] then
      local questlevel = tonumber(data["lvl"])
      local color = pfQuestCompat.GetDifficultyColor(questlevel)
      tooltip:AddLine("|cffffffff" .. "Quest Level" .. ": |r" .. questlevel, color.r, color.g, color.b)
    end
    if data["min"] then
      local questlevel = tonumber(data["min"])
      local color = pfQuestCompat.GetDifficultyColor(questlevel)
      tooltip:AddLine("|cffffffff" .. "Required Level" .. ": |r" .. questlevel, color.r, color.g, color.b)
    end
  end

  tooltip:Show()
end

-- GetPlayerSkill
-- Returns false if the player doesn't have the required skill, or their rank if they do
function pfDatabase:GetPlayerSkill(skill)
  if not professions[skill] then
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

-- GetBitByRace
-- Returns bit of the current race
function pfDatabase:GetBitByRace(model)
  -- scan for regular bitmasks
  for bit, v in pairs(bitraces) do
    if model == v then
      return bit
    end
  end

  -- return alliance/horde racemask as fallback for unknown races
  local maskA = pfQuestCompat.client > 11200 and 1101 or 77
  local maskH = pfQuestCompat.client > 11200 and 690 or 178
  return UnitFactionGroup("player") == "Alliance" and maskA or maskH
end

-- GetBitByClass
-- Returns bit of the current class
function pfDatabase:GetBitByClass(class)
  for bit, v in pairs(bitclasses) do
    if class == v then
      return bit
    end
  end
end

-- GetHexDifficultyColor
-- Returns a string with the difficulty color of the given level
function pfDatabase:GetHexDifficultyColor(level, force)
  if force and UnitLevel("player") < level then
    return "|cffff5555"
  else
    local c = pfQuestCompat.GetDifficultyColor(level)
    return string.format("|cff%02x%02x%02x", c.r * 255, c.g * 255, c.b * 255)
  end
end

-- GetRaceMaskByID
function pfDatabase:GetRaceMaskByID(id, db)
  -- Uses module-level factionMap: A=77, H=178, AH/HA=255
  local raceMask = 0

  if db == "quests" and quests[id] then
    raceMask = quests[id]["race"] or raceMask

    if quests[id]["start"] then
      local questStartRaceMask = 0

      -- get quest starter faction (accumulate across all starters: a quest with
      -- A and H starters is open to both factions -> bit.bor yields AH=255)
      if quests[id]["start"]["U"] then
        for _, startUnitId in ipairs(quests[id]["start"]["U"]) do
          if units[startUnitId] and units[startUnitId]["fac"] and factionMap[units[startUnitId]["fac"]] then
            questStartRaceMask = bit.bor(questStartRaceMask, factionMap[units[startUnitId]["fac"]])
          end
        end
      end

      -- get quest object starter faction (accumulate over the U-mask above)
      if quests[id]["start"]["O"] then
        for _, startObjectId in ipairs(quests[id]["start"]["O"]) do
          if objects[startObjectId] and objects[startObjectId]["fac"] and factionMap[objects[startObjectId]["fac"]] then
            questStartRaceMask = bit.bor(questStartRaceMask, factionMap[objects[startObjectId]["fac"]])
          end
        end
      end

      -- apply starter faction as racemask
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

-- GetIDByName
-- Scans localization tables for matching IDs
-- Returns table with all IDs
function pfDatabase:GetIDByName(name, db, partial, server)
  if not pfDB[db] or not pfDB[db]["loc"] then
    return nil
  end
  local ret = {}

  -- Fast path: O(1) index lookup for quests
  if not partial and not server and self.nameIndex[db] and self.nameIndex[db][name] then
    for _, id in pairs(self.nameIndex[db][name]) do
      ret[id] = db == "quests" and (pfDB[db]["loc"][id] and pfDB[db]["loc"][id].T) or pfDB[db]["loc"][id]
    end
    return ret
  end

  -- On-demand scan for manual /db queries and partial matches
  local lname = name and strlower(name) or nil
  for id, loc in pairs(pfDB[db]["loc"]) do
    if db == "quests" then
      loc = loc and loc["T"]
    end

    local custom = server and pfQuest_server[db] and pfQuest_server[db][id] or not server
    if loc and name then
      if partial == true and strfind(strlower(loc), lname, 1, true) and custom then
        ret[id] = loc
      elseif partial == "LOWER" and strlower(loc) == lname and custom then
        ret[id] = loc
      elseif loc == name and custom then
        ret[id] = loc
      end
    end
  end
  return ret
end

-- GetBestMap
-- Scans a map table for all spawns
-- Returns the map with most spawns
function pfDatabase:GetBestMap(maps)
  local bestmap, bestscore = nil, 0

  -- calculate best map results
  for map, count in pairs(maps or {}) do
    if count > bestscore or (count == 0 and bestscore == 0) then
      bestscore = count
      bestmap = map
    end
  end

  return bestmap or nil, bestscore or nil
end

-- SearchAreaTriggerID
-- Scans for all mobs with a specified ID
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchAreaTriggerID(id, meta, maps, prio)
  if not areatrigger[id] or not areatrigger[id]["coords"] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1
  meta = meta or {}

  local passed_title = meta["title"]
  meta["spawn"] = "Exploration Mark"
  meta["spawnid"] = id
  meta["item"] = nil
  meta["title"] = passed_title or meta["quest"] or meta["item"] or meta["spawn"]
  meta["level"] = "N/A"
  meta["spawntype"] = "Trigger"
  meta["respawn"] = "N/A"
  meta["description"] = pfDatabase:BuildQuestDescription(meta)

  for _, data in pairs(areatrigger[id]["coords"]) do
    local x, y, zone = unpack(data)

    if zone and zone > 0 then
      meta["zone"] = zone
      meta["x"] = x
      meta["y"] = y

      maps[zone] = maps[zone] and maps[zone] + prio or prio
      pfMap:AddNode(meta)
    end
  end

  meta["title"] = passed_title
  return maps
end

-- Shared spawn-coordinate walk for SearchMobID / SearchObjectID. Iterates the
-- packed coord tuples {x,y,zone,respawn}, and for each real spawn (zone > 0)
-- sets the per-node fields, tallies maps[zone], and adds the map node.
-- Reforged: respawn defaults to 0 ("unknown") rather than being compared raw --
-- a tuple that omits the 4th slot would make `nil > 0` throw out of the node
-- builder (see the long note that used to live inline in SearchMobID).
local function WalkCoords(coords, meta, maps, prio)
  for _, data in pairs(coords) do
    local x, y, zone, respawn = unpack(data)
    if zone > 0 then
      meta["zone"] = zone
      meta["x"] = x
      meta["y"] = y
      meta["respawn"] = (respawn or 0) > 0 and SecondsToTime(respawn)
      maps[zone] = maps[zone] and maps[zone] + prio or prio
      pfMap:AddNode(meta)
    end
  end
end

-- SearchMobID
-- Scans for all mobs with a specified ID
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchMobID(id, meta, maps, prio)
  if not units[id] or not units[id]["coords"] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1
  meta = meta or {}

  -- hoist invariant fields outside the coord loop; these are the same for
  -- every spawn point of this mob so there is no need to set them per-coord
  local passed_title = meta["title"]
  meta["spawn"] = pfDB.units.loc[id]
  meta["spawnid"] = id
  meta["title"] = passed_title or meta["quest"] or meta["item"] or meta["spawn"]
  meta["level"] = units[id]["lvl"] or UNKNOWN
  meta["spawntype"] = "Unit"
  -- Reforged: who this unit belongs to, for the map tooltip (issue #31). Set
  -- unconditionally, nil included: SearchMetaRelation and the quest walk reuse
  -- ONE meta table across every entity they visit, so leaving the previous
  -- unit's faction in place would label the next node with it.
  meta["faction"] = units[id]["fac"]
  -- description only depends on the above invariant fields + QTYPE/quest/item
  -- compute once here; AddNode will skip its own BuildQuestDescription call
  meta["description"] = pfDatabase:BuildQuestDescription(meta)

  WalkCoords(units[id]["coords"], meta, maps, prio)

  meta["title"] = passed_title
  return maps
end

-- Search MetaRelation
-- Scans for all entries within the specified meta name
-- Adds map nodes for each and returns its map table
-- query = { relation-name, relation-min, relation-max }
local alias = {
  ["flightmaster"] = "flight",
  ["taxi"] = "flight",
  ["flights"] = "flight",
  ["raremobs"] = "rares",
}

local skill = {
  ["herbs"] = true,
  ["mines"] = true,
  ["rares"] = true,
  ["chests"] = true,
}

-- Reforged: several tracking lists carry internal server NPCs that are not real
-- POIs -- the "[DND] TAR Pedestal - ..." set alone appears in vendor, repair AND
-- banker, with spawns in every capital and starting zone (issue #16), plus a few
-- [UNUSED]/[PH]/TEST leftovers. They are data, not display bugs, so filter them
-- where the tracking nodes are built: one choke point covers every list and any
-- future junk. Scoped to meta tracking only, so quest and search results can
-- never be affected. Verified against the full merged database: 38 distinct
-- names match, all of them genuinely internal, zero legitimate POIs.
local invalidnames = { "%[DND%]", "%(DND%)", "%[UNUSED%]", "<UNUSED>", "UNUSED",
                       "%[PH%]", "%[Not used%]", "TEST", "Only GM can see" }
local function IsInvalidPOIName(name)
  if not name then return nil end
  for i = 1, table.getn(invalidnames) do
    if string.find(name, invalidnames[i]) then return true end
  end
end
pfDatabase.IsInvalidPOIName = IsInvalidPOIName

function pfDatabase:SearchMetaRelation(query, meta)
  local maps = {}

  -- abort on invalid queries
  if not query or not query.name then
    return
  end

  -- convert track name aliases
  local track = alias[query.name] or query.name

  if pfDB["meta"] and pfDB["meta"][track] then
    -- check which faction should be searched
    local faction = query.faction and string.lower(query.faction)
      or (UnitFactionGroup("player") and string.lower(UnitFactionGroup("player")))
    faction = faction == "horde" and "H" or faction == "alliance" and "A" or ""

    -- iterate over all tracking entries
    for entry, value in pairs(pfDB["meta"][track]) do
      if skill[track] and tonumber(query.min) and tonumber(value) < tonumber(query.min) then
        -- required skill is lower than the queried one
      elseif skill[track] and tonumber(query.max) and tonumber(value) > tonumber(query.max) then
        -- required skill is lower than the queried one
      elseif not skill[track] and not string.find(value, faction) then
        -- faction is different from the queried one
      else
        local prev_icon = meta.icon
        local object = pfDB["objects"]["loc"][math.abs(entry)]
        local unit = pfDB["units"]["loc"][entry]

        -- skip internal/invalid entries (see IsInvalidPOIName above)
        if IsInvalidPOIName(entry < 0 and object or unit) then
          meta.icon = prev_icon
        else

        -- set node as tracking result
        meta.tracking = true

        -- handle custom tracking icons
        if pfQuest_config.trackingicons == "0" then
          meta.icon = nil
        elseif entry < 0 and object and pfDatabase.icons[object] then
          meta.icon = pfDatabase.icons[object]
        elseif entry > 0 and unit and pfDatabase.icons[unit] then
          meta.icon = pfDatabase.icons[unit]
        end

        -- set custom fade range for skill-trackables
        if meta.icon and skill[track] then
          meta.fade_range = 85
        elseif meta.icon then
          meta.fade_range = 10
        else
          meta.fade_range = nil
        end

        if entry < 0 then
          pfDatabase:SearchObjectID(math.abs(entry), meta, maps)
        else
          pfDatabase:SearchMobID(entry, meta, maps)
        end

        -- reset meta table
        meta.icon = prev_icon
        meta.tracking = false
        end
      end
    end
  end

  return maps
end

-- Search TrackMeta
-- Scans for all entries within the specified list
-- Adds map nodes for each, saves it to the persistent
-- tracking variable per character and returns a map table
function pfDatabase:TrackMeta(list, state)
  local list = alias[list] or list
  local identifier = "TRACK_" .. string.upper(list)

  local meta = {
    ["addon"] = identifier,
    ["icon"] = pfQuestConfig.path .. "\\img\\tracking\\" .. list,
  }

  local query = {
    name = list,
  }

  -- hide previous tracks
  pfQuest_track[list] = nil
  pfMap:DeleteNode(identifier)
  pfMap:UpdateNodes()

  -- break here if nothing should be tracked
  if not state then
    return
  end

  -- add extended state values to query
  -- this is used for min/max values
  if type(state) == "table" then
    for k, v in pairs(state) do
      query[k] = v
    end
  end

  -- save and perform the actual meta tracking
  pfQuest_track[list] = { query, meta }
  local maps = pfDatabase:SearchMetaRelation(query, meta)

  -- remove invalid results
  if not maps then
    pfQuest_track[list] = nil
  end

  -- return map results
  return maps
end

-- SearchMob
-- Scans for all mobs with a specified name
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchMob(mob, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(mob, "units", partial)) do
    if units[id] and units[id]["coords"] then
      maps = pfDatabase:SearchMobID(id, meta, maps)
    end
  end

  return maps
end

-- SearchZoneID
-- Scans for all zones with a specific ID
-- Add nodes to the center of that location
function pfDatabase:SearchZoneID(id, meta, maps, prio)
  if not zones[id] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1

  local zone, _, _, x, y = unpack(zones[id])

  if zone > 0 then
    maps[zone] = maps[zone] and maps[zone] + prio or prio

    meta = meta or {}
    local passed_title = meta["title"]
    meta["spawn"] = pfDB.zones.loc[id] or UNKNOWN
    meta["spawnid"] = id

    meta["title"] = passed_title or meta["quest"] or meta["item"] or meta["spawn"]
    meta["zone"] = zone
    meta["level"] = "N/A"
    meta["spawntype"] = "Area/Zone"
    meta["respawn"] = "N/A"
    meta["x"] = x
    meta["y"] = y
    meta["description"] = pfDatabase:BuildQuestDescription(meta)

    pfMap:AddNode(meta)
    meta["title"] = passed_title
  end

  return maps
end

-- SearchZone
-- Scans for all zones with a specified name
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchZone(obj, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(obj, "zones", partial)) do
    if zones[id] then
      maps = pfDatabase:SearchZoneID(id, meta, maps)
    end
  end

  return maps
end

function pfDatabase:SearchObjectSkill(id)
  if not id or not tonumber(id) then
    return
  end
  local skill, caption = nil, nil

  if pfDB["meta"] and pfDB["meta"]["herbs"] and pfDB["meta"]["herbs"][-id] then
    skill = pfDB["meta"]["herbs"][-id]
    caption = "Herbalism"
  elseif pfDB["meta"] and pfDB["meta"]["mines"] and pfDB["meta"]["mines"][-id] then
    skill = pfDB["meta"]["mines"][-id]
    caption = "Mining"
  end

  return skill, caption
end

-- Scans for all objects with a specified ID
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchObjectID(id, meta, maps, prio)
  if not objects[id] or not objects[id]["coords"] then
    return maps
  end

  local skill, caption = pfDatabase:SearchObjectSkill(id)
  local maps = maps or {}
  local prio = prio or 1
  meta = meta or {}

  -- hoist invariant fields outside the coord loop
  local passed_title = meta["title"]
  meta["spawn"] = pfDB.objects.loc[id]
  meta["spawnid"] = id
  meta["title"] = passed_title or meta["quest"] or meta["item"] or meta["spawn"]
  meta["level"] = skill and string.format("%s [%s]", skill, caption) or nil
  meta["spawntype"] = "Object"
  -- same reason as SearchMobID above: always assign, so a unit visited earlier
  -- through the same meta table cannot leak its faction onto this object
  meta["faction"] = objects[id]["fac"]
  -- description only depends on invariant fields; compute once
  meta["description"] = pfDatabase:BuildQuestDescription(meta)

  WalkCoords(objects[id]["coords"], meta, maps, prio)

  meta["title"] = passed_title
  return maps
end

-- SearchObject
-- Scans for all objects with a specified name
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchObject(obj, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(obj, "objects", partial)) do
    if objects[id] and objects[id]["coords"] then
      maps = pfDatabase:SearchObjectID(id, meta, maps)
    end
  end

  return maps
end

-- Visit every drop/vendor source of an item, expanding refloot ("R") into its
-- member units ("U") and objects ("O"). Calls fn(sourceId, kind, chance) once
-- per source, where kind is "U" (unit), "O" (object), or "V" (vendor). Pure
-- traversal: callers apply their own chance/allowedTypes filtering. This
-- replaces the three copy-pasted U/O/R walks in SearchItemID and the two in
-- SearchItemQuestStarters.
local function ForEachItemSource(itemId, fn)
  local it = items[itemId]
  if not it then return end
  -- direct drops: effective chance is the source's own recorded chance
  if it["U"] then
    for id, c in pairs(it["U"]) do fn(id, "U", c, false) end
  end
  if it["O"] then
    for id, c in pairs(it["O"]) do fn(id, "O", c, false) end
  end
  -- reference loot: the member's displayed chance is the REF's chance (the
  -- member's own chance is not used for droprate), matching the original walk.
  if it["R"] and refloot then
    for ref, chance in pairs(it["R"]) do
      local rl = refloot[ref]
      if rl then
        if rl["U"] then
          for id in pairs(rl["U"]) do fn(id, "U", chance, true) end
        end
        if rl["O"] then
          for id in pairs(rl["O"]) do fn(id, "O", chance, true) end
        end
      end
    end
  end
end

-- SearchItemID
-- Scans for all items with a specified ID
-- Adds map nodes for each drop and vendor
-- Returns its map table
function pfDatabase:SearchItemID(id, meta, maps, allowedTypes)
  if not items[id] then
    return maps
  end

  local maps = maps or {}
  local meta = meta or {}

  meta["itemid"] = id
  meta["item"] = pfDB.items.loc[id]

  local minChance = tonumber(pfQuest_config.mindropchance)
  if not minChance then
    minChance = 0
  end

  -- search drops (units, objects, refloot) via the shared iterator. Direct
  -- object drops additionally require chance > 0 (refloot-object drops do not).
  ForEachItemSource(id, function(sourceId, kind, chance, isRef)
    local allow = (not allowedTypes) or allowedTypes[kind]
    if not allow or not (chance >= minChance) then return end
    if kind == "O" and not isRef and not (chance > 0) then return end
    meta["texture"] = nil
    meta["droprate"] = chance
    meta["sellcount"] = nil
    if kind == "U" then
      maps = pfDatabase:SearchMobID(sourceId, meta, maps)
    else
      maps = pfDatabase:SearchObjectID(sourceId, meta, maps)
    end
  end)

  -- search vendor goods
  if items[id]["V"] and ((not allowedTypes) or allowedTypes["V"]) then
    for unit, chance in pairs(items[id]["V"]) do
      meta["texture"] = pfQuestConfig.path .. "\\img\\icon_vendor"
      meta["droprate"] = nil
      meta["sellcount"] = chance
      maps = pfDatabase:SearchMobID(unit, meta, maps)
    end
  end

  return maps
end

-- SearchItem
-- Scans for all items with a specified name
-- Adds map nodes for each drop and vendor
-- Returns its map table
function pfDatabase:SearchItem(item, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(item, "items", partial)) do
    maps = pfDatabase:SearchItemID(id, meta, maps)
  end

  return maps
end

-- SearchVendor
-- Scans for all items with a specified name
-- Adds map nodes for each vendor
-- Returns its map table
function pfDatabase:SearchVendor(item, meta, partial)
  local maps = {}
  local meta = meta or {}

  for id in pairs(pfDatabase:GetIDByName(item, "items", partial)) do
    meta["itemid"] = id
    meta["item"] = pfDB.items.loc[id]

    -- search vendor goods
    if items[id] and items[id]["V"] then
      for unit, chance in pairs(items[id]["V"]) do
        meta["texture"] = pfQuestConfig.path .. "\\img\\icon_vendor"
        meta["droprate"] = nil
        meta["sellcount"] = chance
        maps = pfDatabase:SearchMobID(unit, meta, maps)
      end
    end
  end

  return maps
end

-- SearchQuestID
-- Scans for all quests with a specified ID
-- Adds map nodes for each objective and involved units
-- Returns its map table
function pfDatabase:SearchItemQuestStarters(id, itemIds, meta, maps)
  if not itemIds or pfQuest_config["epochHideItemDrops"] == "1" then return maps end
  maps = maps or {}

  local plevel = UnitLevel("player")
  local itemLoc = pfDB["items"]["loc"] or pfDB["items"]["enUS"]
  local unitLoc = pfDB["units"]["loc"] or pfDB["units"]["enUS"]
  local objectLoc = pfDB["objects"]["loc"] or pfDB["objects"]["enUS"]
  local questLoc = pfDB["quests"]["loc"] or pfDB["quests"]["enUS"]

  for _, item in pairs(itemIds) do
    if items[item] then
      local drop_sources = {}
      local sources_with_levels = {}

      ForEachItemSource(item, function(sourceId, kind, chance)
        if kind == "U" then
          local unit_name = unitLoc and unitLoc[sourceId]
          if unit_name and not drop_sources[unit_name] then
            drop_sources[unit_name] = true
            local unit_level = units[sourceId] and units[sourceId]["lvl"] or "?"
            sources_with_levels[unit_name] = {level = unit_level, chance = chance}
          end
        else -- object
          local obj_name = objectLoc and objectLoc[sourceId]
          if obj_name and not drop_sources[obj_name] then
            drop_sources[obj_name] = true
            sources_with_levels[obj_name] = {level = "Object", chance = chance}
          end
        end
      end)

      local source_names = {}
      for source_name in pairs(drop_sources) do
        table.insert(source_names, source_name)
      end
      table.sort(source_names)
      local source_count = table.getn(source_names)
      local sources_text = ""
      for idx = 1, math.min(source_count, 3) do
        if idx > 1 then sources_text = sources_text .. ", " end
        sources_text = sources_text .. source_names[idx]
      end
      if source_count > 3 then
        sources_text = sources_text .. " (+" .. (source_count - 3) .. " more)"
      end

      local best_source = nil
      local best_count = 0

      ForEachItemSource(item, function(sourceId, kind)
        local ent = kind == "U" and units[sourceId] or objects[sourceId]
        if ent and ent["coords"] then
          local count = table.getn(ent["coords"])
          if count > best_count then
            best_count = count
            best_source = {type = kind == "U" and "unit" or "object", id = sourceId}
          end
        end
      end)

      if best_source then
        local coords_table = best_source.type == "unit" and units[best_source.id]["coords"] or objects[best_source.id]["coords"]
        local zones_coords = {}
        if coords_table then
          for _, data in pairs(coords_table) do
            local x, y, zone = unpack(data)
            if zone and zone > 0 and not zones_coords[zone] then
              zones_coords[zone] = {x, y}
            end
          end
        end

        for zone, coords in pairs(zones_coords) do
          local item_meta = {}
          for k, v in pairs(meta or {}) do item_meta[k] = v end

          local qtitle = questLoc and questLoc[id] and questLoc[id].T or UNKNOWN
          item_meta["quest"] = item_meta["quest"] or qtitle
          item_meta["questid"] = id
          item_meta["QTYPE"] = "ITEM_START"
          item_meta["layer"] = 3
          item_meta["texture"] = pfQuestConfig.path .. "\\img\\available"
          local itemName = itemLoc and itemLoc[item] or UNKNOWN
          item_meta["spawn"] = itemName
          item_meta["spawnid"] = item
          item_meta["item"] = itemName
          item_meta["dropsources"] = sources_text
          item_meta["dropsources_levels"] = sources_with_levels
          item_meta["title"] = item_meta["quest"] or item_meta["spawn"]
          item_meta["zone"] = zone
          item_meta["x"] = coords[1]
          item_meta["y"] = coords[2]
          item_meta["level"] = "N/A"
          item_meta["spawntype"] = "Item Drop"
          item_meta["respawn"] = "N/A"
          item_meta["qlvl"] = quests[id] and quests[id]["lvl"]
          item_meta["qmin"] = quests[id] and quests[id]["min"]

          if quests[id] and quests[id]["min"] and quests[id]["min"] > plevel then
            item_meta["vertex"] = VERTEX_RED
            item_meta["layer"] = 2
          elseif quests[id] and quests[id]["lvl"] and quests[id]["lvl"] > 0 and quests[id]["lvl"] + 10 < plevel then
            item_meta["vertex"] = VERTEX_WHITE
            item_meta["layer"] = 2
          elseif quests[id] and quests[id]["event"] then
            item_meta["vertex"] = VERTEX_BLUE
            item_meta["layer"] = 2
          end

          item_meta["description"] = pfDatabase:BuildQuestDescription(item_meta)

          maps[zone] = maps[zone] and maps[zone] + 1 or 1
          pfMap:AddNode(item_meta)
        end
      end
    end
  end

  return maps
end

-- Match one leaderboard line against the quest's objectives of one kind, by
-- name first. If a client-tagged line ("monster"/"object"/"item") matched
-- nothing by name (client text often names the source instead of the
-- objective), attribute its status to the sole candidate of that kind.
-- Guessing is safe only with exactly one candidate.
local function attributeLine(parse, kind, ids, locTbl, objName, text, status, lineType, wantType, objNeeded)
  local need = (kind == "I" and objNeeded) and tonumber(objNeeded) or nil
  local target, count, matched = nil, 0, false
  for _, id in ipairs(ids) do
    count = count + 1
    target = id
    local locName = locTbl and locTbl[id]
    if locName and (locName == objName or (objName and strfind(objName, locName, 1, true)) or (text and strfind(text, locName, 1, true))) then
      parse[kind][id] = status
      if need then parse_need[id] = need end
      target, matched = nil, true
    end
  end
  if target and count == 1 and lineType == wantType then
    parse[kind][target] = status
    if need then parse_need[target] = need end
    matched = true
  end
  return matched
end

-- Parse quest-log (and party) objective progress into parse_obj/parse_need.
-- Returns true when the quest is corroborated-complete and node building should
-- be skipped. objComplete prefers the parsed x/y count over the API done flag:
-- some custom cores raise the per-objective done flag on the FIRST kill (QA:
-- 1/12 slain hid that mob's nodes until relog), so the leaderboard text is the
-- ground truth whenever it parses. The complete flag is only trusted when the
-- leaderboard agrees (see the Reforged notes in the corroboration below).
local function ParseQuestObjectives(id, meta)
  clear_parse_obj()

  if meta["qlogid"] then
    local objectives = GetNumQuestLeaderBoards(meta["qlogid"])
    local _, _, _, _, _, complete = compat.GetQuestLogTitle(meta["qlogid"])

    local function objComplete(objNum, objNeeded, done)
      if objNum and objNeeded then
        return (objNum + 0) >= (objNeeded + 0)
      end
      return done
    end

    -- Reforged: only trust the complete flag when the leaderboard agrees (all
    -- objectives done, or none present). Some wotlk cores flap isComplete for a
    -- moment during the post-kill QUEST_LOG_UPDATE burst; an unconditional
    -- return re-added nothing after the caller deleted the quest's nodes,
    -- wiping the quest from map+minimap until /reload.
    if complete then
      local corroborated = true
      if objectives and objectives > 0 then
        for i = 1, objectives, 1 do
          local text, _, done = GetQuestLogLeaderBoard(i, meta["qlogid"])
          local _, _, objNum, objNeeded = strfind(text or "", "([%d]+)%s*/%s*([%d]+)%s*$")
          if not objComplete(objNum, objNeeded, done) then
            corroborated = false
            break
          end
        end
      end
      if corroborated then
        return true
      end
    end

    if objectives and quests[id] and quests[id]["obj"] then
      local q_obj = quests[id]["obj"]
      for i = 1, objectives, 1 do
        local text, type, done = GetQuestLogLeaderBoard(i, meta["qlogid"])

        local objName, objNum, objNeeded
        if text then
          local _, _, n, cur, req = strfind(text, "^(.-)%s*:%s*([%d]+)%s*/%s*([%d]+)%s*$")
          if n and cur and req then
            objName = n
            objNum = cur
            objNeeded = req
            local _, _, stripped = strfind(objName, "^(.-)%s+slain$")
            if stripped then objName = stripped end
          else
            local _, _, mn, mc, mr = strfind(text, pfUI.api.SanitizePattern(QUEST_MONSTERS_KILLED))
            if mn then
              objName, objNum, objNeeded = mn, mc, mr
            else
              local _, _, on, oc, orq = strfind(text, pfUI.api.SanitizePattern(QUEST_OBJECTS_FOUND))
              if on then objName, objNum, objNeeded = on, oc, orq end
            end
          end
        end

        local status = objComplete(objNum, objNeeded, done) and "DONE" or "PROG"

        local matchedU = q_obj["U"] and attributeLine(parse_obj, "U", q_obj["U"], pfDB.units.loc, objName, text, status, type, "monster", objNeeded)
        local matchedO = q_obj["O"] and attributeLine(parse_obj, "O", q_obj["O"], pfDB.objects.loc, objName, text, status, type, "object", objNeeded)
        local matchedI = q_obj["I"] and attributeLine(parse_obj, "I", q_obj["I"], pfDB.items.loc, objName, text, status, type, "item", objNeeded)

        -- A use-counted line ("laid to rest", "buried") can match nothing while
        -- the quest's only step is its required item. Hand it to the sole IR item
        -- so a held single-use item hides its source; a monster line with kills
        -- around stays a kill line and never gets stolen.
        local hasU = q_obj["U"] and q_obj["U"][1] ~= nil
        if not (matchedU or matchedO or matchedI) and q_obj["IR"] then
          local soleIR, irCount = nil, 0
          for _, item in pairs(q_obj["IR"]) do soleIR, irCount = item, irCount + 1 end
          if irCount == 1 and soleIR and (not hasU or type ~= "monster") then
            parse_obj["I"][soleIR] = status
            if objNeeded then parse_need[soleIR] = tonumber(objNeeded) end
          end
        end
      end
    end
  end

  -- Party quests have no qlogid; mirror the sender's progress into parse_obj
  -- with the same DONE/PROG values so finished objectives filter out.
  if meta["partyDone"] and quests[id]["obj"] then
    local q_obj = quests[id]["obj"]
    local function markDone(kind, ids, locTbl)
      if not ids or not locTbl then return end
      for _, x in pairs(ids) do
        if locTbl[x] and meta.partyDone[locTbl[x]] then parse_obj[kind][x] = "DONE" end
      end
    end
    markDone("U", q_obj["U"], pfDB.units and pfDB.units.loc)
    markDone("O", q_obj["O"], pfDB.objects and pfDB.objects.loc)
    markDone("I", q_obj["I"], pfDB.items and pfDB.items.loc)
  end

  return false
end

-- Build objective nodes for a quest: item-requirements (IR), then unit/object/
-- item/areatrigger/zone objectives, skipping ones already DONE in parse_obj.
local function AddObjectiveNodes(id, meta, maps)
  if not quests[id]["obj"] then return maps end
  local skip_objects
  local skip_creatures

  -- item requirements
  if quests[id]["obj"]["IR"] then
    local requirement
    for _, item in pairs(quests[id]["obj"]["IR"]) do
      if itemreq[item] then
        requirement = pfDB["items"]["loc"][item] or UNKNOWN
        for object, spell in pairs(itemreq[item]) do
          if object < 0 then
            meta["texture"] = nil
            meta["layer"] = 2
            meta["QTYPE"] = "OBJECT_OBJECTIVE_ITEMREQ"
            meta.itemreq = requirement
            skip_objects = skip_objects or {}
            skip_objects[math.abs(object)] = true
            pfDatabase:TrackQuestItemDependency(requirement, id)
            pfDatabase:TrackQuestItemDependency(item, id)
            local hasItem = pfDatabase.itemlist.db[requirement] or pfDatabase.itemlist.db[item]
            -- Show the use-target as soon as the item is held: for use-counted
            -- objectives (e.g. 6395's "Buried: 0/1") the count only completes AT
            -- the target, so requiring DONE would hide the very pin to reach.
            local showItemReq = (not meta["qlogid"]) or hasItem
            if showItemReq then
              maps = pfDatabase:SearchObjectID(math.abs(object), meta, maps)
            end
          elseif object > 0 then
            meta["texture"] = nil
            meta["layer"] = 2
            meta["QTYPE"] = "UNIT_OBJECTIVE_ITEMREQ"
            meta.itemreq = requirement
            skip_creatures = skip_creatures or {}
            skip_creatures[math.abs(object)] = true
            pfDatabase:TrackQuestItemDependency(requirement, id)
            pfDatabase:TrackQuestItemDependency(item, id)
            local hasItem = pfDatabase.itemlist.db[requirement] or pfDatabase.itemlist.db[item]
            local showItemReq = (not meta["qlogid"]) or hasItem
            if showItemReq then
              maps = pfDatabase:SearchMobID(math.abs(object), meta, maps)
            end
          end
        end
      end
    end
    meta.itemreq = nil
  end

  -- units
  if quests[id]["obj"]["U"] then
    meta.itemreq = nil
    for _, unit in pairs(quests[id]["obj"]["U"]) do
      if not parse_obj["U"][unit] or parse_obj["U"][unit] ~= "DONE" then
        if not skip_creatures or not skip_creatures[unit] then
          meta["texture"] = nil
          meta["QTYPE"] = "UNIT_OBJECTIVE"
          maps = pfDatabase:SearchMobID(unit, meta, maps)
        end
      end
    end
  end

  -- objects
  if quests[id]["obj"]["O"] then
    meta.itemreq = nil
    for _, object in pairs(quests[id]["obj"]["O"]) do
      if not parse_obj["O"][object] or parse_obj["O"][object] ~= "DONE" then
        if not skip_objects or not skip_objects[object] then
          meta["texture"] = nil
          meta["layer"] = 2
          meta["QTYPE"] = "OBJECT_OBJECTIVE"
          maps = pfDatabase:SearchObjectID(object, meta, maps)
        end
      end
    end
  end

  -- items
  if quests[id]["obj"]["I"] then
    meta.itemreq = nil
    for _, item in pairs(quests[id]["obj"]["I"]) do
      -- A held single-use item needs no more farming: the remaining step is its
      -- use-target (rendered by the IR branch above), not its loot source.
      -- Multi-count objectives keep their sources (partial stacks still need work).
      local itemName = pfDB["items"]["loc"][item] or UNKNOWN
      local singleHeld = parse_need[item] == 1
        and (pfDatabase.itemlist.db[item] or pfDatabase.itemlist.db[itemName])
      if (not parse_obj["I"][item] or parse_obj["I"][item] ~= "DONE") and not singleHeld then
        meta["texture"] = nil
        meta["layer"] = 2
        if parse_obj["I"][item] then
          meta["QTYPE"] = "ITEM_OBJECTIVE_LOOT"
        else
          meta["QTYPE"] = "ITEM_OBJECTIVE_USE"
        end
        maps = pfDatabase:SearchItemID(item, meta, maps)
      end
    end
    meta["item"] = nil
    meta["itemid"] = nil
    meta["droprate"] = nil
    meta["sellcount"] = nil
  end

  -- areatrigger
  if quests[id]["obj"]["A"] then
    for _, areatrigger in pairs(quests[id]["obj"]["A"]) do
      meta["texture"] = nil
      meta["layer"] = 2
      meta["QTYPE"] = "AREATRIGGER_OBJECTIVE"
      maps = pfDatabase:SearchAreaTriggerID(areatrigger, meta, maps)
    end
  end

  -- zones
  if quests[id]["obj"]["Z"] then
    for _, zone in pairs(quests[id]["obj"]["Z"]) do
      meta["texture"] = nil
      meta["layer"] = 2
      meta["QTYPE"] = "ZONE_OBJECTIVE"
      maps = pfDatabase:SearchZoneID(zone, meta, maps)
    end
  end

  return maps
end

-- Build the unified quest cluster markers (grouped spawn points) for a quest.
local function AddClusterMarkers(meta)
  local addon = meta["addon"] or "PFDB"
  local cacheKey = meta.quest and meta.questid
    and (meta.quest .. "\1" .. tostring(meta.questid)) or meta.quest
  if not meta.quest then return end
  for _, cluster in ipairs(pfMap:GetClusterData(addon, cacheKey)) do
    local data, map, hash = cluster.data, cluster.map, cluster.hash
    meta = data.meta
    meta["title"] = meta["title"] or meta["quest"]
    meta["cluster"] = true
    meta["zone"] = map
    local icon = pfQuest_config["clustermono"] == "1" and "_mono" or ""
    if meta.item then
      meta["x"], meta["y"], meta["priority"] = getcluster(data.coords, meta["quest"] .. hash .. map)
      meta["texture"] = pfQuestConfig.path .. "\\img\\cluster_item" .. icon
      pfMap:AddNode(meta, true)
    elseif meta.spawntype and meta.spawntype == "Unit" and meta.spawn and not meta.itemreq then
      meta["x"], meta["y"], meta["priority"] = getcluster(data.coords, meta["quest"] .. hash .. map)
      meta["texture"] = pfQuestConfig.path .. "\\img\\cluster_mob" .. icon
      pfMap:AddNode(meta, true)
    else
      meta["x"], meta["y"], meta["priority"] = getcluster(data.coords, meta["quest"] .. hash .. map)
      meta["texture"] = pfQuestConfig.path .. "\\img\\cluster_misc" .. icon
      pfMap:AddNode(meta, true)
    end
  end
end

-- Add ender nodes (turn-in) for a quest: unit/object targets, with the
-- complete/pending texture chosen from the quest log state.
local function AddQuestEnders(id, meta, maps)
  if not quests[id]["end"] or meta["addon"] == "PARTY" then
    return maps
  end
  -- compute complete state once, outside both ender loops
  local ender_texture
  local ender_pending = true
  if meta["qlogid"] then
    local _, _, _, _, _, complete = compat.GetQuestLogTitle(meta["qlogid"])
    complete = complete or GetNumQuestLeaderBoards(meta["qlogid"]) == 0 and true or nil
    ender_texture = (complete == true or complete == 1) and pfQuestConfig.path .. "\\img\\complete_c"
      or pfQuestConfig.path .. "\\img\\complete"
    ender_pending = not complete
  else
    ender_texture = pfQuestConfig.path .. "\\img\\complete_c"
  end
  if quests[id]["end"]["U"] then
    for _, unit in pairs(quests[id]["end"]["U"]) do
      meta["texture"] = ender_texture
      meta["QTYPE"] = "NPC_END"
      meta["ender"] = ender_pending or nil
      maps = pfDatabase:SearchMobID(unit, meta, maps, 0)
    end
  end
  if quests[id]["end"]["O"] then
    for _, object in pairs(quests[id]["end"]["O"]) do
      meta["texture"] = ender_texture
      meta["QTYPE"] = "OBJECT_END"
      meta["ender"] = ender_pending or nil
      maps = pfDatabase:SearchObjectID(object, meta, maps, 0)
    end
  end
  return maps
end

-- Add starter nodes (givers) for a quest: unit/object/item sources.
local function AddQuestStarters(id, meta, maps)
  if not quests[id]["start"] or meta["qlogid"] or meta["addon"] == "PARTY" then
    return maps
  end
  if quests[id]["start"]["U"] then
    for _, unit in pairs(quests[id]["start"]["U"]) do
      meta["QTYPE"] = "NPC_START"
      meta["layer"] = meta["layer"] or 4
      meta["texture"] = pfQuestConfig.path .. "\\img\\available_c"
      maps = pfDatabase:SearchMobID(unit, meta, maps, 0)
    end
  end
  if quests[id]["start"]["O"] then
    for _, object in pairs(quests[id]["start"]["O"]) do
      meta["QTYPE"] = "OBJECT_START"
      meta["texture"] = pfQuestConfig.path .. "\\img\\available_c"
      maps = pfDatabase:SearchObjectID(object, meta, maps, 0)
    end
  end
  if quests[id]["start"]["I"] and pfQuest_config["epochHideItemDrops"] ~= "1" then
    maps = pfDatabase:SearchItemQuestStarters(id, quests[id]["start"]["I"], meta, maps)
  end
  return maps
end

function pfDatabase:SearchQuestID(id, meta, maps)
  if not quests[id] then
    return
  end
  local maps = maps or {}
  local meta = meta or {}

  meta["questid"] = id
  meta["quest"] = pfDB.quests.loc[id] and pfDB.quests.loc[id].T
  meta["title"] = meta["title"] or meta["quest"]
  meta["qlvl"] = quests[id]["lvl"]
  meta["qmin"] = quests[id]["min"]

  -- clear previous unified quest nodes (id-scoped key, matches AddNode/GetClusterData)
  if meta.quest then
    local clearKey = meta.questid and (meta.quest .. "\1" .. tostring(meta.questid)) or meta.quest
    pfMap:ClearUnifiedCache(clearKey)
  end

  if pfQuest_config["currentquestgivers"] == "1" then
    -- search quest-starter
    maps = AddQuestStarters(id, meta, maps)

    -- search quest-ender
    maps = AddQuestEnders(id, meta, maps)
    -- enders share meta with the objective branches below; clear the flag
    meta["ender"] = nil
  end

  -- Clear and reuse the module-level parse_obj table, then parse quest-log
  -- objective progress (and party progress) into parse_obj/parse_need.
  -- Returns true when the quest is fully corroborated-complete and the caller
  -- should abort node building for it.
  if ParseQuestObjectives(id, meta) then
    return maps
  end

  -- search quest-objectives (IR + U/O/I/A/Z)
  maps = AddObjectiveNodes(id, meta, maps)

  -- prepare unified quest location markers (cache key is title+questid,
  -- matching the AddNode storage key for this quest)
  AddClusterMarkers(meta)

  return maps
end

-- SearchQuest
-- Scans for all quests with a specified name
-- Adds map nodes for each objective and involved unit
-- Returns its map table
function pfDatabase:SearchQuest(quest, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(quest, "quests", partial)) do
    maps = pfDatabase:SearchQuestID(id, meta, maps)
  end

  return maps
end

-- QuestFilter title/id hide rules. keys = the two legacy config aliases (either
-- enables the filter). match = substrings (OR); exact = exact-title set; skip = a
-- substring that rescues the quest from being hidden; idrange = numeric id range.
-- Patterns are plain substrings (no Lua magic chars), so strfind is a literal find.
local QUEST_HIDE_FILTERS = {
  { keys = { "epochHidePvPQuests", "hidepvpquests" },
    match = { "Warsong", "Arathi", "Alterac", "Battleground", "Call to Skirmish" },
    skip = "Alteraci Shilling" },
  { keys = { "epochHideCommissionQuests", "hidecommission" },
    match = { "Commission for" } },
  { keys = { "epochHideCoinQuests", "hidecoinquests" },
    idrange = { 26127, 26166 } },
  { keys = { "epochHideDonationQuests", "hidedonationquests" },
    match = { "A Donation of Wool", "A Donation of Silk", "A Donation of Mageweave",
              "A Donation of Runecloth", "Additional Runecloth" } },
  { keys = { "epochHideChickenQuests", "hidechickenquests" },
    match = { "CLUCK!" } },
  { keys = { "epochHideFelwoodFlowers", "hidefelwoodflowers" },
    exact = { ["Corrupted Windblossom"] = true, ["Corrupted Whipper Root"] = true,
              ["Corrupted Songflower"] = true, ["Corrupted Night Dragon"] = true } },
}

function pfDatabase:QuestFilter(id, plevel, pclass, prace)
  -- fast reject: race, class, and missing loc name are session-constants,
  -- pre-computed in BuildStaticRejectSet to avoid repeating bit ops per call
  if pfDatabase.staticRejectSet[id] then
    return
  end

  -- hide active quest
  if pfQuest.questlog[id] then
    return
  end

  -- hide completed quests
  if pfQuest_history[id] then
    return
  end

  -- hide missing pre-quests
  if quests[id]["pre"] then
    -- check all pre-quests for one to be completed
    local one_complete = nil
    for _, prequest in pairs(quests[id]["pre"]) do
      if pfQuest_history[prequest] then
        one_complete = true
        break
      end
    end

    -- hide if none of the pre-quests has been completed
    if not one_complete then
      return
    end
  end

  -- Reforged: richer availability from the WotLK relations overlay (quests-relations335,
  -- sourced from AzerothCore Questie). pfQuest's `pre` above only models "ANY one prereq
  -- completed", so it kept showing quests you're actually locked out of. All checks below
  -- read only the quest log / completed history, which pfQuest already tracks -- no new API.
  local rel = qrel[id]
  if rel then
    -- exclusiveTo: taking/finishing a mutually-exclusive quest removes this one
    if rel.excl then
      for _, ex in ipairs(rel.excl) do
        if pfQuest.questlog[ex] or pfQuest_history[ex] then return end
      end
    end
    -- nextQuestInChain: if the later chain link is in the log or done, this one is behind you
    if rel.chain and (pfQuest.questlog[rel.chain] or pfQuest_history[rel.chain]) then
      return
    end
    -- preQuestGroup: EVERY quest in the group must be complete (stricter than `pre`'s ANY)
    if rel.prg then
      for _, pq in ipairs(rel.prg) do
        if not pfQuest_history[pq] then return end
      end
    end
  end

  -- hide non-available quests for your race (redundant when staticRejectSet is warm,
  -- retained as fallback for the brief window before locale detection completes)
  if quests[id]["race"] and not (bit.band(quests[id]["race"], prace) == prace) then
    return
  end

  -- hide non-available quests for your class
  if pclass and quests[id]["class"] and not (bit.band(quests[id]["class"], pclass) == pclass) then
    return
  end

  -- hide non-available quests for your profession (uses cache when inside SearchQuests)
  if quests[id]["skill"] then
    local skillRank = pfDatabase:GetPlayerSkillCached(quests[id]["skill"])
    if not skillRank or (quests[id]["skillmin"] and skillRank < quests[id]["skillmin"]) then
      return
    end
  end

  -- hide lowlevel quests
  if quests[id]["lvl"] and quests[id]["lvl"] > 0 and quests[id]["lvl"] < plevel - 4 and pfQuest_config["showlowlevel"] == "0" then
    return
  end

  -- hide highlevel quests (or show those that are 3 levels above)
  if quests[id]["min"] and quests[id]["min"] > plevel + (pfQuest_config["showhighlevel"] == "1" and 3 or 0) then
    return
  end

  -- hide event quests
  if quests[id]["event"] and pfQuest_config["showfestival"] == "0" then
    return
  end

  local questLoc = pfDB["quests"]["loc"] or pfDB["quests"]["enUS"]
  local title = questLoc and questLoc[id] and questLoc[id].T

  -- hide PvP quests
  -- Data-driven title/quest hide filters. Each entry is active when any of its
  -- config keys is "1"; it hides the quest when the title matches. Six blocks
  -- used to be copy-pasted here; adding a filter is now one table entry.
  for _, f in ipairs(QUEST_HIDE_FILTERS) do
    if (pfQuest_config[f.keys[1]] == "1" or pfQuest_config[f.keys[2]] == "1") then
      if f.idrange then
        if id >= f.idrange[1] and id <= f.idrange[2] then return end
      elseif title then
        local hit
        if f.exact then
          hit = f.exact[title]
        else
          for _, pat in ipairs(f.match) do
            if strfind(title, pat) then hit = true break end
          end
        end
        if hit then
          -- a skip pattern (e.g. "Alteraci Shilling") rescues the quest
          if not (f.skip and strfind(title, f.skip)) then
            return
          end
        end
      end
    end
  end

  return true
end

-- SearchQuests skill cache: built once per SearchQuests call, used by QuestFilter
-- via pfDatabase:GetPlayerSkillCached(). Avoids scanning all skill lines per quest.
pfDatabase.skillcache = {}
function pfDatabase:BuildSkillCache()
  for k in pairs(self.skillcache) do
    self.skillcache[k] = nil
  end
  for i = 0, GetNumSkillLines() do
    local skillName, _, _, skillRank = GetSkillLineInfo(i)
    if skillName then
      self.skillcache[skillName] = skillRank
    end
  end
end

function pfDatabase:GetPlayerSkillCached(skill)
  if not professions[skill] then
    return false
  end
  local rank = self.skillcache[professions[skill]]
  return rank or false
end

-- SearchQuests incremental node cache.
-- Tracks which quest IDs passed QuestFilter on the last run. On subsequent
-- calls only the delta (quests entering or leaving the passing set) is
-- processed, so SearchMobID/SearchObjectID are skipped for quests whose
-- questgiver nodes already exist. Must be cleared whenever pfMap.nodes
-- ["PFQUEST"] is wiped (e.g. ResetAll).
-- (Initialised at line ~435 alongside nameIndex so BuildNameIndex can clear it.)

-- SearchQuests
-- Scans for available quests and adds/removes questgiver map nodes.
-- On the first call processes all quests; on subsequent calls only the
-- delta between the previous passing set and the current one is touched.
function pfDatabase:SearchQuests(meta, maps)
  local maps = maps or {}
  local meta = meta or {}

  local plevel = UnitLevel("player")
  local pfaction = UnitFactionGroup("player")
  if pfaction == "Horde" then
    pfaction = "H"
  elseif pfaction == "Alliance" then
    pfaction = "A"
  else
    pfaction = "GM"
  end

  local _, race = UnitRace("player")
  local prace = pfDatabase:GetBitByRace(race)
  local _, class = UnitClass("player")
  local pclass = pfDatabase:GetBitByClass(class)

  -- build skill cache once for this scan (used by QuestFilter / GetPlayerSkillCached)
  pfDatabase:BuildSkillCache()

  -- Reforged perf: the per-quest / per-node timers below are debug-only
  -- instrumentation. Gate them so a normal (non-debug) SearchQuests does not pay
  -- ~2x GetTime() for every quest in the DB on every questlog change.
  local debug = pfQuest_config and pfQuest_config.debug
  local t_filter, t_nodes, t_start = 0, 0, GetTime()

  -- Phase 1: build the full set of quests that currently pass the filter.
  -- This loop is unavoidable but is the only O(all_quests) work we do.
  -- Static rejects (wrong race/class, missing name) are skipped before
  -- calling QuestFilter to avoid the function call overhead entirely.
  local currentSet = {}
  local staticReject = self.staticRejectSet
  for id in pairs(quests) do
    if not staticReject[id] then
      local tf0 = debug and GetTime()
      local pass = pfDatabase:QuestFilter(id, plevel, pclass, prace)
      if debug then t_filter = t_filter + (GetTime() - tf0) end
      if pass then
        currentSet[id] = true
      end
    end
  end

  -- Phase 2: remove nodes for quests that left the passing set.
  -- Skip quests that are now active: their nodes were just refreshed by
  -- SearchQuestID during queue processing and must not be wiped here.
  local t_rm0 = debug and GetTime()
  local removed = 0
  for id in pairs(self.lastQuestGiversSet) do
    if not currentSet[id] and not (pfQuest and pfQuest.questlog and pfQuest.questlog[id]) then
      local title = (pfDB.quests.loc[id] and pfDB.quests.loc[id].T) or UNKNOWN
      pfMap:DeleteNode("PFQUEST", title)
      removed = removed + 1
    end
  end
  local t_rm = debug and (GetTime() - t_rm0) or 0

  -- Phase 3: add nodes only for quests newly entering the passing set.
  -- Quests already in lastQuestGiversSet are skipped — their nodes exist.
  for id in pairs(currentSet) do
    if not self.lastQuestGiversSet[id] then
      -- set metadata
      local qtitle = (pfDB.quests.loc[id] and pfDB.quests.loc[id].T) or UNKNOWN
      meta["quest"] = qtitle
      meta["title"] = qtitle
      meta["questid"] = id
      meta["texture"] = pfQuestConfig.path .. "\\img\\available_c"

      meta["spawn"] = nil
      meta["spawnid"] = nil
      meta["description"] = nil
      meta["level"] = nil
      meta["spawntype"] = nil
      meta["faction"] = nil
      meta["zone"] = nil
      meta["x"] = nil
      meta["y"] = nil
      meta["respawn"] = nil

      meta["qlvl"] = quests[id]["lvl"]
      meta["qmin"] = quests[id]["min"]

      meta["vertex"] = VERTEX_BLACK
      meta["layer"] = 3

      -- tint high level quests red
      if quests[id]["min"] and quests[id]["min"] > plevel then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_RED
        meta["layer"] = 2
      end

      -- tint low level quests grey
      if quests[id]["lvl"] and quests[id]["lvl"] > 0 and quests[id]["lvl"] + 10 < plevel then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_WHITE
        meta["layer"] = 2
      end

      -- tint event quests as blue
      if quests[id]["event"] then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_BLUE
        meta["layer"] = 2
      end

      -- add questgiver nodes
      if quests[id]["start"] then
        -- units
        if quests[id]["start"]["U"] then
          meta["QTYPE"] = "NPC_START"
          for _, unit in pairs(quests[id]["start"]["U"]) do
            if units[unit] and strfind(units[unit]["fac"] or pfaction, pfaction) then
              local tn0 = debug and GetTime()
              maps = pfDatabase:SearchMobID(unit, meta, maps)
              if debug then t_nodes = t_nodes + (GetTime() - tn0) end
            end
          end
        end

        -- objects
        if quests[id]["start"]["O"] then
          meta["QTYPE"] = "OBJECT_START"
          for _, object in pairs(quests[id]["start"]["O"]) do
            if objects[object] and strfind(objects[object]["fac"] or pfaction, pfaction) then
              local tn0 = debug and GetTime()
              maps = pfDatabase:SearchObjectID(object, meta, maps)
              if debug then t_nodes = t_nodes + (GetTime() - tn0) end
            end
          end
        end

        -- items
        if quests[id]["start"]["I"] and pfQuest_config["epochHideItemDrops"] ~= "1" then
          maps = pfDatabase:SearchItemQuestStarters(id, quests[id]["start"]["I"], meta, maps)
        end
      end
    end
  end

  -- Update lastQuestGiversSet to reflect the current passing set.
  -- Reuse the table in-place to avoid allocation.
  for id in pairs(self.lastQuestGiversSet) do
    self.lastQuestGiversSet[id] = nil
  end
  for id in pairs(currentSet) do
    self.lastQuestGiversSet[id] = true
  end

  if debug then
    pfQuest:Debug(
      format(
        "|cffff3333TIMER SearchQuests total=%.4fs  filter=%.4fs  remove=%d(%.4fs)  nodes=%.4fs",
        GetTime() - t_start,
        t_filter,
        removed,
        t_rm,
        t_nodes
      )
    )
  end
end

-- AddCustomIcon
-- Helper function to add custom tracking node icons
--   id: negative for objects, positive for units
--   img: path to the image that is appended to root
--   root: optional, default: "Interface\\AddOns\\pfQuest"
function pfDatabase:AddCustomIcon(id, img, root)
  if not id or not img then
    return
  end

  root = root and root .. "\\" or pfQuestConfig.path .. "\\"

  local object = pfDB["objects"]["loc"][math.abs(id)]
  local unit = pfDB["units"]["loc"][math.abs(id)]

  if id < 0 and object then
    pfDatabase.icons[object] = root .. img
  elseif id > 0 and unit then
    pfDatabase.icons[unit] = root .. img
  end
end

function pfDatabase:FormatQuestText(questText)
  -- Reforged: nil-safe. The converted WotLK overlay quests carry no quest
  -- DESCRIPTION text (loc["D"] is nil); an unguarded gsub(nil) here threw in
  -- GetQuestIDs' scoring loop and KILLED the whole quest OnUpdate pass --
  -- after a node delete the re-add never ran, so quest pins vanished on the
  -- next kill/loot until a settings change forced a full rebuild (QA:
  -- Battle of Hillsbrad + Souvenirs of Death dots gone mid-progress).
  if not questText then return "" end
  questText = string.gsub(questText, "$[Nn]", UnitName("player"))
  questText = string.gsub(questText, "$[Cc]", strlower(UnitClass("player")))
  questText = string.gsub(questText, "$[Rr]", strlower(UnitRace("player")))
  questText = string.gsub(questText, "$[Bb]", "\n")
  -- UnitSex("player") returns 2 for male and 3 for female
  -- that's why there is an unused capture group around the $[Gg]
  return string.gsub(questText, "($[Gg])([^:]+):([^;]+);", "%" .. UnitSex("player"))
end

-- GetQuestIDs
-- Try to guess the quest ID based on the questlog ID
-- Returns possible quest IDs
function pfDatabase:GetQuestIDs(qid)
  if GetQuestLink then
    local questLink = GetQuestLink(qid)
    if questLink then
      local _, _, id = strfind(questLink, "|c.*|Hquest:([%d]+):([-]?[%d]+)|h%[(.*)%]|h|r")
      if id then
        return { [1] = tonumber(id) }
      end
    end
  end

  local oldID = GetQuestLogSelection()
  SelectQuestLogEntry(qid)
  local text, objective = GetQuestLogQuestText()
  local title, level, _, header = compat.GetQuestLogTitle(qid)
  SelectQuestLogEntry(oldID)

  if header or not title then
    return
  end
  -- shortcut: keys embed full quest text; cap or hash them if save size ever becomes a complaint
  local identifier = title .. ":" .. (level or "") .. ":" .. (objective or "") .. ":" .. (text or "")

  -- always make sure the quest-cache exists
  pfQuest_questcache = pfQuest_questcache or {}

  if pfQuest_questcache[identifier] then
    return pfQuest_questcache[identifier]
  end

  local _, race = UnitRace("player")
  local prace = pfDatabase:GetBitByRace(race)
  local _, class = UnitClass("player")
  local pclass = pfDatabase:GetBitByClass(class)

  local best = 0
  local results = {}

  local candidate_ids = pfDatabase.nameIndex["quests"] and pfDatabase.nameIndex["quests"][title]
  local tcount = candidate_ids and #candidate_ids or 0

  -- no title was found, run levenshtein on titles
  if tcount == 0 and title then
    local tlen = string.len(title)
    local tscore, tbest, ttitle = nil, math.min(tlen / 2, 5), nil
    for id, data in pairs(pfDB["quests"]["loc"]) do
      if quests[id] and data.T then
        if math.abs(string.len(data.T) - tlen) < tbest then
          tscore = lev(data.T, title, tbest)
          if tscore < tbest then
            tbest = tscore
            ttitle = data.T
          end
        end
      end
    end

    if not ttitle then
      -- return early on unknown quests; never cached so repeat lookups re-scan
      -- (save file stays clean), whether or not locale-checks are still running
      return { title }
    else
      -- set title to best result
      title = ttitle
      candidate_ids = pfDatabase.nameIndex["quests"] and pfDatabase.nameIndex["quests"][title]
      tcount = candidate_ids and #candidate_ids or 0
    end
  end

  if candidate_ids then
    for _, id in ipairs(candidate_ids) do
      local data = pfDB["quests"]["loc"][id]
      local score = 0

      if quests[id] and data and data.T == title then
        -- low score for same name
        score = 1

        -- check level and set score
        if quests[id]["lvl"] == level then
          score = score + 8
        end

        -- check race and set score
        if quests[id]["race"] and (bit.band(quests[id]["race"], prace) == prace) then
          score = score + 8
        end

        -- check class and set score
        if pclass and quests[id]["class"] and (bit.band(quests[id]["class"], pclass) == pclass) then
          score = score + 8
        end

        -- if multiple quests share the same name, use levenshtein algorithm,
        -- to compare quest text distances in order to estimate the best quest id
        if tcount > 1 then
          -- check objective and calculate score
          if data["O"] and objective then
            score = score + max(24 - lev(pfDatabase:FormatQuestText(data["O"]), objective, 24), 0)
          end

          -- check description and calculate score
          if data["D"] and text then
            score = score + max(24 - lev(pfDatabase:FormatQuestText(data["D"]), text, 24), 0)
          end
        end

        if score > best then
          best = score
        end
        results[score] = results[score] or {}
        if score > 0 then
          table.insert(results[score], id)
        end
      end
    end
  end

  -- no-match: return empty without caching — repeats re-scan, save file stays clean
  if best == 0 or not results[best] then
    return {}
  end
  pfQuest_questcache[identifier] = results[best]
  return results[best]
end

local function LoadCustomData(always)
  -- table.getn doesn't work here :/
  local icount = 0
  for _, _ in pairs(pfQuest_server["items"]) do
    icount = icount + 1
  end

  if icount > 0 or always then
    for id, name in pairs(pfQuest_server["items"]) do
      pfDB["items"]["loc"][id] = name
    end
    DEFAULT_CHAT_FRAME:AddMessage(
      "|cff33ffccpf|cffffffffQuest: |cff33ffcc" .. icount .. "|cffffffff " .. "custom items loaded."
    )
  end
end

local pfServerScan = CreateFrame("Frame", "pfServerItemScan", UIParent)
pfServerScan:SetWidth(200)
pfServerScan:SetHeight(100)
pfServerScan:SetPoint("TOP", 0, 0)
pfServerScan:Hide()

pfServerScan.scanID = 1
pfServerScan.max = 100000
pfServerScan.perloop = 100

pfServerScan.header = pfServerScan:CreateFontString("Caption", "LOW", "GameFontWhite")
pfServerScan.header:SetFont(STANDARD_TEXT_FONT, 13, "OUTLINE")
pfServerScan.header:SetJustifyH("CENTER")
pfServerScan.header:SetPoint("CENTER", 0, 0)

pfServerScan:RegisterEvent("VARIABLES_LOADED")
pfServerScan:SetScript("OnEvent", function()
  pfQuest_server = pfQuest_server or {}
  pfQuest_server["items"] = pfQuest_server["items"] or {}
  LoadCustomData()
end)

pfServerScan:SetScript("OnHide", function()
  ItemRefTooltip:Show()
  LoadCustomData(true)
end)

pfServerScan:SetScript("OnShow", function()
  this.scanID = 1
  pfQuest_server["items"] = {}
  DEFAULT_CHAT_FRAME:AddMessage("|cff33ffccpf|cffffffffQuest: " .. "Server scan started...")
end)

local ignore, custom_id, custom_skip = {}
pfServerScan:SetScript("OnUpdate", function()
  if this.scanID >= this.max then
    this:Hide()
    return
  end

  -- scan X items per update
  for i = this.scanID, this.scanID + this.perloop do
    pfServerScan.header:SetText(
      "Scanning server for items..." .. " " .. string.format("%.1f", 100 * i / this.max) .. "%"
    )
    local link = "item:" .. i .. ":0:0:0"

    ItemRefTooltip:SetOwner(UIParent, "ANCHOR_PRESERVE")
    ItemRefTooltip:SetHyperlink(link)

    if ItemRefTooltipTextLeft1 and ItemRefTooltipTextLeft1:IsVisible() then
      local name = ItemRefTooltipTextLeft1:GetText()
      ItemRefTooltip:Hide()

      -- skip-wait for item retrieval
      if name == (RETRIEVING_ITEM_INFO or "") then
        if not ignore[i] then
          if custom_id == i and custom_skip >= 3 then
            -- ignore item and proceed
            ignore[i] = true
          elseif custom_id == i then
            -- try again up to 3 times
            custom_skip = custom_skip + 1
            return
          elseif custom_id ~= i then
            -- give it another try
            custom_id = i
            custom_skip = 0
            return
          end
        end
      end

      -- assign item to custom server table
      if not pfDB["items"]["loc"][i] and not ignore[i] then
        pfQuest_server["items"][i] = name
      end
    end
  end

  this.scanID = this.scanID + this.perloop
end)

function pfDatabase:ScanServer()
  pfServerScan:Show()
end

-- Pre-create frame and handler for QueryServer (avoid creating per call)
local queryFrame
local function OnQuestQueryComplete(self)
  self:UnregisterEvent("QUEST_QUERY_COMPLETE")

  -- Retrieve completed quests after the QUEST_QUERY_COMPLETE event
  local completedQuests = GetQuestsCompleted()

  if type(completedQuests) == "table" then
    -- Reforged: report the result in chat -- the query used to finish
    -- silently, leaving no way to tell it ran (QA report).
    local total, new = 0, 0
    for questID, _ in pairs(completedQuests) do
      total = total + 1
      local hkey = tonumber(questID) or questID
      if not pfQuest_history[hkey] then new = new + 1 end
      pfQuest_history[hkey] = { time(), UnitLevel("player") }
    end

    if pfJournal and pfJournal.MarkDirty then pfJournal:MarkDirty() end

    -- Auto-close mutually exclusive quests
    local closed = 0
    local quests = pfDB["quests"]["data"]
    for qID in pairs(pfQuest_history) do
      local qData = quests[qID]
      if qData and qData["close"] then
        for _, closedQuestID in ipairs(qData["close"]) do
          if not pfQuest_history[closedQuestID] then
            pfQuest_history[closedQuestID] = { time(), UnitLevel("player") }
            closed = closed + 1
          end
        end
      end
    end

    -- Reset all quest markers after processing completed quests
    pfQuest:ResetAll()

    local extraMsg = closed > 0 and string.format(" (%d mutually exclusive auto-closed)", closed) or ""
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
      "|cff33ffccpf|cffffffffQuest|cff33ffcc:|r server query complete -- %d quests flagged as completed (%d new)%s.",
      total, new, extraMsg))
  elseif completedQuests == nil then
    print("Error: GetQuestsCompleted() returned nil.")
  else
    print("Error: GetQuestsCompleted() did not return a valid table. Value: ", completedQuests)
  end
end

function pfDatabase:QueryServer()
  -- break here on incompatible versions
  if not QueryQuestsCompleted then
    DEFAULT_CHAT_FRAME:AddMessage("|cff33ffccpf|cffffffffQuest: Option is not available on your server.")
    return
  end

  -- Reuse frame instead of creating new one each call
  if not queryFrame then
    queryFrame = CreateFrame("Frame")
    queryFrame:SetScript("OnEvent", OnQuestQueryComplete)
  end

  queryFrame:RegisterEvent("QUEST_QUERY_COMPLETE")
  QueryQuestsCompleted()
end
