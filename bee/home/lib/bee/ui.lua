-- 屏幕显示
local term = require("term")
local unicode = require("unicode")
local util = require("bee.util")
local db = require("bee.db")
local lib = require("bee.library")

local M = {}
local cfg

function M.init(config) cfg = config end

local PHASE = {
  start = "进行中",
  anc_imprint = "印刻始祖公主蜂",
  build_breed = "培育亲本公主蜂",
  mutate = "诱变",
  queen_imprint = "印刻蜂后",
  queen_breed = "蜂后产后代",
  offspring_imprint = "印刻后代",
  breed = "繁育补库存",
  rebuild_imprint = "重建公主蜂·印刻",
  rebuild_breed = "重建公主蜂·杂交",
  rebuild_analyze = "重建公主蜂·分析",
  done = "完成",
}
local KIND = { make = "培育", refill = "补库", import = "导入", analyze = "分析" }

local function fit(s, w)
  if unicode.wlen(s) <= w then return s end
  local r = ""
  for i = 1, unicode.len(s) do
    local c = unicode.sub(s, i, i)
    if unicode.wlen(r .. c) > w - 1 then break end
    r = r .. c
  end
  return r .. "…"
end

function M.draw(sched)
  local w, h = term.getViewport()
  local lines = {}
  local function add(s) lines[#lines + 1] = fit(s, w) end
  local s = sched.state
  local now = util.now()

  local nm, nr = 0, 0
  for _, j in ipairs(s.jobs) do
    if j.kind == "make" then nm = nm + 1 elseif j.kind == "refill" then nr = nr + 1 end
  end
  add(string.format("== 蜜蜂自动化 == 培育 %d/%d 补库 %d/%d  [A] 添加目标 [Q] 退出",
    nm, sched.limit(), nr, sched.refillLimit()))
  add("-- 目标 --")
  if #s.targets == 0 then add("  （无。用 bee add <物种> 添加）") end
  for _, t in ipairs(s.targets) do
    local msg = sched.targetMsg[t] or "规划中"
    local first = msg:match("^[^\n]*")
    add(string.format("  %s: %s", db.name(t), first))
    if msg:find("\n") then
      for l in msg:gmatch("\n([^\n]*)") do add("    " .. l) end
    end
  end
  add("-- 任务 --")
  for _, j in ipairs(s.jobs) do
    local name = (j.kind == "import" or j.kind == "analyze") and "" or db.name(j.sp)
    add(string.format("  #%d %s %s · %s (%s)", j.id, KIND[j.kind] or j.kind, name,
      PHASE[j.phase] or j.phase, util.fmtTime(now - (j.phaseT or now))))
    if j.blocked then
      add("     ! " .. j.blocked)
    elseif j.info then
      add("       " .. j.info)
    end
  end
  local all = lib.all()
  local nsp, low = 0, {}
  for sp, e in pairs(all) do
    nsp = nsp + 1
    if e.drones < cfg.droneTarget or e.princesses < cfg.princessTarget then
      low[#low + 1] = string.format("%s %d雄/%d公", db.name(sp), e.drones, e.princesses)
    end
  end
  add(string.format("-- 物种库：%d 种，未满 %d 种 --", nsp, #low))
  if #low > 0 then add("  " .. table.concat(low, "  ")) end
  add("-- 日志 --")
  local room = h - #lines
  local L = util.logLines
  for i = math.max(1, #L - room + 1), #L do add(L[i]) end

  term.clear()
  for i = 1, math.min(#lines, h) do
    term.setCursor(1, i)
    term.write(lines[i])
  end
end

return M
