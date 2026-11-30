-- Quest handling: reading quest-log progress, building map nodes for quest
-- givers (starters), turn-ins (enders) and objectives, filtering quests for this
-- character, and the SearchQuests driver that updates them step by step.
-- Split out of database.lua. Data tables are read at call time through
-- pfDatabase._d (filled in by pfDatabase.Reload).

local pairs = pairs
local ipairs = ipairs
local tonumber = tonumber
local strfind = strfind or string.find
local format = format or string.format
local compat = pfQuestCompat

local getcluster = pfDatabase._util.getcluster
local VERTEX = pfDatabase._util.VERTEX
local VERTEX_BLACK, VERTEX_RED, VERTEX_WHITE, VERTEX_BLUE = VERTEX.BLACK, VERTEX.RED, VERTEX.WHITE, VERTEX.BLUE

-- Scratch progress table, reused on every SearchQuestID call to avoid garbage.
-- U = units (mobs), O = objects, I = items. Values are DONE/PROG per id.
local parse_obj = { ["U"] = {}, ["O"] = {}, ["I"] = {} }
-- Required counts for item objectives (same reuse rule as parse_obj above).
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

-- Read quest-log (and party) objective progress into parse_obj/parse_need.
-- Returns true when the quest is proven complete so node building can be
-- skipped. The parsed "x/y" count beats the API done flag: some custom
-- servers set done on the FIRST kill (QA: 1/12 slain hid that mob's nodes
-- until relog), so the leaderboard text wins whenever it has numbers. The done
-- flag is only trusted when the leaderboard agrees with it (see below).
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

    if objectives and pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["obj"] then
      local q_obj = pfDatabase._d.quests[id]["obj"]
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
  if meta["partyDone"] and pfDatabase._d.quests[id]["obj"] then
    local q_obj = pfDatabase._d.quests[id]["obj"]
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
  if not pfDatabase._d.quests[id]["obj"] then return maps end
  local skip_objects
  local skip_creatures

  -- item requirements
  if pfDatabase._d.quests[id]["obj"]["IR"] then
    local requirement
    for _, item in pairs(pfDatabase._d.quests[id]["obj"]["IR"]) do
      if pfDatabase._d.itemreq[item] then
        requirement = pfDB["items"]["loc"][item] or UNKNOWN
        for object, spell in pairs(pfDatabase._d.itemreq[item]) do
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
  if pfDatabase._d.quests[id]["obj"]["U"] then
    meta.itemreq = nil
    for _, unit in pairs(pfDatabase._d.quests[id]["obj"]["U"]) do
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
  if pfDatabase._d.quests[id]["obj"]["O"] then
    meta.itemreq = nil
    for _, object in pairs(pfDatabase._d.quests[id]["obj"]["O"]) do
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
  if pfDatabase._d.quests[id]["obj"]["I"] then
    meta.itemreq = nil
    for _, item in pairs(pfDatabase._d.quests[id]["obj"]["I"]) do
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
  if pfDatabase._d.quests[id]["obj"]["A"] then
    for _, areatrigger in pairs(pfDatabase._d.quests[id]["obj"]["A"]) do
      meta["texture"] = nil
      meta["layer"] = 2
      meta["QTYPE"] = "AREATRIGGER_OBJECTIVE"
      maps = pfDatabase:SearchAreaTriggerID(areatrigger, meta, maps)
    end
  end

  -- zones
  if pfDatabase._d.quests[id]["obj"]["Z"] then
    for _, zone in pairs(pfDatabase._d.quests[id]["obj"]["Z"]) do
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
  if not pfDatabase._d.quests[id]["end"] or meta["addon"] == "PARTY" then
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
  if pfDatabase._d.quests[id]["end"]["U"] then
    for _, unit in pairs(pfDatabase._d.quests[id]["end"]["U"]) do
      meta["texture"] = ender_texture
      meta["QTYPE"] = "NPC_END"
      meta["ender"] = ender_pending or nil
      maps = pfDatabase:SearchMobID(unit, meta, maps, 0)
    end
  end
  if pfDatabase._d.quests[id]["end"]["O"] then
    for _, object in pairs(pfDatabase._d.quests[id]["end"]["O"]) do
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
  if not pfDatabase._d.quests[id]["start"] or meta["qlogid"] or meta["addon"] == "PARTY" then
    return maps
  end
  if pfDatabase._d.quests[id]["start"]["U"] then
    for _, unit in pairs(pfDatabase._d.quests[id]["start"]["U"]) do
      meta["QTYPE"] = "NPC_START"
      meta["layer"] = meta["layer"] or 4
      meta["texture"] = pfQuestConfig.path .. "\\img\\available_c"
      maps = pfDatabase:SearchMobID(unit, meta, maps, 0)
    end
  end
  if pfDatabase._d.quests[id]["start"]["O"] then
    for _, object in pairs(pfDatabase._d.quests[id]["start"]["O"]) do
      meta["QTYPE"] = "OBJECT_START"
      meta["texture"] = pfQuestConfig.path .. "\\img\\available_c"
      maps = pfDatabase:SearchObjectID(object, meta, maps, 0)
    end
  end
  if pfDatabase._d.quests[id]["start"]["I"] and pfQuest_config["epochHideItemDrops"] ~= "1" then
    maps = pfDatabase:SearchItemQuestStarters(id, pfDatabase._d.quests[id]["start"]["I"], meta, maps)
  end
  return maps
end

function pfDatabase:SearchQuestID(id, meta, maps)
  if not pfDatabase._d.quests[id] then
    return
  end
  local maps = maps or {}
  local meta = meta or {}

  meta["questid"] = id
  meta["quest"] = pfDB.quests.loc[id] and pfDB.quests.loc[id].T
  meta["title"] = meta["title"] or meta["quest"]
  meta["qlvl"] = pfDatabase._d.quests[id]["lvl"]
  meta["qmin"] = pfDatabase._d.quests[id]["min"]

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
  if pfDatabase._d.quests[id]["pre"] then
    -- check all pre-quests for one to be completed
    local one_complete = nil
    for _, prequest in pairs(pfDatabase._d.quests[id]["pre"]) do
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
  local rel = pfDatabase._d.qrel[id]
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
  if pfDatabase._d.quests[id]["race"] and not (bit.band(pfDatabase._d.quests[id]["race"], prace) == prace) then
    return
  end

  -- hide non-available quests for your class
  if pclass and pfDatabase._d.quests[id]["class"] and not (bit.band(pfDatabase._d.quests[id]["class"], pclass) == pclass) then
    return
  end

  -- hide non-available quests for your profession (uses cache when inside SearchQuests)
  if pfDatabase._d.quests[id]["skill"] then
    local skillRank = pfDatabase:GetPlayerSkillCached(pfDatabase._d.quests[id]["skill"])
    if not skillRank or (pfDatabase._d.quests[id]["skillmin"] and skillRank < pfDatabase._d.quests[id]["skillmin"]) then
      return
    end
  end

  -- hide lowlevel quests
  if pfDatabase._d.quests[id]["lvl"] and pfDatabase._d.quests[id]["lvl"] > 0 and pfDatabase._d.quests[id]["lvl"] < plevel - 4 and pfQuest_config["showlowlevel"] == "0" then
    return
  end

  -- hide highlevel quests (or show those that are 3 levels above)
  if pfDatabase._d.quests[id]["min"] and pfDatabase._d.quests[id]["min"] > plevel + (pfQuest_config["showhighlevel"] == "1" and 3 or 0) then
    return
  end

  -- hide event quests
  if pfDatabase._d.quests[id]["event"] and pfQuest_config["showfestival"] == "0" then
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
  if not pfDatabase._d.professions[skill] then
    return false
  end
  local rank = self.skillcache[pfDatabase._d.professions[skill]]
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
  for id in pairs(pfDatabase._d.quests) do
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

      meta["qlvl"] = pfDatabase._d.quests[id]["lvl"]
      meta["qmin"] = pfDatabase._d.quests[id]["min"]

      meta["vertex"] = VERTEX_BLACK
      meta["layer"] = 3

      -- tint high level quests red
      if pfDatabase._d.quests[id]["min"] and pfDatabase._d.quests[id]["min"] > plevel then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_RED
        meta["layer"] = 2
      end

      -- tint low level quests grey
      if pfDatabase._d.quests[id]["lvl"] and pfDatabase._d.quests[id]["lvl"] > 0 and pfDatabase._d.quests[id]["lvl"] + 10 < plevel then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_WHITE
        meta["layer"] = 2
      end

      -- tint event quests as blue
      if pfDatabase._d.quests[id]["event"] then
        meta["texture"] = pfQuestConfig.path .. "\\img\\available"
        meta["vertex"] = VERTEX_BLUE
        meta["layer"] = 2
      end

      -- add questgiver nodes
      if pfDatabase._d.quests[id]["start"] then
        -- units
        if pfDatabase._d.quests[id]["start"]["U"] then
          meta["QTYPE"] = "NPC_START"
          for _, unit in pairs(pfDatabase._d.quests[id]["start"]["U"]) do
            if pfDatabase._d.units[unit] and strfind(pfDatabase._d.units[unit]["fac"] or pfaction, pfaction) then
              local tn0 = debug and GetTime()
              maps = pfDatabase:SearchMobID(unit, meta, maps)
              if debug then t_nodes = t_nodes + (GetTime() - tn0) end
            end
          end
        end

        -- objects
        if pfDatabase._d.quests[id]["start"]["O"] then
          meta["QTYPE"] = "OBJECT_START"
          for _, object in pairs(pfDatabase._d.quests[id]["start"]["O"]) do
            if pfDatabase._d.objects[object] and strfind(pfDatabase._d.objects[object]["fac"] or pfaction, pfaction) then
              local tn0 = debug and GetTime()
              maps = pfDatabase:SearchObjectID(object, meta, maps)
              if debug then t_nodes = t_nodes + (GetTime() - tn0) end
            end
          end
        end

        -- items
        if pfDatabase._d.quests[id]["start"]["I"] and pfQuest_config["epochHideItemDrops"] ~= "1" then
          maps = pfDatabase:SearchItemQuestStarters(id, pfDatabase._d.quests[id]["start"]["I"], meta, maps)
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

