-- game_bridge.lua
-- 注入到游戏 xLua 环境的传送辅助模块（注册在 package.loaded["__kogyoku_teleport"]）。
-- 负责：世界/角色状态、当前追踪目标读取、安全贴地传送、大地图光标坐标转换、点位文件读取。

return [[
local M = {}
M._ver = 4

local COLLISION_MASK = 2101249
local LANDING_LIFT = 0.35
local LANDING_RING_OFFSETS = { 0, 45, -45, 90, -90, 135, -135, 180 }
local LANDING_NEAR_RADII = { 0, 1.1, 2.1, 4.0, 8.0 }
local LANDING_FAR_RADII = { 0, 4.0, 8.0, 16.0, 32.0, 64.0 }
local MIN_LAND_SLOPE = 0.65
local MAX_WADE_DEPTH = 0.75
local LANDING_NEAR_WINDOW = 6.0
local DEGREES = 180.0 / math.pi
local LEDGER_SOURCE = 128
local MAP_NAMES = {
  [100] = "新芽山谷",
  [101] = "弗利斯城邦",
  [102] = "夏露露村",
}

local tp = nil
local tp_comp = nil
local tp_orig_check = nil
local cleanup_op = nil
local last_cleanup_at = 0
local map_store_cache = nil
local ground_mask_cache = nil

local unpack = table.unpack or unpack

local function get_lock()
  local lk = package.loaded["__kogyoku_runner_lock"]
  if type(lk) ~= "table" then
    lk = { owner = nil, stop_fn = nil }
    package.loaded["__kogyoku_runner_lock"] = lk
  end
  return lk
end

function M.lock_acquire(owner)
  local lk = get_lock()
  if lk.owner and lk.owner ~= owner and type(lk.stop_fn) == "function" then
    pcall(lk.stop_fn)
  end
  lk.owner = owner
  lk.stop_fn = function()
    pcall(M.tp_cancel)
  end
  return "ok"
end

function M.lock_release(owner)
  local lk = get_lock()
  if lk.owner == owner then
    lk.owner = nil
    lk.stop_fn = nil
  end
  return "ok"
end

function M.lock_owner()
  local lk = get_lock()
  return tostring(lk.owner or "")
end

local function now_sec()
  local ok, t = pcall(function() return CS.UnityEngine.Time.realtimeSinceStartup end)
  return (ok and type(t) == "number") and t or os.clock()
end

local function safe_num(v, def)
  local n = tonumber(v)
  if not n or n ~= n or n == math.huge or n == -math.huge then return def end
  return n
end

local function clean_str(s)
  return (tostring(s or ""):gsub("[\t\r\n|]", " "))
end

local function enum_val(v)
  if type(v) == "number" then return v end
  local ok, n = pcall(function() return v:GetHashCode() end)
  if ok and type(n) == "number" then return n end
  return tonumber(v) or 0
end

local function truthy(v)
  return v == true or v == 1 or (type(v) == "number" and v ~= 0) or tostring(v) == "True"
end

local function current_world_id()
  local ok, wid = pcall(function()
    local inst = CS.Lens.Gameplay.Modules.Azur.AzurWorld.Instance
    if inst then
      local c = inst.CurWorldId
      if c and c > 0 then return c end
    end
    local proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter
    return proxy and proxy.curWorldId or 0
  end)
  return (ok and safe_num(wid, 0)) or 0
end

local function is_loading()
  local ok, v = pcall(function() return CS.Azur.Gameplay.Flows.GameFlow.inLoading end)
  return ok and v == true
end

local function controlling_entity()
  local ok, handle = pcall(function()
    local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
    local h = EM.ControllingHeroEntity
    if h and h:IsValid() then return h end
    return EM.ControllingEntity
  end)
  if not ok or not handle then return nil, nil, nil end
  local ok_e, ent = pcall(function() return handle.entity end)
  if not ok_e or not ent then return nil, nil, nil end
  local ok_d, data = pcall(function() return ent.data end)
  if not ok_d or not data then return handle, ent, nil end
  return handle, ent, data
end

local function read_vec3(v)
  if v == nil then return nil end
  local ok, x, y, z = pcall(function() return v.x, v.y, v.z end)
  if not ok then x, y, z = nil, nil, nil end
  if x == nil or y == nil or z == nil then
    return nil
  end
  x, y, z = safe_num(x, nil), safe_num(y, nil), safe_num(z, nil)
  if not x or not y or not z then return nil end
  if math.abs(x) > 1e7 or math.abs(y) > 1e7 or math.abs(z) > 1e7 then return nil end
  return x, y, z
end

local function read_player_pos()
  local _, _, data = controlling_entity()
  if data then
    local ok, pos = pcall(function() return data:GetPosition() end)
    if ok and pos then
      local x, y, z = read_vec3(pos)
      if x then return x, y, z end
    end
  end
  local ok, pos = pcall(function()
    local pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.playerMgr
    local pd = pm and pm:get_myPlayerData()
    return pd and pd:get_mainControlPosition()
  end)
  if ok and pos then return read_vec3(pos) end
  return nil
end

local map_name_cache = {}
local function resolve_map_name(wid)
  if not wid or wid <= 0 then return "" end
  if map_name_cache[wid] then return map_name_cache[wid] end
  local name = ""
  pcall(function()
    local ct = CS.Azur.Gameplay.Table.TDWorldCityTable
    local row = ct and ct.GetData(wid, false)
    if row then
      local v = row.name
      if type(v) == "string" then name = clean_str(v)
      elseif v ~= nil then pcall(function() name = clean_str(v.value) end) end
    end
  end)
  if name == "" then name = MAP_NAMES[wid] or ("地图 " .. tostring(wid)) end
  map_name_cache[wid] = name
  return name
end

function M.focused()
  local ok, v = pcall(function() return CS.UnityEngine.Application.isFocused end)
  if not ok then return "1" end
  return v == true and "1" or "0"
end

function M.world_state()
  local wid = current_world_id()
  local loading = is_loading() and 1 or 0
  local valid = 0
  local px, py, pz = 0, 0, 0
  local x, y, z = read_player_pos()
  if x then
    px, py, pz = x, y, z
    valid = 1
  end
  local name = resolve_map_name(wid)
  return string.format("%d|%d|%d|%.2f|%.2f|%.2f|%s", wid, loading, valid, px, py, pz, clean_str(name))
end

-- ---- 反射读取 MapStore / 任务追踪节点 ----
local function binding_flags()
  local ok, bf = pcall(function() return CS.System.Reflection.BindingFlags end)
  if ok and bf then
    return bf.Public | bf.NonPublic | bf.Instance
  end
  return 52
end

local function binding_flags_all()
  local ok, bf = pcall(function() return CS.System.Reflection.BindingFlags end)
  if ok and bf then
    return bf.Public | bf.NonPublic | bf.Instance | bf.Static
  end
  return 60
end

local function field_value(obj, name)
  if obj == nil then return nil end
  local ok, value = pcall(function()
    local t = obj:GetType()
    local flags = binding_flags()
    while t ~= nil do
      local f = t:GetField(name, flags)
      if f ~= nil then return f:GetValue(obj) end
      t = t.BaseType
    end
  end)
  if ok then return value end
  return nil
end

local function member_value(obj, name)
  if obj == nil then return nil end
  -- xLua 包装过的公开字段/属性直接读最快；私有字段再走反射。
  local ok, value = pcall(function() return obj[name] end)
  if ok and value ~= nil then return value end
  local v = field_value(obj, name)
  if v ~= nil then return v end
  ok, value = pcall(function()
    local t = obj:GetType()
    local p = t:GetProperty(name, binding_flags_all())
    if p then return p:GetValue(obj) end
  end)
  if ok then return value end
  return nil
end

local function vec3_of(v)
  if v == nil then return nil end
  local ok, x, y, z = pcall(function() return v.x, v.y, v.z end)
  if not ok then x, y, z = nil, nil, nil end
  x = tonumber(x) or tonumber(field_value(v, "x"))
  y = tonumber(y) or tonumber(field_value(v, "y"))
  z = tonumber(z) or tonumber(field_value(v, "z"))
  if not x or not y or not z then return nil end
  if x ~= x or y ~= y or z ~= z then return nil end
  return x, y, z
end

local function find_map_store()
  if map_store_cache ~= nil then return map_store_cache end
  pcall(function()
    local aw = rawget(_G, "AzurWorld")
    local mgr = aw and aw.MapMgr
    local st = mgr and mgr.mapStore
    if st ~= nil then map_store_cache = st end
  end)
  if map_store_cache ~= nil then return map_store_cache end
  pcall(function()
    local sm_cls = CS.Lens.Gameplay.UI.StoreManager
    local sm = sm_cls and sm_cls.Instance
    if sm == nil then return end
    local dict = field_value(sm, "m_typeDict")
    if dict == nil then return end
    local e = dict:GetEnumerator()
    while e ~= nil and e:MoveNext() do
      local val = e.Current.Value
      local tn = ""
      pcall(function() tn = tostring(val:GetType().FullName) end)
      if tn == "Lens.Gameplay.UI.MapStore" or tn:match("MapStore$") then
        map_store_cache = val
        break
      end
    end
    pcall(function() if e then e:Dispose() end end)
  end)
  return map_store_cache
end

local function read_cur_target(wid)
  local store = find_map_store()
  if store == nil then return nil, "no_store" end
  local cur = member_value(store, "curTargetInfo")
  if cur == nil then return nil, "idle" end
  if not truthy(member_value(cur, "isTracing")) then return nil, "idle" end
  local pos = member_value(cur, "pos")
  local x, y, z = vec3_of(pos)
  if not x or not y or not z or (x == 0 and y == 0 and z == 0) then return nil, "idle" end
  if math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return nil, "idle" end
  return {
    x = x, y = y, z = z,
    scene = safe_num(enum_val(member_value(cur, "sceneId")), 0),
    world_map = safe_num(enum_val(member_value(cur, "worldMapId")), 0),
    id = safe_num(enum_val(member_value(cur, "id")), 0),
    node_type = safe_num(enum_val(member_value(cur, "nodeType")), 0),
    name = clean_str(member_value(cur, "name")),
  }, "tracking"
end

local function each_list_item(list, fn)
  if list == nil then return end
  local cnt = safe_num(member_value(list, "Count"), nil)
  if cnt and cnt > 0 then
    for i = 0, cnt - 1 do
      local node = nil
      pcall(function() node = list[i] end)
      if node == nil then pcall(function() node = list:get_Item(i) end) end
      if node ~= nil then
        if fn(node) then return end
      end
    end
    return
  end
  pcall(function()
    local e = list:GetEnumerator()
    while e ~= nil and e:MoveNext() do
      if fn(e.Current) then pcall(function() e:Dispose() end) return end
    end
    if e then e:Dispose() end
  end)
end

local function map_mgr()
  local mgr = nil
  pcall(function() mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.MapMgr end)
  if mgr == nil then
    pcall(function()
      local aw = rawget(_G, "AzurWorld")
      mgr = aw and aw.MapMgr
    end)
  end
  return mgr
end

-- ---- 任务追踪读取（V2 跨世界） ----
local task_manager_cache = nil
local task_store_cache = nil
local task_infos_cache = nil
local task_store_missing = false
local task_mgr_missing = false

local function reflect_type(full_name)
  local ok, t = pcall(function() return CS.System.Type.GetType(full_name .. ", Assembly-CSharp") end)
  if ok and t ~= nil then return t end
  ok, t = pcall(function()
    local asm = CS.System.Reflection.Assembly.Load("Assembly-CSharp")
    return asm and asm:GetType(full_name)
  end)
  if ok and t ~= nil then return t end
  return nil
end

local function static_field_value(full_name, field)
  local t = reflect_type(full_name)
  if t == nil then return nil end
  local ok, v = pcall(function()
    local f = t:GetField(field, binding_flags_all())
    if f ~= nil then return f:GetValue(nil) end
  end)
  if ok then return v end
  return nil
end

local function each_dict(dict, fn)
  if dict == nil then return end
  pcall(function()
    local e = dict:GetEnumerator()
    while e ~= nil and e:MoveNext() do
      local cur = e.Current
      fn(cur.Key, cur.Value)
    end
    pcall(function() if e then e:Dispose() end end)
  end)
end

local function find_method_on_type(t, name, argc)
  if t == nil then return nil end
  local ok, methods = pcall(function() return t:GetMethods(binding_flags_all()) end)
  if not ok or methods == nil then return nil end
  local len = 0
  pcall(function() len = methods.Length end)
  for i = 0, len - 1 do
    local m = nil
    pcall(function() m = methods[i] end)
    if m ~= nil then
      local nm, pc = nil, nil
      pcall(function() nm = m.Name end)
      pcall(function() pc = m:GetParameters().Length end)
      if nm == name and (argc == nil or pc == argc) then return m end
    end
  end
  return nil
end

local function invoke_member(obj, name, argc, ...)
  local args = { ... }
  if argc == 0 then
    local ok, r = pcall(function() return obj[name](obj) end)
    if ok then return true, r end
  else
    local ok, r = pcall(function() return obj[name](obj, unpack(args, 1, argc)) end)
    if ok then return true, r end
  end
  local t = nil
  pcall(function() t = obj:GetType() end)
  local m = find_method_on_type(t, name, argc)
  if m == nil then return false, nil end
  local arr = CS.System.Array.CreateInstance(typeof(CS.System.Object), argc)
  for i = 1, argc do
    pcall(function() arr:SetValue(args[i], i - 1) end)
  end
  local ok, r = pcall(function() return m:Invoke(obj, arr) end)
  return ok, r
end

local function find_play(class_name)
  local dict = static_field_value("Azur.Gameplay.Core.Play.AzurPlay", "m_AzurPlaysDict")
  if dict == nil then
    pcall(function()
      local cls = CS.Azur.Gameplay.Core.Play.AzurPlay
      if cls then dict = cls.m_AzurPlaysDict end
    end)
  end
  local found = nil
  each_dict(dict, function(_, v)
    if found == nil and v ~= nil then
      local nm = ""
      pcall(function() nm = tostring(v:GetType().FullName) end)
      if nm == class_name or nm:match(class_name .. "$") then found = v end
    end
  end)
  return found
end

local function task_manager()
  if task_manager_cache ~= nil then return task_manager_cache end
  if task_mgr_missing then return nil end
  task_manager_cache = find_play("Azur.Gameplay.Task.TaskManager")
  if task_manager_cache == nil then task_mgr_missing = true end
  return task_manager_cache
end

local function find_task_store()
  if task_store_cache ~= nil then return task_store_cache end
  if task_store_missing then return nil end
  pcall(function()
    local sm_cls = CS.Lens.Gameplay.UI.StoreManager
    local sm = sm_cls and sm_cls.Instance
    if sm == nil then return end
    local dict = field_value(sm, "m_typeDict")
    each_dict(dict, function(_, val)
      if task_store_cache ~= nil or val == nil then return end
      local tn = ""
      pcall(function() tn = tostring(val:GetType().FullName) end)
      if tn == "Lens.Gameplay.UI.TaskStore" or tn:match("TaskStore$") then
        task_store_cache = val
      end
    end)
  end)
  if task_store_cache == nil then task_store_missing = true end
  return task_store_cache
end

local function task_infos()
  if task_infos_cache ~= nil then return task_infos_cache end
  task_infos_cache = static_field_value("Azur.Gameplay.Task.TaskManager", "taskTraceInfos")
  return task_infos_cache
end

local function first_trace_info(task_id)
  local infos = task_infos()
  if infos == nil then return nil end
  local found = nil
  each_dict(infos, function(k, v)
    if found ~= nil or v == nil then return end
    if safe_num(enum_val(k), -1) ~= task_id then return end
    local first = nil
    local cnt = safe_num(member_value(v, "Count"), nil)
    if cnt and cnt > 0 then
      pcall(function() first = v[0] end)
      if first == nil then pcall(function() first = v:get_Item(0) end) end
    else
      local len = safe_num(member_value(v, "Length"), nil)
      if len and len > 0 then pcall(function() first = v[0] end) end
      if first == nil then first = v end
    end
    found = first
  end)
  return found
end

local function node_target_for_maps(scenes)
  local mgr = map_mgr()
  if mgr == nil then return nil end
  local seen = {}
  for _, mid in ipairs(scenes) do
    if mid and mid > 0 and not seen[mid] then
      seen[mid] = true
      local dic = nil
      pcall(function() dic = mgr:GetMapNodeDic(mid, true) end)
      if dic ~= nil then
        local found = nil
        pcall(function()
          local e = dic:GetEnumerator()
          while e ~= nil and e:MoveNext() and not found do
            local entry = e.Current
            each_list_item(entry.Value, function(node)
              if not truthy(member_value(node, "hasTaskTracePos")) then return false end
              pcall(function() node:RefreshNodeTraceState() end)
              local x, y, z = vec3_of(member_value(node, "taskTracePos"))
              if not x or (x == 0 and y == 0 and z == 0) then return false end
              local scene = safe_num(enum_val(member_value(node, "taskTraceSceneId")), mid)
              found = {
                x = x, y = y, z = z, scene = scene,
                name = clean_str(member_value(node, "name")),
              }
              return true
            end)
          end
          pcall(function() if e then e:Dispose() end end)
        end)
        if found then return found end
      end
    end
  end
  return nil
end

local function finite_pos(x, y, z)
  if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return false end
  if x ~= x or y ~= y or z ~= z then return false end
  if math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return false end
  return true
end

local function read_traced_task(wid, allow_node)
  local candidates, seen = {}, {}
  local store = find_task_store()
  if store ~= nil then
    local v = field_value(store, "<highestPriorityTraceTask>k__BackingField")
    if v == nil then v = field_value(store, "highestPriorityTraceTask") end
    local id = safe_num(enum_val(v), 0)
    if id > 0 and not seen[id] then
      seen[id] = true
      candidates[#candidates + 1] = id
    end
  end
  local mgr = task_manager()
  if mgr ~= nil then
    local ok, list = invoke_member(mgr, "GetTraceTaskList", 0)
    if ok and list ~= nil then
      local function add_id(raw)
        local id = safe_num(enum_val(raw), 0)
        if id > 0 and not seen[id] then
          seen[id] = true
          candidates[#candidates + 1] = id
        end
      end
      if type(list) == "table" then
        for _, raw in ipairs(list) do add_id(raw) end
      else
        each_list_item(list, function(raw)
          add_id(raw)
          return false
        end)
      end
    end
  end
  for _, task in ipairs(candidates) do
    local name = ""
    if mgr ~= nil then
      local ok_name, metadata = invoke_member(mgr, "TryGetLoadedTaskMetadata", 1, task)
      if ok_name and metadata ~= nil then
        local mv = member_value(metadata, "<mainTaskName>k__BackingField")
        if mv == nil then mv = member_value(metadata, "mainTaskName") end
        if mv ~= nil then name = clean_str(mv) end
      end
    end
    local info = first_trace_info(task)
    local scene, world_map = 0, 0
    local x, y, z = nil, nil, nil
    if info ~= nil then
      local hud = member_value(info, "m_HudContext")
      if hud ~= nil then
        local hs = field_value(hud, "m_SceneId")
        if hs == nil then hs = member_value(hud, "m_SceneId") end
        local wm = field_value(hud, "m_WorldMapId")
        if wm == nil then wm = member_value(hud, "m_WorldMapId") end
        scene = safe_num(enum_val(hs), 0)
        world_map = safe_num(enum_val(wm), 0)
      end
      local trigger = member_value(info, "<TriggerData>k__BackingField")
      if trigger ~= nil then
        local ts = member_value(trigger, "<sceneId>k__BackingField")
        if ts == nil then ts = member_value(trigger, "sceneId") end
        if safe_num(enum_val(ts), 0) > 0 then scene = safe_num(enum_val(ts), 0) end
        local pos = member_value(trigger, "<targetPos>k__BackingField")
        if pos == nil then pos = member_value(trigger, "targetPos") end
        if pos ~= nil then
          local px = member_value(pos, "<x>k__BackingField")
          if px == nil then px = member_value(pos, "x") end
          local py = member_value(pos, "<y>k__BackingField")
          if py == nil then py = member_value(pos, "y") end
          local pz = member_value(pos, "<z>k__BackingField")
          if pz == nil then pz = member_value(pos, "z") end
          x, y, z = tonumber(px), tonumber(py), tonumber(pz)
          if not (finite_pos(x, y, z) and not (x == 0 and y == 0 and z == 0)) then
            x, y, z = nil, nil, nil
          end
        end
      end
    end
    if x == nil and allow_node then
      local scenes = {}
      if scene > 0 then scenes[#scenes + 1] = scene end
      if wid and wid > 0 then scenes[#scenes + 1] = wid end
      if wid == 100 or wid == 101 or wid == 200 then
        scenes[#scenes + 1] = 100
        scenes[#scenes + 1] = 101
        scenes[#scenes + 1] = 200
      end
      local node = node_target_for_maps(scenes)
      if node ~= nil then
        x, y, z = node.x, node.y, node.z
        if node.scene and node.scene > 0 then scene = node.scene end
        if name == "" and node.name ~= "" then name = node.name end
      end
    end
    if x ~= nil then
      if scene <= 0 and world_map > 0 then scene = world_map end
      return {
        x = x, y = y, z = z, scene = scene, world_map = world_map,
        id = task, node_type = 0, name = name, task = task, source = "task",
      }, "tracking"
    end
  end
  return nil, "idle"
end

local function tracked_text(wid, target)
  return table.concat({
    "tracking", tostring(wid), tostring(target.scene), tostring(target.world_map),
    tostring(target.id), tostring(target.node_type),
    string.format("%.2f", target.x), string.format("%.2f", target.y), string.format("%.2f", target.z),
    clean_str(target.name), tostring(target.task or 0), tostring(target.source or ""),
  }, "|")
end

-- 预览：先读当前追踪物；没有时读取当前追踪任务（含任务节点兜底，实测约 8ms）。
function M.tracked_preview()
  local wid = current_world_id()
  local target, status = read_cur_target(wid)
  if target ~= nil then
    target.task = 0
    target.source = "cur"
    return tracked_text(wid, target)
  end
  local task_target = read_traced_task(wid, true)
  if task_target ~= nil then return tracked_text(wid, task_target) end
  if status == "no_store" and map_mgr() == nil then
    return "err:no_reader|" .. tostring(wid)
  end
  return "idle|" .. tostring(wid)
end

function M.tracked_target()
  local wid = current_world_id()
  local target, status = read_cur_target(wid)
  if target ~= nil then
    target.task = 0
    target.source = "cur"
    return tracked_text(wid, target)
  end
  local task_target = read_traced_task(wid, true)
  if task_target ~= nil then return tracked_text(wid, task_target) end
  -- 没有任务信息时，再兜底读当前地图的追踪节点
  if status ~= "no_store" or map_mgr() ~= nil then
    local node = node_target_for_maps({ wid, 100, 101, 200 })
    if node ~= nil then
      if not node.scene or node.scene <= 0 then node.scene = wid end
      node.id = 0; node.node_type = 0; node.world_map = 0; node.task = 0; node.source = "node"
      return tracked_text(wid, node)
    end
    if status == "no_store" and map_mgr() == nil then
      return "err:no_reader|" .. tostring(wid)
    end
    return "idle|" .. tostring(wid)
  end
  return "err:no_reader|" .. tostring(wid)
end

-- ---- 原生传送流程（与大地图光标传送同一入口：ClientTransferStartFlow） ----
-- 直接写角色坐标在目标区域未流式加载时会被游戏判定异常并送回主城；
-- 这里改为先原地探测目标地面，再交给游戏自己的传送流程完成加载与落地。
local function make_transfer_done()
  local done = CS.System.Array.CreateInstance(typeof(CS.System.Boolean), 1)
  local cb = CS.System.Action(function() done:SetValue(true, 0) end)
  return cb, done
end

local function start_native_transfer(x, y, z, yaw)
  local pm = nil
  pcall(function() pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.positionMgr end)
  if pm == nil then return nil, "err:no_position" end
  local okc, cb, done = pcall(make_transfer_done)
  if not okc or cb == nil or done == nil then return nil, "err:callback" end
  local pos = CS.UnityEngine.Vector3(x, y, z)
  local angles = CS.UnityEngine.Vector3(0, yaw or 0, 0)
  local ok = pcall(function() pm:ClientTransferStartFlow(pos, angles, cb) end)
  if not ok then return nil, "err:transfer" end
  return { cb = cb, done = done }
end

local function transfer_done(handle)
  if not handle or not handle.done then return false end
  local ok, v = pcall(function() return handle.done:GetValue(0) end)
  return ok and v == true
end

local function sample_ground(tx, ty, tz)
  local found_y = nil
  pcall(function()
    local NM = CS.Lens.Gameplay.Modules.BigWorld.NavMeshManager
    local bottom = ty - 3.0
    local y = ty + 1.2
    while y > bottom do
      local probe = CS.UnityEngine.Vector3(tx, y, tz)
      local hit = NM.AlignCollisionPosition(probe, COLLISION_MASK)
      if hit then
        local hx, hy, hz = read_vec3(hit)
        if hx then
          local dx, dz = hx - tx, hz - tz
          if dx * dx + dz * dz < 16.0 and hy >= bottom and hy < y - 0.005 then
            found_y = hy
            return
          end
        end
      end
      y = y - 1.2
    end
  end)
  return found_y
end

local water_mask_cache = nil
local function surface_masks()
  if ground_mask_cache ~= nil then return ground_mask_cache, water_mask_cache end
  local ground, water = 0, 0
  pcall(function()
    for _, name in ipairs({ "Default", "Terrain", "Brush", "Home" }) do
      local layer = CS.UnityEngine.LayerMask.NameToLayer(name)
      if type(layer) == "number" and layer >= 0 then
        ground = ground | (1 << layer)
      end
    end
    local wl = CS.UnityEngine.LayerMask.NameToLayer("Water")
    if type(wl) == "number" and wl >= 0 then water = 1 << wl end
  end)
  ground_mask_cache, water_mask_cache = ground, water
  return ground, water
end

local function ground_mask()
  local ground, water = surface_masks()
  return ground | water
end

local function broad_surface(tx, tz, ref_y, search_h)
  local mask = ground_mask()
  if mask == 0 then return nil end
  local top = (ref_y or 0) + search_h
  local dist = search_h * 2 + 20
  local ok, hits = pcall(function()
    local origin = CS.UnityEngine.Vector3(tx, top, tz)
    local down = CS.UnityEngine.Vector3(0, -1, 0)
    -- xLua 不会把数字自动转成 QueryTriggerInteraction 枚举，必须显式传枚举值；
    -- 水面碰撞体是触发器，需要 Collide 才会命中。
    local collide = CS.UnityEngine.QueryTriggerInteraction.Collide
    return CS.UnityEngine.Physics.RaycastAll(origin, down, dist, mask, collide)
  end)
  if not ok or hits == nil then
    ok, hits = pcall(function()
      local origin = CS.UnityEngine.Vector3(tx, top, tz)
      local down = CS.UnityEngine.Vector3(0, -1, 0)
      return CS.UnityEngine.Physics.RaycastAll(origin, down, dist, mask)
    end)
  end
  if not ok or hits == nil then return nil end
  local count = 0
  pcall(function() count = hits.Length end)
  local ref = ref_y or 0
  local tol = 0.5
  local below, above = nil, nil
  for i = 0, count - 1 do
    local hit = nil
    pcall(function() hit = hits[i] end)
    if hit == nil then pcall(function() hit = hits:GetValue(i) end) end
    if hit ~= nil then
      local y, ny = nil, nil
      pcall(function()
        local pt = hit.point
        local nm = hit.normal
        if pt then y = pt.y end
        if nm then ny = nm.y end
      end)
      if type(y) == "number" and type(ny) == "number" and ny >= 0.65 then
        if y <= ref + tol then
          -- 优先落在参考高度及其下方的最近一层：山洞/桥底取地板，
          -- 空中的飞行奇波取正下方水面或地面，不会吸到上方的高空碰撞体/屋顶。
          if below == nil or y > below then below = y end
        elseif above == nil or y < above then
          -- 参考高度下方没有碰撞面（如 y=0 的平面坐标）时取最低的有效面。
          above = y
        end
      end
    end
  end
  return below or above
end

-- 大地图点击落点：移植自大世界全能助手 map_teleport.find_surface。
-- 从高空一直打到地下，排除 [Puzzle]/[GPO] 的巨大天花板碰撞体，并比较地面与水面高度。
local function is_puzzle_ceiling(hit)
  local ok, v = pcall(function()
    local col = hit.collider
    if col == nil or col.name ~= "Cube" then return false end
    local tr = col.transform
    local parent = tr and tr.parent
    if parent == nil or parent.name ~= "[Puzzle]" then return false end
    local group = parent.parent
    if group == nil or group.name ~= "[GPO]" then return false end
    local size = col.bounds and col.bounds.size
    return size ~= nil and size.x >= 1000 and size.z >= 1000 and size.y <= 10
  end)
  return ok and v == true
end

local function raycast_hits(origin, down, dist, mask, collide)
  local ok, hits = pcall(function()
    local mode = collide and CS.UnityEngine.QueryTriggerInteraction.Collide
      or CS.UnityEngine.QueryTriggerInteraction.Ignore
    return CS.UnityEngine.Physics.RaycastAll(origin, down, dist, mask, mode)
  end)
  if not ok or hits == nil then return nil end
  return hits
end

local function map_surface(tx, tz, est_y)
  local ground, water = surface_masks()
  local top = math.max(1000, (est_y or 0) + 500)
  local dist = top + 1000
  local origin = CS.UnityEngine.Vector3(tx, top, tz)
  local down = CS.UnityEngine.Vector3(0, -1, 0)
  local best_walk, best_any = nil, nil
  if ground ~= 0 then
    local hits = raycast_hits(origin, down, dist, ground, false)
    if hits then
      local count = 0
      pcall(function() count = hits.Length end)
      for i = 0, count - 1 do
        local hit = nil
        pcall(function() hit = hits[i] end)
        if hit == nil then pcall(function() hit = hits:GetValue(i) end) end
        if hit ~= nil then
          local y, ny = nil, nil
          pcall(function()
            local pt, nm = hit.point, hit.normal
            if pt then y = pt.y end
            if nm then ny = nm.y end
          end)
          if type(y) == "number" and type(ny) == "number" and not is_puzzle_ceiling(hit) then
            if ny >= 0.5 and (best_walk == nil or y > best_walk) then best_walk = y end
            if best_any == nil or y > best_any then best_any = y end
          end
        end
      end
    end
  end
  local best_water = nil
  if water ~= 0 then
    local hits = raycast_hits(origin, down, dist, water, true)
    if hits then
      local count = 0
      pcall(function() count = hits.Length end)
      for i = 0, count - 1 do
        local hit = nil
        pcall(function() hit = hits[i] end)
        if hit == nil then pcall(function() hit = hits:GetValue(i) end) end
        if hit ~= nil then
          local y = nil
          pcall(function() local pt = hit.point; if pt then y = pt.y end end)
          if type(y) == "number" and (best_water == nil or y > best_water) then best_water = y end
        end
      end
    end
  end
  local ground_y = best_walk or best_any
  if ground_y ~= nil and best_water ~= nil then
    if best_water > ground_y then return best_water + 0.5 end
    return ground_y + 0.35
  elseif ground_y ~= nil then
    return ground_y + 0.35
  elseif best_water ~= nil then
    return best_water + 0.5
  end
  return nil
end

-- 目标附近安全落点：优先取目标高度附近的可站立地面，过滤深水与 [Puzzle]/[GPO] 假天花板，
-- 避免落到水下/低层地形后被游戏判定异常并送回传送点。
local function landing_column(tx, ty, tz, search_h, max_dy)
  local ground, water = surface_masks()
  if ground == 0 then return nil end
  local top = ty + search_h
  local dist = search_h * 2 + 20
  local origin = CS.UnityEngine.Vector3(tx, top, tz)
  local down = CS.UnityEngine.Vector3(0, -1, 0)
  local hits = raycast_hits(origin, down, dist, ground, false)
  if not hits then return nil end
  local count = 0
  pcall(function() count = hits.Length end)
  local low = max_dy and (ty - max_dy) or (ty - search_h)
  local high = max_dy and (ty + max_dy) or (ty + LANDING_NEAR_WINDOW)
  local best_y, best_score = nil, nil
  for i = 0, count - 1 do
    local hit = nil
    pcall(function() hit = hits[i] end)
    if hit == nil then pcall(function() hit = hits:GetValue(i) end) end
    if hit ~= nil and not is_puzzle_ceiling(hit) then
      local y, ny = nil, nil
      pcall(function()
        local pt, nm = hit.point, hit.normal
        if pt then y = pt.y end
        if nm then ny = nm.y end
      end)
      if type(y) == "number" and type(ny) == "number" and ny >= MIN_LAND_SLOPE
        and y >= low and y <= high then
        local dy = y - ty
        local score = math.abs(dy) * 2.0 + (dy > 0 and dy or 0)
        if best_score == nil or score < best_score then
          best_score, best_y = score, y
        end
      end
    end
  end
  if best_y == nil then return nil end
  -- 深水过滤：水面高出地面超过可涉水深度时拒绝，避免落地后触发游戏自动送回。
  if water ~= 0 then
    local whits = raycast_hits(origin, down, dist, water, true)
    if whits then
      local wcount = 0
      pcall(function() wcount = whits.Length end)
      local max_wy = nil
      for i = 0, wcount - 1 do
        local whit = nil
        pcall(function() whit = whits[i] end)
        if whit == nil then pcall(function() whit = whits:GetValue(i) end) end
        if whit ~= nil then
          local wy = nil
          pcall(function() local pt = whit.point; if pt then wy = pt.y end end)
          if type(wy) == "number" and (max_wy == nil or wy > max_wy) then max_wy = wy end
        end
      end
      if max_wy ~= nil and max_wy > best_y + MAX_WADE_DEPTH then return nil end
    end
  end
  return best_y
end

local function find_safe_landing(tx, ty, tz, search_h, yaw)
  local base_angle = yaw or 0
  local function search_ring(radii, max_dy)
    for _, radius in ipairs(radii) do
      local offsets = radius == 0 and { 0 } or LANDING_RING_OFFSETS
      local best, best_score = nil, nil
      for _, deg in ipairs(offsets) do
        local theta = base_angle + deg / DEGREES
        local x = tx + math.sin(theta) * radius
        local z = tz + math.cos(theta) * radius
        local gy = landing_column(x, ty, z, search_h, max_dy)
        if gy then
          local score = math.abs(gy - ty) * 2.0 + radius + math.abs(deg) / 360.0
          if best_score == nil or score < best_score then
            local land_yaw = base_angle
            if radius > 0 then
              land_yaw = math.atan(tx - x, tz - z) * DEGREES
            end
            best = { x = x, y = gy + LANDING_LIFT, z = z, yaw = land_yaw }
            best_score = score
          end
        end
      end
      if best then return best end
    end
  end
  -- 先找目标高度附近的地面/平台；没有再向周边找干燥低地，绝不让水面/低层水下地面通过。
  return search_ring(LANDING_NEAR_RADII, LANDING_NEAR_WINDOW)
    or search_ring(LANDING_FAR_RADII, nil)
end

local function call_any(cls, inst, name, ...)
  local args = table.pack(...)
  if inst ~= nil then
    local ok, r = pcall(function() return inst[name](inst, unpack(args, 1, args.n)) end)
    if ok then return true, r end
  end
  local ok, r = pcall(function() return cls[name](cls, unpack(args, 1, args.n)) end)
  if ok then return true, r end
  ok, r = pcall(function() return cls[name](unpack(args, 1, args.n)) end)
  return ok, r
end

local function start_terrain_probe(x, y, z)
  local cls = nil
  pcall(function() cls = CS.Lens.Gameplay.Managers.WorldScene.WorldSceneManager end)
  if cls == nil then return nil end
  local inst = nil
  pcall(function() inst = cls._instance end)
  if inst == nil then pcall(function() inst = cls.Instance end) end
  local go = nil
  pcall(function() go = CS.UnityEngine.GameObject("KogyokuTeleportProbe") end)
  if go == nil then return nil end
  local tr = nil
  pcall(function() tr = go.transform end)
  if tr == nil then pcall(function() tr = go:GetComponent(typeof(CS.UnityEngine.Transform)) end) end
  if tr == nil then
    pcall(function() CS.UnityEngine.Object.Destroy(go) end)
    return nil
  end
  local pos = CS.UnityEngine.Vector3(x, y, z)
  pcall(function() tr.position = pos end)
  local ok_add = call_any(cls, inst, "AddPointColliderProbe", tr, 4.0)
  if not ok_add then
    pcall(function() CS.UnityEngine.Object.Destroy(go) end)
    return nil
  end
  local released = false
  local function release()
    if released then return end
    released = true
    call_any(cls, inst, "RemoveColliderProbe", tr)
    pcall(function() CS.UnityEngine.Object.Destroy(go) end)
  end
  local function ready()
    local ok, v = call_any(cls, inst, "IsInCollisionArea", pos)
    return ok and v == true
  end
  return { ready = ready, release = release }
end

function M.tp_cancel()
  if tp and tp.probe then
    pcall(tp.probe.release)
  end
  tp = nil
  return "ok"
end

local function start_transfer_stage(state, y)
  local handle, err = start_native_transfer(state.tx, y, state.tz, state.yaw)
  if handle == nil then
    tp = nil
    return false, err or "err:transfer"
  end
  state.stage = "transfer"
  state.transfer = handle
  state.transfer_started = now_sec()
  state.transfer_deadline = state.transfer_started + 15.0
  state.final_y = y
  return true
end

function M.tp_start(x, y, z, yaw, max_wait, mode, search_h)
  x, y, z = safe_num(x, nil), safe_num(y, nil), safe_num(z, nil)
  if not x or not y or not z then return "err:bad_args" end
  max_wait = math.max(1.0, math.min(20.0, safe_num(max_wait, 8.0)))
  search_h = math.max(10.0, math.min(1000.0, safe_num(search_h, 200.0)))
  mode = mode or "ground"
  if yaw ~= nil and yaw < 0 then yaw = nil end
  local wid = current_world_id()
  if wid <= 0 then return "err:no_world" end
  if is_loading() then return "err:loading" end
  M.tp_cancel()
  local now = now_sec()
  local state = {
    world = wid, mode = mode, tx = x, ty = y, tz = z, yaw = yaw,
    search_h = search_h, started = now, frame = 0,
  }
  if mode == "direct" then
    tp = state
    local ok, err = start_transfer_stage(state, y)
    if not ok then return err end
    return "holding"
  end

  -- ground：在目标附近找安全干燥落点（过滤深水/假天花板）；map：走大地图点击专用采样。
  -- 已加载就直接走原生传送，未加载则挂地形探针等待流式加载。
  local gy = nil
  if mode == "ground" then
    local land = find_safe_landing(x, y, z, search_h, yaw)
    if land then
      state.tx, state.tz, state.yaw = land.x, land.z, land.yaw
      gy = land.y
    end
  else
    gy = map_surface(x, z, y)
  end
  if gy ~= nil then
    tp = state
    local ok, err = start_transfer_stage(state, gy)
    if not ok then return err end
    return "holding"
  end
  local probe = start_terrain_probe(x, y, z)
  state.stage = "probe"
  state.probe = probe
  state.probe_started = now
  -- 等待流式加载到 probe.ready()，最晚到 probe_deadline；不再用固定 1.5 秒提前截断。
  state.probe_deadline = now + math.max(1.5, math.min(6.0, max_wait))
  tp = state
  return "holding"
end

function M.tp_tick()
  if not tp then return "idle" end
  local now = now_sec()
  tp.frame = tp.frame + 1
  if tp.stage == "probe" then
    local ready = false
    if tp.probe then
      if tp.probe.ready() then
        ready = true
      end
    else
      ready = true
    end
    if not ready and now >= tp.probe_deadline then ready = true end
    if not ready then return "holding" end
    if tp.probe then
      pcall(tp.probe.release)
      tp.probe = nil
    end
    local gy = nil
    if tp.mode == "ground" then
      local land = find_safe_landing(tp.tx, tp.ty, tp.tz, tp.search_h, tp.yaw)
      if land then
        tp.tx, tp.tz, tp.yaw = land.x, land.z, land.yaw
        gy = land.y
      end
    else
      gy = map_surface(tp.tx, tp.tz, tp.ty)
    end
    if gy == nil then
      local mode = tp.mode
      tp = nil
      if mode == "ground" then return "err:no_safe_ground" end
      return "err:ground_not_loaded"
    end
    local ok, err = start_transfer_stage(tp, gy)
    if not ok then return err end
    return "holding"
  end
  if tp.stage == "transfer" then
    if transfer_done(tp.transfer) then
      tp = nil
      return "done"
    end
    if now >= tp.transfer_deadline then
      tp = nil
      return "err:transfer_timeout"
    end
    return "holding"
  end
  tp = nil
  return "err:bad_state"
end

-- ---- 跨世界任务传送（游戏原生任务跳转流程） ----
local cross = nil

local function invoke_open_task_jump(task_id)
  local ok = pcall(function()
    local cls = CS.Azur.Gameplay.UI.PageTask
    cls.OpenTaskJumpTarget(task_id, nil, false)
  end)
  if ok then return true end
  local t = reflect_type("Azur.Gameplay.UI.PageTask")
  local m = find_method_on_type(t, "OpenTaskJumpTarget", 3)
  if m == nil then return false end
  local arr = CS.System.Array.CreateInstance(typeof(CS.System.Object), 3)
  pcall(function() arr:SetValue(task_id, 0) end)
  pcall(function() arr:SetValue(nil, 1) end)
  pcall(function() arr:SetValue(false, 2) end)
  local ok2 = pcall(function() m:Invoke(nil, arr) end)
  return ok2
end

function M.cross_start(task_id, expect_scene)
  task_id = safe_num(task_id, 0)
  expect_scene = safe_num(expect_scene, 0)
  if task_id <= 0 then return "err:bad_task" end
  if is_loading() then return "err:loading" end
  local wid = current_world_id()
  if wid <= 0 then return "err:no_world" end
  cross = nil
  if not invoke_open_task_jump(task_id) then return "err:open" end
  local now = now_sec()
  cross = {
    task = task_id, from = wid, expect = expect_scene,
    started = now, page_seen = 0, pressed = false,
    jump_attempts = 0, jump_timer = 0, confirmed = 0, confirm_timer = 0,
    deadline = now + 25.0,
  }
  return "ok"
end

function M.cross_cancel()
  cross = nil
  return "ok"
end

function M.tip_present()
  local ok, shown = pcall(function() return L_UI:checkPageShown("pageCommonTip") end)
  if ok and shown == true then return "1" end
  ok, shown = pcall(function() return L_UI:checkPageOpen("pageCommonTip") end)
  return (ok and shown == true) and "1" or "0"
end

local function find_page_by_name(name)
  local page = nil
  pcall(function()
    if L_UI:checkPageShown(name) or L_UI:checkPageOpen(name) then
      page = C_UIMgr.GetPage(name)
    end
  end)
  return page
end

local function click_page_confirm(page)
  local diag = {}
  local confirm_words = {
    ["確認"] = true, ["确认"] = true, ["確定"] = true, ["确定"] = true,
    ["Confirm"] = true, ["CONFIRM"] = true, ["OK"] = true, ["Ok"] = true, ["ok"] = true,
    ["是"] = true, ["Yes"] = true, ["YES"] = true,
  }
  local labels = nil
  local ok_labels = pcall(function() labels = page.gameObject:GetComponentsInChildren(typeof(CS.TMPro.TextMeshProUGUI), true) end)
  if labels ~= nil then
    local len = 0
    pcall(function() len = labels.Length end)
    for i = 0, len - 1 do
      local lab = nil
      pcall(function() lab = labels[i] end)
      if lab ~= nil then
        local txt = ""
        pcall(function() txt = tostring(lab.text):gsub("%s+", "") end)
        if i < 8 then diag[#diag + 1] = tostring(txt) end
        if confirm_words[txt] then
          local btn = nil
          pcall(function() btn = lab:GetComponentInParent(typeof(CS.UnityEngine.UI.Button)) end)
          if btn == nil then
            pcall(function() btn = lab.gameObject:GetComponentInParent(typeof(CS.UnityEngine.UI.Button)) end)
          end
          if btn ~= nil then
            local clicked = pcall(function() btn.onClick:Invoke() end)
            if clicked then return "button", diag end
          end
        end
      end
    end
  end
  diag[#diag + 1] = "labels=" .. tostring(ok_labels) .. "/" .. tostring(labels and (function() local n = 0 pcall(function() n = labels.Length end) return n end)() or -1)
  local btn_count = -1
  pcall(function()
    local btns = page.gameObject:GetComponentsInChildren(typeof(CS.UnityEngine.UI.Button), true)
    pcall(function() btn_count = btns.Length end)
  end)
  diag[#diag + 1] = "btns=" .. tostring(btn_count)
  local ok, err = pcall(function() page:OnClick_Confirm() end)
  if ok then return "method", diag end
  diag[#diag + 1] = "err=" .. tostring(err)
  local ok_ref, res = invoke_member(page, "OnClick_Confirm", 0)
  if ok_ref then return "reflect", diag end
  diag[#diag + 1] = "ref=" .. tostring(ok_ref) .. "/" .. tostring(res)
  return "failed", diag
end

function M.cross_tick()
  if not cross then return "idle" end
  local now = now_sec()
  local wid = current_world_id()
  if wid > 0 and wid ~= cross.from and not is_loading() then
    if cross.expect <= 0 or wid == cross.expect then
      local arrived = wid
      cross = nil
      return "arrived|" .. tostring(arrived)
    end
  end
  if not cross.pressed then
    local big = find_page_by_name("pageBigMap")
    if big ~= nil then
      cross.page_seen = cross.page_seen + 1
      if cross.page_seen >= 2 and cross.jump_attempts < 4 and now >= cross.jump_timer then
        local ok = pcall(function() big:TeleportAndTraceNodeLogic() end)
        if not ok then invoke_member(big, "TeleportAndTraceNodeLogic", 0) end
        cross.jump_attempts = cross.jump_attempts + 1
        cross.jump_timer = now + 1.0
        cross.pressed = true
      end
    end
  end
  -- 游戏可能直接弹出跨图确认提示，也可能先开大地图跳转页再弹；两种都在这里自动确认。
  if cross.confirmed < 4 and now >= cross.confirm_timer then
    local tip = find_page_by_name("pageCommonTip")
    if tip ~= nil then
      local how, diag = click_page_confirm(tip)
      local type_name = "?"
      pcall(function() type_name = tostring(tip:GetType().Name) end)
      cross.confirmed = cross.confirmed + 1
      cross.confirm_timer = now + 0.6
      local extra = ""
      if how ~= "button" and diag then extra = "|" .. table.concat(diag, ",") end
      return "waiting|confirmed" .. tostring(cross.confirmed) .. ":" .. how .. ":" .. type_name .. extra
    end
  end
  if now >= cross.deadline then
    cross = nil
    return "err:cross_timeout"
  end
  if cross.pressed then return "waiting|jump_pressed" end
  return "waiting"
end

-- ---- 大地图光标 ----
local function page_open()
  local ok, v = pcall(function() return L_UI:checkPageOpen("pageBigMap") end)
  return ok and v == true
end

local function mouse_position()
  local ok, x, y = pcall(function()
    local m = CS.UnityEngine.Input.mousePosition
    return m.x, m.y
  end)
  if ok and type(x) == "number" and type(y) == "number" then return x, y end
  ok, x, y = pcall(function()
    local mouse_cls = CS.UnityEngine.InputSystem.Mouse
    local mouse = mouse_cls and mouse_cls.current
    local ctrl = mouse and mouse.position
    local pos = ctrl and ctrl:ReadValueAsObject()
    return pos and pos.x, pos and pos.y
  end)
  if ok and type(x) == "number" and type(y) == "number" then return x, y end
  return nil, nil
end

local function screen_to_local(layer, sx, sy)
  local pos = member_value(layer, "position")
  local fwd = member_value(layer, "forward")
  if pos == nil or fwd == nil then return nil end
  local p0x, p0y, p0z = read_vec3(pos)
  local nx, ny, nz = read_vec3(fwd)
  if not p0x or not nx then return nil end
  local cam = nil
  pcall(function()
    local go = layer.gameObject
    local canvas = go and go:GetComponentInParent(typeof(CS.UnityEngine.Canvas))
    local root = canvas
    if canvas then
      local rc = member_value(canvas, "rootCanvas")
      if rc ~= nil then root = rc end
    end
    if root then
      local mode = member_value(root, "renderMode")
      if mode ~= nil and enum_val(mode) ~= 0 then
        local wc = member_value(root, "worldCamera")
        if wc ~= nil then cam = wc end
      end
    end
  end)
  local rox, roy, roz, rdx, rdy, rdz = sx, sy, 0, 0, 0, 1
  if cam ~= nil then
    pcall(function()
      local ray = cam:ScreenPointToRay(CS.UnityEngine.Vector3(sx, sy, 0))
      local ro = member_value(ray, "origin")
      local rd = member_value(ray, "direction")
      local ax, ay, az = read_vec3(ro)
      local bx, by, bz = read_vec3(rd)
      if ax and bx then rox, roy, roz, rdx, rdy, rdz = ax, ay, az, bx, by, bz end
    end)
  end
  local denom = rdx * nx + rdy * ny + rdz * nz
  if math.abs(denom) < 1e-6 then return nil end
  local t = ((p0x - rox) * nx + (p0y - roy) * ny + (p0z - roz) * nz) / denom
  if cam ~= nil and t <= 0 then return nil end
  local hit = CS.UnityEngine.Vector3(rox + rdx * t, roy + rdy * t, roz + rdz * t)
  local local_pt = nil
  pcall(function() local_pt = layer:InverseTransformPoint(hit) end)
  if local_pt == nil then return nil end
  local lx, ly = read_vec3(local_pt)
  return lx, ly
end

local function local_to_world(data, lx, ly)
  local p0 = nil
  local px = nil
  local pz = nil
  pcall(function() p0 = data:WorldToLocal(CS.UnityEngine.Vector3(0, 0, 0)) end)
  pcall(function() px = data:WorldToLocal(CS.UnityEngine.Vector3(100, 0, 0)) end)
  pcall(function() pz = data:WorldToLocal(CS.UnityEngine.Vector3(0, 0, 100)) end)
  if p0 == nil or px == nil or pz == nil then return nil end
  local p0x, p0y = read_vec3(p0)
  local pxx, pxy = read_vec3(px)
  local pzx, pzy = read_vec3(pz)
  if not p0x or not pxx or not pzx then return nil end
  local a = (pxx - p0x) / 100
  local c = (pxy - p0y) / 100
  local b = (pzx - p0x) / 100
  local d = (pzy - p0y) / 100
  local det = a * d - b * c
  if math.abs(det) < 1e-9 then return nil end
  local dx, dy = lx - p0x, ly - p0y
  local wx = (d * dx - b * dy) / det
  local wz = (-c * dx + a * dy) / det
  if wx ~= wx or wz ~= wz or math.abs(wx) > 1e6 or math.abs(wz) > 1e6 then return nil end
  local check = nil
  pcall(function() check = data:WorldToLocal(CS.UnityEngine.Vector3(wx, 0, wz)) end)
  if check ~= nil then
    local cx, cy = read_vec3(check)
    if cx and (math.abs(cx - lx) > 2 or math.abs(cy - ly) > 2) then return nil end
  end
  return wx, wz
end

function M.map_cursor()
  if not page_open() then return "err:no_map" end
  local page = nil
  pcall(function() page = C_UIMgr.GetPage("pageBigMap") end)
  if page == nil then return "err:no_map" end
  local data = field_value(page, "mapData")
  local layer = field_value(page, "m_entityNode")
  if data == nil or layer == nil then return "err:no_map" end
  local scale = tonumber(member_value(data, "imgScale"))
  if not scale or scale <= 0 then return "err:no_map" end
  local wid = current_world_id()
  local scene = safe_num(enum_val(member_value(data, "sceneId")), 0)
  local sx, sy = mouse_position()
  if not sx or not sy then return "err:mouse" end
  local lx, ly = screen_to_local(layer, sx, sy)
  if not lx or not ly then return "err:map_point" end
  local wx, wz = local_to_world(data, lx, ly)
  if not wx or not wz then return "err:map_point" end
  if scene ~= wid then
    return string.format("mismatch|%.3f|%.3f|%d", wx, wz, scene)
  end
  return string.format("ok|%.3f|%.3f|%d", wx, wz, wid)
end

function M.close_map()
  pcall(function() L_UI:close("pageBigMap") end)
  return "ok"
end

-- ---- 官方跨大世界地图传送（参考 kogyoku.world/cross_world.lua） ----
-- 先通过 proxyCenter:RequestTransfer 进入目标地图的已解锁主城传送点，
-- 到达目标世界后再由主流程执行地图内点击传送。
function M.request_transfer(target_map)
  target_map = safe_num(target_map, 0)
  if target_map <= 0 then return "err:bad_map" end
  if current_world_id() == target_map then return "ok|0|same|0" end
  local village_waypoint = 2000001
  local centers = { [100] = { 11, -44 }, [101] = { 600, 600 } }
  local function find_birth_point(city_id)
    local best_id, best_dist = 0, nil
    pcall(function()
      local aw = rawget(_G, "AzurWorld")
      local mgr = aw and aw.MapMgr or nil
      if mgr == nil then
        local okm, mm = pcall(function() return CS.Lens.Gameplay.Modules.Azur.AzurWorld.MapMgr end)
        mgr = okm and mm or nil
      end
      if mgr == nil then return end
      local store = nil
      pcall(function() store = mgr.mapStore end)
      pcall(function() if store == nil then store = member_value(mgr, "mapStore") end end)
      local center = centers[city_id]
      local lists = {}
      pcall(function() lists[#lists + 1] = mgr:GetAllTransferNode(city_id, true) end)
      pcall(function() lists[#lists + 1] = mgr:GetAllSubTransferNode(city_id, true) end)
      for _, list in ipairs(lists) do
        if list and type(list.Count) == "number" then
          for i = 0, list.Count - 1 do
            local n = list[i]
            if n and n.sceneId == city_id and n.isUnLock then
              local bid = math.floor(safe_num(n.birthPosId, 0))
              local unlocked = bid > 0 and (not store or store:IsTransPointUnlock(bid))
              local is_village = (city_id == 200 and n.filterMarkId == village_waypoint and bid > 0)
              if is_village then
                best_id, best_dist = bid, -1
                return
              elseif unlocked then
                local d = 0
                if center then
                  local ok_p, pos = pcall(function() return n:GetNodePos() end)
                  if ok_p and pos then
                    d = (pos.x - center[1]) ^ 2 + (pos.z - center[2]) ^ 2
                  end
                end
                if not best_dist or d < best_dist then best_id, best_dist = bid, d end
              end
            end
          end
        end
      end
    end)
    if best_id > 0 then return best_id, "unlock_node" end

    local ok_t, tbl = pcall(function() return CS.Azur.Gameplay.Table.TDWorldBorthposTable end)
    if ok_t and tbl then
      local ok1, f1, p1 = pcall(function() return tbl.QueryCityBirthPos(city_id) end)
      if ok1 and f1 and safe_num(p1, 0) > 0 then return math.floor(safe_num(p1, 0)), "query1" end
      local ok2, f2, p2 = pcall(function() return tbl.QueryCityBirthPos(city_id, 0) end)
      if ok2 and f2 and safe_num(p2, 0) > 0 then return math.floor(safe_num(p2, 0)), "query2" end
      local table_id = 0
      pcall(function()
        local inst = tbl.GetInstance and tbl.GetInstance(false)
        local it = inst and inst.GetKeysEnumerator and inst:GetKeysEnumerator()
        if not it then return end
        while it:MoveNext() do
          local id = math.floor(safe_num(it.Current, 0))
          if id > 0 then
            local row = tbl.GetData(id, false)
            if row then
              local cid = math.floor(safe_num(row.cityId, 0))
              if cid == 0 then cid = math.floor(safe_num(row.sceneId, 0)) end
              if cid == city_id then
                local is_def = false
                pcall(function() is_def = (safe_num(row.isDefault, 0) == 1) or (row.isDefault == true) end)
                if is_def then table_id = id; break end
                if table_id == 0 or id < table_id then table_id = id end
              end
            end
          end
        end
        pcall(function() it:Dispose() end)
      end)
      if table_id > 0 then return table_id, "birth_table" end
    end

    local mark_id = 0
    pcall(function()
      local ft = CS.Azur.Gameplay.Table.TDWorldFilterMarkTable
      local rows = ft and ft.GetListDataBySceneId and ft.GetListDataBySceneId(city_id)
      if rows and type(rows.Count) == "number" then
        for i = 0, rows.Count - 1 do
          local row = rows[i]
          if row then
            local pid = math.floor(safe_num(row.param, 0))
            if pid <= 0 then pid = math.floor(safe_num(row.borthPosId, 0)) end
            if pid <= 0 then pid = math.floor(safe_num(row.pointId, 0)) end
            if pid > 0 then mark_id = pid; break end
          end
        end
      end
    end)
    if mark_id > 0 then return mark_id, "filter_mark" end
    return 0, "none"
  end

  local proxy = nil
  pcall(function() proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter end)
  if not proxy then return "err:no_proxy" end
  local point, src = find_birth_point(target_map)
  if point <= 0 then return "err:no_point|" .. tostring(src) end
  local lt = nil
  pcall(function()
    local ET = CS.Azur.Gameplay.World.Proxy.ETranslateLoadingType
    if ET then
      local ok_c, v = pcall(function() return ET.__CastFrom(0) end)
      if ok_c and v ~= nil then
        lt = v
      else
        local ok_e, ve = pcall(function() return CS.System.Enum.ToObject(typeof(ET), 0) end)
        lt = (ok_e and ve ~= nil) and ve or (ET.None or ET.Normal or ET.Default)
      end
    end
  end)
  if lt == nil then lt = 0 end
  local ok8, err8 = pcall(function() proxy:RequestTransfer(target_map, point, lt, false, false, 0, 0, nil) end)
  if ok8 then return string.format("ok|%d|%s|ok8", point, tostring(src)) end
  local ok3, err3 = pcall(function() proxy:RequestTransfer(target_map, point, lt) end)
  if ok3 then return string.format("ok|%d|%s|ok3", point, tostring(src)) end
  local ok2, err2 = pcall(function() proxy:RequestTransfer(target_map, point) end)
  if ok2 then return string.format("ok|%d|%s|ok2", point, tostring(src)) end
  return "err:transfer|" .. tostring(err8) .. "|" .. tostring(err3) .. "|" .. tostring(err2)
end

-- ---- 点位状态文件读取（状态目录由宿主 write_state 写入） ----
function M.read_state_file(name)
  name = tostring(name or "")
  if not name:match("^[%w%._%-]+$") then return "" end
  local ok, text = pcall(function()
    local sep = "\\"
    local base = CS.System.Environment.GetFolderPath(CS.System.Environment.SpecialFolder.LocalApplicationData)
    local path = base .. sep .. "KogyokuBox" .. sep .. "plugins" .. sep .. "pets" .. sep .. "live" .. sep
      .. "runtime" .. sep .. "state" .. sep .. "kogyoku.teleport" .. sep .. name
    if not CS.System.IO.File.Exists(path) then return "" end
    return CS.System.IO.File.ReadAllText(path)
  end)
  if ok and type(text) == "string" then return text end
  return ""
end

-- ---- 温和异步释放未使用的流式资产（防止连续同图传送堆积 AssetBundle 与显存） ----
function M.cleanup_assets(force)
  if tp ~= nil or is_loading() then
    return "busy"
  end
  if cleanup_op ~= nil then
    local ok_d, done = pcall(function() return cleanup_op.isDone end)
    if ok_d and done == false then
      return "running"
    end
    cleanup_op = nil
  end
  local now = now_sec()
  if not force and last_cleanup_at > 0 and (now - last_cleanup_at) < 60.0 then
    return "cooldown"
  end
  local ok, op = pcall(function()
    return CS.UnityEngine.Resources.UnloadUnusedAssets()
  end)
  if ok and op ~= nil then
    cleanup_op = op
    last_cleanup_at = now
    return "started"
  end
  return "unavailable"
end

package.loaded["__kogyoku_teleport"] = M
return "ok"
]]
