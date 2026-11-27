-- 调度器：管理目标队列和任务，负责状态文件读写
local topo = require("bee.topo")
local bees = require("bee.bees")
local lib = require("bee.library")
local mach = require("bee.machines")
local jobs = require("bee.jobs")
local planner = require("bee.planner")
local db = require("bee.db")
local util = require("bee.util")

local M = {}
local cfg

-- state = { targets = {uid...}, jobs = {...}, nextId = n, stats = {makeAvg, makeN} }
M.state = nil
M.targetMsg = {} -- uid -> 状态文字（不存盘）
local lastPlan = -math.huge

function M.init(config) cfg = config end

local function statePath() return cfg.root .. "/data/state.db" end

function M.load()
  local s = util.loadTable(statePath()) or {}
  s.targets = s.targets or {}
  s.jobs = s.jobs or {}
  s.nextId = s.nextId or 1
  s.stats = s.stats or {}
  local now = util.now()
  mach.reserved = {}
  jobs.locks = {}
  for _, j in ipairs(s.jobs) do
    -- 时间戳是本次开机的 uptime，重启后按存下的经过时间换算
    j.t0 = now - (j.age or 0)
    j.phaseT = now - (j.phaseAge or 0)
    if j.d.genT then j.d.genT = now end
    j.retryAt = nil
    for _, id in ipairs(jobs.machinesOf(j)) do mach.reserved[id] = j.id end
    if j.kind ~= "import" and j.kind ~= "analyze" then jobs.locks[j.sp] = j.id end
    if j.kind == "make" and j.d.qsp then jobs.locks[j.d.qsp] = j.id end
    if j.kind == "refill" and j.phase:find("^rebuild") then jobs.locks["#rebuild"] = j.id end
  end
  M.state = s
  return s
end

function M.save()
  local s = M.state
  local now = util.now()
  for _, j in ipairs(s.jobs) do
    j.age = now - (j.t0 or now)
    j.phaseAge = now - (j.phaseT or now)
    j.changed = nil
  end
  util.saveTable(statePath(), s)
end

function M.addTarget(uid)
  for _, t in ipairs(M.state.targets) do
    if t == uid then return false end
  end
  table.insert(M.state.targets, uid)
  M.save()
  return true
end

function M.removeTarget(uid)
  for i, t in ipairs(M.state.targets) do
    if t == uid then table.remove(M.state.targets, i); M.save(); return true end
  end
  return false
end

-- 并行上限：培育任务和补库存任务分开算。
-- 自适应时培育任务最多占 蜂箱数-1 台，至少留一台蜂箱给补库存，避免互相等待
function M.limit()
  if cfg.maxParallel and cfg.maxParallel > 0 then return cfg.maxParallel end
  local n = mach.count("apiary")
  return n >= 2 and n - 1 or 1
end

function M.refillLimit()
  if cfg.maxRefill and cfg.maxRefill > 0 then return cfg.maxRefill end
  return math.max(1, mach.count("apiary"))
end

local function countKind(kind)
  local n = 0
  for _, j in ipairs(M.state.jobs) do
    if j.kind == kind then n = n + 1 end
  end
  return n
end

local function activeCount() return countKind("make") end

-- 培育任务给 B 亲本预留 1 只雄蜂，直到放进诱变机
lib.pending = function()
  local r = {}
  for _, j in ipairs(M.state and M.state.jobs or {}) do
    local d = j.d
    if j.kind == "analyze" and d.ana and d.sp then
      local left = (d.n or 0) - (d.got or 0)
      if left > 0 then
        local p = r[d.sp] or { drones = 0, princesses = 0 }
        r[d.sp] = p
        if d.type == "drone" then p.drones = p.drones + left
        elseif d.type == "princess" then p.princesses = p.princesses + left end
      end
    end
  end
  return r
end

lib.reservedBy = function(sp, exceptJobId)
  local n = 0
  if not M.state then return 0 end
  for _, j in ipairs(M.state.jobs) do
    if j.kind == "make" and j.id ~= exceptJobId and j.d.b == sp and not j.d.bUsed and j.phase ~= "done" then
      n = n + 1
    end
  end
  return n
end

local function addJob(job)
  job.id = M.state.nextId
  M.state.nextId = M.state.nextId + 1
  table.insert(M.state.jobs, job)
  if job.kind ~= "import" and job.kind ~= "analyze" then jobs.locks[job.sp] = job.id end
  job.changed = true
  return job
end

-- 预计耗时：步数 × 实测平均每步耗时
function M.estimate(steps)
  local avg = M.state.stats.makeAvg
  if not avg then return nil end
  return #steps * avg
end

local function createJobs()
  local s = M.state
  local limit = M.limit()
  -- 正在进行的培育任务用到的亲本（多个任务共用同一亲本时要求更多库存）
  local inUse = {}
  for _, j in ipairs(s.jobs) do
    if j.kind == "make" then
      inUse[j.d.a] = (inUse[j.d.a] or 0) + 1
      inUse[j.d.b] = (inUse[j.d.b] or 0) + 1
    end
  end
  -- 1. 目标
  local i = 1
  while i <= #s.targets do
    local t = s.targets[i]
    if lib.has(t) and not jobs.locks[t] then
      util.log("目标完成：%s", db.name(t))
      table.remove(s.targets, i)
      M.targetMsg[t] = nil
      s.changed = true
    else
      local steps, err = planner.plan(t)
      if not steps then
        M.targetMsg[t] = err
      else
        local est = M.estimate(steps)
        M.targetMsg[t] = string.format("还需 %d 步%s", #steps,
          est and ("，预计 " .. util.fmtTime(est)) or "")
        for _, st in ipairs(steps) do
          if activeCount() >= limit then break end
          -- 亲本雄蜂留一点余量再开工（造亲本公主蜂每代消耗 1 只 A 雄蜂），
          -- 不够时由补库存任务先补，避免把亲本的雄蜂用光又得重新培育
          -- 两个亲本都要有公主蜂在库：这样补库存随时能把雄蜂补回来
          if not lib.has(st.result) and not jobs.locks[st.result]
            and lib.princesses(st.a) >= 1 and lib.princesses(st.b) >= 1
            and lib.spare(st.a) >= cfg.parentReserve * ((inUse[st.a] or 0) + 1)
            and lib.spare(st.b) >= (inUse[st.b] or 0) + 1 then
            inUse[st.a] = (inUse[st.a] or 0) + 1
            inUse[st.b] = (inUse[st.b] or 0) + 1
            addJob(jobs.new("make", st.result, { a = st.a, b = st.b, mutation = st.mutation }))
            util.log("开始培育 %s ← %s + %s", db.name(st.result), db.name(st.a), db.name(st.b))
          end
        end
      end
      i = i + 1
    end
  end
  -- 2. 补库存
  local refillCap = M.refillLimit()
  local refills = countKind("refill")
  local hasAnalyzer = mach.count("analyzer") > 0
  -- 先补正在培育的任务所用的亲本，再补其它
  local order = {}
  for sp, e in pairs(lib.all()) do
    order[#order + 1] = { sp = sp, e = e, pri = inUse[sp] and 0 or 1, n = e.drones }
  end
  table.sort(order, function(x, y)
    if x.pri ~= y.pri then return x.pri < y.pri end
    return x.n < y.n
  end)
  for _, o in ipairs(order) do
    local sp, e = o.sp, o.e
    if refills >= refillCap then break end
    if e.drones > 0 and lib.needsRefill(sp) and not jobs.locks[sp]
      and (e.princesses > 0 or (hasAnalyzer and e.drones >= 2)) then
      addJob(jobs.new("refill", sp))
      refills = refills + 1
    end
  end
  -- 3. 导入
  if topo.first("import") then
    local has = false
    for _, j in ipairs(s.jobs) do if j.kind == "import" then has = true end end
    if not has and topo.find("import", function(x) return bees.isBee(x) end) then
      addJob(jobs.new("import", "#import"))
    end
  end
  -- 4. 分析物种库里没分析过的蜂（有分析仪、且配置没关掉时）
  if cfg.analyzeLibrary ~= false and topo.first("analyzer") then
    local has = false
    for _, j in ipairs(s.jobs) do if j.kind == "analyze" then has = true end end
    if not has and topo.find("library", function(x) return bees.isBee(x) and not bees.isAnalyzed(x) end) then
      addJob(jobs.new("analyze", "#analyze"))
    end
  end
end

-- 返回 true 表示这一轮搬了东西或推进了阶段：主循环应立即进入下一轮，不睡眠
function M.tick()
  topo.beginTick()
  local moves0 = topo.moves
  local s = M.state
  local now = util.now()
  local changed = s.changed
  s.changed = nil

  -- 推进任务
  for _, j in ipairs(s.jobs) do
    if j.phase ~= "done" and (not j.retryAt or now >= j.retryAt) then
      j.retryAt = nil
      local m0 = topo.moves
      local ok, err = pcall(jobs.step, j)
      if not ok then
        j.blocked = "出错：" .. tostring(err)
        j.retryAt = now + cfg.blockedRetry
        util.log("任务 #%d 出错: %s", j.id, tostring(err))
      elseif not j.changed and topo.moves == m0 and not j.retryAt then
        -- 这一轮什么都没做成（在等机器）：过一会儿再查，省下转运器调用给正在搬东西的任务
        j.retryAt = now + (cfg.pollInterval or 1)
      end
    end
    if j.changed then changed = true end
  end

  -- 清理已完成的任务
  local i = 1
  while i <= #s.jobs do
    local j = s.jobs[i]
    if j.phase == "done" then
      if j.kind == "make" then
        local el = now - j.t0
        local st = s.stats
        st.makeN = (st.makeN or 0) + 1
        st.makeAvg = st.makeAvg and (st.makeAvg * 0.7 + el * 0.3) or el
      end
      jobs.releaseAll(j)
      table.remove(s.jobs, i)
      changed = true
    else
      i = i + 1
    end
  end

  -- 新建任务（每 5 秒一次）
  if now - lastPlan >= 5 then
    lastPlan = now
    local ok, err = pcall(createJobs)
    if not ok then util.log("规划出错: %s", tostring(err)) end
    for _, j in ipairs(s.jobs) do if j.changed then changed = true end end
  end

  if changed then M.save() end
  return changed or topo.moves ~= moves0
end

return M
