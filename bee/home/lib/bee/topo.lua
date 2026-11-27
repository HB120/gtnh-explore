-- 拓扑：扫描所有转运器周围的机器和箱子，负责在它们之间搬运物品
local component = require("component")
local util = require("bee.util")
local bees = require("bee.bees")

local M = {}
local cache = {}  -- 读过的物品栏 node.id -> stacks
local cacheT = {} -- 读取时间
local cfg

M.nodes = {}      -- id -> node
M.byRole = {}     -- role -> {node, ...}
M.unknown = {}    -- 识别不了的物品栏，供 bee scan 显示
M.tps = {}        -- addr -> proxy

local MACHINE_ROLES = { apiary = true, analyzer = true, mutatron = true, imprinter = true }
M.MACHINE_ROLES = MACHINE_ROLES

function M.init(config) cfg = config end

local function short(addr) return addr:sub(1, 4) end

local function classifyMachine(name, size)
  for role, rule in pairs(cfg.machines) do
    if name:find(rule.pattern) and (rule.size == nil or rule.size == size) then
      return role
    end
  end
  return nil
end

local function classifyChest(label)
  if type(label) ~= "string" then return nil end
  for role, marker in pairs(cfg.markers) do
    if util.startsWith(label, marker) then return role end
  end
  return nil
end

local function addNode(id, kind, role, label, size, addr, tp, side)
  local node = M.nodes[id]
  if not node then
    node = { id = id, kind = kind, role = role, label = label, size = size, access = {} }
    M.nodes[id] = node
    M.byRole[role] = M.byRole[role] or {}
    table.insert(M.byRole[role], node)
  end
  table.insert(node.access, { addr = addr, tp = tp, side = side })
  return node
end

function M.scan()
  cache = {}
  M.nodes, M.byRole, M.unknown, M.tps = {}, {}, {}, {}
  for addr in component.list("transposer") do
    local tp = component.proxy(addr)
    M.tps[addr] = tp
    for side = 0, 5 do
      local size = tp.getInventorySize(side)
      if type(size) == "number" and size > 0 then
        local name = tp.getInventoryName(side) or "?"
        local key = short(addr) .. ":" .. side
        local role = cfg.overrides[key]
        local kind
        if role then
          kind = MACHINE_ROLES[role] and "machine" or "chest"
        else
          role = classifyMachine(name, size)
          if role then
            kind = "machine"
          else
            local marker = tp.getStackInSlot(side, 1)
            local label = marker and marker.label
            role = classifyChest(label)
            if role then
              kind = "chest"
              addNode("chest:" .. label, kind, role, label, size, addr, tp, side)
            else
              table.insert(M.unknown, { addr = addr, side = side, name = name, size = size,
                label = label })
            end
            role = nil -- 箱子已处理
          end
        end
        if role and kind == "machine" then
          addNode(role .. ":" .. key, kind, role, key, size, addr, tp, side)
        elseif role and kind == "chest" then
          addNode("chest:" .. key, kind, role, key, size, addr, tp, side)
        end
      end
    end
  end
  M.buildGraph()
end

function M.list(role) return M.byRole[role] or {} end
function M.first(role) return (M.byRole[role] or {})[1] end

---------------------------------------------------------------- 读物品栏
-- 转运器的每次调用都至少占一个游戏刻，是整个程序最慢的地方，所以读过的物品栏要缓存：
-- · 机器会自己改变物品：每轮开始清掉
-- · 箱子只有程序和玩家会动：程序每次搬运都会清掉涉及的箱子；
--   另外每 chestRefresh 秒全部重读一次，以发现玩家手动放入/取走的东西
M.io = 0          -- 累计转运器调用次数
M.moves = 0       -- 累计成功搬运次数（主循环据此判断"有活干"，不睡眠直接进入下一轮）

function M.beginTick()
  local now = util.now()
  local ttl = cfg.chestRefresh or 5
  for id in pairs(cache) do
    local n = M.nodes[id]
    if not n or n.kind ~= "chest" or now - (cacheT[id] or 0) > ttl or now < (cacheT[id] or 0) then
      cache[id] = nil
    end
  end
end
function M.invalidate(node) if node then cache[node.id] = nil end end

function M.stacks(node)
  local c = cache[node.id]
  if c then return c end
  local a = node.access[1]
  local res = {}
  M.io = M.io + 1
  local it = a.tp.getAllStacks(a.side)
  if not it then return res end
  local i = 0
  while true do
    local st = it()
    if st == nil then break end
    i = i + 1
    if not bees.isEmpty(st) then res[i] = st end
  end
  cache[node.id] = res
  cacheT[node.id] = util.now()
  return res
end

-- 一次读出整个物品栏（1 次调用）比逐格读（每格 1 次调用）快得多
function M.stackAt(node, slot)
  return M.stacks(node)[slot]
end

-- 读取流体总量（名字匹配 pattern；pattern 为 nil 时全部相加）
function M.fluid(node, pattern)
  local a = node.access[1]
  M.io = M.io + 1
  local ok, tanks = pcall(a.tp.getFluidInTank, a.side)
  if not ok or type(tanks) ~= "table" then return 0 end
  local sum = 0
  for i = 1, (tanks.n or #tanks) do
    local t = tanks[i]
    if type(t) == "table" and (t.amount or 0) > 0 then
      local nm = (t.name or "") .. " " .. (t.label or "")
      if pattern == nil or nm:lower():find(pattern) then sum = sum + t.amount end
    end
  end
  return sum
end

function M.firstEmptySlot(node, fromSlot)
  local st = M.stacks(node)
  for s = fromSlot or 1, node.size do
    if not st[s] then return s end
  end
  return nil
end

---------------------------------------------------------------- 路由
-- 转运器之间不能直接传物品（转运器本身不是容器），要靠两者共同接触的箱子接力。
-- 能当接力点的箱子：暂存箱（可以有多个：暂存A、暂存B……）和可选的中转箱。
-- 物品只在一次 move 调用里经过接力箱，不会长期停留。
local bufAdj -- addr -> { {to=addr, buf=node}, ... }

local function hopNodes()
  local r = {}
  for _, role in ipairs(cfg.hopRoles or { "staging", "buffer" }) do
    for _, n in ipairs(M.list(role)) do r[#r + 1] = n end
  end
  return r
end

function M.buildGraph()
  bufAdj = {}
  for _, b in ipairs(hopNodes()) do
    for _, a1 in ipairs(b.access) do
      for _, a2 in ipairs(b.access) do
        if a1.addr ~= a2.addr then
          bufAdj[a1.addr] = bufAdj[a1.addr] or {}
          table.insert(bufAdj[a1.addr], { to = a2.addr, buf = b })
        end
      end
    end
  end
end

local function accessOf(node, addr)
  for _, a in ipairs(node.access) do
    if a.addr == addr then return a end
  end
end

-- 返回跳转列表 { {addr, from=node, to=node}, ... }
function M.route(src, dst)
  for _, a in ipairs(src.access) do
    if accessOf(dst, a.addr) then return { { addr = a.addr, from = src, to = dst } } end
  end
  -- BFS
  local prev, queue, seen = {}, {}, {}
  for _, a in ipairs(src.access) do
    queue[#queue + 1] = a.addr
    seen[a.addr] = true
  end
  local head = 1
  while head <= #queue do
    local cur = queue[head]; head = head + 1
    if accessOf(dst, cur) then
      -- 回溯
      local hops, node = {}, cur
      local toNode = dst
      while prev[node] do
        local p = prev[node]
        table.insert(hops, 1, { addr = node, from = p.buf, to = toNode })
        toNode = p.buf
        node = p.addr
      end
      table.insert(hops, 1, { addr = node, from = src, to = toNode })
      return hops
    end
    for _, e in ipairs(bufAdj[cur] or {}) do
      if not seen[e.to] then
        seen[e.to] = true
        prev[e.to] = { addr = cur, buf = e.buf }
        queue[#queue + 1] = e.to
      end
    end
  end
  return nil
end

-- 粗略判断 dst 箱子能不能再放下 stack（有空格，或有同种物品的未满堆叠）
local function sameKind(a, b)
  if a.name ~= b.name then return false end
  if a.individual or b.individual then
    return bees.species(a) == bees.species(b) and bees.isNatural(a) == bees.isNatural(b)
      and bees.isAnalyzed(a) == bees.isAnalyzed(b)
  end
  return a.label == b.label
end

function M.canAccept(dst, stack)
  local st = M.stacks(dst)
  local first = (dst.kind == "chest" and not dst.label:find(":")) and 2 or 1
  for s = first, dst.size do
    local x = st[s]
    if not x then return true end
    if stack and sameKind(x, stack) and (x.size or 0) < (x.maxSize or 64) then return true end
  end
  return false
end

-- 把 src 的 srcSlot 里的 count 个物品搬到 dst（dstSlot 为 nil 时由游戏自动选格子）
-- 返回实际搬运数量
function M.move(src, srcSlot, dst, dstSlot, count, noReturn)
  local hops = M.route(src, dst)
  if not hops then
    util.log("无法从 %s 到达 %s（相邻转运器之间要共用一个暂存箱）", src.id, dst.id)
    return 0
  end
  local curSlot = srcSlot
  local moved = count
  for i, h in ipairs(hops) do
    local tp = M.tps[h.addr]
    local sa = accessOf(h.from, h.addr).side
    local sb = accessOf(h.to, h.addr).side
    local targetSlot
    if i == #hops then
      targetSlot = dstSlot
    else
      targetSlot = M.firstEmptySlot(h.to, 2) -- 接力箱第 1 格是标记
      if not targetSlot then
        util.log("接力箱 %s 已满", h.to.id)
        return 0
      end
    end
    local n
    M.io = M.io + 1
    cache[h.from.id] = nil
    cache[h.to.id] = nil
    if targetSlot then
      n = tp.transferItem(sa, sb, moved, curSlot, targetSlot)
    else
      n = tp.transferItem(sa, sb, moved, curSlot)
    end
    n = tonumber(n) or 0
    if n <= 0 then
      if i > 1 and not noReturn then
        -- 已经进了接力箱但后面走不通（目标拒收，比如诱变条件不满足）：
        -- 物品退回来源箱子；来源是机器时退到暂存箱
        local back = (src.kind == "chest") and src or nil
        local r = 0
        if back then r = M.move(h.from, curSlot, back, nil, moved, true) end
        if r < moved and h.from.role ~= "staging" then
          r = r + M.store(h.from, curSlot, "staging", moved - r)
        end
        if r < moved and h.from.role ~= "staging" then
          util.log("搬运中途失败（%s → %s），有物品留在接力箱 %s", src.id, dst.id, h.from.id)
        end
      end
      return 0
    end
    M.moves = M.moves + 1
    moved = n
    curSlot = targetSlot
  end
  return moved
end

-- 放进某种用途的任意一个箱子（物种库/废料/暂存……）
function M.store(src, srcSlot, role, count)
  local total = 0
  local stack = M.stackAt(src, srcSlot)
  for _, node in ipairs(M.list(role)) do
    if node ~= src and M.canAccept(node, stack) then
      local n = M.move(src, srcSlot, node, nil, count - total)
      total = total + n
      if total >= count then break end
    end
  end
  return total
end

-- 在某种用途的所有箱子里找物品，pred(stack, slot) 为真即返回 node, slot, stack
function M.find(role, pred)
  for _, node in ipairs(M.list(role)) do
    for slot, st in pairs(M.stacks(node)) do
      if slot > 1 and pred(st, slot) then return node, slot, st end
    end
  end
  return nil
end

-- 统计某种用途的所有箱子里满足条件的物品数量
function M.countIn(role, pred)
  local n = 0
  for _, node in ipairs(M.list(role)) do
    for slot, st in pairs(M.stacks(node)) do
      if slot > 1 and pred(st) then n = n + (st.size or 1) end
    end
  end
  return n
end

-- 把中转箱里残留的东西清到暂存箱（启动时调用）
function M.sweepBuffers()
  for _, b in ipairs(M.list("buffer")) do
    for slot, st in pairs(M.stacks(b)) do
      if slot > 1 then
        util.log("清理中转箱残留: %s", bees.describe(st))
        M.store(b, slot, "staging", st.size)
      end
    end
  end
end

return M
