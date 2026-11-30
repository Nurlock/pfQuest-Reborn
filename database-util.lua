-- pfQuest-Reborn database utilities: pure helpers shared across the database
-- layer (levenshtein, cluster point, emptiness, EPL coordinate correction).
-- These carry their own cache/closure state; database.lua consumes them through
-- pfDatabase._util so the hot paths keep local-call speed. Split out of
-- database.lua (util + codec) to keep the core focused on search/quest logic.

local pairs, next = pairs, next
local getn = table.getn
local format = format or string.format
local min = math.min
local floor = floor or math.floor
local strlen = strlen or string.len
local strbyte = string.byte

-- Cluster point state (reused across getcluster calls).
local best, neighbors = { index = 1, neighbors = 0 }, 0
local cache = {}
local cache_count = 0
local CLUSTER_CACHE_MAX = 200
local ymin, ymax, xmin, xmax

local function getcluster(tbl, name)
  local count = 0
  best.index, best.neighbors = 1, 0
  -- Key on the name, the length, and a cheap content signature (first+last
  -- coord). The count/length alone is not enough: the same key can see changed
  -- coordinates with an unchanged count, which would otherwise serve a stale
  -- cluster point. The signature is O(1) and keeps the cache correct.
  local first = tbl[1]
  local last = tbl[getn(tbl)]
  local cacheindex = format("%s:%s:%s,%s:%s,%s", name, getn(tbl),
    first and first[1] or "", first and first[2] or "",
    last and last[1] or "", last and last[2] or "")

  if not cache[cacheindex] then
    if cache_count >= CLUSTER_CACHE_MAX then
      cache = {}
      cache_count = 0
    end
    for index, data in pairs(tbl) do
      xmin, xmax = data[1] - 5, data[1] + 5
      ymin, ymax = data[2] - 5, data[2] + 5
      neighbors = 0
      count = count + 1
      for _, compare in pairs(tbl) do
        if compare[1] > xmin and compare[1] < xmax and compare[2] > ymin and compare[2] < ymax then
          neighbors = neighbors + 1
        end
      end
      if neighbors > best.neighbors then
        best.neighbors = neighbors
        best.index = index
      end
    end
    cache[cacheindex] = { tbl[best.index][1] + 0.001, tbl[best.index][2] + 0.001, count }
    cache_count = cache_count + 1
  end

  return cache[cacheindex][1], cache[cacheindex][2], cache[cacheindex][3]
end

-- Detects if a non-indexed table is empty
local function isempty(tbl)
  return next(tbl) == nil
end

-- Eastern Plaguelands (zone 139) coordinate correction. Corrected lazily inside
-- coordMeta on access without a full-database startup scan.
local EPL_ZONE = 139
local EPL_OLD = { 3872.71, 2580.90, -2184.64, 3799.83 }
local EPL_NEW = { 4031.25, 2687.50, -2287.50, 3704.17 }
local function correctEPL(tup)
  if tup[3] ~= EPL_ZONE or not tup[1] or not tup[2] then
    return
  end
  local wy = EPL_OLD[3] - tup[1] / 100 * EPL_OLD[1]
  local wx = EPL_OLD[4] - tup[2] / 100 * EPL_OLD[2]
  tup[1] = floor((EPL_NEW[3] - wy) / EPL_NEW[1] * 10000 + 0.5) / 100
  tup[2] = floor((EPL_NEW[4] - wx) / EPL_NEW[2] * 10000 + 0.5) / 100
end

-- Levenshtein state (exact-distance cache, reused across calls).
local len1, len2, cost, lev_best
-- Exact-distance cache only: keyed levcache[s1][s2] = dist (nested, so strings
-- containing ':' can never collide). Early-abort (limit) results are NEVER
-- cached -- a bound is not a distance, and caching it poisoned later calls that
-- use a different limit. On a hit we apply the caller's limit to the exact value.
local levcache = {}
local levkeys = {}
local levcache_idx = 1
local LEVCACHE_MAX = 500

local lev_matrix = {}
for i = 0, 100 do
  lev_matrix[i] = {}
end

local function lev(str1, str2, limit)
  local sub = levcache[str1]
  local cached = sub and sub[str2]
  if cached then
    if limit and cached >= limit then return limit end
    return cached
  end

  len1, len2, cost = strlen(str1), strlen(str2), 0

  if len1 == 0 then
    return len2
  elseif len2 == 0 then
    return len1
  elseif str1 == str2 then
    return 0
  elseif limit and math.abs(len1 - len2) >= limit then
    return limit
  end

  local matrix = lev_matrix
  for i = 0, len1, 1 do
    if not matrix[i] then
      matrix[i] = {}
    end
    matrix[i][0] = i
    for j = 1, len2 do
      matrix[i][j] = nil
    end
  end

  for j = 0, len2, 1 do
    matrix[0][j] = j
  end

  for i = 1, len1, 1 do
    lev_best = limit
    for j = 1, len2, 1 do
      cost = strbyte(str1, i) == strbyte(str2, j) and 0 or 1
      matrix[i][j] = min(matrix[i - 1][j] + 1, matrix[i][j - 1] + 1, matrix[i - 1][j - 1] + cost)
      if limit and matrix[i][j] < limit then
        lev_best = matrix[i][j]
      end
    end
    if limit and lev_best >= limit then
      -- early abort: the true distance is >= limit. Return the bound but do NOT
      -- cache it (it is not the real distance).
      return limit
    end
  end

  local dist = matrix[len1][len2]
  local oldPair = levkeys[levcache_idx]
  if oldPair then
    if levcache[oldPair[1]] then
      levcache[oldPair[1]][oldPair[2]] = nil
    end
  end
  levkeys[levcache_idx] = { str1, str2 }
  if not levcache[str1] then levcache[str1] = {} end
  levcache[str1][str2] = dist
  levcache_idx = (levcache_idx % LEVCACHE_MAX) + 1
  return dist
end

pfDatabase = pfDatabase or {}
pfDatabase._util = {
  getcluster = getcluster,
  isempty = isempty,
  correctEPL = correctEPL,
  EPL_ZONE = EPL_ZONE,
  lev = lev,
  -- Pre-defined vertex color tables (avoid creating new tables each quest).
  VERTEX = {
    BLACK = { 0, 0, 0 },
    RED = { 1, 0.6, 0.6 },
    WHITE = { 1, 1, 1 },
    BLUE = { 0.2, 0.8, 1 },
  },
}
