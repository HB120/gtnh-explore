-- 蜜蜂自动化 主程序
-- 用法：
--   bee scan            检查机器和箱子识别结果
--   bee init            从游戏读取杂交表（第一次运行或更新整合包后执行）
--   bee find <关键字>    查物种 UID
--   bee plan <物种>      只显示杂交路径，不执行
--   bee add <物种>       添加目标
--   bee del <物种>       删除目标
--   bee lib             显示物种库
--   bee run  或  bee     开始运行（按 Q 安全退出，随时可以重新 bee run 继续）
--   bee reset           清空所有任务和目标（不动箱子里的东西）
--   bee diag            列出所有组件和方法（排查适配器问题）
-- OpenOS 会把 require 过的库缓存到重启为止；先清掉，保证用的是硬盘上最新的文件
for k in pairs(package.loaded) do
  if k == "bee" or k:sub(1, 4) == "bee." then package.loaded[k] = nil end
end
local VERSION = "2026-11-27a"
local shell = require("shell")
local event = require("event")
local term = require("term")

local util = require("bee.util")
local config = require("bee.config")
local bees = require("bee.bees")
local topo = require("bee.topo")
local lib = require("bee.library")
local db = require("bee.db")
local mach = require("bee.machines")
local jobs = require("bee.jobs")
local planner = require("bee.planner")
local sched = require("bee.scheduler")

local args = shell.parse(...)
local cmd = args[1] or "run"

local cfg = config.load()
require("filesystem").makeDirectory(cfg.root .. "/data")
for _, m in ipairs({ bees, topo, lib, db, mach, jobs, sched }) do m.init(cfg) end
local ok_ui, ui = pcall(require, "bee.ui")
if ok_ui then ui.init(cfg) end

local function needDb()
  if not db.load() then
    io.stderr:write("还没有杂交表，请先运行 bee init\n")
    os.exit(1)
  end
end

local function resolve(q)
  if not q then
    io.stderr:write("请给出物种（UID 或名字）\n")
    os.exit(1)
  end
  local r = db.findSpecies(q)
  if #r == 0 then
    io.stderr:write("找不到物种：" .. q .. "（用 bee find 查）\n")
    os.exit(1)
  elseif #r > 1 then
    print("匹配到多个物种，请用完整 UID：")
    for _, u in ipairs(r) do print("  " .. u .. "  " .. db.name(u)) end
    os.exit(1)
  end
  return r[1]
end

-- 显示导入箱里待处理的蜂（lib/plan 是只读命令，不会搬东西）
local function showImport()
  local cnt, n = {}, 0
  for _, node in ipairs(topo.list("import")) do
    for slot, st in pairs(topo.stacks(node)) do
      if slot > 1 and bees.isBee(st) then
        local k = db.name(bees.species(st)) .. ({ drone = " 雄", princess = " 公", queen = " 蜂后" })[bees.beeType(st)]
        cnt[k] = (cnt[k] or 0) + (st.size or 1)
        n = n + (st.size or 1)
      end
    end
  end
  if n == 0 then return end
  local parts = {}
  for k, v in pairs(cnt) do parts[#parts + 1] = k .. "×" .. v end
  table.sort(parts)
  print(string.format("导入箱里有 %d 只蜂待入库：%s", n, table.concat(parts, "  ")))
  print("（导入只在 bee run 运行时进行：整叠印刻成模板后入库）")
end

local ROLE_CN = {
  apiary = "林业蜂箱", analyzer = "分析仪", mutatron = "诱变机", imprinter = "印刻机",
  ancestor = "始祖公主蜂箱", supply = "耗材箱", library = "物种库", waste = "废料箱",
  product = "产物箱", staging = "暂存箱", buffer = "中转箱", import = "导入箱",
}

if cmd == "diag" then
  local component = require("component")
  print("程序版本 " .. VERSION)
  for addr, ctype in component.list() do
    local ok, m = pcall(component.methods, addr)
    local names = {}
    if ok and type(m) == "table" then for k in pairs(m) do names[#names + 1] = tostring(k) end end
    table.sort(names)
    local s = table.concat(names, " ")
    if ctype == "transposer" or ctype == "gpu" or ctype == "screen" or ctype == "filesystem"
      or ctype == "computer" or ctype == "eeprom" or ctype == "keyboard" then
      s = "(" .. #names .. " 个方法)"
    end
    print(addr:sub(1, 8) .. "  " .. tostring(ctype) .. "  " .. s)
  end
  print("适配器检测：" .. (db.findAdapter() and "找到" or "没找到"))

elseif cmd == "scan" then
  topo.scan()
  print("== 识别结果 ==")
  local roles = {}
  for r in pairs(topo.byRole) do roles[#roles + 1] = r end
  table.sort(roles)
  for _, r in ipairs(roles) do
    for _, n in ipairs(topo.byRole[r]) do
      local acc = {}
      for _, a in ipairs(n.access) do acc[#acc + 1] = a.addr:sub(1, 4) .. ":" .. a.side end
      print(string.format("  %-8s %s  [%s]", ROLE_CN[r] or r, n.label, table.concat(acc, " ")))
    end
  end
  if #topo.unknown > 0 then
    print("== 未识别（没有标记物、或机器名不匹配）==")
    for _, u in ipairs(topo.unknown) do
      print(string.format("  %s:%d  名字=%s  格数=%d  第1格=%s", u.addr:sub(1, 4), u.side, u.name, u.size,
        tostring(u.label)))
    end
  end
  print("== 检查 ==")
  local must = { "apiary", "mutatron", "imprinter", "ancestor", "supply", "library", "waste", "staging" }
  local okAll = true
  for _, r in ipairs(must) do
    if #topo.list(r) == 0 then print("  缺少：" .. ROLE_CN[r]); okAll = false end
  end
  if #topo.list("analyzer") == 0 then print("  提示：没有分析仪，公主蜂丢失后无法自动重建") end
  -- 连通性：所有节点都要能到达物种库/废料箱/暂存箱
  local hub = topo.first("staging")
  if hub then
    for id, n in pairs(topo.nodes) do
      if n ~= hub and not topo.route(n, hub) then
        print("  无法连通：" .. id .. " → 暂存箱（相邻两个转运器要共同接触一个暂存箱）")
        okAll = false
      end
    end
  end
  for _, n in ipairs(topo.list("imprinter")) do
    if not topo.stackAt(n, mach.SLOT.imprinter.template) then
      print("  印刻机 " .. n.label .. " 没有插模板")
    end
  end
  -- 耗材箱：显示物品 ID，方便核对 config.items
  for _, n in ipairs(topo.list("supply")) do
    local found = false
    for slot, st in pairs(topo.stacks(n)) do
      if slot > 1 then
        local tag = bees.isLabware(st) and "  ← 识别为器皿" or ""
        if tag ~= "" then found = true end
        print(string.format("  耗材箱 %s 第%d格: %s (%s)%s", n.label, slot, st.label or "?", st.name, tag))
      end
    end
    if not found then print("  耗材箱里没有识别到器皿（检查 config.items.labware）") end
  end
  -- 流体：诱变机诱变剂、分析仪蜂蜜
  for _, n in ipairs(topo.list("mutatron")) do
    print(string.format("  诱变机 %s 诱变剂 %d mB", n.label, topo.fluid(n, "mutagen")))
  end
  for _, n in ipairs(topo.list("analyzer")) do
    print(string.format("  分析仪 %s 蜂蜜 %d mB", n.label, topo.fluid(n, "honey")))
  end
  if okAll then print("  全部就绪") end

elseif cmd == "init" then
  print("正在从游戏读取杂交表……")
  local data, err = db.build(function(i, n, uid)
    if i % 20 == 0 or i == n then
      io.write(string.format("\r  %d/%d %-40s", i, n, uid))
    end
  end)
  print()
  if not data then io.stderr:write(err .. "\n"); os.exit(1) end
  local nsp, nm = 0, 0
  for _ in pairs(data.species) do nsp = nsp + 1 end
  for _, l in pairs(data.mutations) do nm = nm + #l end
  print(string.format("完成：%d 个物种，%d 条杂交", nsp, nm))
  db.load()
  db.writeConditionTemplate()
  print("已生成/更新 " .. cfg.root .. "/conditions.lua（特殊条件提示，可以手动编辑）")

elseif cmd == "find" then
  needDb()
  local q = (args[2] or ""):lower()
  local n = 0
  for uid, s in pairs(db.data.species) do
    if uid:lower():find(q, 1, true) or (s.name or ""):find(args[2] or "", 1, true) then
      print(string.format("  %-40s %s", uid, s.name or ""))
      n = n + 1
    end
  end
  print(n .. " 个结果")

elseif cmd == "plan" then
  needDb()
  topo.scan()
  local uid = resolve(args[2])
  local steps, err = planner.plan(uid)
  if not steps then print(err); showImport(); os.exit(1) end
  if #steps == 0 then print(db.name(uid) .. " 已在物种库") os.exit(0) end
  print(string.format("%s 需要 %d 步：", db.name(uid), #steps))
  for i, s in ipairs(steps) do
    local mark = db.MUTATRON_REQUIREMENTS[s.result] and "  [需满足条件]" or ""
    print(string.format("  %2d. %s ← %s(公主) + %s(雄)%s", i, db.name(s.result), db.name(s.a), db.name(s.b), mark))
  end

elseif cmd == "add" then
  needDb()
  sched.load()
  local uid = resolve(args[2])
  if sched.addTarget(uid) then print("已添加目标：" .. db.name(uid)) else print("目标已存在") end

elseif cmd == "del" then
  needDb()
  sched.load()
  local uid = resolve(args[2])
  if sched.removeTarget(uid) then print("已删除目标（进行中的任务会继续做完当前物种）") else print("没有这个目标") end

elseif cmd == "lib" then
  needDb()
  topo.scan()
  local all = lib.all()
  local list = {}
  for sp, e in pairs(all) do list[#list + 1] = { sp = sp, e = e } end
  table.sort(list, function(a, b) return db.name(a.sp) < db.name(b.sp) end)
  for _, x in ipairs(list) do
    print(string.format("  %-20s %2d 雄  %d 公  %s", db.name(x.sp), x.e.drones, x.e.princesses, x.sp))
  end
  print(#list .. " 个物种")
  showImport()

elseif cmd == "reset" then
  io.write("确定清空所有任务和目标？机器里正在处理的蜂需要你手动取出。(y/N) ")
  if (io.read() or ""):lower() == "y" then
    util.saveTable(cfg.root .. "/data/state.db", { targets = {}, jobs = {}, nextId = 1, stats = {} })
    print("已清空")
  end

elseif cmd == "run" then
  needDb()
  topo.scan()
  sched.load()
  topo.sweepBuffers()
  lib.scan()
  util.log("启动：%d 个任务，%d 个目标", #sched.state.jobs, #sched.state.targets)
  local lastDraw = -math.huge
  while true do
    local ok, busy = pcall(sched.tick)
    if not ok then util.log("出错: %s", tostring(busy)); busy = false end
    if util.now() - lastDraw >= 1 then
      lastDraw = util.now()
      if ok_ui then pcall(ui.draw, sched) end
    end
    -- 有活干时不睡眠（只让出一个游戏刻），空闲时才等 tickInterval
    local ev, _, ch = event.pull(busy and 0 or cfg.tickInterval, "key_down")
    if ev == "key_down" and (ch == string.byte("q") or ch == string.byte("Q")) then
      sched.save()
      term.clear()
      print("已保存状态并退出。重新运行 bee run 继续。")
      break
    elseif ev == "key_down" and (ch == string.byte("a") or ch == string.byte("A")) then
      -- 运行中添加目标
      term.clear()
      io.write("输入要培育的物种（UID 或名字，回车取消）：")
      local q = term.read()
      q = q and q:gsub("%s+$", "") or ""
      if q ~= "" then
        local r = db.findSpecies(q)
        if #r == 1 then
          sched.addTarget(r[1])
          util.log("添加目标：%s", db.name(r[1]))
        else
          util.log("找不到唯一匹配的物种：%s（%d 个匹配）", q, #r)
        end
      end
      lastDraw = -math.huge
    end
  end

else
  print("未知命令：" .. cmd)
  print("可用：scan init find plan add del lib run reset diag")
end
