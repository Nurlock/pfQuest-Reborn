-- pfQuest Reborn: Objective Progress Chat Announcements
-- Announces individual quest objective updates to group chat with clickable item links

pfQuestAnnounce = {}

local objectiveState = {}

-- One scan per objective name, rebuilt when the log changes. UI_INFO_MESSAGE
-- fires per loot tick; two full log scans per tick does not scale in raids.
local objectiveCache = {}

local function ParseObjectiveLine(text)
  return string.match(text, "(.*):%s*([-%d]+)%s*/%s*([-%d]+)%s*$")
end

local function GetObjectiveQuestInfo(objectiveName)
  local numQuestLogEntries = GetNumQuestLogEntries and GetNumQuestLogEntries() or 0
  local lowerTarget = string.lower(objectiveName)
  local questName, matchedItemId = nil, nil
  for pass = 1, 2 do
    for i = 1, numQuestLogEntries do
      local questTitle, _, _, _, isHeader = GetQuestLogTitle(i)
      if not isHeader and questTitle then
        local numObjectives = GetNumQuestLeaderBoards and GetNumQuestLeaderBoards(i) or 0
        for j = 1, numObjectives do
          local description = GetQuestLogLeaderBoard(j, i)
          if description then
            local objName = ParseObjectiveLine(description)
            local lowerObj = objName and string.lower(objName)
            if lowerObj and (lowerObj == lowerTarget
                or (pass == 2 and string.find(lowerObj, lowerTarget, 1, true))) then
              local link = GetQuestLink and GetQuestLink(i)
              if not questName then
                questName = link or questTitle
              end
              if not matchedItemId then
                local questId = link and tonumber(string.match(link, "quest:(%d+)"))
                if questId and pfDB and pfDB["quests"] and pfDB["quests"]["data"] then
                  local qData = pfDB["quests"]["data"][questId]
                  if qData and qData["obj"] and qData["obj"]["I"] then
                    for _, itemId in pairs(qData["obj"]["I"]) do
                      local iname = GetItemInfo(itemId)
                      if iname and string.find(lowerTarget, string.lower(iname), 1, true) then
                        matchedItemId = itemId
                        break
                      end
                    end
                  end
                end
              end
              if questName and matchedItemId then
                return questName, matchedItemId
              end
            end
          end
        end
      end
    end
  end
  return questName, matchedItemId
end

pfQuestAnnounce.OnQuestUpdate = function(message)
  local inParty = (GetNumPartyMembers and GetNumPartyMembers() > 0) or (GetNumRaidMembers and GetNumRaidMembers() > 0)
  if not inParty then
    return
  end

  if not message or type(message) ~= "string" then
    return
  end

  local itemName, numItems, numNeeded = ParseObjectiveLine(message)
  if not (itemName and numItems and numNeeded) then
    return
  end

  local iNumItems = tonumber(numItems) or 0
  local iNumNeeded = tonumber(numNeeded) or 1
  local stillNeeded = iNumNeeded - iNumItems

  if not objectiveState[itemName] then
    objectiveState[itemName] = { lastCount = 0, announced = false }
  end

  if objectiveState[itemName].lastCount == iNumItems then
    return
  end
  objectiveState[itemName].lastCount = iNumItems

  local announceFinished = not pfQuest_config or pfQuest_config["epochannounceFinished"] ~= "0"
  local announceRemaining = pfQuest_config and pfQuest_config["epochannounceRemaining"] == "1"

  if stillNeeded < 1 then
    if not announceFinished or objectiveState[itemName].announced then
      return
    end
  else
    objectiveState[itemName].announced = false
    if not announceRemaining then
      return
    end
  end

  local cached = objectiveCache[itemName]
  local questName, itemId
  if cached then
    questName, itemId = cached.questName, cached.itemId
  else
    questName, itemId = GetObjectiveQuestInfo(itemName)
    objectiveCache[itemName] = { questName = questName, itemId = itemId }
  end
  local itemLink = nil
  if itemId and GetItemInfo then
    local _, link = GetItemInfo(itemId)
    itemLink = link
  end

  local outMessage = nil
  local showItem = pfQuest_config and pfQuest_config["epochannounceShowItem"] ~= "0"

  if stillNeeded < 1 then
    objectiveState[itemName].announced = true
    local display = (showItem and itemLink) or itemName
    if questName then
      outMessage = "Finished " .. display .. " for " .. questName .. "."
    else
      outMessage = "Finished " .. display .. "."
    end
  else
    local display = (showItem and itemLink) or itemName
    if questName then
      outMessage = display .. " for " .. questName .. " (" .. stillNeeded .. " left)"
    else
      outMessage = display .. " (" .. stillNeeded .. " left)"
    end
  end

  if outMessage and outMessage ~= "" and SendChatMessage then
    local channel = "PARTY" -- never RAID: one subgroup's chat, no 40-client storm
    SendChatMessage(outMessage, channel)
  end
  return outMessage
end

pfQuestAnnounce.AnnounceQuest = function(questId, title, isTurnIn)
  if pfQuest_config and pfQuest_config["questannounce"] == "0" then
    return
  end
  local inParty = (GetNumPartyMembers and GetNumPartyMembers() > 0) or (GetNumRaidMembers and GetNumRaidMembers() > 0)
  if not inParty then
    return
  end
  local channel = "PARTY" -- never RAID: one subgroup's chat, no 40-client storm
  local qTitle = title
  local numericId = tonumber(questId) or 0
  local level = 0
  if pfDB and pfDB.quests then
    if pfDB.quests.loc and pfDB.quests.loc[numericId] then
      qTitle = pfDB.quests.loc[numericId].T
    end
    if pfDB.quests.data and pfDB.quests.data[numericId] then
      level = pfDB.quests.data[numericId].lvl or 0
    end
  end
  if not qTitle and pfQuest and pfQuest.questlog and pfQuest.questlog[questId] then
    qTitle = pfQuest.questlog[questId].title
  end
  qTitle = qTitle or (type(questId) == "string" and questId) or ("Quest " .. tostring(questId))
  local questLink
  if _G and _G.GetQuestLink and pfQuest and pfQuest.questlog and pfQuest.questlog[questId] and pfQuest.questlog[questId].qlogid then
    questLink = _G.GetQuestLink(pfQuest.questlog[questId].qlogid)
  end
  if not questLink and numericId > 0 then
    questLink = string.format("|cffffff00|Hquest:%d:%d|h[%s]|h|r", numericId, level, qTitle)
  else
    questLink = questLink or ("[" .. qTitle .. "]")
  end
  local action = isTurnIn and "Quest Turned In" or "Quest Completed"
  local msg = "{rt1} pfQuest: " .. action .. ": " .. questLink .. "!"
  if SendChatMessage then
    SendChatMessage(msg, channel)
  end
end

local function PruneObjectiveState()
  if not next(objectiveState) then return end
  local numEntries = GetNumQuestLogEntries and GetNumQuestLogEntries() or 0
  if numEntries == 0 then return end
  local activeCounts = {}
  for i = 1, numEntries do
    local questTitle, _, _, _, isHeader = GetQuestLogTitle(i)
    if not isHeader and questTitle then
      local numObjectives = GetNumQuestLeaderBoards and GetNumQuestLeaderBoards(i) or 0
      for j = 1, numObjectives do
        local description = GetQuestLogLeaderBoard(j, i)
        if description then
          local objName, cur = ParseObjectiveLine(description)
          if objName then
            local n = tonumber(cur) or 0
            local lower = string.lower(objName)
            if not activeCounts[lower] or n < activeCounts[lower] then
              activeCounts[lower] = n
            end
          end
        end
      end
    end
  end
  for name, st in pairs(objectiveState) do
    local lowerName = string.lower(name)
    local cur = activeCounts[lowerName]
    if cur == nil or cur < st.lastCount then
      objectiveState[name] = nil
    end
  end
end

local frame = CreateFrame("Frame", "pfQuestAnnounceFrame")
frame:RegisterEvent("UI_INFO_MESSAGE")
frame:RegisterEvent("QUEST_LOG_UPDATE")
frame:SetScript("OnEvent", function(self, event, msg)
  if event == "QUEST_LOG_UPDATE" then
    objectiveCache = {}
    PruneObjectiveState()
  elseif event == "UI_INFO_MESSAGE" and msg then
    pfQuestAnnounce.OnQuestUpdate(msg)
  end
end)
