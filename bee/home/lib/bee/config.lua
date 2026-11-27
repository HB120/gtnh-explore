-- 读取 /home/bee/config.lua，缺的项用默认值补齐
local util = require("bee.util")

local M = {}

M.root = "/home/bee"

local defaults = {
  markers = {
    ancestor = "始祖公主蜂", supply = "耗材", library = "物种库", waste = "废料",
    product = "产物", staging = "暂存", buffer = "中转", import = "导入",
  },
  machines = {
    apiary    = { pattern = "apiculture",            size = 12 },
    analyzer  = { pattern = "for%.core",             size = 12 },
    mutatron  = { pattern = "gendustry%.mutatron$",  size = 4 },
    imprinter = { pattern = "gendustry%.imprinter$", size = 4 },
  },
  overrides = {},
  items = { labware = "gendustry:Labware", waste = "gendustry:Waste" },
  droneTarget = 16,
  princessTarget = 1,
  parentReserve = 4,
  mutagenPerRun = 5000,
  honeyPerAnalyze = 100,
  labwareKeep = 4,
  maxParallel = 0,
  maxRefill = 0,
  hopRoles = { "staging", "buffer" },
  analyzeLibrary = true,
  imprintStall = 120,
  pollInterval = 1,
  conditionRetry = 30,
  chestRefresh = 5,
  tickInterval = 0.2,
  blockedRetry = 5,
  apiaryWarnTime = 600,
}

local function merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table" then
      merge(dst[k], v)
    elseif dst[k] == nil then
      dst[k] = v
    end
  end
  return dst
end

function M.load(root)
  root = root or M.root
  M.root = root
  local cfg, err = util.loadLuaFile(root .. "/config.lua")
  if not cfg then
    io.stderr:write("配置文件读取失败，使用默认值: " .. tostring(err) .. "\n")
    cfg = {}
  end
  merge(cfg, defaults)
  cfg.root = root
  return cfg
end

return M
