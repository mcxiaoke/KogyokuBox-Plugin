-- 离线行为测试：用假 LuaManager / 假 ctx 跑传送状态机、动作、点位与热键，不依赖游戏。
local path = arg and arg[0] and arg[0]:gsub("test%.lua$", "main.lua") or "main.lua"
local mod = assert(loadfile(path))()
local json = assert(loadfile((path:gsub("main%.lua$", "json.lua"))))()

local function new_env(opts)
  opts = opts or {}
  local state = {
    helper_loaded = false,
    files = {},
    disk = {},
    keys = {},
    tp_calls = {},
    ticks_left = opts.hold_ticks or 1,
    tp_final = "done",
    lock_owner = opts.lock_owner or "",
    closed_map = false,
    canceled = false,
    world = opts.world or { wid = 200, loading = false, valid = true, x = 10, y = 20, z = 30, map_name = "测试山谷" },
    tracked = opts.tracked or "idle|200",
    focused = opts.focused ~= false,
    map_cursor = opts.map_cursor or "err:no_map",
    special = opts.special,
    tp_start_result = opts.tp_start_result,
    reported = "",
    not_ready = opts.not_ready or false,
  }
  for name, text in pairs(opts.disk or {}) do state.disk[name] = text end

  local settings = {
    x = "12", y = "34", z = "-56",
    snap_ground = "true",
    point_name = "",
    selected_points = "",
    hotkey_tracked_vk = "123",
    hotkey_special_vk = "122",
    hotkey_selected_vk = "0",
    close_map = "true",
    ground_search_height = "200",
    ground_wait_sec = "8",
    revision = "",
    action = "",
  }
  for k, v in pairs(opts.settings or {}) do settings[k] = v end

  local function world_state_text()
    local w = state.world
    return string.format("%d|%d|%d|%.2f|%.2f|%.2f|%s",
      w.wid, w.loading and 1 or 0, w.valid and 1 or 0, w.x, w.y, w.z, w.map_name or "")
  end

  local function handle_expr(expr)
    if expr == "world_state()" then return world_state_text() end
    if expr == "focused()" then return state.focused and "1" or "0" end
    if expr == "tracked_target()" or expr == "tracked_preview()" then return state.tracked end
    if expr == "map_cursor()" then return state.map_cursor end
    if expr == "close_map()" then state.closed_map = true; return "ok" end
    if expr == "tp_cancel()" then state.canceled = true; state.ticks_left = 0; return "ok" end
    if expr == "lock_owner()" then return state.lock_owner end
    if expr == "cross_cancel()" then state.cross_canceled = true; return "ok" end
    local cleanup_arg = expr:match("^cleanup_assets%(([^%)]*)%)$")
    if cleanup_arg ~= nil then
      state.cleanup_calls = (state.cleanup_calls or 0) + 1
      return "ok"
    end
    local req_map = expr:match("^request_transfer%((%d+)%)$")
    if req_map then
      state.cross_requests = state.cross_requests or {}
      state.cross_requests[#state.cross_requests + 1] = tonumber(req_map)
      return state.request_transfer_result or "ok|10001|unlock_node|ok3"
    end
    local task_id, expect = expr:match("^cross_start%((%d+),(%d+)%)$")
    if task_id then
      state.cross_calls = state.cross_calls or {}
      state.cross_calls[#state.cross_calls + 1] = { task = tonumber(task_id), expect = tonumber(expect) }
      if state.cross_start_result then return state.cross_start_result end
      state.cross_queue = state.cross_queue or { "waiting", "arrived|251" }
      return "ok"
    end
    if expr == "cross_tick()" then
      if state.cross_queue and #state.cross_queue > 0 then
        return table.remove(state.cross_queue, 1)
      end
      return state.cross_tick_result or "waiting"
    end
    local owner = expr:match('^lock_acquire%("([^"]+)"%)$')
    if owner then
      state.lock_owner = owner
      return "ok"
    end
    owner = expr:match('^lock_release%("([^"]+)"%)$')
    if owner then
      if state.lock_owner == owner then state.lock_owner = "" end
      return "ok"
    end
    local file = expr:match('^read_state_file%("([^"]+)"%)$')
    if file then return state.disk[file] or "" end
    if expr == "tp_tick()" then
      if state.ticks_left > 1 then
        state.ticks_left = state.ticks_left - 1
        return "holding"
      end
      state.ticks_left = 0
      if type(state.tp_final) == "function" then return state.tp_final() end
      return state.tp_final
    end
    local rest = expr:match("^tp_start%((.*)%)$")
    if rest then
      local f = {}
      for part in (rest .. ","):gmatch("([^,]*),") do f[#f + 1] = part:gsub("^%s+", ""):gsub("%s+$", "") end
      local args = {
        x = tonumber(f[1]), y = tonumber(f[2]), z = tonumber(f[3]),
        yaw = tonumber(f[4]), wait = tonumber(f[5]),
        mode = f[6]:gsub('^"', ""):gsub('"$', ""),
        search_h = tonumber(f[7]),
      }
      state.tp_calls[#state.tp_calls + 1] = args
      if state.tp_start_result ~= nil then return state.tp_start_result end
      return "holding"
    end
    return ""
  end

  local mgr = { tag = "LuaManager" }
  local world_cls = { tag = "AzurWorld" }
  local special_manager = {
    tag = "SpecialMonsterHudManager",
    hadVaildSpecialMon = function() return state.special ~= nil end,
  }
  local get_iter = {idx = 0}
  function get_iter:GetEnumerator()
    local idx = 0
    return {
      MoveNext = function()
        if state.special ~= nil and idx == 0 then idx = 1; return true end
        return false
      end,
      get_Current = function()
        local s = state.special
        return {
          objectId = s.oid,
          complete = false,
          _syncData = { ["<SpecialType>k__BackingField"] = s.st or 0,
                        ["<SpecialValue>k__BackingField"] = 0,
                        ["<ColorfulId>k__BackingField"] = s.ci or 0 },
          bornPosition = { x = s.x, y = s.y, z = s.z },
        }
      end,
      Dispose = function() end,
    }
  end
  local server_map = { m_ObjectServerDatas = get_iter }
  local scene_service = { map = { m_Server = server_map } }
  local g = {
    find = function(ns, name)
      if name == "LuaManager" then return mgr end
      if name == "AzurWorld" then return world_cls end
    end,
    get = function(obj, field)
      if type(obj) == "table" then return obj[field] end
    end,
    invoke = function(obj, method, sig, arg1)
      if method == "IsLuaStarted" then return true end
      if method == "GetValue" then return obj[1] end
      if obj == world_cls and method == "get_service" then return scene_service end
      if obj == world_cls and method == "get_SpecialMonsterHudManager" then return special_manager end
      if obj == special_manager and method == "hadVaildSpecialMon" then return state.special ~= nil end
      if obj == get_iter and method == "get_Values" then
        return { GetEnumerator = function() return get_iter:GetEnumerator() end }
      end
      if method == "GetEnumerator" and type(obj) == "table" and obj.GetEnumerator then return obj:GetEnumerator() end
      if method == "MoveNext" and type(obj) == "table" and obj.MoveNext then return obj:MoveNext() end
      if method == "get_Current" and type(obj) == "table" and obj.get_Current then return obj:get_Current() end
      if method == "DoString" then
        state.do_string_calls = (state.do_string_calls or 0) + 1
        local code = tostring(arg1 or "")
        if code:find('package.loaded["__kogyoku_teleport"] = M', 1, true) then
          state.helper_loaded = true
          return { "ok" }
        end
        if code:find('__KOGYOKU_TELEPORT_RELOAD__', 1, true) and not state.helper_loaded then
          return { "__KOGYOKU_TELEPORT_RELOAD__" }
        end
        local expr = code:match("return M%.(.+)$")
        if expr then return { handle_expr(expr) } end
        return { "" }
      end
    end,
  }

  local ctx
  ctx = {
    game = g,
    world_ready = function()
      state.world_ready_calls = (state.world_ready_calls or 0) + 1
      return not state.not_ready
    end,
    key_down = function(vk) return state.keys[vk] == true end,
    setting = function(key, default)
      if settings[key] == nil then return default end
      return settings[key]
    end,
    report = function(st, msg) state.reported = msg end,
    write_state = function(name, text)
      state.files[name] = text
      state.disk[name] = text
    end,
  }
  return ctx, state, settings
end

local function tick(ctx, count)
  for _ = 1, (count or 1) do mod.on_tick(ctx, 0.1) end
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

local function press(ctx, state, vk)
  state.keys[vk] = true
  tick(ctx, 1)
  state.keys[vk] = false
end

local function contains(s, sub)
  return type(s) == "string" and s:find(sub, 1, true) ~= nil
end

-- 1. 启动待命，状态行显示地图（不含冗余当前位置坐标）
local ctx, st = new_env()
mod.on_start(ctx)
tick(ctx, 3)
check("启动后显示待命与地图且不显示当前位置", contains(st.reported, "待命") and contains(st.reported, "测试山谷") and not contains(st.reported, "当前位置"))
check("启动后写出空点位目录", st.files["catalog.json"] ~= nil and contains(st.files["catalog.json"], '"groups":[]'))

-- 2. F12 传送到当前追踪目标
ctx, st = new_env({ tracked = "tracking|200|200|0|11|1|100.5|50.2|-20.0|星识任务" })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
tick(ctx, 2)
check("F12 读取到追踪目标并调用传送", #st.tp_calls == 1 and math.abs(st.tp_calls[1].x - 100.5) < 0.01
  and math.abs(st.tp_calls[1].y - 50.2) < 0.01 and math.abs(st.tp_calls[1].z + 20.0) < 0.01)
check("追踪传送走贴地模式", st.tp_calls[1] and st.tp_calls[1].mode == "ground")
check("传送中占用共享锁", st.lock_owner == "kogyoku.teleport")
tick(ctx, 1)
check("落地后释放共享锁并提示成功", st.lock_owner == "" and contains(st.reported, "已传送至追踪目标"))
check("成功提示包含目标名", contains(st.reported, "星识任务"))

-- 3. 追踪目标在另一张地图：不传送并提示
ctx, st = new_env({ tracked = "tracking|200|100|0|11|1|100.0|50.0|-20.0|别图任务" })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
tick(ctx, 3)
check("跨图追踪目标不传送", #st.tp_calls == 0)
check("跨图追踪目标给出提示", contains(st.reported, "另一张地图"))

-- 4. 没有追踪目标：等待几帧后提示
ctx, st = new_env({ tracked = "idle|200" })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
tick(ctx, 13)
check("无追踪目标不传送", #st.tp_calls == 0)
check("无追踪目标给出提示", contains(st.reported, "当前没有追踪目标"))

-- 5. 追踪目标闪烁一帧：后续恢复仍可传送
ctx, st = new_env({ tracked = "idle|200" })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
st.tracked = "tracking|200|200|0|11|1|88.0|12.0|34.0|闪烁目标"
tick(ctx, 2)
check("追踪目标短暂闪烁后仍能传送", #st.tp_calls == 1 and math.abs(st.tp_calls[1].x - 88.0) < 0.01)

-- 6. 其他模组占用传送锁：拒绝
ctx, st = new_env({ tracked = "tracking|200|200|0|11|1|100.0|50.0|-20.0|任务", lock_owner = "kogyoku.capture" })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
tick(ctx, 2)
check("其他模组传送时不抢占", #st.tp_calls == 0 and st.lock_owner == "kogyoku.capture")
check("其他模组传送时给出提示", contains(st.reported, "其他模组正在传送"))

-- 7. 游戏窗口未聚焦：热键不触发
ctx, st = new_env({ tracked = "tracking|200|200|0|11|1|100.0|50.0|-20.0|任务", focused = false })
mod.on_start(ctx)
tick(ctx, 1)
press(ctx, st, 123)
tick(ctx, 3)
check("窗口未聚焦时忽略 F12", #st.tp_calls == 0)

-- 8. 手动坐标动作
local ctx8, st8, set8 = new_env({ settings = { x = "12", y = "34", z = "-56" } })
mod.on_start(ctx8)
tick(ctx8, 1)
set8.action = "tp_coords"
set8.revision = "rev-1"
tick(ctx8, 1)
check("动作传送到输入坐标", #st8.tp_calls == 1 and st8.tp_calls[1].x == 12 and st8.tp_calls[1].y == 34 and st8.tp_calls[1].z == -56)
check("动作传送走贴地模式", st8.tp_calls[1] and st8.tp_calls[1].mode == "ground")
tick(ctx8, 1)
check("动作传送完成提示", contains(st8.reported, "已传送至坐标"))
set8.snap_ground = "false"
set8.action = "tp_coords"
set8.revision = "rev-2"
tick(ctx8, 1)
tick(ctx8, 1)
check("关闭贴地走 direct 模式并立即完成", #st8.tp_calls == 2 and st8.tp_calls[2].mode == "direct")
set8.x = "not-a-number"
set8.action = "tp_coords"
set8.revision = "rev-3"
tick(ctx8, 1)
check("无效坐标不传送并提示", #st8.tp_calls == 2 and contains(st8.reported, "坐标必须是有效数字"))

-- 9. 保存点位、覆盖更新、自动命名、重启后加载
local ctx9, st9, set9 = new_env({ settings = { point_name = "矿点" } })
mod.on_start(ctx9)
tick(ctx9, 1)
set9.action = "save_point"
set9.revision = "s1"
tick(ctx9, 1)
check("保存点位写出 points.json", st9.files["points.json"] ~= nil and contains(st9.files["points.json"], "矿点"))
local doc = json.decode(st9.files["points.json"])
check("points.json 含 1 个点位及坐标", #doc.points == 1 and doc.points[1].name == "矿点" and doc.points[1].x == 10 and doc.points[1].map == 200)
local cat = json.decode(st9.files["catalog.json"])
check("catalog.json 按当前地图分组", #cat.groups == 1 and cat.groups[1].id == "map_200" and cat.groups[1].items[1].label == "矿点")
st9.world.x = 15
set9.action = "save_point"
set9.revision = "s2"
tick(ctx9, 1)
doc = json.decode(st9.files["points.json"])
check("同名点位保存为覆盖更新", #doc.points == 1 and doc.points[1].x == 15)
check("覆盖更新有提示", contains(st9.reported, "已更新点位"))

set9.point_name = ""
set9.action = "save_point"
set9.revision = "s3"
tick(ctx9, 1)
doc = json.decode(st9.files["points.json"])
check("空名称自动命名点位", #doc.points == 2 and contains(doc.points[2].name, "点位 "))

local saved_disk = {}
for k, v in pairs(st9.disk) do saved_disk[k] = v end
local ctx9b, st9b = new_env({ disk = saved_disk })
mod.on_start(ctx9b)
tick(ctx9b, 2)
local cat9b = json.decode(st9b.files["catalog.json"])
check("重启后从状态文件恢复点位", cat9b ~= nil and #cat9b.groups == 1 and #cat9b.groups[1].items == 2)

-- 10. 所选点位传送 / 多选拒绝 / 更新 / 删除 / 其他地图拒绝
local ctx10, st10, set10 = new_env({ disk = saved_disk })
mod.on_start(ctx10)
tick(ctx10, 1)
local d10 = json.decode(st10.disk["points.json"])
set10.selected_points = d10.points[1].id
set10.action = "tp_point"
set10.revision = "p1"
tick(ctx10, 1)
tick(ctx10, 1)
check("传送到所选点位", #st10.tp_calls == 1 and st10.tp_calls[1].x == d10.points[1].x and st10.tp_calls[1].z == d10.points[1].z)
set10.selected_points = d10.points[1].id .. "," .. d10.points[2].id
set10.action = "tp_point"
set10.revision = "p2"
tick(ctx10, 1)
check("多选点位拒绝传送", #st10.tp_calls == 1 and contains(st10.reported, "一次只能选择一个点位"))
set10.selected_points = ""
set10.action = "tp_point"
set10.revision = "p3"
tick(ctx10, 1)
check("未选点位给出提示", contains(st10.reported, "请先在点位清单中勾选一个点位"))

set10.selected_points = d10.points[1].id
set10.action = "update_point"
set10.revision = "p4"
st10.world.x, st10.world.y, st10.world.z = 77, 88, 99
tick(ctx10, 1)
local d10b = json.decode(st10.files["points.json"])
check("用当前位置更新所选点位", d10b.points[1].x == 77 and d10b.points[1].y == 88 and d10b.points[1].z == 99)

set10.action = "delete_point"
set10.revision = "p5"
tick(ctx10, 1)
local d10c = json.decode(st10.files["points.json"])
check("删除所选点位", #d10c.points == 1 and d10c.points[1].id ~= d10.points[1].id)
local cat10 = json.decode(st10.files["catalog.json"])
check("删除后清单同步更新", #cat10.groups == 1 and #cat10.groups[1].items == 1)

local other_disk = {
  ["points.json"] = '{"schema":1,"points":[{"id":"p1","map":100,"map_name":"新芽山谷","name":"别图点","x":1,"y":2,"z":3}]}',
}
local ctx11, st11, set11 = new_env({ disk = other_disk })
mod.on_start(ctx11)
tick(ctx11, 1)
set11.selected_points = "p1"
set11.action = "tp_point"
set11.revision = "o1"
tick(ctx11, 1)
check("其他地图点位拒绝传送", #st11.tp_calls == 0 and contains(st11.reported, "点位属于另一张地图"))

-- 11. F10 大地图光标热键已移除，仅保留大地图 Alt+左键
local ctx12, st12 = new_env({ map_cursor = "ok|120.5|-80.25|200" })
mod.on_start(ctx12)
tick(ctx12, 1)
press(ctx12, st12, 121)
check("F10 热键不再触发大地图传送", #st12.tp_calls == 0)

local ctx13, st13 = new_env({ map_cursor = "err:no_map" })
mod.on_start(ctx13)
tick(ctx13, 1)
st13.keys[0x12] = true
st13.keys[0x01] = true
tick(ctx13, 1)
st13.keys[0x01] = false
st13.keys[0x12] = false
tick(ctx13, 1)
check("未打开大地图时 Alt+左键不传送", #st13.tp_calls == 0)

local ctx14, st14 = new_env({ map_cursor = "mismatch|-80.5|120.25|100", settings = { map_click_cross = "false" } })
mod.on_start(ctx14)
tick(ctx14, 1)
st14.keys[0x12] = true
st14.keys[0x01] = true
tick(ctx14, 1)
st14.keys[0x01] = false
st14.keys[0x12] = false
tick(ctx14, 1)
check("关闭跨世界地图点击时拒绝", #st14.tp_calls == 0 and contains(st14.reported, "大地图显示的不是当前地图"))

local ctx14b, st14b = new_env({ map_cursor = "mismatch|-80.5|120.25|100" })
mod.on_start(ctx14b)
tick(ctx14b, 1)
st14b.keys[0x12] = true
st14b.keys[0x01] = true
tick(ctx14b, 1)
st14b.keys[0x01] = false
st14b.keys[0x12] = false
check("跨世界地图点击先占用共享锁", st14b.lock_owner == "kogyoku.teleport" and st14b.closed_map == true)
tick(ctx14b, 4)
check("跨世界地图点击调用原生跨图", st14b.cross_requests and #st14b.cross_requests == 1 and st14b.cross_requests[1] == 100)
st14b.world = { wid = 100, loading = false, valid = true, x = 10, y = 50, z = 20, map_name = "新芽山谷" }
tick(ctx14b, 20)
check("跨世界到达后执行目标世界内点击传送", #st14b.tp_calls == 1
  and st14b.tp_calls[1].mode == "map" and st14b.tp_calls[1].x == -80.5
  and st14b.tp_calls[1].z == 120.25 and st14b.tp_calls[1].y == 50)

-- 12. F11 传送到最近特殊奇波
local ctx15, st15 = new_env({ special = { oid = 500123, st = 4, x = 120.5, y = 45.0, z = -80.25 } })
mod.on_start(ctx15)
tick(ctx15, 1)
press(ctx15, st15, 122)
check("F11 热键传送到最近特殊奇波", #st15.tp_calls == 1
  and st15.tp_calls[1].x == 120.5 and st15.tp_calls[1].y == 45.0 and st15.tp_calls[1].z == -80.25
  and st15.tp_calls[1].mode == "ground")
tick(ctx15, 2)
check("最近特殊奇波传送完成提示", contains(st15.reported, "已传送至最近特殊奇波")
  and contains(st15.reported, "星彩"))

local ctx15b, st15b = new_env()
mod.on_start(ctx15b)
tick(ctx15b, 1)
press(ctx15b, st15b, 122)
check("没有特殊奇波时不传送并提示", #st15b.tp_calls == 0 and contains(st15b.reported, "当前地图没有发现特殊奇波"))

-- 12b. Alt+左键 大地图点击传送
local ctx15c, st15c = new_env({ map_cursor = "ok|120.5|-80.25|200" })
mod.on_start(ctx15c)
tick(ctx15c, 1)
st15c.keys[0x01] = true
tick(ctx15c, 1)
st15c.keys[0x01] = false
tick(ctx15c, 1)
check("仅左键不触发大地图点击传送", #st15c.tp_calls == 0)
st15c.keys[0x10] = true
st15c.keys[0x01] = true
tick(ctx15c, 1)
st15c.keys[0x01] = false
st15c.keys[0x10] = false
tick(ctx15c, 1)
check("Shift+左键不触发大地图点击传送", #st15c.tp_calls == 0)
st15c.keys[0x12] = true
st15c.keys[0x01] = true
tick(ctx15c, 1)
st15c.keys[0x01] = false
st15c.keys[0x12] = false
tick(ctx15c, 1)
check("Alt+左键 大地图点击传送", #st15c.tp_calls == 1
  and st15c.tp_calls[1].x == 120.5 and st15c.tp_calls[1].z == -80.25
  and st15c.tp_calls[1].mode == "map")
check("Alt+左键 传送后关闭大地图", st15c.closed_map == true)
check("Alt+左键 传送完成提示", contains(st15c.reported, "已传送至地图点击"))

-- 14. 跨世界追踪任务：其他地图的任务目标先走原生任务跳转，到达后地图内传送
local CROSS_RAW = "tracking|101|251|0|206001|0|129.68|2.15|110.48|跨图任务|206001|task"
local ctx17, st17, set17 = new_env({ tracked = CROSS_RAW })
mod.on_start(ctx17)
tick(ctx17, 1)
press(ctx17, st17, 123)
tick(ctx17, 2)
check("跨世界目标调用任务跳转", st17.cross_calls and #st17.cross_calls == 1
  and st17.cross_calls[1].task == 206001 and st17.cross_calls[1].expect == 251)
check("跨世界期间占用共享锁", st17.lock_owner == "kogyoku.teleport")
tick(ctx17, 1) -- cross_tick -> waiting
check("跨世界等待中提示正在跨世界", contains(st17.reported, "正在跨世界前往"))
-- 模拟游戏切到目标世界
st17.world = { wid = 251, loading = false, valid = true, x = 120, y = 2.5, z = 100, map_name = "任务场景" }
tick(ctx17, 1) -- cross_tick -> arrived|251
check("跨世界到达后等待地图稳定", contains(st17.reported, "已进入目标世界"))
-- 加上稳定时间（1.5 秒）
tick(ctx17, 16)
check("稳定后开始地图内传送", #st17.tp_calls == 1 and st17.tp_calls[1].mode == "ground"
  and math.abs(st17.tp_calls[1].x - 129.68) < 0.01 and math.abs(st17.tp_calls[1].z - 110.48) < 0.01)
tick(ctx17, 1)
check("跨世界最终传送完成并释放锁", st17.lock_owner == "" and contains(st17.reported, "已传送至追踪目标"))
-- 关闭跨世界开关时只提示不跳转
local ctx18, st18, set18 = new_env({ tracked = CROSS_RAW, settings = { cross_map = "false" } })
mod.on_start(ctx18)
tick(ctx18, 1)
press(ctx18, st18, 123)
tick(ctx18, 2)
check("关闭跨世界时不发起任务跳转", (st18.cross_calls == nil or #st18.cross_calls == 0) and #st18.tp_calls == 0)
check("关闭跨世界时给出提示", contains(st18.reported, "跨世界传送已关闭"))
-- 跨世界失败（超时）释放锁
local ctx19, st19 = new_env({ tracked = CROSS_RAW })
mod.on_start(ctx19)
tick(ctx19, 1)
press(ctx19, st19, 123)
tick(ctx19, 2)
st19.cross_queue = { "err:cross_timeout" }
tick(ctx19, 1)
check("跨世界超时释放锁并提示", st19.lock_owner == "" and contains(st19.reported, "跨世界传送超时"))

-- 13. 停用清理：取消在途传送并释放锁
local ctx16, st16 = new_env({ tracked = "tracking|200|200|0|11|1|100.0|50.0|-20.0|任务", hold_ticks = 5 })
mod.on_start(ctx16)
tick(ctx16, 1)
press(ctx16, st16, 123)
tick(ctx16, 2)
check("停用前传送在途并持锁", #st16.tp_calls == 1 and st16.lock_owner == "kogyoku.teleport")
mod.on_stop(ctx16)
check("停用时取消传送并释放锁", st16.canceled == true and st16.lock_owner == "")

-- 15. 空闲 60 帧（约 1 秒）节流：避免每帧触发 DoString 与 world_ready IL2CPP 句柄分配
local ctx20, st20 = new_env()
mod.on_start(ctx20)
for _ = 1, 60 do mod.on_tick(ctx20, 0.016) end
check("空闲 60 帧 DoString 次数受控", (st20.do_string_calls or 0) <= 10)
check("空闲 60 帧 world_ready 次数受控", (st20.world_ready_calls or 0) <= 5)

-- 16. 累计 8 次传送后自动触发一次轻量资源卸载
local ctx21, st21, set21 = new_env({ settings = { x = "12", y = "34", z = "-56" } })
mod.on_start(ctx21)
tick(ctx21, 1)
for i = 1, 8 do
  set21.action = "tp_coords"
  set21.revision = "rev-clean-" .. i
  tick(ctx21, 1) -- 启动传送
  tick(ctx21, 1) -- tp_tick -> done
end
check("累计 8 次传送触发 cleanup_assets", (st21.cleanup_calls or 0) == 1)

if failed > 0 then
  error(failed .. " 项失败")
end
print("全部通过")
