-- A standalone flavor zip (vanilla/tbc/wotlk) ships only its own db/: no
-- main-addon copy is there to define pfDB first. init/data.xml must therefore
-- load db/init.lua (the pfDB skeleton) before any data file indexes it, or the
-- client fails with "No database loaded". Reproduces the wotlk-zip bug.
local function load_file(path, env)
  local f = io.open(path, "r")
  assert(f, "Could not open " .. path)
  local fn, err = (loadstring or load)(f:read("*a"), path)
  assert(fn, err)
  setfenv(fn, env)
  return fn()
end

local function includes(xmlpath)
  local xml = assert(io.open(xmlpath, "r")):read("*a")
  local order = {}
  for inc in string.gmatch(xml, '<Include%s+file%s*=%s*"([^"]+)"') do
    table.insert(order, (string.gsub(inc, "\\", "/")))
  end
  return order
end

-- 1. Skeleton first: db/init.lua must be the first data.xml include.
local data = includes("init/data.xml")
assert(#data > 0, "init/data.xml must list database files")
assert(data[1] == "../db/init.lua",
  "db/init.lua (pfDB skeleton) must load before any data file, got: " .. tostring(data[1]))
print("  PASS: init/data.xml defines pfDB before any data file")

-- 2. Exact client load order (data.xml, then enUS.xml) into a fresh env.
local env = {}
local function repo_path(inc)
  return (string.gsub(inc, "^%.%./", ""))
end
for _, inc in ipairs(data) do
  load_file(repo_path(inc), env)
end
for _, inc in ipairs(includes("init/enUS.xml")) do
  load_file(repo_path(inc), env)
end
assert(env.pfDB, "pfDB must exist after data.xml + enUS.xml load")
print("  PASS: shipped database files load in toc order without error")

-- 3. The exact database.lua sanity condition behind "No database loaded".
local qloc = env.pfDB["quests"] and (env.pfDB["quests"]["enUS"] or env.pfDB["quests"]["loc"])
assert(qloc and next(qloc),
  "quests locale table must be non-empty or the client prints 'No database loaded'")
print("  PASS: quests locale table is populated (no 'No database loaded')")
print("  ALL FLAVOR STANDALONE TESTS PASSED")
