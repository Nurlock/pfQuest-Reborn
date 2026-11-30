-- compat: one codebase works on Vanilla, TBC and WotLK clients (picks API per client)
local compat = pfQuestCompat

-- Performance: cache frequently-used globals
local pairs, ipairs, next = pairs, ipairs, next
local strfind, strlower = strfind or string.find, strlower or string.lower
local insert = table.insert
local tostring, tonumber, type = tostring, tonumber, type
local GetTime = GetTime
local UnitLevel, UnitRace, UnitClass = UnitLevel, UnitRace, UnitClass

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
  -- locale swap reassigns .loc tables: _d holds .data refs (stable) except
  -- professions, which is a loc table. Refresh it so GetPlayerSkill
  -- never reads a stale locale after a fallback swap.
  if pfDatabase._d then pfDatabase._d.professions = pfDB["professions"]["loc"] or pfDB["professions"]["enUS"] or {} end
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
  -- one item can feed several quests: keep a set, never overwrite
  local set = self.itemlist.registry[item]
  if not set then set = {} self.itemlist.registry[item] = set end
  set[qid] = true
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
  for item, qids in pairs(this.registry) do
    for qid in pairs(qids) do
      if not pfQuest.questlog[qid] then qids[qid] = nil end
    end
    if not next(qids) then this.registry[item] = nil end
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
      for qid in pairs(this.registry[item]) do pfQuest:DropQuestEntry(qid) end
    end
  end

  -- find removed items
  for item in pairs(previous) do
    if not this.db[item] and this.registry[item] then
      for qid in pairs(this.registry[item]) do pfQuest:DropQuestEntry(qid) end
    end
  end

  this:Hide()
end)

-- check for unlocalized servers and fallback to enUS databases when the server
-- returns item names that are different to the database ones. (check via. Hearthstone)
CreateFrame("Frame", "pfQuestLocaleCheck", UIParent):SetScript("OnUpdate", function()
  -- throttle to ten checks per second
  local now = GetTime()
  if (this.tick or 0) > now then
    return
  end
  this.tick = now + 0.1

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

  -- Shared data-access mirror so split modules can read the same tables the
  -- local aliases above point at, without duplicating the upvalue coupling.
  pfDatabase._d = {
    items = items, units = units, objects = objects, quests = quests,
    zones = zones, refloot = refloot, itemreq = itemreq,
    areatrigger = areatrigger, professions = professions, qrel = qrel,
  }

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

  -- quest resolvability just changed (locale data arriving): drop the
  -- GetQuestIDs session memo so unknown/weak slots re-resolve. Guarded:
  -- this also runs at load, before database-server.lua defines the flusher.
  if self.FlushQuestIDMemo then self:FlushQuestIDMemo() end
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

  -- Race/class may be unknown before PLAYER_ENTERING_WORLD. The missing-loc
  -- check does not depend on them, so it always runs; BuildNameIndex runs
  -- again from the locale-detection OnUpdate after login, filling the rest.
  local _, race = UnitRace("player")
  local _, class = UnitClass("player")
  local prace = race and pfDatabase:GetBitByRace(race)
  local pclass = class and pfDatabase:GetBitByClass(class)

  for id in pairs(quests) do
    local data = quests[id]
    local locale = pfDB.quests.loc[id]
    if not locale or not locale.T then
      reject[id] = true
    elseif prace and data.race and bit.band(data.race, prace) ~= prace then
      reject[id] = true
    elseif pclass and data.class and bit.band(data.class, pclass) ~= pclass then
      reject[id] = true
    end
  end
end

pfDatabase:BuildNameIndex()

-- ShowExtendedTooltip
-- Draws quest informations into a tooltip
-- module-level: rebuilt per tooltip call before, but the mapping never changes
local QUEST_START_DATABASES = { U = "units", O = "objects", I = "items" }
local QUEST_END_DATABASES = { U = "units", O = "objects" }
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
      for key, db in pairs(QUEST_START_DATABASES) do
        if data["start"][key] then
          local entries = {}
          for _, sid in pairs(data["start"][key]) do
            insert(entries, pfDB[db]["loc"][sid] or UNKNOWN)
          end

          tooltip:AddDoubleLine("Quest Start" .. ":", table.concat(entries, ", "), 1, 1, 1, 1, 1, 0.8)
        end
      end
    end

    -- quest end
    if data["end"] then
      for key, db in pairs(QUEST_END_DATABASES) do
        if data["end"][key] then
          local entries = {}
          for _, sid in ipairs(data["end"][key]) do
            insert(entries, pfDB[db]["loc"][sid] or UNKNOWN)
          end

          tooltip:AddDoubleLine("Quest End" .. ":", table.concat(entries, ", "), 1, 1, 1, 1, 1, 0.8)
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

-- Single door to pfDB for feature code: nothing outside database-*.lua reads
-- it directly. Every accessor returns nil when the DB is not loaded. Loc
-- entries are strings, except quests (tables, name in .T). Returned tables
-- are live: callers must read, never write through them.
local function dbt(db) return pfDB and pfDB[db] end
local function locTbl(db) local t = dbt(db) return t and (t.loc or t.enUS) end
function pfDatabase:GetLocName(db, id)
  local e = locTbl(db)
  e = e and e[id]
  if type(e) == "table" then return e.T end
  return e
end
function pfDatabase:GetDataTable(db) local t = dbt(db) return t and t.data end
function pfDatabase:GetLocTable(db) return locTbl(db) end
function pfDatabase:GetData(db, id) local d = self:GetDataTable(db) return d and d[id] end
function pfDatabase:GetLocaleEntry(db, lang, id) local t = dbt(db) local l = t and lang and t[lang] return l and l[id] end
function pfDatabase:GetLocales() return pfDB and pfDB.locales end
function pfDatabase:GetMinimapSizes() return pfDB and pfDB.minimap end
function pfDatabase:GetMetaLists() return pfDB and pfDB.meta end
function pfDatabase:IsRankedUnit(id) local d = self:GetData("units", id) return d and d.rnk end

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

