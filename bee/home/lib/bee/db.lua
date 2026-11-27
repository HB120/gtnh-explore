-- 杂交数据：从适配器读取全部杂交表并缓存到硬盘；特殊条件数据库
local component = require("component")
local util = require("bee.util")

local M = {}
local cfg
M.data = nil       -- { species = {uid -> {name,temperature,humidity}}, mutations = {resultUid -> {{a,b,chance,cond}}} }
M.conditions = {}  -- 手动维护：resultUid -> 提示文字

-- GTNH 2.9.0 config/gendustry/overrides/tuning.cfg 里设为 REQUIREMENTS 的物种：
-- 诱变机对它们会检查杂交条件（在诱变机所在位置判定），其余物种诱变机直接无视条件
M.MUTATRON_REQUIREMENTS = {
  ["forestry.speciesLeporine"] = true,
  ["forestry.speciesMerry"] = true,
  ["forestry.speciesTipsy"] = true,
  ["forestry.speciesTricky"] = true,
  ["extrabees.species.chad"] = true,
  ["gregtech.bee.speciesCosmicneutronium"] = true,
  ["gregtech.bee.speciesInfinitycatalyst"] = true,
  ["gregtech.bee.speciesInfinity"] = true,
  ["gregtech.bee.speciesAmericium"] = true,
  ["gregtech.bee.speciesEuropium"] = true,
  ["gregtech.bee.speciesKevlar"] = true,
  ["gregtech.bee.speciesDrake"] = true,
}

function M.init(config) cfg = config end

local function dataPath() return cfg.root .. "/data/mutations.db" end
local function condPath() return cfg.root .. "/conditions.lua" end

-- 注意：component.methods 返回 方法名 -> 是否直接调用（布尔值），
-- Forestry 的方法不是直接调用，值是 false，所以只能判断"键是否存在"
function M.findAdapter()
  local seen = {}
  for addr, ctype in component.list() do
    local ok, methods = pcall(component.methods, addr)
    if ok and type(methods) == "table" and methods.getBeeParents ~= nil and methods.listAllSpecies ~= nil then
      return component.proxy(addr)
    end
    local okp, p = pcall(component.proxy, addr)
    if okp and p and p.getBeeParents ~= nil and p.listAllSpecies ~= nil then return p end
    if tostring(ctype):find("apiculture") or tostring(ctype):find("bee") then
      local names = {}
      if ok and type(methods) == "table" then for k in pairs(methods) do names[#names + 1] = k end end
      table.sort(names)
      seen[#seen + 1] = addr:sub(1, 8) .. " " .. tostring(ctype) .. " 方法: " .. table.concat(names, " ")
    end
  end
  return nil, seen
end

local function asList(t)
  -- OC 把 Java 集合转成 Lua 表；兼容 {n=..} 和普通数组
  local r = {}
  if type(t) ~= "table" then return r end
  for _, v in pairs(t) do
    if type(v) == "table" then r[#r + 1] = v end
  end
  return r
end

-- 从游戏里重新生成杂交表（几百次调用，需要一点时间）
function M.build(progress)
  local ad, seen = M.findAdapter()
  if not ad then
    local msg = "找不到带 getBeeParents 的适配器（适配器要贴着林业蜂箱）"
    if seen and #seen > 0 then msg = msg .. "\n找到的蜂相关组件：\n  " .. table.concat(seen, "\n  ") end
    return nil, msg
  end
  local data = { species = {}, mutations = {} }
  local function addSpecies(a)
    if type(a) == "table" and a.uid and not data.species[a.uid] then
      data.species[a.uid] = { name = a.name, temperature = a.temperature, humidity = a.humidity }
    end
  end
  local all = asList(ad.listAllSpecies())
  for i, sp in ipairs(all) do
    addSpecies(sp)
    if progress then progress(i, #all, sp.uid) end
    local muts = asList(ad.getBeeParents(sp.uid))
    local list = {}
    for _, m in ipairs(muts) do
      if m.allele1 and m.allele2 then
        addSpecies(m.allele1)
        addSpecies(m.allele2)
        local cond = {}
        for _, c in pairs(m.specialConditions or {}) do
          if type(c) == "string" then cond[#cond + 1] = c end
        end
        list[#list + 1] = { a = m.allele1.uid, b = m.allele2.uid, chance = m.chance, cond = cond }
      end
    end
    data.mutations[sp.uid] = list
  end
  local fs = require("filesystem")
  fs.makeDirectory(cfg.root .. "/data")
  util.saveTable(dataPath(), data)
  M.data = data
  return data
end

function M.load()
  M.data = util.loadTable(dataPath())
  local c = util.loadLuaFile(condPath())
  M.conditions = type(c) == "table" and c or {}
  return M.data ~= nil
end

function M.name(uid)
  local s = M.data and M.data.species[uid]
  return (s and s.name) or uid
end

function M.parents(uid)
  return (M.data and M.data.mutations[uid]) or {}
end

-- 按 UID、中文名或 UID 后缀查找物种，返回匹配列表
function M.findSpecies(q)
  local res = {}
  if not M.data then return res end
  if M.data.species[q] then return { q } end
  local ql = q:lower()
  for uid, s in pairs(M.data.species) do
    local ul = uid:lower()
    if s.name == q or ul == ql or ul:sub(-#ql - 7) == "species" .. ql or ul:sub(-#ql - 1) == "." .. ql then
      res[#res + 1] = uid
    end
  end
  table.sort(res)
  return res
end

-- 诱变时如果条件不满足，屏幕上显示的提示
function M.conditionHint(result, mutation)
  if M.conditions[result] then return M.conditions[result] end
  if mutation and mutation.cond and #mutation.cond > 0 then
    return table.concat(mutation.cond, "；")
  end
  return "条件不满足（请在 conditions.lua 里补充说明）"
end

-- 生成条件数据库模板：列出所有诱变机会检查条件的物种及游戏给出的条件原文
function M.writeConditionTemplate()
  local lines = {
    "-- 特殊条件数据库：诱变机在\"条件不满足\"时显示的提示",
    "-- 键是结果物种 UID，值是提示文字。诱变机的条件在【诱变机自身的位置】判定，",
    "-- 例如\"需要下方有某方块\"指的是诱变机下方。",
    "return {",
  }
  local uids = {}
  for uid in pairs(M.MUTATRON_REQUIREMENTS) do uids[#uids + 1] = uid end
  table.sort(uids)
  for _, uid in ipairs(uids) do
    local conds = {}
    for _, m in ipairs(M.parents(uid)) do
      for _, c in ipairs(m.cond or {}) do conds[#conds + 1] = c end
    end
    local hint = M.conditions[uid] or (#conds > 0 and table.concat(conds, "；") or "请填写")
    lines[#lines + 1] = string.format("  [%q] = %q, -- %s", uid, hint, M.name(uid))
  end
  lines[#lines + 1] = "}"
  util.writeFile(condPath(), table.concat(lines, "\n") .. "\n")
end

return M
