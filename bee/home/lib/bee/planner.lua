-- 杂交路径规划：从目标物种往回推，直到物种库里已有的物种
local db = require("bee.db")
local lib = require("bee.library")

local M = {}
local INF = math.huge

-- 返回 steps（按依赖排好序的 {result, a, b, mutation}），或 nil, 错误信息
-- have(uid) 判断物种是否已在库（默认：库里有雄蜂）
function M.plan(target, have)
  have = have or function(sp) return lib.has(sp) end
  local cost, best, visiting = {}, {}, {}

  local function c(sp)
    if have(sp) then return 0 end
    if cost[sp] then return cost[sp] end
    if visiting[sp] then return INF end -- 环
    visiting[sp] = true
    local bestCost, bestM = INF, nil
    for _, m in ipairs(db.parents(sp)) do
      local ca = c(m.a)
      if ca < INF then
        local cb = c(m.b)
        local total = ca + cb + 1
        -- 同代价时优先选两个亲本都已在库的
        if total < bestCost or (total == bestCost and bestM and ca + cb == 0) then
          bestCost, bestM = total, m
        end
      end
    end
    visiting[sp] = nil
    cost[sp] = bestCost
    best[sp] = bestM
    return bestCost
  end

  if c(target) == INF then
    return nil, M.missingBases(target, have)
  end

  local steps, done = {}, {}
  local function expand(sp)
    if have(sp) or done[sp] then return end
    done[sp] = true
    local m = best[sp]
    -- 让库里雄蜂多的一方当公主蜂那一侧（造公主蜂要消耗几只雄蜂）
    local a, b = m.a, m.b
    expand(a)
    expand(b)
    steps[#steps + 1] = { result = sp, a = a, b = b, mutation = m }
  end
  expand(target)
  return steps
end

-- 目标不可达时，列出缺失的基础物种（没有杂交来源、库里也没有）
function M.missingBases(target, have)
  local missing, seen = {}, {}
  local function walk(sp, depth)
    if seen[sp] or have(sp) or depth > 12 then return end
    seen[sp] = true
    local ps = db.parents(sp)
    if #ps == 0 then
      missing[#missing + 1] = sp
      return
    end
    for _, m in ipairs(ps) do
      walk(m.a, depth + 1)
      walk(m.b, depth + 1)
    end
  end
  walk(target, 0)
  table.sort(missing)
  local names = {}
  for i, sp in ipairs(missing) do
    if i > 15 then names[#names + 1] = "..."; break end
    names[#names + 1] = db.name(sp) .. "(" .. sp .. ")"
  end
  return "无法到达目标。库里缺少这些基础物种中的至少一部分。\n" ..
    "把它们的纯种公主蜂和雄蜂放进导入箱，再运行 bee run（导入只在运行时进行）：\n  " ..
    table.concat(names, "\n  ")
end

return M
