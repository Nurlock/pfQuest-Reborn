-- Map-node builders: given an entity ID (mob, object, item, zone, trigger), add
-- its spawn points to the map and return which zones got nodes. Also scans the
-- meta tracking lists (vendors, trainers, ...). Split out of database.lua.
-- Data tables are read at call time through pfDatabase._d (filled by Reload).

local pairs = pairs
local unpack = unpack or table.unpack
local UNKNOWN = UNKNOWN

local VERTEX = pfDatabase._util.VERTEX
local VERTEX_RED, VERTEX_WHITE, VERTEX_BLUE = VERTEX.RED, VERTEX.WHITE, VERTEX.BLUE

-- Clear the per-node display fields that leak across node builders. The node
-- builders share ONE meta table, so a field left set by a previous builder would
-- label the next node with it. Only faction is reset here: droprate/sellcount/
-- texture are set by the item/vendor parent immediately before calling a
-- sub-builder (SearchItemID -> SearchMobID/SearchObjectID), so resetting them
-- here would clobber that context. Those parents clean up on exit instead.
local function ResetMeta(meta)
  meta["faction"] = nil
end

-- Clear the item-context fields an item/vendor builder sets, so they do not
-- leak into a later, unrelated node built from the same shared meta.
local function ResetItemMeta(meta)
  meta["item"] = nil
  meta["itemid"] = nil
  meta["droprate"] = nil
  meta["sellcount"] = nil
  meta["texture"] = nil
end

-- Shared prologue for SearchMobID / SearchObjectID: one meta setup for both
-- entity kinds, so a fix here can never miss one side. Level differs per kind
-- (mob level vs object skill caption) and is passed in by the caller.
local function InitSpawnMeta(db, id, meta, spawntype, level)
  meta = meta or {}
  ResetMeta(meta)
  local passed_title = meta["title"]
  meta["spawn"] = pfDatabase:GetLocName(db, id)
  meta["spawnid"] = id
  meta["title"] = passed_title or meta["quest"] or meta["item"] or meta["spawn"]
  meta["level"] = level
  meta["spawntype"] = spawntype
  -- always assign, nil included: builders share ONE meta table across entities,
  -- so a previous unit's faction must never leak onto the next node
  meta["faction"] = pfDatabase._d[db][id]["fac"]
  -- description only depends on the fields above; AddNode skips its own build
  meta["description"] = pfDatabase:BuildQuestDescription(meta)
  return meta, passed_title
end

function pfDatabase:SearchAreaTriggerID(id, meta, maps, prio)
  if not pfDatabase._d.areatrigger[id] or not pfDatabase._d.areatrigger[id]["coords"] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1
  meta = meta or {}
  ResetMeta(meta)

  local passed_title = meta["title"]
  meta["spawn"] = "Exploration Mark"
  meta["spawnid"] = id
  ResetItemMeta(meta) -- independent builder: never inherit item context
  meta["title"] = passed_title or meta["quest"] or meta["spawn"]
  meta["level"] = "N/A"
  meta["spawntype"] = "Trigger"
  meta["respawn"] = "N/A"
  meta["description"] = pfDatabase:BuildQuestDescription(meta)

  for _, data in pairs(pfDatabase._d.areatrigger[id]["coords"]) do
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
-- Coord tables are packed arrays (no holes): table.getn counts every spawn.
local function WalkCoords(coords, meta, maps, prio)
  for _, data in pairs(coords) do
    local x, y, zone, respawn = unpack(data)
    if zone and zone > 0 then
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
  if not pfDatabase._d.units[id] or not pfDatabase._d.units[id]["coords"] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1
  local meta, passed_title = InitSpawnMeta("units", id, meta, "Unit", pfDatabase._d.units[id]["lvl"] or UNKNOWN)

  WalkCoords(pfDatabase._d.units[id]["coords"], meta, maps, prio)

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
-- Note: plain "UNUSED" already covers "[UNUSED]"/"<UNUSED>" and plain "TEST"
-- covers "[TEST]"/"<TEST>" (plain substring find). Re-run the DB check when
-- the database changes.
local invalidnames = { "%[DND%]", "%(DND%)", "UNUSED",
                       "%[PH%]", "%[Not used%]", "TEST", "Only GM can see" }
local function IsInvalidPOIName(name)
  if type(name) ~= "string" then return nil end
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

  meta = meta or {}

  -- convert track name aliases
  local track = alias[query.name] or query.name

  if pfDB["meta"] and pfDB["meta"][track] then
    -- check which faction should be searched
    local playerFaction = UnitFactionGroup("player")
    local faction = query.faction and string.lower(query.faction)
      or (playerFaction and string.lower(playerFaction))
    faction = faction == "horde" and "H" or faction == "alliance" and "A" or ""

    -- iterate over all tracking entries
    for entry, value in pairs(pfDB["meta"][track]) do
      if skill[track] and tonumber(query.min) and tonumber(value) < tonumber(query.min) then
        -- required skill is lower than the queried one
      elseif skill[track] and tonumber(query.max) and tonumber(value) > tonumber(query.max) then
        -- required skill is lower than the queried one
      -- empty faction (unknown player faction) matches everything on purpose:
      -- a peer/quest walk with no faction context still shows both sides
      elseif not skill[track] and faction ~= "" and not string.find(value, faction) then
        -- faction is different from the queried one
      else
        local object = pfDB["objects"]["loc"][math.abs(entry)]
        local unit = pfDB["units"]["loc"][entry]

        -- skip internal/invalid entries (see IsInvalidPOIName above)
        if not IsInvalidPOIName(entry < 0 and object or unit) then
          local prev_icon, prev_tracking = meta.icon, meta.tracking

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
          meta.tracking = prev_tracking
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
    if pfDatabase._d.units[id] and pfDatabase._d.units[id]["coords"] then
      maps = pfDatabase:SearchMobID(id, meta, maps)
    end
  end

  return maps
end

-- SearchZoneID
-- Scans for all zones with a specific ID
-- Add nodes to the center of that location
function pfDatabase:SearchZoneID(id, meta, maps, prio)
  if not pfDatabase._d.zones[id] then
    return maps
  end

  local maps = maps or {}
  local prio = prio or 1

  local zone, _, _, x, y = unpack(pfDatabase._d.zones[id])

  if zone > 0 then
    maps[zone] = maps[zone] and maps[zone] + prio or prio

    meta = meta or {}
    ResetMeta(meta)
    ResetItemMeta(meta) -- independent builder: never inherit item context
    local passed_title = meta["title"]
    meta["spawn"] = pfDB.zones.loc[id] or (pfDB.zones.enUS and pfDB.zones.enUS[id]) or UNKNOWN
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
    if pfDatabase._d.zones[id] then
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
  if not pfDatabase._d.objects[id] or not pfDatabase._d.objects[id]["coords"] then
    return maps
  end

  local skill, caption = pfDatabase:SearchObjectSkill(id)
  local maps = maps or {}
  local prio = prio or 1
  local meta, passed_title = InitSpawnMeta("objects", id, meta, "Object", skill and string.format("%s [%s]", skill, caption) or nil)

  WalkCoords(pfDatabase._d.objects[id]["coords"], meta, maps, prio)

  meta["title"] = passed_title
  return maps
end

-- SearchObject
-- Scans for all objects with a specified name
-- Adds map nodes for each and returns its map table
function pfDatabase:SearchObject(obj, meta, partial)
  local maps = {}

  for id in pairs(pfDatabase:GetIDByName(obj, "objects", partial)) do
    if pfDatabase._d.objects[id] and pfDatabase._d.objects[id]["coords"] then
      maps = pfDatabase:SearchObjectID(id, meta, maps)
    end
  end

  return maps
end

-- Visit every drop source of an item, expanding refloot ("R") into its member
-- units ("U") and objects ("O"). Contract: fn(sourceId, kind, chance, isRef)
-- is called once per source; kind is "U" or "O"; chance is the direct drop
-- chance, or the parent refloot's chance for ref members (the member's own
-- chance is display-only); isRef marks refloot members. Vendors ("V") are
-- not included; SearchItemID/SearchVendor handle those separately. Pure
-- traversal: callers apply their own chance/allowedTypes filtering.
local function ForEachItemSource(itemId, fn)
  local it = pfDatabase._d.items[itemId]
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
  if it["R"] and pfDatabase._d.refloot then
    for ref, chance in pairs(it["R"]) do
      local rl = pfDatabase._d.refloot[ref]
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
  if not pfDatabase._d.items[id] then
    return maps
  end

  local maps = maps or {}
  local meta = meta or {}

  meta["itemid"] = id
  meta["item"] = pfDB.items.loc[id] or (pfDB.items.enUS and pfDB.items.enUS[id])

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
  if pfDatabase._d.items[id]["V"] and ((not allowedTypes) or allowedTypes["V"]) then
    for unit, chance in pairs(pfDatabase._d.items[id]["V"]) do
      meta["texture"] = pfQuestConfig.path .. "\\img\\icon_vendor"
      meta["droprate"] = nil
      meta["sellcount"] = chance
      maps = pfDatabase:SearchMobID(unit, meta, maps)
    end
  end

  ResetItemMeta(meta)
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
    meta["item"] = pfDB.items.loc[id] or (pfDB.items.enUS and pfDB.items.enUS[id])

    -- search vendor goods
    if pfDatabase._d.items[id] and pfDatabase._d.items[id]["V"] then
      for unit, chance in pairs(pfDatabase._d.items[id]["V"]) do
        meta["texture"] = pfQuestConfig.path .. "\\img\\icon_vendor"
        meta["droprate"] = nil
        meta["sellcount"] = chance
        maps = pfDatabase:SearchMobID(unit, meta, maps)
      end
    end
  end

  ResetItemMeta(meta)
  return maps
end

-- SearchItemQuestStarters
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

  -- total order on ids: numeric when both are, string compare otherwise.
  -- ids are numbers in practice, but a mixed key must never throw here
  local function idLess(a, b)
    if type(a) == "number" and type(b) == "number" then return a < b end
    return tostring(a) < tostring(b)
  end

  for _, item in pairs(itemIds) do
    if pfDatabase._d.items[item] then
      local drop_sources = {}
      local sources_with_levels = {}

      ForEachItemSource(item, function(sourceId, kind, chance)
        if kind == "U" then
          local unit_name = unitLoc and unitLoc[sourceId]
          if unit_name and not drop_sources[unit_name] then
            drop_sources[unit_name] = true
            local unit_level = pfDatabase._d.units[sourceId] and pfDatabase._d.units[sourceId]["lvl"] or "?"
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
      local best_count = -1

      ForEachItemSource(item, function(sourceId, kind)
        local ent = kind == "U" and pfDatabase._d.units[sourceId] or pfDatabase._d.objects[sourceId]
        if ent and ent["coords"] then
          local count = table.getn(ent["coords"]) -- packed array, no holes (DB invariant)
          -- prefer the most spawn points; break ties by lowest id so node
          -- placement is deterministic across sessions (pairs() order is not
          -- stable). Ignore sources with no coordinates.
          if count > 0 and (not best_source or count > best_count or (count == best_count and idLess(sourceId, best_source.id))) then
            best_count = count
            best_source = {type = kind == "U" and "unit" or "object", id = sourceId}
          end
        end
      end)

      if best_source then
        local coords_table = best_source.type == "unit" and pfDatabase._d.units[best_source.id]["coords"] or pfDatabase._d.objects[best_source.id]["coords"]
        local zones_coords = {}
        if coords_table then
          for _, data in pairs(coords_table) do
            local x, y, zone = unpack(data)
            -- lowest tuple wins per zone: pairs() order is not stable, so
            -- first-seen would place nodes differently across sessions
            local seen = zones_coords[zone]
            if zone and zone > 0 and (not seen or x < seen[1] or (x == seen[1] and y < seen[2])) then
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
          item_meta["qlvl"] = pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["lvl"]
          item_meta["qmin"] = pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["min"]

          if pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["min"] and pfDatabase._d.quests[id]["min"] > plevel then
            item_meta["vertex"] = VERTEX_RED
            item_meta["layer"] = 2
          elseif pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["lvl"] and pfDatabase._d.quests[id]["lvl"] > 0 and pfDatabase._d.quests[id]["lvl"] + 10 < plevel then
            item_meta["vertex"] = VERTEX_WHITE
            item_meta["layer"] = 2
          elseif pfDatabase._d.quests[id] and pfDatabase._d.quests[id]["event"] then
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
