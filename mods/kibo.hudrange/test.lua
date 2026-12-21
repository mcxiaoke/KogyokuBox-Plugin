-- 离线行为测试：用假 ctx 跑一遍状态机，不依赖游戏。
local path = arg and arg[0] and arg[0]:gsub("test%.lua$", "main.lua") or "main.lua"
local mod = assert(loadfile(path))()

local SQUARE = 5000 * 5000

local function new_ctx(opts)
  opts = opts or {}
  local manager = { outer = 1225, hud = 100, tag = 7, count = 3 }
  local scene = { tag = 11 }
  local world = { type = "AzurWorld" }
  local aoi = { scale = 1.0, refreshes = 0, tag = 21 }
  local keys = {}
  local writes = 0
  local state_files = opts.state_files or {}
  local records = opts.records or {}
  local lua_mgr = { tag = "LuaManager" }
  local svc = { map = { m_Server = { m_ObjectServerDatas = { values = {} } } } }
  local map_svc = svc.map
  local srv = map_svc.m_Server
  local dict = srv.m_ObjectServerDatas
  local vals = { enum = true }
  local en = { idx = 0 }
  local function find_record(oid)
    for _, rec in ipairs(records) do
      if rec.objectId == oid then return rec end
    end
  end
  local g = {
    find = function(ns, name)
      if name == "LuaManager" then return lua_mgr end
      if name == "WorldAOIMgr" then return aoi end
      return world
    end,
  }
  function g.get(obj, field)
    if obj == scene and field == "<service>k__BackingField" then return scene end
    if field == "m_MainScreenOuterDistanceSqr" then return obj.outer end
    if field == "m_MainScreenHudDistanceSqr" then return obj.hud end
    if field == "m_MainScreenTipsTargets" then return { Count = obj.count } end
    if obj == svc and field == "map" then return map_svc end
    if obj == map_svc and field == "m_Server" then return srv end
    if obj == srv and field == "m_ObjectServerDatas" then return dict end
    if type(obj) == "table" and obj[field] ~= nil then return obj[field] end
  end
  function g.set(obj, field, value)
    writes = writes + 1
    if field == "m_MainScreenOuterDistanceSqr" then obj.outer = value end
    if field == "m_MainScreenHudDistanceSqr" then obj.hud = value end
  end
  function g.invoke(obj, method, args, val)
    if method == "get_SpecialMonsterHudManager" then return manager end
    if method == "GetHashCode" then return obj.tag end
    if method == "get_Instance" then return world end
    if method == "get_CurWorldId" and obj == world then return opts.world_id or 101 end
    if method == "get_AOI" then return aoi end
    if method == "get_AOIRangeScale" then return aoi.scale end
    if method == "set_AOIRangeScale" then aoi.scale = val; return true end
    if method == "RefreshCurGetter" then aoi.refreshes = aoi.refreshes + 1; return true end
    if obj == world and method == "get_service" then return svc end
    if obj == dict and method == "get_Values" then return vals end
    if obj == vals and method == "GetEnumerator" then en.idx = 0; return en end
    if obj == en and method == "MoveNext" then
      en.idx = en.idx + 1
      return en.idx <= #records
    end
    if obj == en and method == "get_Current" then return records[en.idx] end
    if obj == dict and method == "get_Item" then return find_record(val) end
    if obj == manager and method == "hadVaildSpecialMon" then return true end
    if obj == lua_mgr and method == "IsLuaStarted" then return true end
    if obj == lua_mgr and method == "DoString" then
      local code = tostring(val or "")
      if code:find("known_targets.txt", 1, true) then
        return { state_files["known_targets.txt"] or "" }
      end
      return { "" }
    end
    if method == "GetValue" then return obj[1] end
  end
  local settings = {
    range_m = 5000,
    pulse_sec = 5,
    always_on = opts.always_on or false,
    aoi_enabled = opts.aoi_enabled or false,
    aoi_scale = opts.aoi_scale or 3.0,
  }
  local ctx
  ctx = {
    game = g,
    session = {},
    world_ready = function() return opts.ready ~= false end,
    key_down = function(vk) return keys[vk] == true end,
    setting = function(key, default)
      if settings[key] == nil then return default end
      return settings[key]
    end,
    report = function(state, message) ctx.last = message end,
    write_state = function(name, text) state_files[name] = text end,
    log = function(message) ctx.logs = (ctx.logs or "") .. tostring(message) .. "\n" end,
  }
  return ctx, manager, keys, function() return writes end, settings, aoi, state_files
end

local function ticks(ctx, seconds)
  local left = seconds
  while left > 0 do
    mod.on_tick(ctx, 0.1)
    left = left - 0.1
  end
end

local failed = 0
local function check(name, ok)
  if ok then
    print("ok   " .. name)
  else
    failed = failed + 1
    print("FAIL " .. name)
  end
end

-- 1. 进图自动扫 3 秒后还原原值
local ctx, manager = new_ctx()
mod.on_start(ctx)
ticks(ctx, 0.9)
check("进图后拉到配置距离", manager.outer == SQUARE)
check("上报带发现数量", tostring(ctx.last):find("发现=3", 1, true) ~= nil)
ticks(ctx, 3.4)
check("自动扫描结束回到 1225", manager.outer == 1225)

-- 2. 待机不再写内存
local writes_idle = 0
local before = nil
for _ = 1, 20 do
  mod.on_tick(ctx, 0.1)
  if manager.outer ~= 1225 then writes_idle = writes_idle + 1 end
end
check("待机保持 1225", writes_idle == 0)

-- 3. 按 V 扫 5 秒
local ctx2, manager2, keys2 = new_ctx()
mod.on_start(ctx2)
ticks(ctx2, 0.4)
keys2[0x56] = true
ticks(ctx2, 0.2)
keys2[0x56] = false
ticks(ctx2, 0.2)
check("按 V 后拉远", manager2.outer == SQUARE)
ticks(ctx2, 5.2)
check("5 秒后还原", manager2.outer == 1225)

-- 4. F9 常驻
local ctx3, manager3, keys3 = new_ctx()
mod.on_start(ctx3)
ticks(ctx3, 0.4)
keys3[0x78] = true
ticks(ctx3, 0.2)
keys3[0x78] = false
ticks(ctx3, 2.0)
check("F9 常驻保持拉远", manager3.outer == SQUARE)

-- 5. 停用还原
mod.on_stop(ctx3)
check("on_stop 还原 1225", manager3.outer == 1225)

-- 6. 离开世界还原
local ctx4, manager4 = new_ctx()
mod.on_start(ctx4)
ticks(ctx4, 0.4)
check("进入世界拉远", manager4.outer == SQUARE)
ctx4.world_ready = function() return false end
mod.on_tick(ctx4, 0.1)
check("离开世界后还原", manager4.outer == 1225)

-- 7. 工具箱开关现场切换（command）
local ctx5, manager5, _, _, settings5 = new_ctx()
mod.on_start(ctx5)
ticks(ctx5, 0.4)
settings5.command = "on:1"
ticks(ctx5, 0.4)
check("工具箱开启后常驻", manager5.outer == SQUARE)
settings5.command = "off:2"
ticks(ctx5, 0.4)
check("工具箱关闭后还原", manager5.outer == 1225)

-- 8. 待机时发现新特殊奇波自动触发 5 秒脉冲扫描
local ctx6, manager6 = new_ctx()
manager6.count = 0
mod.on_start(ctx6)
ticks(ctx6, 4.0)
check("初始扫描后待机 1225", manager6.outer == 1225)
manager6.count = 1
ticks(ctx6, 1.3)
check("发现新目标自动脉冲拉远", manager6.outer == SQUARE)
ticks(ctx6, 5.4)
check("自动脉冲 5 秒后还原 1225", manager6.outer == 1225)

-- 9. 内置 AOI 开关：开启拉大、改倍率、关闭还原、停用还原
local ctx7, _, _, _, settings7, aoi7 = new_ctx()
mod.on_start(ctx7)
ticks(ctx7, 0.4)
check("AOI 默认关闭保持 1.0", aoi7.scale == 1.0)
settings7.aoi_enabled = true
settings7.aoi_scale = 3.5
ticks(ctx7, 0.4)
check("开启 AOI 后设为 3.5", aoi7.scale == 3.5 and aoi7.refreshes >= 1)
check("状态附带 AOI 标记", tostring(ctx7.last):find("AOI x3.5", 1, true) ~= nil)
settings7.aoi_enabled = false
ticks(ctx7, 0.4)
check("关闭 AOI 后还原 1.0", aoi7.scale == 1.0)
settings7.aoi_enabled = true
ticks(ctx7, 0.4)
check("再次开启 AOI", aoi7.scale == 3.5)
mod.on_stop(ctx7)
check("on_stop 还原 AOI 为 1.0", aoi7.scale == 1.0)

-- 10. 自定义快捷键与修饰键（工具箱写入平台按键枚举，模组转换为 VK；默认仍是 V/F9）
local ctx8, manager8, keys8, _, settings8 = new_ctx()
settings8.hotkey_scan_vk = "23" -- 平台键 F8 -> VK 0x77
settings8.hotkey_pin_vk = "75"  -- 平台键 Z -> VK 0x5A
settings8.hotkey_pin_ctrl = "true"
mod.on_start(ctx8)
ticks(ctx8, 4.0)
check("自定义快捷键前先结束进图扫描", manager8.outer == 1225)
keys8[0x56] = true
ticks(ctx8, 0.2)
keys8[0x56] = false
ticks(ctx8, 0.2)
check("改键后旧 V 键不再触发扫描", manager8.outer == 1225)
keys8[0x77] = true
ticks(ctx8, 0.2)
keys8[0x77] = false
ticks(ctx8, 0.2)
check("自定义扫描键 F8 触发拉远", manager8.outer == SQUARE)
ticks(ctx8, 5.2)
check("自定义扫描键 5 秒后还原", manager8.outer == 1225)
keys8[0x5A] = true
ticks(ctx8, 0.2)
keys8[0x5A] = false
ticks(ctx8, 0.4)
check("缺少修饰键不触发常驻切换", manager8.outer == 1225)
keys8[0x11] = true
keys8[0x5A] = true
ticks(ctx8, 0.2)
keys8[0x5A] = false
keys8[0x11] = false
ticks(ctx8, 0.4)
check("自定义 Ctrl+Z 切换为常驻", manager8.outer == SQUARE)
check("状态提示展示自定义按键名", tostring(ctx8.last):find("Ctrl+Z", 1, true) ~= nil)
keys8[0x11] = true
keys8[0x5A] = true
ticks(ctx8, 0.2)
keys8[0x5A] = false
keys8[0x11] = false
ticks(ctx8, 0.4)
check("再次按 Ctrl+Z 关闭常驻并还原", manager8.outer == 1225)
mod.on_stop(ctx8)

-- 11. 特殊奇波发现记录持久化到 known_targets.txt，重启后恢复，服务端失效/变普通后清理
local function make_special_record(oid, st, x, y, z)
  return {
    objectId = oid, active = true, complete = false,
    _syncData = {
      ["<SpecialType>k__BackingField"] = st,
      ["<SpecialValue>k__BackingField"] = 0,
      ["<ColorfulId>k__BackingField"] = 0,
    },
    hasBornPositionSet = true,
    bornPosition = { x = x, y = y, z = z },
  }
end

local function ticks_with(m, ctx, seconds)
  local left = seconds
  while left > 0 do
    m.on_tick(ctx, 0.1)
    left = left - 0.1
  end
end

local function new_mod()
  return assert(loadfile(path))()
end

do
  local shared_files = {}
  local mod9 = new_mod()
  local ctx9 = new_ctx({
    world_id = 103,
    records = { make_special_record(6500999, 5, 12.5, 34.5, -56.5) },
    state_files = shared_files,
  })
  mod9.on_start(ctx9)
  ticks_with(mod9, ctx9, 1.0)
  local saved = shared_files["known_targets.txt"] or ""
  check("发现特殊奇波后写入本地 known_targets.txt",
    saved:find("103\t6500999\t闪光星彩\t", 1, true) ~= nil and saved:find("12.500\t34.500\t-56.500", 1, true) ~= nil)

  -- 模拟游戏重启：新的模组实例从状态文件恢复缓存，尚未扫描到目标时也不清空
  local mod10 = new_mod()
  local ctx10 = new_ctx({ world_id = 103, records = {}, state_files = shared_files })
  mod10.on_start(ctx10)
  ticks_with(mod10, ctx10, 0.5)
  local restored = ctx10.session.known_by_world and ctx10.session.known_by_world[103]
  local target = restored and restored[6500999]
  check("重启后从本地文件恢复特殊奇波记录",
    target ~= nil and target.kind == "闪光星彩" and math.abs((target.x or 0) - 12.5) < 0.01)
  check("恢复后状态显示已缓存目标", tostring(ctx10.last):find("发现=1", 1, true) ~= nil)

  -- 服务端已把该对象刷回普通组：应自动核销并重写状态文件
  local mod11 = new_mod()
  local ctx11 = new_ctx({
    world_id = 103,
    records = { make_special_record(6500999, 0, 12.5, 34.5, -56.5) },
    state_files = shared_files,
  })
  mod11.on_start(ctx11)
  ticks_with(mod11, ctx11, 0.6)
  local after = ctx11.session.known_by_world and ctx11.session.known_by_world[103]
  check("服务端变回普通组后移除旧缓存", after == nil or after[6500999] == nil)
  check("移除后同步重写本地状态文件", not (shared_files["known_targets.txt"] or ""):find("6500999", 1, true))
end

if failed > 0 then
  error(failed .. " 项失败")
end
print("全部通过")
