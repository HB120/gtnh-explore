-- 机器操作：槽位定义、占用管理、补耗材
-- 槽位编号是 OC 的 1 起始编号（源码里的 Java 槽位 + 1）
local topo = require("bee.topo")
local bees = require("bee.bees")
local util = require("bee.util")

local M = {}
local cfg

M.SLOT = {
  -- 林业蜂箱：0 蜂后/公主 1 雄蜂 2-8 产物 9-11 框架（转运器只能从产物槽取出）
  apiary = { queen = 1, drone = 2, prodFirst = 3, prodLast = 9 },
  -- Gendustry 诱变机：0 公主蜂 1 雄蜂 2 产出 3 器皿
  mutatron = { princess = 1, drone = 2, out = 3, labware = 4 },
  -- Gendustry 印刻机：0 模板（程序不碰）1 器皿 2 个体 3 产出
  imprinter = { template = 1, labware = 2, input = 3, out = 4 },
  -- 林业分析仪：0 分析中 1 蜂蜜罐 2-7 输入 8-11 输出
  analyzer = { analyzing = 1, inFirst = 3, inLast = 8, outFirst = 9, outLast = 12 },
}
local S = M.SLOT

M.reserved = {} -- nodeId -> jobId

function M.init(config) cfg = config end

function M.node(id) return id and topo.nodes[id] or nil end

function M.release(id)
  if id then M.reserved[id] = nil end
end

local function slotsEmpty(node, slots)
  local st = topo.stacks(node)
  for _, s in ipairs(slots) do
    if st[s] then return false end
  end
  return true, st
end

local function range(a, b)
  local r = {}
  for i = a, b do r[#r + 1] = i end
  return r
end

-- 把蜂箱产物槽里的非蜂物品清走（蜂巢等）
function M.dumpApiaryNonBees(node)
  local st = topo.stacks(node)
  for s = S.apiary.prodFirst, S.apiary.prodLast do
    local x = st[s]
    if x and not bees.isBee(x) then
      local n = 0
      if topo.first("product") then n = topo.store(node, s, "product", x.size) end
      if n < x.size then topo.store(node, s, "waste", x.size - n) end
    end
  end
end

-- 清空蜂箱产物槽（所有东西进废料/产物箱），用于回收无主的蜂箱
function M.flushApiary(node)
  M.dumpApiaryNonBees(node)
  local st = topo.stacks(node)
  for s = S.apiary.prodFirst, S.apiary.prodLast do
    if st[s] then topo.store(node, s, "waste", st[s].size) end
  end
end

-- 找一台空闲机器并占用，返回 node 或 nil, 原因
local CN = { apiary = "蜂箱", mutatron = "诱变机", imprinter = "印刻机", analyzer = "分析仪" }

function M.acquire(kind, jobId)
  local reason = "等待空闲的" .. (CN[kind] or kind)
  if #topo.list(kind) == 0 then reason = "没有" .. (CN[kind] or kind) .. "（bee scan 检查）" end
  for _, node in ipairs(topo.list(kind)) do
    if not M.reserved[node.id] then
      local ok
      if kind == "apiary" then
        ok = slotsEmpty(node, { S.apiary.queen, S.apiary.drone })
        if ok then M.flushApiary(node) end
      elseif kind == "imprinter" then
        local e, st = slotsEmpty(node, { S.imprinter.input, S.imprinter.out })
        ok = e
        if e and not st[S.imprinter.template] then
          ok = false
          reason = "印刻机 " .. node.label .. " 没有插模板"
        end
      elseif kind == "mutatron" then
        ok = slotsEmpty(node, { S.mutatron.princess, S.mutatron.drone, S.mutatron.out })
      elseif kind == "analyzer" then
        local sl = range(S.analyzer.inFirst, S.analyzer.outLast)
        sl[#sl + 1] = S.analyzer.analyzing
        ok = slotsEmpty(node, sl)
      end
      if ok then
        M.reserved[node.id] = jobId
        return node
      end
    end
  end
  return nil, reason
end

function M.count(kind) return #topo.list(kind) end

-- 保证机器的器皿槽有器皿，返回 true 或 false, 提示
function M.ensureLabware(node, slot)
  local cur = topo.stackAt(node, slot)
  local have = cur and cur.size or 0
  if have >= cfg.labwareKeep then return true end
  local need = cfg.labwareKeep - have
  local src, sslot = topo.find("supply", function(x) return bees.isLabware(x) end)
  if src then
    topo.move(src, sslot, node, slot, need)
    have = have + need
  end
  if have > 0 then return true end
  return false, "缺少基因实验器皿（放进耗材箱）"
end

function M.mutagenOk(node)
  local amt = topo.fluid(node, "mutagen")
  if amt >= cfg.mutagenPerRun then return true end
  return false, string.format("诱变机 %s 诱变剂不足（%d/%d mB）", node.label, amt, cfg.mutagenPerRun)
end

function M.honeyOk(node)
  local amt = topo.fluid(node, "honey")
  if amt >= cfg.honeyPerAnalyze then return true end
  return false, string.format("分析仪蜂蜜不足（%d/%d mB）", amt, cfg.honeyPerAnalyze)
end

-- 把物品从 src 搬到 dst 的指定格；src 和 dst 是同一台机器时经暂存箱周转
function M.relocate(src, srcSlot, dst, dstSlot, count)
  count = count or 1
  if src ~= dst then return topo.move(src, srcSlot, dst, dstSlot, count) end
  local stg = topo.first("staging")
  if not stg then return 0 end
  local tmp = topo.firstEmptySlot(stg, 2)
  if not tmp then return 0 end
  local n = topo.move(src, srcSlot, stg, tmp, count)
  if n <= 0 then return 0 end
  local m = topo.move(stg, tmp, dst, dstSlot, n)
  return m
end

-- 蜂箱产物槽里的物品列表 { {slot, stack}, ... }
function M.apiaryProducts(node)
  local st = topo.stacks(node)
  local res = {}
  for s = S.apiary.prodFirst, S.apiary.prodLast do
    if st[s] then res[#res + 1] = { slot = s, stack = st[s] } end
  end
  return res, st
end

return M
