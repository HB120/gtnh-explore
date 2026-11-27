-- 通用工具：序列化、文件读写、时间、日志（只存在内存里，不写硬盘）
local util = {}

local computer_ok, computer = pcall(require, "computer")

function util.now()
  if computer_ok and computer and computer.uptime then return computer.uptime() end
  return os.clock()
end

---------------------------------------------------------------- 序列化
local function ser(v, out, indent, seen)
  local t = type(v)
  if t == "string" then
    out[#out + 1] = string.format("%q", v)
  elseif t == "number" or t == "boolean" or t == "nil" then
    out[#out + 1] = tostring(v)
  elseif t == "table" then
    if seen[v] then error("cannot serialize recursive table") end
    seen[v] = true
    out[#out + 1] = "{\n"
    local pad = string.rep(" ", indent + 1)
    -- 先数组部分，再键值部分，保证输出稳定
    local n = #v
    for i = 1, n do
      out[#out + 1] = pad
      ser(v[i], out, indent + 1, seen)
      out[#out + 1] = ",\n"
    end
    local keys = {}
    for k in pairs(v) do
      if not (type(k) == "number" and k >= 1 and k <= n and math.floor(k) == k) then
        keys[#keys + 1] = k
      end
    end
    table.sort(keys, function(a, b)
      local ta, tb = type(a), type(b)
      if ta ~= tb then return ta < tb end
      return a < b
    end)
    for _, k in ipairs(keys) do
      out[#out + 1] = pad
      if type(k) == "string" and k:match("^[%a_][%w_]*$") then
        out[#out + 1] = k
      else
        out[#out + 1] = "["
        ser(k, out, indent + 1, seen)
        out[#out + 1] = "]"
      end
      out[#out + 1] = " = "
      ser(v[k], out, indent + 1, seen)
      out[#out + 1] = ",\n"
    end
    out[#out + 1] = string.rep(" ", indent) .. "}"
    seen[v] = nil
  else
    error("cannot serialize type " .. t)
  end
end

function util.serialize(v)
  local out = {}
  ser(v, out, 0, {})
  return table.concat(out)
end

function util.unserialize(s)
  local fn, err = load("return " .. s, "=data", "t", {})
  if not fn then return nil, err end
  local ok, res = pcall(fn)
  if not ok then return nil, res end
  return res
end

---------------------------------------------------------------- 文件
function util.readFile(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- 先写临时文件再改名，避免写到一半断电导致状态文件损坏
function util.writeFile(path, s)
  local tmp = path .. ".tmp"
  local f, err = io.open(tmp, "w")
  if not f then return nil, err end
  f:write(s)
  f:close()
  local ok_fs, fs = pcall(require, "filesystem")
  if ok_fs and fs and fs.rename then
    if fs.exists(path) then fs.remove(path) end
    fs.rename(tmp, path)
  else
    os.remove(path)
    os.rename(tmp, path)
  end
  return true
end

function util.loadTable(path)
  local s = util.readFile(path)
  if not s then return nil end
  return util.unserialize(s)
end

function util.saveTable(path, t)
  return util.writeFile(path, util.serialize(t))
end

-- 加载一个"return {...}"形式的 Lua 配置文件
function util.loadLuaFile(path)
  local s = util.readFile(path)
  if not s then return nil, "文件不存在: " .. path end
  local fn, err = load(s, "=" .. path, "t", {})
  if not fn then return nil, err end
  local ok, res = pcall(fn)
  if not ok then return nil, res end
  return res
end

---------------------------------------------------------------- 日志（内存环形缓冲）
util.logLines = {}
util.logMax = 12

function util.log(fmt, ...)
  local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
  local t = util.now()
  local line = string.format("[%6.0f] %s", t, msg)
  local L = util.logLines
  L[#L + 1] = line
  while #L > util.logMax do table.remove(L, 1) end
  if util.echo then util.echo(line) end
end

---------------------------------------------------------------- 杂项
function util.count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

function util.shallowCopy(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

function util.fmtTime(sec)
  sec = math.floor(sec or 0)
  if sec < 60 then return sec .. "秒" end
  if sec < 3600 then return string.format("%d分%d秒", math.floor(sec / 60), sec % 60) end
  return string.format("%d时%d分", math.floor(sec / 3600), math.floor(sec % 3600 / 60))
end

function util.startsWith(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end

return util
