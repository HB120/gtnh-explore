-- 任务状态机。每个任务只记录"阶段名 + 少量数据 + 占用的机器 id"，
-- 每次状态变化写进状态文件，重启后按机器里的实际物品继续。
--
-- make   造新物种：始祖公主蜂印刻 → 与 A 雄蜂杂交到显性 A → 诱变(+B 雄蜂) → 印刻蜂后
--        → 蜂箱产后代 → 逐只印刻后代入库
-- refill 补库存：有公主蜂就直接繁育；没有就用始祖公主蜂重建（需要分析仪）
-- import 导入：导入箱里的蜂整叠印刻后入库
-- analyze 分析：物种库里没分析过的蜂送去分析仪，分析完放回
local topo = require("bee.topo")
local bees = require("bee.bees")
local lib = require("bee.library")
local mach = require("bee.machines")
local db = require("bee.db")
local util = require("bee.util")

local SL = mach.SLOT
local M = {}
local rebuildStart -- 前向声明
local cfg

function M.init(config) cfg = config end

M.locks = {} -- species -> jobId（同一物种同一时间只允许一个任务）

---------------------------------------------------------------- 基础
function M.new(kind, sp, d)
  return { id = nil, kind = kind, sp = sp, phase = "start", d = d or {},
    t0 = util.now(), phaseT = util.now() }
end

local function go(job, phase)
  job.phase = phase
  job.phaseT = util.now()
  job.blocked = nil
  job.info = nil
  job.changed = true
end

local function block(job, msg, delay)
  job.blocked = msg
  job.retryAt = util.now() + (delay or cfg.blockedRetry)
end

local function info(job, msg)
  job.blocked = nil
  job.info = msg
end

local function N(id) return mach.node(id) end

local function findAncestor()
  return topo.find("ancestor", function(st) return bees.beeType(st) == "princess" end)
end

-- 处理掉一个物品：蜂入废料，其他入产物/废料
local function discard(node, slot, st)
  st = st or topo.stackAt(node, slot)
  if not st then return end
  if not bees.isBee(st) and topo.first("product") then
    local n = topo.store(node, slot, "product", st.size)
    if n >= st.size then return end
  end
  topo.store(node, slot, "waste", st.size)
end

---------------------------------------------------------------- 印刻子流程
-- count：一次送进去的数量。印刻机输入槽可以放一整叠雄蜂，机器每次扣 1 只自动连续处理，
-- 相同基因的产物在输出槽合并。公主蜂/蜂后不能堆叠，总是 1。
local function impStart(job, src, slot, count)
  local m, why = mach.acquire("imprinter", job.id)
  if not m then return false, why end
  local ok, w2 = mach.ensureLabware(m, SL.imprinter.labware)
  if not ok then mach.release(m.id); return false, w2 end
  local n = topo.move(src, slot, m, SL.imprinter.input, count or 1)
  if n < 1 then mach.release(m.id); return false, "无法把蜂放进印刻机" end
  job.d.imp = m.id
  job.d.impN, job.d.impGot, job.d.impT = n, 0, util.now()
  job.changed = true
  return true
end

-- 返回: "done", node, stack | "wait" | "lost"
-- 注意：Gendustry 机器开工时就把输入扣掉，结果存在机器内部，做完才出现在产出槽。
-- 所以"输入和产出都空"表示正在加工，不是丢失。
local function impPoll(job)
  local m = N(job.d.imp)
  if not m then job.d.imp = nil; return "lost" end
  local out = topo.stackAt(m, SL.imprinter.out)
  if out then job.d.impT = util.now(); return "done", m, out end
  local d = job.d
  if d.impN and (d.impGot or 0) > 0 and not topo.stackAt(m, SL.imprinter.input) then
    -- 一叠里已经收到过产物、输入也空了，却迟迟没有新产物：认为已经做完（数量对不上时的保险）
    local dt = util.now() - (d.impT or 0)
    if dt < 0 then d.impT = util.now() elseif dt > (cfg.imprintStall or 120) then
      util.log("印刻机 %s：%d 只里只收到 %d 只，按完成处理", m.label, d.impN, d.impGot)
      d.impGot = d.impN
      return "finished"
    end
  end
  if topo.stackAt(m, SL.imprinter.input) then
    -- 还没开工：可能缺器皿/没电
    local lw = topo.stackAt(m, SL.imprinter.labware)
    if not lw then
      local ok, why = mach.ensureLabware(m, SL.imprinter.labware)
      if not ok then block(job, why); return "wait" end
    end
    if not topo.stackAt(m, SL.imprinter.template) then
      block(job, "印刻机 " .. m.label .. " 没有插模板")
      return "wait"
    end
    info(job, "等待印刻机开工（检查供电）")
  else
    info(job, "印刻中")
  end
  return "wait"
end

-- n：本次收走的产物数量。一叠还没收齐时继续占用印刻机，返回 false
local function impDone(job, n)
  local d = job.d
  if n and d.impN then
    d.impGot = (d.impGot or 0) + n
    if d.impGot < d.impN then job.changed = true; return false end
  end
  mach.release(d.imp)
  d.imp, d.impN, d.impGot, d.impT = nil, nil, nil, nil
  job.changed = true
  return true
end

---------------------------------------------------------------- 蜂箱子流程
-- 放公主蜂/蜂后进蜂箱；droneSp 不为 nil 时再从库里放一只该物种雄蜂
-- 蜂箱的蜂后槽和雄蜂槽都取不出来，所以先确认雄蜂有货再放公主蜂
local function droneAvail(job, sp, keep)
  if keep and keep > 0 then return lib.spare(sp, job.id) >= 1 end
  return lib.drones(sp) >= 1
end

local function apiaryStart(job, ap, src, slot, droneSp, keep)
  if droneSp and not droneAvail(job, droneSp, keep) then
    return false, "等待 " .. db.name(droneSp) .. " 雄蜂补充"
  end
  local n = mach.relocate(src, slot, ap, SL.apiary.queen, 1)
  if n < 1 then return false, "无法把蜂放进蜂箱" end
  -- 万一雄蜂没放进去，之后 apiaryDone 会继续尝试
  if droneSp and not lib.takeDrone(droneSp, ap, SL.apiary.drone, keep, keep and keep > 0 and job.id or nil) then
    info(job, "库里暂缺 " .. db.name(droneSp) .. " 雄蜂")
  end
  job.d.genT = util.now()
  job.changed = true
  return true
end

-- 一代是否结束（蜂后槽空了）；超时给提示
-- droneSp：公主蜂在蜂箱里但还没配雄蜂时，从库里补这个物种的雄蜂
local function apiaryDone(job, ap, droneSp, keep)
  local q = topo.stackAt(ap, SL.apiary.queen)
  if q and bees.beeType(q) == "princess" and not topo.stackAt(ap, SL.apiary.drone) then
    if droneSp and lib.takeDrone(droneSp, ap, SL.apiary.drone, keep, keep and keep > 0 and job.id or nil) then
      job.d.genT = util.now()
      job.changed = true
    else
      block(job, "库里缺少 " .. db.name(droneSp or "?") .. " 雄蜂，蜂箱里的公主蜂在等待")
    end
    return false
  end
  if q then
    local el = util.now() - (job.d.genT or util.now())
    if el > cfg.apiaryWarnTime then
      info(job, "蜂箱 " .. ap.label .. " 已 " .. util.fmtTime(el) .. " 未完成，检查花/气候/产物槽是否满")
    end
    return false
  end
  if topo.stackAt(ap, SL.apiary.drone) and not topo.stackAt(ap, SL.apiary.queen) then
    -- 公主蜂没进去但雄蜂在：不正常，等一下
    return false
  end
  return true
end

---------------------------------------------------------------- make
local make = {}

function make.start(job)
  local d = job.d
  if lib.spare(d.a, job.id) < 1 then return block(job, "等待亲本 " .. db.name(d.a) .. " 雄蜂") end
  if lib.spare(d.b, job.id) < 1 then return block(job, "等待亲本 " .. db.name(d.b) .. " 雄蜂") end
  go(job, "anc_imprint")
end

-- 1. 始祖公主蜂 → 印刻机
function make.anc_imprint(job)
  local d = job.d
  if not d.imp then
    if lib.spare(d.a, job.id) < 1 then return block(job, "等待 " .. db.name(d.a) .. " 雄蜂补充") end
    local src, slot = findAncestor()
    if not src then return block(job, "缺少始祖公主蜂（放进始祖公主蜂箱）") end
    local ok, why = impStart(job, src, slot)
    if not ok then return block(job, why) end
    return info(job, "印刻始祖公主蜂")
  end
  local r, m, out = impPoll(job)
  if r == "lost" then return end
  if r == "wait" then return end
  if bees.beeType(out) ~= "princess" then
    util.log("[%s] 始祖公主蜂印刻时死亡，重试", db.name(job.sp))
    discard(m, SL.imprinter.out, out)
    impDone(job)
    return
  end
  local ap, why = mach.acquire("apiary", job.id)
  if not ap then return info(job, why) end
  local ok, w2 = apiaryStart(job, ap, m, SL.imprinter.out, d.a, 1)
  if not ok then
    mach.release(ap.id)
    return block(job, w2)
  end
  impDone(job)
  d.apiary = ap.id
  go(job, "build_breed")
end

-- 2. 公主蜂与 A 雄蜂杂交，直到后代公主蜂显性物种是 A
function make.build_breed(job)
  local d = job.d
  local ap = N(d.apiary)
  if not ap then d.apiary = nil; return go(job, "anc_imprint") end
  if not apiaryDone(job, ap, d.a, 1) then return end
  local prods = mach.apiaryProducts(ap)
  local pr
  for _, p in ipairs(prods) do
    if bees.beeType(p.stack) == "princess" then pr = p end
  end
  if not pr then
    util.log("[%s] 蜂箱没有产出公主蜂，重新开始", db.name(job.sp))
    mach.flushApiary(ap); mach.release(ap.id); d.apiary = nil
    return go(job, "anc_imprint")
  end
  if bees.species(pr.stack) == d.a then
    -- 显性物种已经是 A，送去诱变机。先确认 B 雄蜂有货，否则公主蜂留在蜂箱里等
    -- （诱变机的输入槽取不出来，进去了就不能反悔）
    if lib.spare(d.b, job.id) < 1 then
      return block(job, "等待 " .. db.name(d.b) .. " 雄蜂补充")
    end
    local mu, why = mach.acquire("mutatron", job.id)
    if not mu then return info(job, why) end
    local ok, w = mach.mutagenOk(mu)
    if ok then ok, w = mach.ensureLabware(mu, SL.mutatron.labware) end
    if not ok then mach.release(mu.id); return block(job, w) end
    if topo.move(ap, pr.slot, mu, SL.mutatron.princess, 1) < 1 then
      mach.release(mu.id)
      return block(job, "无法把公主蜂放进诱变机")
    end
    mach.flushApiary(ap); mach.release(ap.id); d.apiary = nil
    d.mut = mu.id
    -- 同一 tick 里紧接着放 B 雄蜂
    if lib.takeDrone(d.b, mu, SL.mutatron.drone, 1, job.id) then
      d.dronePlaced = true
      d.bUsed = true
    end
    return go(job, "mutate")
  end
  -- 还不是 A，再杂交一代
  local ok, why = apiaryStart(job, ap, ap, pr.slot, d.a, 1)
  if not ok then
    -- A 雄蜂暂时没货：放弃这只杂种公主蜂、让出蜂箱，等补库存后从头再来（避免占着蜂箱互相等待）
    util.log("[%s] %s，放弃当前公主蜂并让出蜂箱", db.name(job.sp), why)
    mach.flushApiary(ap); mach.release(ap.id); d.apiary = nil
    go(job, "start")
    return block(job, why)
  end
  mach.flushApiary(ap)
  job.changed = true
end

-- 3. 诱变：放 B 雄蜂，等产出蜂后
function make.mutate(job)
  local d = job.d
  local mu = N(d.mut)
  if not mu then d.mut = nil; return go(job, "anc_imprint") end
  local out = topo.stackAt(mu, SL.mutatron.out)
  if not out then
    local hasP = topo.stackAt(mu, SL.mutatron.princess)
    local hasD = topo.stackAt(mu, SL.mutatron.drone)
    if d.dronePlaced and not hasP and not hasD then
      -- 已开工：两个亲本都被扣掉了，结果在机器内部
      return info(job, "诱变中")
    end
    if not hasP then
      -- 还没开工公主蜂就不见了
      mach.release(mu.id); d.mut = nil
      return go(job, "anc_imprint")
    end
    if not hasD then
      local ok, w = mach.mutagenOk(mu)
      if ok then ok, w = mach.ensureLabware(mu, SL.mutatron.labware) end
      if not ok then return block(job, w) end
      if lib.spare(d.b, job.id) < 1 then return block(job, "等待 " .. db.name(d.b) .. " 雄蜂补充") end
      if not lib.takeDrone(d.b, mu, SL.mutatron.drone, 1, job.id) then
        -- 诱变机拒收第二个亲本 = 杂交条件不满足
        -- 每次尝试都要来回搬一次雄蜂，条件满足前没必要频繁试
        return block(job, "诱变条件不满足：" .. db.conditionHint(job.sp, d.mutation), cfg.conditionRetry or 30)
      end
      d.dronePlaced = true
      d.bUsed = true
      job.changed = true
      return info(job, "诱变中")
    end
    local ok, w = mach.mutagenOk(mu)
    if not ok then return block(job, w) end
    return info(job, "诱变中")
  end
  d.dronePlaced = nil
  if bees.beeType(out) ~= "queen" then
    util.log("[%s] 诱变时公主蜂死亡，重试", db.name(job.sp))
    discard(mu, SL.mutatron.out, out)
    mach.release(mu.id); d.mut = nil
    return go(job, "anc_imprint")
  end
  d.qsp = bees.species(out)
  if d.qsp ~= job.sp then
    util.log("[%s] 诱变出了 %s（同一对亲本有多个结果）", db.name(job.sp), db.name(d.qsp))
    -- 这个物种已有别的任务在处理：它的后代会进暂存箱，和那个任务混在一起，所以直接丢弃重来
    if M.locks[d.qsp] and M.locks[d.qsp] ~= job.id then
      discard(mu, SL.mutatron.out, out)
      mach.release(mu.id); d.mut = nil; d.qsp = nil
      return go(job, "anc_imprint")
    end
    M.locks[d.qsp] = job.id
  end
  local ok, why = impStart(job, mu, SL.mutatron.out)
  if not ok then return info(job, why) end
  mach.release(mu.id); d.mut = nil
  go(job, "queen_imprint")
end

-- 4. 蜂后印刻
function make.queen_imprint(job)
  local d = job.d
  if not d.imp then return go(job, "anc_imprint") end
  local r, m, out = impPoll(job)
  if r == "lost" then return go(job, "anc_imprint") end
  if r == "wait" then return end
  if bees.beeType(out) ~= "queen" then
    util.log("[%s] 蜂后印刻时死亡，重新诱变", db.name(job.sp))
    discard(m, SL.imprinter.out, out)
    impDone(job)
    return go(job, "anc_imprint")
  end
  local ap, why = mach.acquire("apiary", job.id)
  if not ap then return info(job, why) end
  local ok, w = apiaryStart(job, ap, m, SL.imprinter.out, nil)
  if not ok then mach.release(ap.id); return block(job, w) end
  impDone(job)
  d.apiary = ap.id
  go(job, "queen_breed")
end

-- 5. 蜂后产后代 → 全部进暂存箱
function make.queen_breed(job)
  local d = job.d
  local ap = N(d.apiary)
  if not ap then d.apiary = nil; return go(job, "offspring_imprint") end
  if not apiaryDone(job, ap) then return end
  mach.dumpApiaryNonBees(ap)
  for _, p in ipairs(mach.apiaryProducts(ap)) do
    if bees.isBee(p.stack) then
      if topo.store(ap, p.slot, "staging", p.stack.size) < p.stack.size then
        return block(job, "暂存箱满了")
      end
    end
  end
  mach.release(ap.id); d.apiary = nil
  go(job, "offspring_imprint")
end

-- 6. 逐只印刻后代 → 入库
function make.offspring_imprint(job)
  local d = job.d
  local sp = d.qsp
  if d.imp then
    local r, m, out = impPoll(job)
    if r == "wait" then return end
    if r == "finished" or r == "lost" then impDone(job); return end
    if r == "done" then
      if bees.isBee(out) then
        local _, _, left = lib.deposit(m, SL.imprinter.out, out)
        if left > 0 then return block(job, "物种库或废料箱满了") end
      else
        util.log("[%s] 后代印刻时死亡", db.name(sp))
        discard(m, SL.imprinter.out, out)
      end
      impDone(job, out.size or 1)
    end
    return
  end
  local foreign = false
  -- 先印刻雄蜂再印刻公主蜂：公主蜂印刻有死亡概率，雄蜂先入库，公主蜂死了还能重建
  local node, slot, st = topo.find("staging", function(x)
    return bees.species(x) == sp and bees.beeType(x) == "drone"
  end)
  if not node then
    node, slot, st = topo.find("staging", function(x) return bees.species(x) == sp end)
  end
  if node then
    local e = lib.get(sp)
    local t = bees.beeType(st)
    local want = t == "drone" and cfg.droneTarget - e.drones or cfg.princessTarget - e.princesses
    if foreign or want <= 0 then
      topo.store(node, slot, "waste", st.size)
      return
    end
    -- 整叠送进印刻机（只送库里还缺的数量，多余的留在暂存箱，下一轮丢弃）
    local ok, why = impStart(job, node, slot, math.min(st.size or 1, want))
    if not ok then return info(job, why) end
    return info(job, "印刻后代")
  end
  -- 暂存箱里没有该物种的蜂了
  if sp == job.sp then
    util.log("完成新物种 %s", db.name(sp))
    return go(job, "done")
  end
  if M.locks[sp] == job.id then M.locks[sp] = nil end
  d.qsp = nil
  go(job, "anc_imprint")
end

---------------------------------------------------------------- refill
local refill = {}

function refill.start(job)
  local e = lib.get(job.sp)
  if e.drones >= cfg.droneTarget and e.princesses >= cfg.princessTarget then
    return go(job, "done")
  end
  if e.drones == 0 then
    util.log("%s 库里没有雄蜂，无法补充", db.name(job.sp))
    return go(job, "done")
  end
  if e.princesses > 0 then return go(job, "breed") end
  if e.drones < 2 then
    util.log("%s 没有公主蜂且只剩 %d 只雄蜂，无法自动重建，请手动补充一只该物种的纯种公主蜂或雄蜂",
      db.name(job.sp), e.drones)
    return go(job, "done")
  end
  -- 重建公主蜂同一时间只允许一个（避免暂存箱里的杂种蜂混在一起）
  if M.locks["#rebuild"] and M.locks["#rebuild"] ~= job.id then
    return block(job, "等待其他物种的公主蜂重建完成")
  end
  M.locks["#rebuild"] = job.id
  go(job, "rebuild_imprint")
end

-- 纯种公主蜂 × 纯种雄蜂：后代全纯，直接入库
function refill.breed(job)
  local d = job.d
  if not d.apiary then
    local ap, why = mach.acquire("apiary", job.id)
    if not ap then return info(job, why) end
    if not lib.takePrincess(job.sp, ap, SL.apiary.queen) then
      mach.release(ap.id)
      return go(job, "start")
    end
    -- 雄蜂取不到时公主蜂在蜂箱里等，apiaryDone 会继续补
    lib.takeDrone(job.sp, ap, SL.apiary.drone)
    d.apiary = ap.id
    d.genT = util.now()
    job.changed = true
    return info(job, "繁育中")
  end
  local ap = N(d.apiary)
  if not ap then d.apiary = nil; return go(job, "start") end
  if not apiaryDone(job, ap, job.sp) then return end
  mach.dumpApiaryNonBees(ap)
  local gotPrincess = false
  for _, p in ipairs(mach.apiaryProducts(ap)) do
    if bees.isBee(p.stack) then
      if bees.beeType(p.stack) == "princess" then gotPrincess = true end
      local _, _, left = lib.deposit(ap, p.slot, p.stack)
      if left > 0 then return block(job, "物种库或废料箱满了") end
    end
  end
  if not gotPrincess then util.log("%s 公主蜂这一代没有留下后代公主蜂", db.name(job.sp)) end
  mach.release(ap.id); d.apiary = nil
  go(job, "start")
end

-- 重建用的配偶：库里雄蜂多于 1 只时用纯种雄蜂（库里永远留 1 只）；
-- 否则用暂存箱里分析过、带有该物种基因的杂种雄蜂（杂种×杂种也有 1/4 概率出纯种）
local function findHybridMate(job)
  return topo.find("staging", function(x)
    return bees.beeType(x) == "drone" and bees.carries(x, job.sp)
  end)
end

rebuildStart = function(job, ap, src, slot)
  local useLib = lib.spare(job.sp, job.id) >= 1
  local hn, hs
  if not useLib then
    hn, hs = findHybridMate(job)
    if not hn then return false, "等待 " .. db.name(job.sp) .. " 雄蜂（库里只剩 1 只保底）" end
  end
  local n = mach.relocate(src, slot, ap, SL.apiary.queen, 1)
  if n < 1 then return false, "无法把蜂放进蜂箱" end
  if useLib then
    lib.takeDrone(job.sp, ap, SL.apiary.drone, 1, job.id)
  else
    topo.move(hn, hs, ap, SL.apiary.drone, 1)
  end
  job.d.genT = util.now()
  job.changed = true
  return true
end

-- 重建 1：始祖公主蜂印刻 → 与该物种雄蜂杂交
function refill.rebuild_imprint(job)
  local d = job.d
  if not d.imp then
    local src, slot, st = findAncestor()
    if not src then return block(job, "缺少始祖公主蜂（放进始祖公主蜂箱）") end
    d.anc = bees.species(st)
    local ok, why = impStart(job, src, slot)
    if not ok then return block(job, why) end
    return info(job, "印刻始祖公主蜂")
  end
  local r, m, out = impPoll(job)
  if r ~= "done" then return end
  if bees.beeType(out) ~= "princess" then
    discard(m, SL.imprinter.out, out)
    impDone(job)
    return
  end
  local ap, why = mach.acquire("apiary", job.id)
  if not ap then return info(job, why) end
  local ok, w = rebuildStart(job, ap, m, SL.imprinter.out)
  if not ok then mach.release(ap.id); return block(job, w) end
  impDone(job)
  d.apiary = ap.id
  go(job, "rebuild_breed")
end

-- 重建 2：一代结束，后代全部进暂存箱等分析
function refill.rebuild_breed(job)
  local d = job.d
  local ap = N(d.apiary)
  if not ap then d.apiary = nil; return go(job, "rebuild_analyze") end
  if not apiaryDone(job, ap, job.sp, 1) then return end
  mach.dumpApiaryNonBees(ap)
  for _, p in ipairs(mach.apiaryProducts(ap)) do
    if bees.isBee(p.stack) then
      if topo.store(ap, p.slot, "staging", p.stack.size) < p.stack.size then
        return block(job, "暂存箱满了")
      end
    end
  end
  mach.release(ap.id); d.apiary = nil
  go(job, "rebuild_analyze")
end

local function mine(job, st)
  local s = bees.species(st)
  return s == job.sp or (job.d.anc and s == job.d.anc)
end

-- 重建 3：逐只分析，纯种入库，杂种公主蜂继续杂交
function refill.rebuild_analyze(job)
  local d = job.d
  if d.ana then
    local an = N(d.ana)
    if not an then d.ana = nil; return end
    local st = topo.stacks(an)
    for s = SL.analyzer.outFirst, SL.analyzer.outLast do
      local x = st[s]
      if x then
        if bees.isPureSpecies(x, job.sp) then
          local _, _, left = lib.deposit(an, s, x)
          if left > 0 then return block(job, "物种库或废料箱满了") end
        elseif bees.beeType(x) == "princess" then
          topo.store(an, s, "staging", x.size) -- 杂种公主蜂，下一代继续
        elseif bees.carries(x, job.sp) and topo.countIn("staging", function(y)
            return bees.beeType(y) == "drone" and bees.carries(y, job.sp) end) < 8 then
          topo.store(an, s, "staging", x.size) -- 带目标基因的杂种雄蜂，缺纯种雄蜂时当配偶
        else
          topo.store(an, s, "waste", x.size)
        end
      end
    end
    -- 输入和输出都空了才算这一只做完
    local busy = false
    st = topo.stacks(an)
    if st[SL.analyzer.analyzing] then busy = true end
    for s = SL.analyzer.inFirst, SL.analyzer.outLast do
      if st[s] then busy = true end
    end
    if busy then
      local ok, w = mach.honeyOk(an)
      if not ok then return block(job, w) end
      return
    end
    mach.release(an.id); d.ana = nil
    job.changed = true
    return
  end
  local e = lib.get(job.sp)
  -- 先分析公主蜂，再分析雄蜂（库里雄蜂够了就不分析，直接丢）
  local node, slot, st = topo.find("staging", function(x)
    return mine(job, x) and not bees.isAnalyzed(x) and bees.beeType(x) == "princess"
  end)
  if not node then
    node, slot, st = topo.find("staging", function(x)
      return mine(job, x) and not bees.isAnalyzed(x)
    end)
    if node and e.drones >= cfg.droneTarget then
      topo.store(node, slot, "waste", st.size)
      return
    end
  end
  if node then
    local an, why = mach.acquire("analyzer", job.id)
    if not an then return info(job, why) end
    local ok, w = mach.honeyOk(an)
    if not ok then mach.release(an.id); return block(job, w) end
    if topo.move(node, slot, an, SL.analyzer.inFirst, st.size) < 1 then
      mach.release(an.id)
      return block(job, "无法把蜂放进分析仪")
    end
    d.ana = an.id
    job.changed = true
    return info(job, "分析中")
  end
  -- 全部分析完
  if e.princesses >= cfg.princessTarget then
    -- 公主蜂已经纯了；暂存箱里剩下的杂种公主蜂丢掉
    local n2, s2, st2 = topo.find("staging", function(x) return mine(job, x) end)
    while n2 do
      topo.store(n2, s2, "waste", st2.size)
      n2, s2, st2 = topo.find("staging", function(x) return mine(job, x) end)
    end
    M.locks["#rebuild"] = nil
    return go(job, "start")
  end
  local pn, ps = topo.find("staging", function(x)
    return mine(job, x) and bees.beeType(x) == "princess"
  end)
  if not pn then
    util.log("%s 重建中公主蜂断代，重新取始祖公主蜂", db.name(job.sp))
    return go(job, "rebuild_imprint")
  end
  local ap, why = mach.acquire("apiary", job.id)
  if not ap then return info(job, why) end
  local ok, w = rebuildStart(job, ap, pn, ps)
  if not ok then mach.release(ap.id); return block(job, w) end
  d.apiary = ap.id
  go(job, "rebuild_breed")
end

---------------------------------------------------------------- import
local import = {}

function import.start(job)
  local d = job.d
  if d.imp then
    local r, m, out = impPoll(job)
    if r == "wait" then return end
    if r == "finished" or r == "lost" then impDone(job); return end
    if r == "done" then
      if bees.isBee(out) then
        local _, _, left = lib.deposit(m, SL.imprinter.out, out)
        if left > 0 then return block(job, "物种库或废料箱满了") end
      else
        discard(m, SL.imprinter.out, out)
      end
      impDone(job, out.size or 1)
    end
    return
  end
  local node, slot, st = topo.find("import", function(x) return bees.isBee(x) end)
  if not node then return go(job, "done") end
  local e = lib.get(bees.species(st))
  local t = bees.beeType(st)
  local want = t == "drone" and cfg.droneTarget - e.drones or t == "princess" and cfg.princessTarget - e.princesses or 0
  if want <= 0 then
    topo.store(node, slot, "waste", st.size)
    return
  end
  local ok, why = impStart(job, node, slot, math.min(st.size or 1, want))
  if not ok then return info(job, why) end
  info(job, "导入 " .. db.name(bees.species(st)))
end

---------------------------------------------------------------- analyze
-- 把物种库里没分析过的蜂整叠送进分析仪，分析完放回物种库（纯粹为了看着舒服）。
-- 分析中的蜂仍计入物种库数量（library.pending），不会触发补库存。
local analyze = {}

local function anaBusy(an)
  local st = topo.stacks(an)
  if st[SL.analyzer.analyzing] then return true end
  for s = SL.analyzer.inFirst, SL.analyzer.inLast do
    if st[s] then return true end
  end
  return false
end

function analyze.start(job)
  local d = job.d
  if d.ana then
    local an = N(d.ana)
    if not an then d.ana = nil; lib.invalidate(); return go(job, "done") end
    local st = topo.stacks(an)
    for s = SL.analyzer.outFirst, SL.analyzer.outLast do
      local x = st[s]
      if x then
        local n = topo.store(an, s, "library", x.size)
        d.got = (d.got or 0) + n
        d.t = util.now()
        job.changed = true
        lib.invalidate()
        if n < (x.size or 1) then return block(job, "物种库满了") end
      end
    end
    if (d.got or 0) < (d.n or 0) then
      if anaBusy(an) then
        local ok, w = mach.honeyOk(an)
        if not ok then return block(job, w) end
        d.t = util.now()
        return info(job, "分析 " .. db.name(d.sp))
      end
      -- 机器里什么都没有了却没收齐：等一会儿再按完成处理（数量对不上时的保险）
      local dt = util.now() - (d.t or 0)
      if dt < 0 then d.t = util.now() end
      if dt <= (cfg.imprintStall or 120) then return end
      util.log("分析仪：%d 只里只收到 %d 只，按完成处理", d.n, d.got or 0)
    end
    mach.release(an.id)
    d.ana, d.sp, d.t, d.n, d.got, d.type = nil, nil, nil, nil, nil, nil
    job.changed = true
    lib.invalidate()
    return
  end
  local node, slot, st = topo.find("library", function(x) return bees.isBee(x) and not bees.isAnalyzed(x) end)
  if not node then return go(job, "done") end
  local an, why = mach.acquire("analyzer", job.id)
  if not an then return info(job, why) end
  local ok, w = mach.honeyOk(an)
  if not ok then mach.release(an.id); return block(job, w) end
  local n = topo.move(node, slot, an, SL.analyzer.inFirst, st.size or 1)
  if n < 1 then
    mach.release(an.id)
    return block(job, "无法把蜂放进分析仪")
  end
  d.ana, d.sp, d.type, d.n, d.got, d.t = an.id, bees.species(st), bees.beeType(st), n, 0, util.now()
  job.changed = true
  lib.invalidate()
  info(job, "分析 " .. db.name(d.sp))
end

---------------------------------------------------------------- 分发
local handlers = { make = make, refill = refill, import = import, analyze = analyze }

function M.step(job)
  local h = handlers[job.kind]
  local f = h and h[job.phase]
  if not f then
    util.log("未知阶段 %s/%s，任务结束", job.kind, tostring(job.phase))
    job.phase = "done"
    return
  end
  f(job)
end

-- 任务占用的机器（重启后重建占用表）
function M.machinesOf(job)
  local r = {}
  for _, k in ipairs({ "apiary", "mut", "imp", "ana" }) do
    if job.d[k] then r[#r + 1] = job.d[k] end
  end
  return r
end

function M.releaseAll(job)
  for _, id in ipairs(M.machinesOf(job)) do mach.release(id) end
  for k, v in pairs(M.locks) do
    if v == job.id then M.locks[k] = nil end
  end
end

return M
