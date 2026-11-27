-- 物品识别：蜂的类型、物种、是否纯种
local M = {}

local cfg

function M.init(config) cfg = config end

function M.isEmpty(stack)
  return stack == nil or stack.name == nil or (stack.size or 0) <= 0
end

function M.isBee(stack)
  return not M.isEmpty(stack) and type(stack.individual) == "table"
    and (stack.individual.type == nil or stack.individual.type == "bee")
end

-- "queen" / "princess" / "drone" / nil
function M.beeType(stack)
  if not M.isBee(stack) then return nil end
  local n = stack.name or ""
  if n:find("Queen") then return "queen" end
  if n:find("Princess") then return "princess" end
  if n:find("Drone") then return "drone" end
  return nil
end

-- 显性物种 UID（未分析也能读到）
function M.species(stack)
  if not M.isBee(stack) then return nil end
  return stack.individual.ident
end

function M.isAnalyzed(stack)
  return M.isBee(stack) and stack.individual.isAnalyzed == true
end

function M.isNatural(stack)
  return M.isBee(stack) and stack.individual.isNatural == true
end

local function speciesUid(chromo)
  if type(chromo) ~= "table" then return nil end
  local s = chromo.species
  if type(s) == "table" then return s.uid end
  return s
end

-- 物种染色体两条都是 uid（需要已分析）
function M.isPureSpecies(stack, uid)
  if not M.isAnalyzed(stack) then return nil end
  local ind = stack.individual
  return speciesUid(ind.active) == uid and speciesUid(ind.inactive) == uid
end

-- 两条物种染色体里至少有一条是 uid（需要已分析）
function M.carries(stack, uid)
  if not M.isAnalyzed(stack) then return false end
  local ind = stack.individual
  return speciesUid(ind.active) == uid or speciesUid(ind.inactive) == uid
end

function M.isLabware(stack)
  return not M.isEmpty(stack) and stack.name:find(cfg.items.labware) ~= nil
end

function M.isWasteItem(stack)
  return not M.isEmpty(stack) and stack.name:find(cfg.items.waste) ~= nil
end

function M.describe(stack)
  if M.isEmpty(stack) then return "空" end
  if M.isBee(stack) then
    return string.format("%s(%s)x%d", M.species(stack) or "?", M.beeType(stack) or "?", stack.size or 1)
  end
  return string.format("%sx%d", stack.label or stack.name, stack.size or 1)
end

return M
