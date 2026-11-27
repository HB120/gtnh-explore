-- 物种库：每个物种 N 只纯种雄蜂 + 1 只纯种公主蜂，全部放在标记为"物种库"的箱子里
local topo = require("bee.topo")
local bees = require("bee.bees")
local util = require("bee.util")

local M = {}
local cfg
local index, dirty = {}, true

function M.init(config) cfg = config end

function M.invalidate() dirty = true end

function M.scan()
  index = {}
  for _, node in ipairs(topo.list("library")) do
    for slot, st in pairs(topo.stacks(node)) do
      if slot > 1 and bees.isBee(st) then
        local sp = bees.species(st)
        local e = index[sp]
        if not e then
          e = { drones = 0, princesses = 0, droneSlots = {}, princessSlots = {} }
          index[sp] = e
        end
        local t = bees.beeType(st)
        if t == "drone" then
          e.drones = e.drones + st.size
          table.insert(e.droneSlots, { node = node, slot = slot, size = st.size })
        elseif t == "princess" then
          e.princesses = e.princesses + st.size
          table.insert(e.princessSlots, { node = node, slot = slot, natural = bees.isNatural(st) })
        end
      end
    end
  end
  -- 正在分析仪里的蜂也算库存（由调度器提供），避免被误判为缺货而触发补库存
  for sp, p in pairs(M.pending()) do
    local e = index[sp]
    if not e then
      e = { drones = 0, princesses = 0, droneSlots = {}, princessSlots = {} }
      index[sp] = e
    end
    e.drones = e.drones + (p.drones or 0)
    e.princesses = e.princesses + (p.princesses or 0)
  end
  dirty = false
end

-- 不在箱子里、但属于物种库的蜂：sp -> { drones, princesses }（调度器设置）
M.pending = function() return {} end

local function ensure() if dirty then M.scan() end end

function M.get(sp)
  ensure()
  return index[sp] or { drones = 0, princesses = 0, droneSlots = {}, princessSlots = {} }
end

function M.all()
  ensure()
  return index
end

function M.drones(sp) return M.get(sp).drones end
function M.princesses(sp) return M.get(sp).princesses end
function M.has(sp) return M.drones(sp) > 0 end
-- 其它任务预留的雄蜂数（由调度器设置：培育任务会给 B 亲本预留 1 只）
M.reservedBy = function(sp, exceptJobId) return 0 end

-- 培育新物种时可用的雄蜂数：保留 1 只给补库存，再扣掉其它任务的预留
function M.spare(sp, jobId)
  return math.max(0, M.drones(sp) - 1 - M.reservedBy(sp, jobId))
end

function M.needsRefill(sp)
  local e = M.get(sp)
  return e.drones < cfg.droneTarget or e.princesses < cfg.princessTarget
end

-- 从库里取一只雄蜂送到 dst 的 dstSlot，成功返回 true
-- keep：至少给库里留这么多只（培育新物种时留 1 只，保证补库存永远有雄蜂可用）
-- jobId：培育任务传入自己的 id，不会动用其它任务预留的雄蜂（补库存不传，可以用任何一只）
function M.takeDrone(sp, dst, dstSlot, keep, jobId)
  local e = M.get(sp)
  local avail = e.drones - (keep or 0)
  if jobId then avail = avail - M.reservedBy(sp, jobId) end
  if avail <= 0 then return false end
  local s = e.droneSlots[1]
  if not s then return false end
  local n = topo.move(s.node, s.slot, dst, dstSlot, 1)
  dirty = true
  return n == 1
end

function M.takePrincess(sp, dst, dstSlot)
  local e = M.get(sp)
  -- 优先取天然公主蜂
  table.sort(e.princessSlots, function(a, b) return (a.natural and 1 or 0) > (b.natural and 1 or 0) end)
  local s = e.princessSlots[1]
  if not s then return false end
  local n = topo.move(s.node, s.slot, dst, dstSlot, 1)
  dirty = true
  return n == 1
end

-- 把 src 某格里的纯种蜂入库；超出目标数量的部分丢废料箱
-- 返回 入库数, 丢弃数
function M.deposit(src, srcSlot, stack)
  local sp = bees.species(stack)
  local t = bees.beeType(stack)
  local e = M.get(sp)
  local want
  if t == "drone" then
    want = math.max(0, cfg.droneTarget - e.drones)
  elseif t == "princess" then
    want = math.max(0, cfg.princessTarget - e.princesses)
  else
    want = 0
  end
  local size = stack.size or 1
  local keep = math.min(want, size)
  local excess = size - keep
  local wasted = 0
  if excess > 0 then wasted = topo.store(src, srcSlot, "waste", excess) end
  local stored = 0
  if keep > 0 then stored = topo.store(src, srcSlot, "library", keep) end
  dirty = true
  -- leftover > 0 说明物种库或废料箱满了，物品留在原处
  local leftover = size - stored - wasted
  return stored, wasted, leftover
end

return M
