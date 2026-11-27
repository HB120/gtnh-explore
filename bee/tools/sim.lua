-- 离线模拟器：在电脑上（不进游戏）模拟 OC 组件和林业/Gendustry 机器，跑通整套流程
-- 用法：lua tools/sim.lua <bee/home 目录> [随机种子]
local HOME = arg and arg[1] or "bee/home"
local SEED = tonumber(arg and arg[2]) or 42
math.randomseed(SEED)

package.path = HOME .. "/lib/?.lua;" .. package.path

---------------------------------------------------------------- 模拟时间
local T = 0
local function advance(dt) T = T + dt end
-- 转运器的方法都是间接调用，每次至少占一个游戏刻（0.05 秒）
IO_CALLS = 0
local function ioCost() IO_CALLS = IO_CALLS + 1; T = T + 0.05 end

---------------------------------------------------------------- 杂交表（假数据）
-- 基础种：forest, meadows, common(由两者杂交), cultivated, noble, diligent, ...
local MUT = {
  { "s.common", "s.forest", "s.meadows" },
  { "s.cultivated", "s.common", "s.forest" },
  { "s.noble", "s.common", "s.cultivated" },
  { "s.diligent", "s.common", "s.cultivated" },
  { "s.majestic", "s.noble", "s.cultivated" },
  { "s.unweary", "s.diligent", "s.cultivated" },
  { "s.industrious", "s.diligent", "s.unweary" },
  { "s.special", "s.noble", "s.diligent", cond = true },
}
local NAMES = { ["s.forest"] = "森林", ["s.meadows"] = "草地", ["s.common"] = "普通", ["s.cultivated"] = "培育",
  ["s.noble"] = "高贵", ["s.diligent"] = "勤奋", ["s.majestic"] = "威严", ["s.unweary"] = "不倦",
  ["s.industrious"] = "勤劳", ["s.special"] = "特殊", ["s.ancient"] = "始祖" }
local function pairValid(a, b)
  local res = {}
  for _, m in ipairs(MUT) do
    if (m[2] == a and m[3] == b) or (m[2] == b and m[3] == a) then res[#res + 1] = m end
  end
  return res
end
local condOK = false -- "特殊"需要满足条件

---------------------------------------------------------------- 蜂
local function bee(kind, s1, s2, tpl, natural, mate)
  return { kind = kind, s1 = s1, s2 = s2 or s1, tpl = tpl or false, natural = natural ~= false,
    analyzed = false, mate = mate }
end
local NAME = { princess = "Forestry:beePrincessGE", drone = "Forestry:beeDroneGE", queen = "Forestry:beeQueenGE" }

local function key(it)
  if it.bee then
    local b = it.bee
    return table.concat({ b.kind, b.s1, b.s2, tostring(b.tpl), tostring(b.natural), tostring(b.analyzed),
      b.mate and (b.mate.s1 .. b.mate.s2) or "" }, "|")
  end
  return it.name
end

local function toStack(it)
  if not it then return nil end
  local st = { name = it.name, label = it.label or it.name, size = it.size, maxSize = it.bee and 1 or 64 }
  if it.bee then
    local b = it.bee
    st.maxSize = (b.kind == "drone") and 64 or 1
    st.individual = { type = "bee", ident = b.s1, isAnalyzed = b.analyzed, isNatural = b.natural }
    if b.analyzed then
      st.individual.active = { species = { uid = b.s1 } }
      st.individual.inactive = { species = { uid = b.s2 } }
    end
  end
  return st
end

local function beeItem(b, n) return { name = NAME[b.kind], bee = b, size = n or 1 } end
local function plain(name, n, label) return { name = name, size = n or 1, label = label } end

---------------------------------------------------------------- 物品栏
local INV = {}
local function inv(id, kind, size, name)
  INV[id] = { id = id, kind = kind, size = size, slots = {}, name = name or "tile.chest", fluid = 0 }
  return INV[id]
end

local function canInsert(v, slot, it)
  local k = v.kind
  local b = it.bee
  if k == "chest" then return true end
  if k == "apiary" then
    if slot == 1 then return b and (b.kind == "princess" or b.kind == "queen") end
    if slot == 2 then return b and b.kind == "drone" end
    return false
  end
  if k == "mutatron" then
    if slot == 4 then return it.name == "gendustry:Labware" end
    if slot == 1 then return b and b.kind == "princess" end
    if slot == 2 then
      if not (b and b.kind == "drone") then return false end
      local p = v.slots[1]
      if not p then return true end
      local ms = pairValid(p.bee.s1, b.s1)
      if #ms == 0 then return false end
      if ms[1].cond and not condOK then return false end
      return true
    end
    return false
  end
  if k == "imprinter" then
    if slot == 2 then return it.name == "gendustry:Labware" end
    if slot == 3 then return b ~= nil end
    return false
  end
  if k == "analyzer" then
    return slot >= 3 and slot <= 8 and b ~= nil
  end
  return false
end

local function canExtract(v, slot)
  local k = v.kind
  if k == "chest" then return true end
  if k == "apiary" then return slot >= 3 and slot <= 9 end
  if k == "mutatron" then return slot == 3 end
  if k == "imprinter" then return slot == 4 end
  if k == "analyzer" then return slot >= 9 end
  return false
end

local function maxStack(it)
  if it.bee then return it.bee.kind == "drone" and 64 or 1 end
  return 64
end

-- 往 v 的 slot 放 it 的 n 个，返回放入数量
local function insertAt(v, slot, it, n)
  if not canInsert(v, slot, it) then return 0 end
  local cur = v.slots[slot]
  if cur then
    if key(cur) ~= key(it) then return 0 end
    local room = maxStack(it) - cur.size
    local m = math.min(room, n)
    cur.size = cur.size + m
    return m
  end
  local m = math.min(maxStack(it), n)
  local copy = {}
  for k2, v2 in pairs(it) do copy[k2] = v2 end
  copy.size = m
  v.slots[slot] = copy
  return m
end

local function insertAny(v, it, n)
  local total = 0
  for s = 1, v.size do
    if v.slots[s] and total < n then total = total + insertAt(v, s, it, n - total) end
  end
  for s = 1, v.size do
    if not v.slots[s] and total < n then total = total + insertAt(v, s, it, n - total) end
  end
  return total
end

---------------------------------------------------------------- 机器逻辑
local function addProduct(v, it)
  for s = 3, 9 do
    local cur = v.slots[s]
    if cur and key(cur) == key(it) and cur.size < maxStack(it) then cur.size = cur.size + it.size; return true end
  end
  for s = 3, 9 do
    if not v.slots[s] then v.slots[s] = it; return true end
  end
  return false
end

local function pick(b) return math.random() < 0.5 and b.s1 or b.s2 end

local function tickMachine(v)
  if v.kind == "apiary" then
    local q = v.slots[1]
    if q and q.bee.kind == "princess" and v.slots[2] then
      local d = v.slots[2]
      v.slots[2] = d.size > 1 and (function() d.size = d.size - 1; return d end)() or nil
      q.bee = bee("queen", q.bee.s1, q.bee.s2, q.bee.tpl, q.bee.natural,
        { s1 = d.bee.s1, s2 = d.bee.s2, tpl = d.bee.tpl })
      q.name = NAME.queen
      v.timer = T + (q.bee.tpl and 20 or 200)
    elseif q and q.bee.kind == "queen" then
      if not q.bee.mate then q.bee.mate = { s1 = q.bee.s1, s2 = q.bee.s2, tpl = false } end
      v.timer = v.timer or (T + (q.bee.tpl and 20 or 200))
      if T >= v.timer then
        local qb, mb = q.bee, q.bee.mate
        local function child(kind)
          local a, b = pick(qb), (math.random() < 0.5 and mb.s1 or mb.s2)
          if math.random() < 0.5 then a, b = b, a end
          return bee(kind, a, b, qb.tpl and mb.tpl, qb.natural)
        end
        v.slots[1] = nil
        v.timer = nil
        addProduct(v, beeItem(child("princess")))
        for _ = 1, 3 do addProduct(v, beeItem(child("drone"))) end
        addProduct(v, plain("Forestry:beeCombs", 2, "蜂巢"))
      end
    end
  elseif v.kind == "mutatron" then
    if v.busy then
      if T >= v.busy.t and not v.slots[3] then v.slots[3] = v.busy.out; v.busy = nil end
    elseif v.slots[1] and v.slots[2] and v.slots[4] and v.fluid >= 5000 and not v.slots[3] then
      local p, d = v.slots[1].bee, v.slots[2].bee
      local ms = pairValid(p.s1, d.s1)
      local m = ms[math.random(#ms)]
      local out
      if not p.natural and math.random() < 0.8 then
        out = plain("gendustry:Waste", 1)
      else
        local qb = bee("queen", m[1], m[1], false, p.natural and math.random() >= 0.3)
        qb.mate = { s1 = m[1], s2 = m[1], tpl = false }
        out = beeItem(qb)
      end
      v.slots[1], v.slots[2] = nil, nil
      v.slots[4].size = v.slots[4].size - 1
      if v.slots[4].size == 0 then v.slots[4] = nil end
      v.fluid = v.fluid - 5000
      v.busy = { t = T + 10, out = out }
    end
  elseif v.kind == "imprinter" then
    if v.busy then
      -- 真实机器：产物与输出槽里的相同物品合并，放不下就留在机器内部等待
      if T >= v.busy.t then
        local cur = v.slots[4]
        if not cur then v.slots[4] = v.busy.out; v.busy = nil
        elseif key(cur) == key(v.busy.out) and cur.size < maxStack(cur) then cur.size = cur.size + 1; v.busy = nil end
      end
    elseif v.slots[1] and v.slots[2] and v.slots[3] then
      local it = v.slots[3]
      local b = it.bee
      local out
      if b.kind ~= "drone" and math.random() < (b.natural and 0.2 or 0.4) then
        out = plain("gendustry:Waste", 1)
      else
        local nb = {}
        for k2, v2 in pairs(b) do nb[k2] = v2 end
        nb.tpl = true
        out = beeItem(nb)
      end
      if it.size > 1 then it.size = it.size - 1 else v.slots[3] = nil end
      v.slots[2].size = v.slots[2].size - 1
      if v.slots[2].size == 0 then v.slots[2] = nil end
      v.busy = { t = T + 5, out = out }
    end
  elseif v.kind == "analyzer" then
    if v.slots[1] then
      if T >= v.anaT then
        local it = v.slots[1]
        it.bee.analyzed = true
        for s = 9, 12 do
          local cur = v.slots[s]
          if cur and key(cur) == key(it) and cur.size < maxStack(cur) then cur.size = cur.size + 1; v.slots[1] = nil; break end
        end
        for s = 9, 12 do
          if v.slots[1] and not v.slots[s] then v.slots[s] = it; v.slots[1] = nil; break end
        end
      end
    else
      for s = 3, 8 do
        if v.slots[s] and v.fluid >= 100 then
          local it = v.slots[s]
          local one = {}
          for k2, v2 in pairs(it) do one[k2] = v2 end
          one.bee = {}
          for k2, v2 in pairs(it.bee) do one.bee[k2] = v2 end
          one.size = 1
          if it.size > 1 then it.size = it.size - 1 else v.slots[s] = nil end
          v.slots[1] = one
          v.fluid = v.fluid - 100
          v.anaT = T + 3
          break
        end
      end
    end
  end
end

local function worldTick()
  for _, v in pairs(INV) do tickMachine(v) end
end

---------------------------------------------------------------- 布局
-- 转运器链（没有中转箱，暂存箱兼作接力）：
-- 转运器 T1: 物种库1, 废料, 耗材, 始祖, 导入, 暂存A
-- 转运器 T2: 暂存A, 蜂箱1, 诱变机1, 印刻机1, 分析仪, 暂存B
-- 转运器 T3: 暂存B, 蜂箱2, 物种库2
local function chest(id, label, size)
  local v = inv(id, "chest", size or 27)
  v.slots[1] = plain("minecraft:paper", 1, label)
  return v
end
chest("lib1", "物种库1"); chest("lib2", "物种库2"); chest("waste", "废料", 200)
chest("supply", "耗材"); chest("anc", "始祖公主蜂"); chest("stg", "暂存A"); chest("stgB", "暂存B")
chest("imp", "导入")
inv("ap1", "apiary", 12, "tile.for.apiculture")
inv("ap2", "apiary", 12, "tile.for.apiculture")
inv("mu1", "mutatron", 4, "tile.gendustry.mutatron").fluid = 1e9
local im = inv("im1", "imprinter", 4, "tile.gendustry.imprinter")
im.slots[1] = plain("gendustry:GeneTemplate", 1, "模板")
inv("an1", "analyzer", 12, "tile.for.core").fluid = 1e9

local TP = {
  ["t1aa-0000"] = { [0] = "lib1", "waste", "supply", "anc", "imp", "stg" },
  ["t2bb-0000"] = { [0] = "stg", "ap1", "mu1", "im1", "an1", "stgB" },
  ["t3cc-0000"] = { [0] = "stgB", "ap2", "lib2" },
}

-- 初始物资
INV.supply.slots[2] = plain("gendustry:Labware", 64)
INV.supply.slots[3] = plain("gendustry:Labware", 64)
for i = 2, 27 do INV.anc.slots[i] = beeItem(bee("princess", "s.ancient", "s.ancient", false, true)) end
-- 导入：森林、草地纯种蜂（野生）
INV.imp.slots[2] = beeItem(bee("princess", "s.forest"), 1)
INV.imp.slots[3] = beeItem(bee("drone", "s.forest"), 8)
INV.imp.slots[4] = beeItem(bee("princess", "s.meadows"), 1)
INV.imp.slots[5] = beeItem(bee("drone", "s.meadows"), 8)

---------------------------------------------------------------- OC 组件模拟
local function makeTransposer(addr)
  local sides = TP[addr]
  local p = {}
  local function V(side) return INV[sides[side]] end
  function p.getInventorySize(side) ioCost(); local v = V(side); return v and v.size or nil end
  function p.getInventoryName(side) ioCost(); local v = V(side); return v and v.name end
  function p.getStackInSlot(side, slot) ioCost(); local v = V(side); return v and toStack(v.slots[slot]) end
  function p.getAllStacks(side)
    ioCost()
    local v = V(side)
    local i = 0
    return function()
      i = i + 1
      if i > v.size then return nil end
      return toStack(v.slots[i]) or {}
    end
  end
  function p.getFluidInTank(side)
    ioCost()
    local v = V(side)
    local nm = v.kind == "mutatron" and "mutagen" or "honey"
    return { { amount = v.fluid, capacity = 10000, name = nm }, n = 1 }
  end
  function p.transferItem(src, sink, count, srcSlot, sinkSlot)
    ioCost()
    local a, b = V(src), V(sink)
    assert(a and b, "no inventory")
    count = count or 64
    local slots = srcSlot and { srcSlot } or {}
    if not srcSlot then for s = 1, a.size do slots[#slots + 1] = s end end
    for _, s in ipairs(slots) do
      local it = a.slots[s]
      if it and canExtract(a, s) then
        local n = math.min(count, it.size)
        local moved = sinkSlot and insertAt(b, sinkSlot, it, n) or insertAny(b, it, n)
        if moved > 0 then
          it.size = it.size - moved
          if it.size <= 0 then a.slots[s] = nil end
          return moved
        end
      end
    end
    return 0
  end
  return p
end

local adapter = {}
function adapter.listAllSpecies()
  local r, seen = {}, {}
  for _, m in ipairs(MUT) do
    if not seen[m[1]] then seen[m[1]] = true; r[#r + 1] = { uid = m[1], name = NAMES[m[1]] } end
  end
  return r
end
function adapter.getBeeParents(uid)
  local r = {}
  for _, m in ipairs(MUT) do
    if m[1] == uid then
      r[#r + 1] = { allele1 = { uid = m[2], name = NAMES[m[2]] }, allele2 = { uid = m[3], name = NAMES[m[3]] },
        chance = 10, specialConditions = m.cond and { "需要下方有测试方块" } or {} }
    end
  end
  return r
end

local component = {}
function component.list(filter)
  local list = {}
  if filter == nil or filter == "transposer" then
    for addr in pairs(TP) do list[addr] = "transposer" end
  end
  if filter == nil then list["adapter-0"] = "tile_for_apiculture_0_name" end
  return pairs(list)
end
function component.methods(addr)
  if addr == "adapter-0" then return { getBeeParents = false, listAllSpecies = false } end -- 真实 OC：非直接调用的方法值为 false
  return {}
end
function component.proxy(addr)
  if addr == "adapter-0" then return adapter end
  return makeTransposer(addr)
end

local FILES = {}
package.preload["component"] = function() return component end
package.preload["computer"] = function() return { uptime = function() return T end } end
package.preload["filesystem"] = function()
  return { makeDirectory = function() end, exists = function(p) return FILES[p] ~= nil end,
    remove = function(p) FILES[p] = nil end, rename = function(a, b) FILES[b] = FILES[a]; FILES[a] = nil end }
end
package.preload["unicode"] = function()
  return { len = function(s) return #s end, wlen = function(s) return #s end, sub = string.sub }
end
package.preload["term"] = function()
  return { getViewport = function() return 120, 40 end, clear = function() end, setCursor = function() end,
    write = function() end }
end

-- 文件读写放在内存里
local realOpen = io.open
io.open = function(path, mode)
  if path:find("config%.lua$") and not mode:find("w") then return realOpen(HOME .. "/bee/config.lua", mode) end
  if mode:find("w") then
    local buf = {}
    return { write = function(_, s) buf[#buf + 1] = s end, close = function() FILES[path] = table.concat(buf) end }
  end
  local s = FILES[path]
  if not s then return nil end
  return { read = function() return s end, close = function() end }
end
os.rename = function(a, b) FILES[b] = FILES[a]; FILES[a] = nil; return true end
os.remove = function(a) FILES[a] = nil; return true end

---------------------------------------------------------------- 运行
local util = require("bee.util")
local config = require("bee.config")
local bees = require("bee.bees")
local topo = require("bee.topo")
local lib = require("bee.library")
local db = require("bee.db")
local mach = require("bee.machines")
local jobs = require("bee.jobs")
local sched = require("bee.scheduler")

util.echo = function(l) print(l) end
local cfg = config.load("/home/bee")
for _, m in ipairs({ bees, topo, lib, db, mach, jobs, sched }) do m.init(cfg) end

assert(db.build())
db.load()
db.writeConditionTemplate()
topo.scan()
for r, l in pairs(topo.byRole) do print("识别", r, #l) end
assert(#topo.unknown == 0, "有未识别的物品栏")

sched.load()
sched.addTarget("s.industrious")
sched.addTarget("s.special")

local function run(maxT, untilFn)
  while T < maxT do
    local busy = sched.tick()
    worldTick()
    advance(busy and 0.05 or cfg.tickInterval)
    if untilFn and untilFn() then return true end
  end
  return false
end

-- 中途模拟一次重启：重新扫描并读状态文件
run(3000)
print("---- 模拟重启 ----")
mach.reserved = {}
jobs.locks = {}
topo.scan()
sched.load()
topo.sweepBuffers()
lib.scan()

-- 特殊物种需要条件：先让它卡住一会儿，再满足条件
run(6000)
print("---- 满足特殊条件 ----")
condOK = true
local function idle() return #sched.state.targets == 0 and #sched.state.jobs == 0 end
local done = run(60000, idle)
if not done then
  -- 模拟玩家补充始祖公主蜂：程序应自动继续，不需要任何操作
  print("---- 补充始祖公主蜂 ----")
  for i = 2, 27 do
    if not INV.anc.slots[i] then INV.anc.slots[i] = beeItem(bee("princess", "s.ancient", "s.ancient", false, true)) end
  end
  done = run(T + 60000, idle)
end

print("==== 结果 ====")
-- 目标做完后再跑一会儿，让分析任务把最后入库的蜂分析完
if done then run(T + 120) end
print("模拟时间", T, "目标全部完成且空闲:", done, "IO调用:", IO_CALLS)
lib.scan()
for sp, e in pairs(lib.all()) do print(string.format("  %-16s 雄 %2d 公 %d", sp, e.drones, e.princesses)) end
for _, j in ipairs(sched.state.jobs) do
  print("  未完成任务", j.id, j.kind, j.sp, j.phase, j.blocked or j.info or "")
end
-- 检查物种库纯度
local bad = 0
for _, id in ipairs({ "lib1", "lib2" }) do
  for s, it in pairs(INV[id].slots) do
    if it.bee and (it.bee.s1 ~= it.bee.s2 or not it.bee.tpl) then
      bad = bad + 1
      print("  !! 物种库里有不纯的蜂", id, s, it.bee.s1, it.bee.s2, it.bee.tpl)
    end
  end
end
-- 检查中转箱和暂存箱是否清空
local stg = 0
for _, id in ipairs({ "stg", "stgB" }) do
  for s, it in pairs(INV[id].slots) do if s > 1 then stg = stg + 1; print("  暂存箱残留", id, key(it), it.size) end end
end
local unana, cnt = 0, {}
for _, id in ipairs({ "lib1", "lib2" }) do
  for s2, it in pairs(INV[id].slots) do
    if it.bee then
      if not it.bee.analyzed then unana = unana + it.size end
      local k = it.bee.s1 .. "/" .. it.bee.kind
      cnt[k] = (cnt[k] or 0) + it.size
    end
  end
end
local over = {}
for k, n in pairs(cnt) do
  if (k:match("/drone$") and n > 16) or (k:match("/princess$") and n > 1) then over[#over + 1] = k .. "=" .. n end
end
if #over > 0 then print("  !! 超出目标数量", table.concat(over, " ")); bad = bad + #over end
print("库里未分析:", unana)
print("不纯/残留问题数:", bad, "暂存残留格:", stg)
if not done or bad > 0 then os.exit(1) end
