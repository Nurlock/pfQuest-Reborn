-- pfQuest-Reborn database server integration: custom/legacy item handling,
-- server item scan, completed-quest query, and quest-ID guessing from the
-- quest log. Split out of database.lua to keep the core focused.

local pairs = pairs
local ipairs = ipairs
local type = type
local tonumber = tonumber
local max = math.max
local strfind = strfind or string.find
local strlower = strlower or string.lower
local compat = pfQuestCompat

-- session-only memo for GetQuestIDs, keyed by quest-log slot. Without
-- GetQuestLink (1.12) the slow path flips log selection and fetches full
-- quest text per quest; the 1s questlog poll would run that for every quest
-- every tick. Validated by title/level/objective-count, so any
-- accept/turn-in/abandon (which shifts slots) re-resolves. Session-only, never
-- persisted: weak guesses are safe here (slot-validated, flushed on data
-- changes) where the save file must stay clean.
local qlogMemo = {}

-- Drops the GetQuestIDs session memo. Called when quest resolvability can
-- change (BuildNameIndex: locale data arriving); guarded at call sites
-- because database.lua also runs before this file is loaded.
pfDatabase.FlushQuestIDMemo = function()
  for k in pairs(qlogMemo) do qlogMemo[k] = nil end
end

local lev = pfDatabase._util.lev

-- data tables read at call time (populated by pfDatabase.Reload)
local function quests() return pfDatabase._d and pfDatabase._d.quests end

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

-- Find the database quest ID for a quest-log entry. The log only gives the
-- quest-log index, so this scores database quests by title, level, race, class,
-- and (for shared names) quest text, and returns the best match.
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

  -- cheap slot validation first: one title C-call instead of the
  -- selection-flip + full-text fetch below (the 1.12 periodic hitch).
  local title, level, _, header = compat.GetQuestLogTitle(qid)
  if header or not title then
    qlogMemo[qid] = nil
    return
  end
  local numObjectives = GetNumQuestLeaderBoards and GetNumQuestLeaderBoards(qid) or 0
  local memo = qlogMemo[qid]
  if memo and memo.title == title and memo.level == level
    and memo.numObjectives == numObjectives then
    return memo.result
  end

  local oldID = GetQuestLogSelection()
  SelectQuestLogEntry(qid)
  local text, objective = GetQuestLogQuestText()
  SelectQuestLogEntry(oldID)

  -- cache key: full quest text makes it unique; shorten it if the save file ever bloats
  local identifier = title .. ":" .. (level or "") .. ":" .. (objective or "") .. ":" .. (text or "")

  -- always make sure the quest-cache exists
  pfQuest_questcache = pfQuest_questcache or {}

  if pfQuest_questcache[identifier] then
    qlogMemo[qid] = { title = title, level = level,
      numObjectives = numObjectives, result = pfQuest_questcache[identifier] }
    return pfQuest_questcache[identifier]
  end

  local _, race = UnitRace("player")
  local prace = pfDatabase:GetBitByRace(race)
  local _, class = UnitClass("player")
  local pclass = pfDatabase:GetBitByClass(class)

  local qd = quests()
  local best = 0
  local results = {}

  local candidate_ids = pfDatabase.nameIndex["quests"] and pfDatabase.nameIndex["quests"][title]
  local tcount = candidate_ids and #candidate_ids or 0

  -- no title was found, run levenshtein on titles
  if tcount == 0 and title then
    local tlen = string.len(title)
    local tscore, tbest, ttitle = nil, math.min(tlen / 2, 5), nil
    for id, data in pairs(pfDB["quests"]["loc"]) do
      if qd[id] and data.T then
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
      -- unknown quest: session-memo only, never the save file, so repeat
      -- polls skip the full-DB levenshtein but the next BuildNameIndex
      -- (locale data arriving) flushes the memo and retries the lookup.
      local res = { title }
      qlogMemo[qid] = { title = title, level = level,
        numObjectives = numObjectives, result = res }
      return res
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

      if qd[id] and data and data.T == title then
        -- low score for same name
        score = 1

        -- check level and set score
        if qd[id]["lvl"] == level then
          score = score + 8
        end

        -- check race and set score
        if qd[id]["race"] and (bit.band(qd[id]["race"], prace) == prace) then
          score = score + 8
        end

        -- check class and set score
        if pclass and qd[id]["class"] and (bit.band(qd[id]["class"], pclass) == pclass) then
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

  -- nothing matched: return empty and do NOT cache, so the next lookup retries.
  -- weak guesses (bare name match, score < 9) are not cached either: a wrong
  -- early guess would otherwise stick forever (save file poison).
  if best == 0 or not results[best] then
    return {}
  end
  if best >= 9 then pfQuest_questcache[identifier] = results[best] end
  qlogMemo[qid] = { title = title, level = level,
    numObjectives = numObjectives, result = results[best] }
  return results[best]
end

local function LoadCustomData(always)
  -- count the server items by hand: the table is keyed by item id, so table.getn
  -- (which only counts 1..n lists) would always return 0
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
    local allquests = pfDB["quests"]["data"]
    for qID in pairs(pfQuest_history) do
      local qData = allquests[qID]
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
