-- 联网安装（多人服务器、拿不到存档文件夹时用）。需要电脑里有因特网卡。
-- 先把整个 bee 文件夹放到你自己的 GitHub 仓库（或任何公网可访问的地方），然后在 OC 里：
--   wget -f https://raw.githubusercontent.com/<你的用户名>/<仓库>/main/bee/tools/install.lua /tmp/install.lua
--   /tmp/install.lua https://raw.githubusercontent.com/<你的用户名>/<仓库>/main/bee
-- 注意：GTNH 默认禁止访问局域网/本机地址，所以不能用电脑上临时开的 http 服务。
local shell = require("shell")
local fs = require("filesystem")

local base = ...
if not base then
  print("用法: install <仓库里 bee 文件夹的 raw 地址>")
  return
end
base = base:gsub("/+$", "")

local files = {
  "home/bin/bee.lua",
  "home/lib/bee/util.lua",
  "home/lib/bee/config.lua",
  "home/lib/bee/bees.lua",
  "home/lib/bee/topo.lua",
  "home/lib/bee/library.lua",
  "home/lib/bee/db.lua",
  "home/lib/bee/planner.lua",
  "home/lib/bee/machines.lua",
  "home/lib/bee/jobs.lua",
  "home/lib/bee/scheduler.lua",
  "home/lib/bee/ui.lua",
}

fs.makeDirectory("/home/bin")
fs.makeDirectory("/home/lib/bee")
fs.makeDirectory("/home/bee/data")

local function get(rel, dst)
  local ok = shell.execute("wget -fq " .. base .. "/" .. rel .. " " .. dst)
  if not ok then error("下载失败: " .. rel) end
  print("  " .. dst)
end

for _, f in ipairs(files) do
  get(f, "/" .. f)
end
if not fs.exists("/home/bee/config.lua") then
  get("home/bee/config.lua", "/home/bee/config.lua")
else
  print("  保留已有的 /home/bee/config.lua")
end
print("安装完成。运行 bee scan 检查识别结果。")
