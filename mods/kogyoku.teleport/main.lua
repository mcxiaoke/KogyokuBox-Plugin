-- kogyoku.teleport / 追踪传送
-- F12 传送到游戏当前追踪目标，F11 传送到最近特殊奇波；支持手动坐标、大地图 Alt+左键点击传送与自定义点位（仅当前地图）。

local BRIDGE_SRC = require("game_bridge")
local json = require("json")

local mod = { manages_status = true }

local OWNER_ID = "kogyoku.teleport"
local MAX_POINTS = 200
local NAME_MAX = 32
local RESULT_SECONDS = 5.0
local CROSS_SETTLE_SECONDS = 1.5
local WORLD_GAP = 1.0
local TRACKED_GAP = 2.0
local OPTS_GAP = 1.0
local REVISION_GAP = 0.1
local READY_GAP = 0.5
local CLEANUP_EVERY_TPS = 8
local BRIDGE_VER = 4
local RELOAD_SENTINEL = "__KOGYOKU_TELEPORT_RELOAD__"
local TRACK_READ_FRAMES = 12
local TRACK_VALID_STREAK = 2
local TRACK_GRACE_FRAMES = 3

local lua_mgr = nil
local helper_ready = false
local clock = 0

local world = { wid = 0, loading = false, valid = false, x = 0, y = 0, z = 0, map_name = "", at = -1 }
local world_next = 0
local tracked_preview = nil
local tracked_next = 0
local opts = nil
local opts_next = 0
local rev_next = 0
local ready_next = 0
local cached_world_ready = false
local tp_since_cleanup = 0
local last_revision = ""
local last_key = { tracked = false, special = false, selected = false }
local last_left_down = false
local last_report = ""
local report_clock = -1
local last_result = nil
local result_until = 0
local tracked_log_key = nil
local points = {}
local points_loaded = false
local points_next_id = 1

local tele = {
  active = false,
  phase = "idle", -- track_read | tp
  kind = "",
  label = "",
  note = "",
  ticks = 0,
  last_valid = nil,
  valid_streak = 0,
  coords = nil,
}

-- ---- 游戏 xLua 桥接 ----
local function lua_exec(g, code)
  lua_mgr = lua_mgr or g.find("Lens.Framework.Managers", "LuaManager")
  if not lua_mgr then return nil end
  local ok_s, started = pcall(g.invoke, lua_mgr, "IsLuaStarted", {})
  if not ok_s or not started then return nil end
  local ok_d, arr = pcall(g.invoke, lua_mgr, "DoString", { "System.String" }, code)
  if not ok_d or arr == nil then return nil end
  local ok_v, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
  if not ok_v then return nil end
  return val
end

local function install_bridge(g)
  local res = lua_exec(g, BRIDGE_SRC)
  if res == "ok" then
    helper_ready = true
    return true
  end
  helper_ready = false
  return false
end

local function ensure_bridge(g)
  if helper_ready then return true end
  return install_bridge(g)
end

-- 单次 DoString 调用桥接函数，仅在游戏重载或版本升级时重装，避免空闲每帧(60FPS)反复发 DoString。
local function call_bridge(g, expr)
  if not helper_ready and not install_bridge(g) then return nil end
  local code = 'local M=package.loaded["__kogyoku_teleport"]; if not M or M._ver~=' .. BRIDGE_VER .. ' then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
  local res = lua_exec(g, code)
  if res == RELOAD_SENTINEL then
    helper_ready = false
    if install_bridge(g) then
      res = lua_exec(g, code)
    else
      return nil
    end
  end
  if res == RELOAD_SENTINEL then return nil end
  return res
end

-- 通过宿主反射适配器直接调用 pageCommonTip 的 OnClick_Confirm（与外部插件同款生效路径）。
local function confirm_tip_via_host(g)
  lua_mgr = lua_mgr or g.find("Lens.Framework.Managers", "LuaManager")
  if not lua_mgr then return false end
  local code = [[
    local ok, shown = pcall(function() return L_UI:checkPageShown("pageCommonTip") end)
    if not ok or not shown then
      ok, shown = pcall(function() return L_UI:checkPageOpen("pageCommonTip") end)
    end
    if not ok or not shown then return nil end
    return C_UIMgr.GetPage("pageCommonTip")
  ]]
  local ok_d, arr = pcall(g.invoke, lua_mgr, "DoString", { "System.String" }, code)
  if not ok_d or arr == nil then return false end
  local ok_v, tip = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
  if not ok_v or tip == nil then return false end
  local ok_i = pcall(g.invoke, tip, "OnClick_Confirm", {})
  return ok_i
end

-- ---- 配置读取 ----
local function cfg_bool(ctx, key, def)
  local v = ctx.setting(key, def)
  if type(v) == "boolean" then return v end
  local s = tostring(v or ""):lower()
  if s == "true" or s == "1" or s == "yes" then return true end
  if s == "false" or s == "0" or s == "no" then return false end
  return def == true
end

local function cfg_num(ctx, key, def, lo, hi)
  local n = tonumber(ctx.setting(key, def)) or def
  if lo and n < lo then n = lo end
  if hi and n > hi then n = hi end
  return n
end

local function cfg_str(ctx, key, def)
  local v = ctx.setting(key, def)
  if v == nil then return def or "" end
  return tostring(v)
end

-- 小玉工具箱的 ShortcutRecorder 保存的是 mygo 平台按键枚举（F1=16..F12=27、0=40..9=49、A=50..Z=75），
-- 而 AzurLuaHost 的 key_down 吃的是 Windows 虚拟键码；这里做一次转换。
local PLATFORM_KEY_TO_VK = {
  [16] = 0x70, [17] = 0x71, [18] = 0x72, [19] = 0x73, [20] = 0x74, [21] = 0x75,
  [22] = 0x76, [23] = 0x77, [24] = 0x78, [25] = 0x79, [26] = 0x7A, [27] = 0x7B,
  [28] = 0xBD, [29] = 0xBB, [30] = 0xBC, [31] = 0xBE, [32] = 0xBF, [33] = 0xBA,
  [34] = 0xDE, [35] = 0xDB, [36] = 0xDD, [37] = 0xDC, [38] = 0xC0, [39] = 0x5D,
}

local function parse_vk(raw)
  local s = tostring(raw or ""):upper():gsub("%s+", "")
  if s == "" or s == "NONE" or s == "UNBOUND" then return 0 end
  local n = tonumber(s)
  if n and n > 0 and n < 256 then
    n = math.floor(n)
    if PLATFORM_KEY_TO_VK[n] then return PLATFORM_KEY_TO_VK[n] end
    if n >= 40 and n <= 49 then return 0x30 + (n - 40) end
    if n >= 50 and n <= 75 then return 0x41 + (n - 50) end
    return n
  end
  local map = {
    F1 = 0x70, F2 = 0x71, F3 = 0x72, F4 = 0x73, F5 = 0x74, F6 = 0x75,
    F7 = 0x76, F8 = 0x77, F9 = 0x78, F10 = 0x79, F11 = 0x7A, F12 = 0x7B,
    ["END"] = 0x23, HOME = 0x24, INSERT = 0x2D, DELETE = 0x2E,
  }
  if map[s] then return map[s] end
  if #s == 1 then
    local b = s:byte(1)
    if (b >= 65 and b <= 90) or (b >= 48 and b <= 57) then return b end
  end
  return 0
end

local function read_hotkey(ctx, key, def_vk)
  return {
    vk = parse_vk(cfg_str(ctx, key .. "_vk", cfg_str(ctx, key, tostring(def_vk or "")))),
    ctrl = cfg_bool(ctx, key .. "_ctrl", false),
    alt = cfg_bool(ctx, key .. "_alt", false),
    shift = cfg_bool(ctx, key .. "_shift", false),
  }
end

local function hotkey_down(ctx, hk)
  if not hk or hk.vk <= 0 or type(ctx.key_down) ~= "function" then return false end
  if ctx.key_down(hk.vk) ~= true then return false end
  if hk.ctrl and ctx.key_down(0x11) ~= true then return false end
  if hk.alt and ctx.key_down(0x12) ~= true then return false end
  if hk.shift and ctx.key_down(0x10) ~= true then return false end
  return true
end

local function load_opts(ctx)
  return {
    tracked = read_hotkey(ctx, "hotkey_tracked", 123),
    special = read_hotkey(ctx, "hotkey_special", 122),
    selected = read_hotkey(ctx, "hotkey_selected", 0),
  }
end

-- ---- 公共辅助 ----
local function log(ctx, text)
  if ctx and type(ctx.log) == "function" then pcall(ctx.log, text) end
end

local function split_fields(raw)
  local out = {}
  if type(raw) ~= "string" then return out end
  for part in (raw .. "|"):gmatch("([^|]*)|") do
    out[#out + 1] = part
  end
  return out
end

local function finite_num(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function coords_valid(x, y, z)
  if not finite_num(x) or not finite_num(y) or not finite_num(z) then return false end
  return math.abs(x) <= 1e6 and math.abs(y) <= 1e6 and math.abs(z) <= 1e6
end

local function fmt_coords(x, y, z)
  return string.format("(%.1f, %.1f, %.1f)", x, y, z)
end

local function set_result(text, seconds)
  last_result = text
  result_until = clock + (seconds or RESULT_SECONDS)
end

local function tp_error_text(code)
  local map = {
    ["err:no_player"] = "无法读取受控角色",
    ["err:no_world"] = "当前地图不可用",
    ["err:loading"] = "游戏正在加载，传送取消",
    ["err:bad_args"] = "坐标无效",
    ["err:world_changed"] = "已切换地图，传送取消",
    ["err:ground_not_loaded"] = "目标位置地面未加载，已取消传送",
    ["err:no_safe_ground"] = "目标附近没有安全落点，已取消传送",
    ["err:transfer_timeout"] = "等待游戏传送完成超时",
    ["err:no_position"] = "传送服务不可用",
    ["err:callback"] = "传送回调不可用",
    ["err:transfer"] = "游戏拒绝了传送请求",
  }
  if code == nil or code == "" then return "游戏侧接口不可用" end
  return map[code] or ("传送失败：" .. tostring(code))
end

local function refresh_world(g, force)
  if not force and clock < world_next then return world end
  world_next = clock + WORLD_GAP
  local w = split_fields(call_bridge(g, "world_state()"))
  if #w >= 7 then
    world.wid = tonumber(w[1]) or 0
    world.loading = w[2] == "1"
    world.valid = w[3] == "1"
    world.x = tonumber(w[4]) or 0
    world.y = tonumber(w[5]) or 0
    world.z = tonumber(w[6]) or 0
    world.map_name = w[7] or ""
    world.at = clock
  else
    world.valid = false
    world.wid = 0
    world.loading = false
    world.at = clock
  end
  return world
end

local function lock_owner(g)
  local owner = call_bridge(g, "lock_owner()")
  return type(owner) == "string" and owner or ""
end

local function lock_release(g)
  call_bridge(g, string.format("lock_release(%q)", OWNER_ID))
end

-- ---- 点位存储 ----
local function sanitize_name(raw)
  local s = tostring(raw or ""):gsub("[\r\n\t]", " "):gsub("^%s+", ""):gsub("%s+$", "")
  local len = utf8.len(s)
  if len == nil then
    s = s:gsub("[^\32-\126]", "")
    len = #s
  end
  if len > NAME_MAX then
    local cut = utf8.offset(s, NAME_MAX + 1)
    if cut then s = s:sub(1, cut - 1) end
  end
  return s
end

local function publish_catalog(ctx)
  local current = world.wid or 0
  local by_map = {}
  for _, p in ipairs(points) do
    if not by_map[p.map] then by_map[p.map] = {} end
    by_map[p.map][#by_map[p.map] + 1] = p
  end
  local ids = {}
  for mid in pairs(by_map) do ids[#ids + 1] = mid end
  table.sort(ids, function(a, b)
    if a == current then return true end
    if b == current then return false end
    return a < b
  end)
  local groups = json.array({})
  for _, mid in ipairs(ids) do
    local items = json.array({})
    local map_name = ""
    for _, p in ipairs(by_map[mid]) do
      if map_name == "" and p.map_name and p.map_name ~= "" then map_name = p.map_name end
      items[#items + 1] = { id = p.id, label = p.name, meta = string.format("(%.1f, %.1f, %.1f)", p.x, p.y, p.z) }
    end
    if mid == current and world.map_name ~= "" then map_name = world.map_name end
    if map_name == "" then map_name = "地图 " .. tostring(mid) end
    groups[#groups + 1] = { id = "map_" .. tostring(mid), name = map_name, items = items }
  end
  local cat = {
    schema = 1,
    map_name = current > 0 and (world.map_name ~= "" and world.map_name or ("地图 " .. tostring(current))) or "",
    groups = groups,
  }
  ctx.write_state("catalog.json", json.encode(cat))
end

local function save_points_file(ctx)
  ctx.write_state("points.json", json.encode({ schema = 1, points = json.array(points) }))
  publish_catalog(ctx)
end

local function load_points(ctx, g)
  local raw = call_bridge(g, 'read_state_file("points.json")')
  points = {}
  points_next_id = 1
  if type(raw) == "string" and raw ~= "" then
    local ok, doc = pcall(json.decode, raw)
    if ok and type(doc) == "table" and type(doc.points) == "table" then
      local seen = {}
      for _, p in ipairs(doc.points) do
        if type(p) == "table" and type(p.id) == "string" and p.id ~= "" and not seen[p.id]
          and finite_num(p.map) and type(p.name) == "string" and p.name ~= ""
          and coords_valid(p.x, p.y, p.z) then
          seen[p.id] = true
          points[#points + 1] = {
            id = p.id,
            map = math.floor(p.map),
            map_name = type(p.map_name) == "string" and sanitize_name(p.map_name) or "",
            name = sanitize_name(p.name),
            x = p.x, y = p.y, z = p.z,
          }
          local n = tonumber(p.id:match("^p(%d+)$"))
          if n and n >= points_next_id then points_next_id = n + 1 end
          if #points >= MAX_POINTS then break end
        end
      end
    end
  end
  points_loaded = true
  publish_catalog(ctx)
end

local function selected_point_ids(ctx)
  local raw = cfg_str(ctx, "selected_points", "")
  local ids = {}
  for part in raw:gmatch("[^,]+") do
    local id = part:gsub("^%s+", ""):gsub("%s+$", "")
    if id ~= "" then ids[#ids + 1] = id end
  end
  return ids
end

local function pick_point(ctx)
  local ids = selected_point_ids(ctx)
  if #ids == 0 then return nil, "请先在点位清单中勾选一个点位" end
  if #ids > 1 then return nil, "一次只能选择一个点位" end
  local id = ids[1]
  for _, p in ipairs(points) do
    if p.id == id then return p end
  end
  return nil, "所选点位不存在，请刷新点位列表"
end

local function save_current_point(ctx, g)
  refresh_world(g, true)
  if not world.valid or world.wid <= 0 then
    set_result("当前位置不可读取")
    return
  end
  local pname = sanitize_name(cfg_str(ctx, "point_name", ""))
  if pname ~= "" then
    for _, p in ipairs(points) do
      if p.map == world.wid and p.name == pname then
        p.x, p.y, p.z = world.x, world.y, world.z
        if world.map_name ~= "" then p.map_name = world.map_name end
        save_points_file(ctx)
        set_result("已更新点位：" .. p.name)
        return
      end
    end
  end
  if #points >= MAX_POINTS then
    set_result("点位数量已达上限（" .. MAX_POINTS .. "）")
    return
  end
  if pname == "" then
    while true do
      pname = "点位 " .. tostring(points_next_id)
      local dup = false
      for _, p in ipairs(points) do
        if p.map == world.wid and p.name == pname then dup = true break end
      end
      if not dup then break end
      points_next_id = points_next_id + 1
    end
  end
  local id = "p" .. tostring(points_next_id)
  points_next_id = points_next_id + 1
  points[#points + 1] = {
    id = id,
    map = world.wid,
    map_name = world.map_name,
    name = pname,
    x = world.x, y = world.y, z = world.z,
  }
  save_points_file(ctx)
  set_result("已保存点位：" .. pname .. " " .. fmt_coords(world.x, world.y, world.z))
end

-- ---- 传送状态机 ----
local function parse_tracked(raw)
  local f = split_fields(raw)
  local status = f[1] or ""
  if status ~= "tracking" then return status, nil end
  if #f < 10 then return "err:bad", nil end
  local target = {
    wid = tonumber(f[2]) or 0,
    scene = tonumber(f[3]) or 0,
    world_map = tonumber(f[4]) or 0,
    id = tonumber(f[5]) or 0,
    node_type = tonumber(f[6]) or 0,
    x = tonumber(f[7]),
    y = tonumber(f[8]),
    z = tonumber(f[9]),
    name = f[10] or "",
    task = tonumber(f[11]) or 0,
    source = f[12] or "",
  }
  if not coords_valid(target.x, target.y, target.z) then return "idle", nil end
  if target.x == 0 and target.y == 0 and target.z == 0 then return "idle", nil end
  return "tracking", target
end

local function target_same_map(target, wid)
  if not wid or wid <= 0 then return false end
  if target.scene and target.scene > 0 then return target.scene == wid end
  if target.world_map and target.world_map > 0 then return target.world_map == wid end
  -- 两项都拿不到时不能假设同图：可能是任务场景/家园等其它地图坐标，直接写会触发游戏回城。
  return false
end

local function clear_tele()
  tele.active = false
  tele.phase = "idle"
  tele.kind = ""
  tele.label = ""
  tele.note = ""
  tele.ticks = 0
  tele.last_valid = nil
  tele.valid_streak = 0
  tele.coords = nil
  tele.target_scene = nil
  tele.task_id = nil
  tele.cross_started = nil
  tele.arrived_wid = nil
  tele.arrive_started = nil
  tele.readable_since = nil
  tele.hold_logged = nil
  tele.cross_last = nil
  tele.confirm_next = nil
end

local function ensure_can_start(ctx, g)
  if not ensure_bridge(g) then return false, "游戏侧接口尚未就绪" end
  if not ctx.world_ready() then return false, "当前不在大世界" end
  refresh_world(g, true)
  if world.loading then return false, "游戏正在加载，请稍候" end
  if world.wid <= 0 or not world.valid then return false, "当前位置不可读取" end
  local owner = lock_owner(g)
  if owner ~= "" and owner ~= OWNER_ID then return false, "其他模组正在传送" end
  return true
end

local function begin_tp(ctx, g, kind, x, y, z, label, mode, extra)
  if not ensure_bridge(g) then return false, "游戏侧接口尚未就绪" end
  if not ctx.world_ready() then return false, "当前不在大世界" end
  if not world.valid or world.wid <= 0 then refresh_world(g, true) end
  if world.loading then return false, "游戏正在加载，请稍候" end
  if world.wid <= 0 or not world.valid then return false, "当前位置不可读取" end
  if not coords_valid(x, y, z) then return false, "坐标无效" end
  local owner = lock_owner(g)
  if owner ~= "" and owner ~= OWNER_ID then return false, "其他模组正在传送" end
  local acq = call_bridge(g, string.format("lock_acquire(%q)", OWNER_ID))
  if acq ~= "ok" then return false, "无法占用传送控制权" end
  local max_wait = (extra and extra.wait) or cfg_num(ctx, "ground_wait_sec", 8, 1, 15)
  local search_h = (extra and extra.search_h) or cfg_num(ctx, "ground_search_height", 200, 10, 1000)
  local expr = string.format("tp_start(%.3f,%.3f,%.3f,%.1f,%.2f,%q,%.1f)", x, y, z, -1.0, max_wait, mode, search_h)
  log(ctx, string.format("开始传送: kind=%s mode=%s target=(%.2f,%.2f,%.2f) 地图=%d 当前位置=(%.2f,%.2f,%.2f) search=%.0f wait=%.1f",
    tostring(kind), tostring(mode), x, y, z, world.wid, world.x, world.y, world.z, search_h, max_wait))
  local res = call_bridge(g, expr)
  log(ctx, "tp_start 返回: " .. tostring(res))
  if res == "holding" then
    tele.active = true
    tele.phase = "tp"
    tele.kind = kind
    tele.label = label
    tele.coords = { x = x, y = y, z = z }
    tele.note = "正在传送至" .. label .. "…"
    return true
  elseif res == "done" then
    lock_release(g)
    set_result("已传送至" .. label, RESULT_SECONDS + 3)
    return true
  end
  lock_release(g)
  return false, tp_error_text(tostring(res or ""))
end

local start_cross_tracked

local function finish_track_start(ctx, g, target)
  refresh_world(g, true)
  local wid = world.wid > 0 and world.wid or target.wid
  log(ctx, string.format("追踪目标: name=%s scene=%d worldMap=%d id=%d nodeType=%d task=%d source=%s pos=(%.2f,%.2f,%.2f) 当前地图=%d 当前位置=(%.2f,%.2f,%.2f)",
    tostring(target.name), target.scene, target.world_map, target.id, target.node_type,
    tonumber(target.task) or 0, tostring(target.source or ""),
    target.x, target.y, target.z, wid, world.x, world.y, world.z))
  if not target_same_map(target, wid) then
    local other = target.scene > 0 and target.scene or target.world_map
    if target.task and target.task > 0 and target.scene and target.scene > 0 then
      if cfg_bool(ctx, "cross_map", true) then
        start_cross_tracked(ctx, g, target)
        return
      end
      clear_tele()
      set_result("追踪目标在另一张地图（地图 " .. tostring(target.scene) .. "），跨世界传送已关闭", RESULT_SECONDS + 1)
      return
    end
    clear_tele()
    if other and other > 0 then
      set_result("追踪目标在另一张地图（地图 " .. tostring(other) .. "），该目标没有可用的跨世界入口", RESULT_SECONDS + 2)
    else
      set_result("无法确认追踪目标所在位置，无法跨世界传送", RESULT_SECONDS + 2)
    end
    return
  end
  if not coords_valid(target.x, target.y, target.z) then
    clear_tele()
    set_result("追踪目标坐标无效")
    return
  end
  local nm = target.name ~= "" and target.name or "未命名"
  local label = "追踪目标：" .. nm .. " " .. fmt_coords(target.x, target.y, target.z)
  clear_tele()
  local ok, err = begin_tp(ctx, g, "tracked", target.x, target.y, target.z, label, "ground")
  if not ok then
    clear_tele()
    set_result(err or "传送失败")
  end
end

local function start_tracked(ctx, g)
  local ok, err = ensure_can_start(ctx, g)
  if not ok then
    set_result(err)
    return
  end
  clear_tele()
  tele.active = true
  tele.phase = "track_read"
  tele.kind = "tracked"
  tele.ticks = 0
  tele.valid_streak = 0
  tele.last_valid = nil
  tele.note = "正在读取追踪目标…"
end

start_cross_tracked = function(ctx, g, target)
  local ok, err = ensure_can_start(ctx, g)
  if not ok then
    clear_tele()
    set_result(err)
    return
  end
  local owner = lock_owner(g)
  if owner ~= "" and owner ~= OWNER_ID then
    clear_tele()
    set_result("其他模组正在传送")
    return
  end
  local acq = call_bridge(g, string.format("lock_acquire(%q)", OWNER_ID))
  if acq ~= "ok" then
    clear_tele()
    set_result("无法占用传送控制权")
    return
  end
  local res = call_bridge(g, string.format("cross_start(%d,%d)", target.task, target.scene))
  log(ctx, string.format("开始跨世界传送: task=%d 目标地图=%d 当前地图=%d 目标=(%.2f,%.2f,%.2f) name=%s cross_start=%s",
    target.task, target.scene, world.wid, target.x, target.y, target.z, tostring(target.name), tostring(res)))
  if res ~= "ok" then
    lock_release(g)
    clear_tele()
    local text = "无法打开跨世界任务传送"
    if res == "err:loading" then
      text = "游戏正在加载，请稍候"
    elseif res == "err:open" then
      text = "无法打开跨世界任务传送（任务跳转入口不可用）"
    elseif res == "err:no_world" then
      text = "当前地图不可用"
    end
    set_result(text, RESULT_SECONDS + 2)
    return
  end
  local nm = target.name ~= "" and target.name or "未命名"
  clear_tele()
  tele.active = true
  tele.phase = "cross_map"
  tele.kind = "tracked"
  tele.label = "追踪目标：" .. nm .. " " .. fmt_coords(target.x, target.y, target.z)
  tele.coords = { x = target.x, y = target.y, z = target.z }
  tele.target_scene = target.scene
  tele.task_id = target.task
  tele.cross_started = clock
  tele.note = "正在跨世界前往：" .. nm .. "…"
end

local function drive_tp(ctx, g)
  local res = call_bridge(g, "tp_tick()")
  if res == "holding" then
    if not tele.hold_logged then
      tele.hold_logged = true
      log(ctx, "tp_tick: holding")
    end
    return
  end
  log(ctx, "tp_tick 结束: " .. tostring(res))
  local label = tele.label
  if res == "done" then
    lock_release(g)
    refresh_world(g, true)
    log(ctx, string.format("传送完成回读: 地图=%d 位置=(%.2f,%.2f,%.2f)", world.wid, world.x, world.y, world.z))
    set_result("已传送至" .. label, RESULT_SECONDS + 3)
    tp_since_cleanup = tp_since_cleanup + 1
    if tp_since_cleanup >= CLEANUP_EVERY_TPS then
      local cres = call_bridge(g, "cleanup_assets(false)")
      if cres == "started" then
        log(ctx, string.format("资源回收 · 已触发异步卸载未使用流式资产（累计传送 %d 次）", tp_since_cleanup))
        tp_since_cleanup = 0
      end
    end
  elseif res == "idle" then
    lock_release(g)
    set_result("传送已中断")
  else
    lock_release(g)
    set_result(tp_error_text(tostring(res or "")))
  end
  clear_tele()
end

local function drive_active(ctx, g)
  if not tele.active then return end
  if not ensure_bridge(g) then
    lock_release(g)
    clear_tele()
    set_result("游戏侧接口不可用")
    return
  end
  if tele.phase == "track_read" then
    tele.ticks = tele.ticks + 1
    local status, target = parse_tracked(call_bridge(g, "tracked_target()"))
    if status == "tracking" and target then
      tele.last_valid = target
      tele.valid_streak = tele.valid_streak + 1
      if tele.valid_streak >= TRACK_VALID_STREAK then
        finish_track_start(ctx, g, target)
        return
      end
    else
      tele.valid_streak = 0
    end
    if tele.ticks >= TRACK_GRACE_FRAMES and tele.last_valid then
      finish_track_start(ctx, g, tele.last_valid)
      return
    end
    if tele.ticks >= TRACK_READ_FRAMES then
      log(ctx, "追踪目标读取结束: status=" .. tostring(status))
      clear_tele()
      if status and status:match("^err") then
        set_result("追踪目标读取不可用")
      else
        set_result("当前没有追踪目标")
      end
    end
    return
  end

  if tele.phase == "map_cross_start" then
    if clock < (tele.cross_start_at or clock) then return end
    local res = call_bridge(g, string.format("request_transfer(%d)", tonumber(tele.target_scene) or 0))
    log(ctx, "跨世界地图传送 request_transfer: " .. tostring(res))
    local f = split_fields(res)
    if f[1] ~= "ok" then
      lock_release(g)
      local detail = tostring(f[2] or f[1] or "未知错误")
      clear_tele()
      set_result("无法跨世界前往目标地图：" .. detail, RESULT_SECONDS + 3)
      return
    end
    tele.phase = "cross_arrive"
    tele.arrived_wid = tonumber(tele.target_scene) or 0
    tele.arrive_started = clock
    tele.readable_since = nil
    tele.note = "正在跨世界前往地图 " .. tostring(tele.target_scene) .. "…"
    return
  end

  if tele.phase == "cross_map" then
    if clock >= (tele.confirm_next or 0) and call_bridge(g, "tip_present()") == "1" then
      tele.confirm_next = clock + 0.5
      local ok = confirm_tip_via_host(g)
      log(ctx, "宿主确认弹窗: " .. tostring(ok))
    end
    local res = call_bridge(g, "cross_tick()")
    if tostring(res) ~= tele.cross_last then
      tele.cross_last = tostring(res)
      log(ctx, "cross_tick: " .. tostring(res))
    end
    local f = split_fields(res)
    local status = f[1] or ""
    if status == "waiting" then
      if clock - (tele.cross_started or clock) > 40.0 then
        call_bridge(g, "cross_cancel()")
        lock_release(g)
        clear_tele()
        set_result("跨世界传送超时")
      end
      return
    elseif status == "arrived" then
      tele.phase = "cross_arrive"
      tele.arrived_wid = tonumber(f[2]) or 0
      tele.arrive_started = clock
      tele.readable_since = nil
      tele.note = "已进入目标世界，等待地图稳定…"
      log(ctx, "跨世界到达: 地图=" .. tostring(tele.arrived_wid) .. " 期望=" .. tostring(tele.target_scene))
      return
    end
    call_bridge(g, "cross_cancel()")
    lock_release(g)
    clear_tele()
    local text = "跨世界传送失败"
    if status == "err:cross_timeout" then
      text = "跨世界传送超时，游戏未进入目标世界"
    elseif status == "err:loading" then
      text = "游戏正在加载，请稍候"
    elseif status == "err:open" then
      text = "无法打开跨世界任务传送（任务跳转入口不可用）"
    end
    log(ctx, "跨世界失败: " .. tostring(res))
    set_result(text, RESULT_SECONDS + 3)
    return
  end

  if tele.phase == "cross_arrive" then
    local ready = ctx.world_ready() and ensure_bridge(g)
    if ready then
      local w = split_fields(call_bridge(g, "world_state()"))
      if #w >= 7 then
        world.wid = tonumber(w[1]) or 0
        world.loading = w[2] == "1"
        world.valid = w[3] == "1"
        world.x = tonumber(w[4]) or 0
        world.y = tonumber(w[5]) or 0
        world.z = tonumber(w[6]) or 0
        world.map_name = w[7] or ""
        world.at = clock
      end
    end
    local ok_world = ready and not world.loading and world.valid and world.wid > 0
      and (world.wid == tele.target_scene or (tele.arrived_wid and tele.arrived_wid > 0 and world.wid == tele.arrived_wid))
    if ok_world then
      if not tele.readable_since then
        tele.readable_since = clock
        tele.note = "已进入目标世界，正在稳定落点…"
        log(ctx, string.format("跨世界世界可读: 地图=%d 位置=(%.2f,%.2f,%.2f) 名称=%s",
          world.wid, world.x, world.y, world.z, tostring(world.map_name)))
      elseif clock - tele.readable_since >= CROSS_SETTLE_SECONDS then
        local label = tele.label
        local coords = tele.coords
        local is_map_click = tele.kind == "map_click"
        local kind = is_map_click and "map_click" or "tracked"
        local mode = is_map_click and "map" or "ground"
        local target_y = coords.y
        if is_map_click then target_y = world.y end
        log(ctx, string.format("跨世界落点: 地图=%d 目标=(%.2f,%.2f,%.2f) 开始地图内传送 kind=%s mode=%s",
          world.wid, coords.x, target_y, coords.z, kind, mode))
        clear_tele()
        local started, berr = begin_tp(ctx, g, kind, coords.x, target_y, coords.z, label, mode)
        if not started then
          lock_release(g)
          clear_tele()
          set_result(berr or "跨世界后地图内传送失败", RESULT_SECONDS + 3)
        end
        return
      end
    elseif clock - (tele.arrive_started or clock) > ((tele.kind == "map_click") and 35.0 or 20.0) then
      call_bridge(g, "cross_cancel()")
      lock_release(g)
      clear_tele()
      set_result("已进入目标世界但角色状态读取超时", RESULT_SECONDS + 3)
    end
    return
  end

  drive_tp(ctx, g)
end

-- ---- 动作与热键 ----
local function handle_action(ctx, g, action)
  if action == "tp_coords" then
    local x = tonumber(cfg_str(ctx, "x", "0"))
    local y = tonumber(cfg_str(ctx, "y", "0"))
    local z = tonumber(cfg_str(ctx, "z", "0"))
    if not coords_valid(x, y, z) then
      set_result("坐标必须是有效数字且位于正负一百万以内")
      return
    end
    local ok, err = ensure_can_start(ctx, g)
    if not ok then set_result(err); return end
    local snap = cfg_bool(ctx, "snap_ground", true)
    local label = "坐标 " .. fmt_coords(x, y, z)
    local started, berr = begin_tp(ctx, g, "coords", x, y, z, label, snap and "ground" or "direct")
    if not started then set_result(berr or "传送失败") end
    return
  end
  if action == "save_point" then
    if not ensure_bridge(g) or not ctx.world_ready() then
      set_result("当前位置不可读取")
      return
    end
    refresh_world(g, true)
    if world.loading or not world.valid or world.wid <= 0 then
      set_result("当前位置不可读取")
      return
    end
    save_current_point(ctx, g)
    return
  end
  if action == "tp_point" then
    local p, perr = pick_point(ctx)
    if not p then set_result(perr); return end
    local ok, err = ensure_can_start(ctx, g)
    if not ok then set_result(err); return end
    if p.map ~= world.wid then
      local mname = (p.map_name and p.map_name ~= "") and p.map_name or ("地图 " .. tostring(p.map))
      set_result("点位属于另一张地图（" .. mname .. "）")
      return
    end
    local snap = cfg_bool(ctx, "snap_ground", true)
    local label = "点位：" .. p.name
    local started, berr = begin_tp(ctx, g, "point", p.x, p.y, p.z, label, snap and "ground" or "direct")
    if not started then set_result(berr or "传送失败") end
    return
  end
  if action == "update_point" then
    local p, perr = pick_point(ctx)
    if not p then set_result(perr); return end
    refresh_world(g, true)
    if not world.valid or world.wid <= 0 then set_result("当前位置不可读取"); return end
    if p.map ~= world.wid then
      set_result("点位属于另一张地图，不能用当前位置更新")
      return
    end
    p.x, p.y, p.z = world.x, world.y, world.z
    if world.map_name ~= "" then p.map_name = world.map_name end
    save_points_file(ctx)
    set_result("已更新点位：" .. p.name .. " " .. fmt_coords(world.x, world.y, world.z))
    return
  end
  if action == "delete_point" then
    local p, perr = pick_point(ctx)
    if not p then set_result(perr); return end
    for i, item in ipairs(points) do
      if item.id == p.id then
        table.remove(points, i)
        break
      end
    end
    save_points_file(ctx)
    set_result("已删除点位：" .. p.name)
    return
  end
  if action == "refresh_points" then
    refresh_world(g, true)
    publish_catalog(ctx)
    set_result("已刷新点位列表（共 " .. tostring(#points) .. " 个）")
    return
  end
end

local function begin_map_cross(ctx, g, wx, wz, mid, label)
  local ok, err = ensure_can_start(ctx, g)
  if not ok then set_result(err); return end
  local owner = lock_owner(g)
  if owner ~= "" and owner ~= OWNER_ID then
    set_result("其他模组正在传送")
    return
  end
  local acq = call_bridge(g, string.format("lock_acquire(%q)", OWNER_ID))
  if acq ~= "ok" then
    set_result("无法占用传送控制权")
    return
  end
  clear_tele()
  tele.active = true
  tele.phase = "map_cross_start"
  tele.kind = "map_click"
  tele.label = label
  tele.coords = { x = wx, y = 0, z = wz }
  tele.target_scene = mid
  tele.cross_started = clock
  tele.cross_start_at = clock + 0.25
  tele.note = string.format("正在跨世界前往地图 %d…", mid)
  if cfg_bool(ctx, "close_map", true) then
    call_bridge(g, "close_map()")
  end
  log(ctx, string.format("开始跨世界地图点击传送: 目标地图=%d 点击=(%.2f, %.2f) 当前地图=%d",
    mid, wx, wz, world.wid))
end

local function start_map_teleport(ctx, g, raw)
  local ok, err = ensure_can_start(ctx, g)
  if not ok then set_result(err); return end
  local f = split_fields(raw or call_bridge(g, "map_cursor()"))
  local status = f[1] or ""
  if status ~= "ok" then
    local text = "无法读取大地图点击位置"
    if status == "err:no_map" then
      text = "请先打开游戏大地图"
    elseif status == "err:map_mismatch" then
      text = "大地图显示的不是当前地图"
    elseif status == "err:mouse" or status == "err:map_point" then
      text = "无法读取大地图点击位置"
    end
    set_result(text)
    return
  end
  local wx = tonumber(f[2])
  local wz = tonumber(f[3])
  local mid = tonumber(f[4]) or 0
  if not finite_num(wx) or not finite_num(wz) or math.abs(wx) > 1e6 or math.abs(wz) > 1e6 then
    set_result("大地图点击坐标无效")
    return
  end
  local label = string.format("地图点击 (%.0f, %.0f)", wx, wz)
  if mid ~= world.wid then
    if not cfg_bool(ctx, "map_click_cross", true) then
      set_result("大地图显示的不是当前地图")
      return
    end
    local mname = mid > 0 and ("地图 " .. tostring(mid)) or "未知地图"
    begin_map_cross(ctx, g, wx, wz, mid, label .. " · " .. mname)
    return
  end
  local search_h = cfg_num(ctx, "ground_search_height", 200, 10, 1000)
  local wait_sec = cfg_num(ctx, "ground_wait_sec", 8, 1, 15)
  local started, berr = begin_tp(ctx, g, "map_click", wx, world.y, wz, label, "map",
    { search_h = search_h, wait = wait_sec })
  if not started then
    set_result(berr or "传送失败")
    return
  end
  if tele.active and cfg_bool(ctx, "close_map", true) then
    call_bridge(g, "close_map()")
  end
end

local function handle_map_click(ctx, g)
  if call_bridge(g, "focused()") ~= "1" then return end
  if not ctx.world_ready() then return end
  local raw = call_bridge(g, "map_cursor()")
  local f = split_fields(raw)
  local status = f[1] or ""
  if status == "ok" then
    start_map_teleport(ctx, g, raw)
    return
  end
  -- 大地图切到别的世界时返回 mismatch|wx|wz|scene，同样可以走跨世界点击传送。
  if status == "mismatch" then
    local mid = tonumber(f[4]) or 0
    if mid <= 0 then return end
    if not cfg_bool(ctx, "map_click_cross", true) then
      set_result("大地图显示的不是当前地图")
      return
    end
    local wx, wz = tonumber(f[2]), tonumber(f[3])
    if not finite_num(wx) or not finite_num(wz) then return end
    local label = string.format("地图点击 (%.0f, %.0f)", wx, wz)
    local norm = string.format("ok|%.3f|%.3f|%d", wx, wz, mid)
    start_map_teleport(ctx, g, norm)
  end
end

local SPECIAL_NONE = {}

local function special_kind_label(st, ci)
  if st == 1 then return "异色" end
  if st == 2 then return "闪光" end
  if st == 3 then return "闪光异色" end
  if st == 4 then return "星彩" end
  if st == 5 then return "闪光星彩" end
  if ci and ci ~= 0 then return "星彩" end
  return "特殊"
end

local function g_call(g, obj, method, sig, ...)
  local ok, v = pcall(g.invoke, obj, method, sig, ...)
  if ok then return v end
  return nil
end

local function g_get(g, obj, field)
  local ok, v = pcall(g.get, obj, field)
  if ok then return v end
  return nil
end

local function g_vec3(g, v)
  if not v then return nil end
  local x, y, z = g_get(g, v, "x"), g_get(g, v, "y"), g_get(g, v, "z")
  if finite_num(x) and finite_num(y) and finite_num(z) then return x, y, z end
  return nil
end

local function host_hud_positions(g, manager)
  local map = {}
  if not manager then return map end
  local dict = g_get(g, manager, "m_MainScreenTipsTargets")
  if not dict then return map end
  local vals = g_call(g, dict, "get_Values", SPECIAL_NONE)
  local en = vals and g_call(g, vals, "GetEnumerator", SPECIAL_NONE)
  if not en then return map end
  pcall(function()
    while g_call(g, en, "MoveNext", SPECIAL_NONE) == true do
      local t = g_call(g, en, "get_Current", SPECIAL_NONE)
      if t then
        local oid = g_get(g, t, "WorldMapId")
        if type(oid) == "number" and oid > 0 and g_get(g, t, "HasRefreshPosition") == true then
          local x, y, z = g_vec3(g, g_get(g, t, "RefreshPosition"))
          if x and (x ~= 0 or y ~= 0 or z ~= 0) then
            map[oid] = { x = x, y = y, z = z }
          end
        end
      end
    end
  end)
  pcall(function() g.invoke(en, "Dispose", SPECIAL_NONE) end)
  return map
end

local function host_static_pos(g, wid, oid)
  local tbl = g.find("Azur.Gameplay.Table", "TDWorldmapTable")
  if not tbl then return nil end
  local row = g_call(g, tbl, "GetDataNullable", { "System.Int32", "System.Int32" }, oid, wid)
  if not row then return nil end
  return g_vec3(g, g_call(g, row, "get_Position", SPECIAL_NONE))
end

local function find_nearest_special(g, wid, px, pz)
  local wt = g.find("Lens.Gameplay.Modules.Azur", "AzurWorld")
  if not wt then return "err:no_world" end
  local svc = g_call(g, wt, "get_service", SPECIAL_NONE)
  local map_svc = svc and g_get(g, svc, "map")
  local srv = map_svc and g_get(g, map_svc, "m_Server")
  local dict = srv and g_get(g, srv, "m_ObjectServerDatas")
  local manager = g_call(g, wt, "get_SpecialMonsterHudManager", SPECIAL_NONE)
  local hud = host_hud_positions(g, manager)
  local function had_valid(oid)
    if not manager or type(oid) ~= "number" or oid <= 0 then return nil end
    local hv = g_call(g, manager, "hadVaildSpecialMon",
      { "System.Int32", "System.Boolean" }, oid, false)
    if type(hv) == "boolean" then return hv end
    return nil
  end
  local best, best_d = nil, nil
  local function add_candidate(oid, x, y, z, st, ci)
    if type(oid) ~= "number" or oid <= 0 then return end
    if not finite_num(x) or not finite_num(y) or not finite_num(z) then return end
    if math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return end
    if x == 0 and y == 0 and z == 0 then return end
    local d = 0
    if px and pz then
      local dx, dz = x - px, z - pz
      d = dx * dx + dz * dz
    end
    if not best or d < best_d then
      best = { oid = oid, x = x, y = y, z = z, dist = math.sqrt(d), kind = special_kind_label(st, ci) }
      best_d = d
    end
  end
  if dict then
    local vals = g_call(g, dict, "get_Values", SPECIAL_NONE)
    local en = vals and g_call(g, vals, "GetEnumerator", SPECIAL_NONE)
    if en then
      pcall(function()
        while g_call(g, en, "MoveNext", SPECIAL_NONE) == true do
          local obj = g_call(g, en, "get_Current", SPECIAL_NONE)
          if obj then
            local oid = tonumber(g_get(g, obj, "objectId")) or 0
            local sd = g_get(g, obj, "_syncData")
            if sd then
              local st = tonumber(g_get(g, sd, "<SpecialType>k__BackingField")) or 0
              local sv = tonumber(g_get(g, sd, "<SpecialValue>k__BackingField")) or 0
              local ci = tonumber(g_get(g, sd, "<ColorfulId>k__BackingField")) or 0
              if st ~= 0 or sv ~= 0 or ci ~= 0 then
                local valid = had_valid(oid)
                if valid == nil then valid = g_get(g, obj, "complete") ~= true end
                if valid then
                  local x, y, z = nil, nil, nil
                  local hp = hud[oid]
                  if hp then x, y, z = hp.x, hp.y, hp.z end
                  if not x then
                    x, y, z = g_vec3(g, g_get(g, obj, "bornPosition"))
                    if x and x == 0 and y == 0 and z == 0 then x, y, z = nil, nil, nil end
                  end
                  if not x then x, y, z = host_static_pos(g, wid, oid) end
                  add_candidate(oid, x, y, z, st, ci)
                end
              end
            end
          end
        end
      end)
      pcall(function() g.invoke(en, "Dispose", SPECIAL_NONE) end)
    end
  end
  if not best then return "none" end
  return string.format("ok|%.3f|%.3f|%.3f|%s|%d|%.1f",
    best.x, best.y, best.z, best.kind, best.oid, best.dist)
end

local function start_special_teleport(ctx, g)
  local ok, err = ensure_can_start(ctx, g)
  if not ok then set_result(err); return end
  local raw = find_nearest_special(g, world.wid, world.x, world.z)
  log(ctx, "最近特殊奇波扫描: " .. tostring(raw))
  local f = split_fields(raw)
  local status = f[1] or ""
  if status ~= "ok" then
    local text = "当前地图没有发现特殊奇波"
    if status == "err:no_world" then
      text = "当前地图数据不可用"
    elseif status ~= "none" then
      log(ctx, "最近特殊奇波读取失败: " .. tostring(raw))
      text = "特殊奇波扫描失败"
    end
    set_result(text)
    return
  end
  local x, y, z = tonumber(f[2]), tonumber(f[3]), tonumber(f[4])
  local kind = f[5] ~= "" and f[5] or "特殊"
  local oid = tonumber(f[6]) or 0
  local dist = tonumber(f[7]) or 0
  if not coords_valid(x, y, z) then
    set_result("最近特殊奇波坐标无效")
    return
  end
  local label = string.format("最近特殊奇波：%s (%d米) %s", kind, math.floor(dist + 0.5), fmt_coords(x, y, z))
  log(ctx, string.format("最近特殊奇波: kind=%s oid=%d dist=%.1f pos=(%.2f,%.2f,%.2f) 地图=%d",
    kind, oid, dist, x, y, z, world.wid))
  local started, berr = begin_tp(ctx, g, "special", x, y, z, label, "ground")
  if not started then set_result(berr or "传送失败") end
end

local function handle_hotkeys(ctx, g, edges)
  if not (edges.tracked or edges.special or edges.selected) then return end
  if call_bridge(g, "focused()") ~= "1" then return end
  if not ctx.world_ready() then return end
  if edges.tracked then
    start_tracked(ctx, g)
    return
  end
  if edges.special then
    start_special_teleport(ctx, g)
    return
  end
  if edges.selected then
    handle_action(ctx, g, "tp_point")
  end
end

local function update_tracked_preview(ctx, g)
  if clock < tracked_next then return end
  tracked_next = clock + TRACKED_GAP
  local raw = call_bridge(g, "tracked_preview()")
  local status, target = parse_tracked(raw)
  if status == "tracking" and target then
    local nm = target.name ~= "" and target.name or "未命名"
    tracked_preview = string.format("追踪目标：%s (%.0f, %.0f, %.0f)", nm, target.x, target.y, target.z)
    local key = tostring(raw)
    if key ~= tracked_log_key then
      tracked_log_key = key
      log(ctx, "追踪预览 raw: " .. key .. " 当前地图=" .. tostring(world.wid))
    end
  elseif status == "idle" then
    tracked_preview = "当前没有追踪目标"
    tracked_log_key = nil
  else
    tracked_preview = nil
    if tostring(raw) ~= tracked_log_key then
      tracked_log_key = tostring(raw)
      log(ctx, "追踪预览异常: " .. tostring(raw))
    end
  end
end

local function build_status(ctx)
  if tele.active then
    if tele.phase == "track_read" then return "正在读取追踪目标…" end
    return tele.note ~= "" and tele.note or "正在传送…"
  end
  if last_result and clock < result_until then return last_result end
  if not world.valid or world.wid <= 0 then return "等待进入大世界" end
  local map_label = world.map_name ~= "" and world.map_name or ("地图 " .. tostring(world.wid))
  local s = "待命 · " .. map_label
  if tracked_preview then s = s .. " · " .. tracked_preview end
  return s
end

local function report_status(ctx, force)
  local msg = build_status(ctx)
  if force or msg ~= last_report or report_clock < 0 or clock - report_clock >= 1.0 then
    last_report = msg
    report_clock = clock
    ctx.report("active", msg)
  end
end

local catalog_map = nil

local function publish_catalog_if_map_changed(ctx)
  local key = tostring(world.wid) .. "|" .. tostring(world.map_name)
  if catalog_map ~= key then
    catalog_map = key
    publish_catalog(ctx)
  end
end

function mod.on_start(ctx)
  clock = 0
  catalog_map = nil
  lua_mgr = nil
  helper_ready = false
  world = { wid = 0, loading = false, valid = false, x = 0, y = 0, z = 0, map_name = "", at = -1 }
  world_next = 0
  tracked_preview = nil
  tracked_next = 0
  opts = load_opts(ctx)
  opts_next = 0
  rev_next = 0
  ready_next = 0
  cached_world_ready = false
  tp_since_cleanup = 0
  last_revision = tostring(ctx.setting("revision", "") or "")
  last_key = { tracked = false, special = false, selected = false }
  last_left_down = false
  last_report = ""
  report_clock = -1
  last_result = nil
  result_until = 0
  tracked_log_key = nil
  points = {}
  points_loaded = false
  points_next_id = 1
  clear_tele()
  ctx.report("active", "等待进入大世界")
end

function mod.on_tick(ctx, dt)
  local step = math.min(math.max(dt or 0, 0), 0.5)
  clock = clock + step
  local g = ctx.game

  if clock >= opts_next then
    opts = load_opts(ctx)
    opts_next = clock + OPTS_GAP
  end

  -- 动作（按 0.1s 节流检查 revision，变化才读取 action，避免每帧 60 次读盘 INI）
  local pending_action = nil
  if clock + 1e-6 >= rev_next then
    rev_next = clock + REVISION_GAP
    local rev = tostring(ctx.setting("revision", "") or "")
    if rev ~= "" and rev ~= last_revision then
      last_revision = rev
      pending_action = tostring(ctx.setting("action", "") or "")
    end
  end

  -- 热键按下沿
  local edges = {}
  local any_edge = false
  for name, hk in pairs(opts) do
    local down = hotkey_down(ctx, hk)
    local pressed = down and not last_key[name]
    edges[name] = pressed
    if pressed then any_edge = true end
    last_key[name] = down
  end

  -- 鼠标左键按下沿（Alt+左键大地图传送）
  local can_key = type(ctx.key_down) == "function"
  local left_now = can_key and ctx.key_down(0x01) == true
  local left_edge = left_now and not last_left_down
  last_left_down = left_now
  local alt_left_edge = left_edge and can_key and ctx.key_down(0x12) == true
    and ctx.key_down(0x11) ~= true and ctx.key_down(0x10) ~= true

  if tele.active then
    drive_active(ctx, g)
    report_status(ctx)
    return
  end

  -- 节流检查 world_ready（待机每 0.5s；有动作/热键/Alt+点击时立即校验）
  if pending_action ~= nil or any_edge or alt_left_edge or clock >= ready_next then
    cached_world_ready = ctx.world_ready() == true
    ready_next = clock + READY_GAP
  end
  if not cached_world_ready then
    world.valid = false
    world.wid = 0
    world.loading = false
    if last_result and clock < result_until then
      report_status(ctx)
    else
      tracked_preview = nil
      local msg = "等待进入大世界"
      if msg ~= last_report then
        last_report = msg
        report_clock = clock
        ctx.report("active", msg)
      end
    end
    return
  end

  if not ensure_bridge(g) then
    local msg = "游戏侧接口尚未就绪"
    if msg ~= last_report then
      last_report = msg
      report_clock = clock
      ctx.report("active", msg)
    end
    return
  end

  refresh_world(g, false)
  if not points_loaded then
    load_points(ctx, g)
  end
  publish_catalog_if_map_changed(ctx)

  if pending_action and pending_action ~= "" then
    handle_action(ctx, g, pending_action)
  end

  if not tele.active and any_edge then
    handle_hotkeys(ctx, g, edges)
  end

  if not tele.active and alt_left_edge and cfg_bool(ctx, "alt_click_map", true) then
    handle_map_click(ctx, g)
  end

  if not tele.active then
    update_tracked_preview(ctx, g)
  end
  report_status(ctx)
end

function mod.on_stop(ctx)
  local g = ctx.game
  if helper_ready then
    pcall(call_bridge, g, "cross_cancel()")
    pcall(call_bridge, g, "tp_cancel()")
    pcall(call_bridge, g, string.format("lock_release(%q)", OWNER_ID))
  end
  clear_tele()
  helper_ready = false
  lua_mgr = nil
  catalog_map = nil
  last_key = { tracked = false, special = false, selected = false }
  last_left_down = false
  return true
end

return mod
