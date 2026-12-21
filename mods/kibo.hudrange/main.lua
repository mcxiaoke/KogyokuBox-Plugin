-- 特殊奇波超视距雷达 · 安全脉冲版
-- 平时保持游戏原值（外圈 1225，即 35 米，零写入）；按扫描快捷键短暂拉远并自动还原，
-- 按常驻快捷键在「安全脉冲」与「常驻」之间切换；快捷键可在模组配置中自定义（默认 V / F9）；
-- 离开世界或停用模组时立即还原。

local mod = { manages_status = true }

local DEFAULT_SCAN_VK, DEFAULT_PIN_VK = 0x56, 0x78 -- 默认 V / F9
local STATE_FILE = "known_targets.txt"
local BASE_OUTER, BASE_HUD = 1225, 100
local AUTO_SCAN_SEC = 3.0
local SAMPLE_GAP = 0.25
local COUNT_GAP = 1.0

local world_type -- AzurWorld 类型，查一次后复用
local target -- 当前 HUD 管理器
local target_tag -- 管理器标识，换图/换角色时会变
local baseline -- 接管前的原值
local pulse_left = 0
local pinned = false
local scan_blocked = true -- 新图需要先扫一次
local scene_seen
local scan_key, pin_key = false, false
local since_sample = 0
local since_count, special_now = 0, nil
local special_list, target_hint = {}, nil
local seen_ids, prev_count = {}, nil
local known_by_world = {}
local state_loaded = false
local camera_type
local lua_mgr_type
local worldmap_table_type
local last_cmd = ""
-- AOI 实体加载范围扩大（可选，与雷达同启停）
local aoi_cls, aoi_inst, aoi_key, aoi_original = nil, nil, nil, nil
local aoi_refresh_pending, aoi_applied_scale = false, nil

local function number_at(g, obj, field)
  local ok, value = pcall(g.get, obj, field)
  if ok and type(value) == "number" then
    return value
  end
end

local function special_kind_label(st, ci)
  if st == 1 then return "异色" end
  if st == 2 then return "闪光" end
  if st == 3 then return "闪光异色" end
  if st == 4 then return "星彩" end
  if st == 5 then return "闪光星彩" end
  if ci and ci ~= 0 then return "星彩" end
  return "特殊"
end

local function relative_dir_label(dx, dz, fx, fz)
  local flen = fx * fx + fz * fz
  local dlen = dx * dx + dz * dz
  if flen < 1e-6 or dlen < 1e-6 then
    return nil
  end
  local dot_fwd = dx * fx + dz * fz
  local dot_right = dx * fz - dz * fx
  local deg = math.deg(math.atan(dot_right, dot_fwd))
  if deg >= -22.5 and deg < 22.5 then return "正前" end
  if deg >= 22.5 and deg < 67.5 then return "右前" end
  if deg >= 67.5 and deg < 112.5 then return "右侧" end
  if deg >= 112.5 and deg < 157.5 then return "右后" end
  if deg >= 157.5 or deg < -157.5 then return "后方" end
  if deg >= -157.5 and deg < -112.5 then return "左后" end
  if deg >= -112.5 and deg < -67.5 then return "左侧" end
  return "左前"
end

local function camera_pose(g)
  camera_type = camera_type or g.find("UnityEngine", "Camera")
  if not camera_type then
    return nil
  end
  local okc, cam = pcall(g.invoke, camera_type, "get_main", {})
  if not okc or not cam then
    return nil
  end
  local okt, tr = pcall(g.invoke, cam, "get_transform", {})
  if not okt or not tr then
    return nil
  end
  local okp, pos = pcall(g.invoke, tr, "get_position", {})
  if not okp or not pos then
    return nil
  end
  local cx = number_at(g, pos, "x")
  local cy = number_at(g, pos, "y")
  local cz = number_at(g, pos, "z")
  if not cx or not cy or not cz then
    return nil
  end
  local fx, fz = 0, 0
  local okf, fwd = pcall(g.invoke, tr, "get_forward", {})
  if okf and fwd then
    fx = number_at(g, fwd, "x") or 0
    fz = number_at(g, fwd, "z") or 0
  end
  return cx, cy, cz, fx, fz
end

local function compute_target_hint(g, list)
  if type(list) ~= "table" or #list == 0 then
    return nil
  end
  local function format_head(kind, name)
    if type(name) == "string" and name ~= "" then
      return kind .. "·" .. name
    end
    return kind
  end
  local cx, _, cz, fx, fz = camera_pose(g)
  if not cx then
    return format_head(list[1].kind, list[1].name)
  end
  local best, best_d
  for _, item in ipairs(list) do
    if item.x and item.z then
      local dx, dz = item.x - cx, item.z - cz
      local d = math.sqrt(dx * dx + dz * dz)
      if not best_d or d < best_d then
        best_d = d
        best = { kind = item.kind, name = item.name, dx = dx, dz = dz, dist = d }
      end
    end
  end
  if not best then
    return format_head(list[1].kind, list[1].name)
  end
  local meters = math.floor(best.dist + 0.5)
  local dir = relative_dir_label(best.dx, best.dz, fx, fz)
  local head = format_head(best.kind, best.name)
  if dir then
    return string.format("%s · %s %dm", head, dir, meters)
  end
  return string.format("%s · %dm", head, meters)
end

local function read_vec3(g, v)
  if not v then
    return nil
  end
  local x = number_at(g, v, "x")
  local y = number_at(g, v, "y")
  local z = number_at(g, v, "z")
  if x and y and z then
    return x, y, z
  end
end

-- 远距离未进 AOI 且不在 SpecialMonsterHudManager（如大世界 Boss / 霸主）时，
-- 从 TDWorldmapTable 静态出生表兜底读取坐标，确保雷达无需走近即可报出方位与距离。
local function lookup_static_pos(g, wid, oid)
  if not wid or wid <= 0 or not oid or oid <= 0 then
    return nil
  end
  worldmap_table_type = worldmap_table_type or g.find("Azur.Gameplay.Table", "TDWorldmapTable")
  if not worldmap_table_type then
    return nil
  end
  local ok, row = pcall(g.invoke, worldmap_table_type, "GetDataNullable", { "System.Int32", "System.Int32" }, oid, wid)
  if not ok or not row then
    return nil
  end
  local oki, rid = pcall(g.invoke, row, "get_id", {})
  local okc, cid = pcall(g.invoke, row, "get_cityId", {})
  if not oki or rid ~= oid or not okc or cid ~= wid then
    return nil
  end
  local okp, pos = pcall(g.invoke, row, "get_Position", {})
  if not okp or not pos then
    return nil
  end
  local x, y, z = read_vec3(g, pos)
  if x and (x ~= 0 or y ~= 0 or z ~= 0) then
    return x, y, z
  end
  return nil
end

local function hud_target_positions(g, manager)
  local map = {}
  local ok, dict = pcall(g.get, manager, "m_MainScreenTipsTargets")
  if not ok or not dict then
    return map
  end
  local okv, vals = pcall(g.invoke, dict, "get_Values", {})
  if not okv or not vals then
    return map
  end
  local oke, en = pcall(g.invoke, vals, "GetEnumerator", {})
  if not oke or not en then
    return map
  end
  while true do
    local okm, more = pcall(g.invoke, en, "MoveNext", {})
    if not okm or more ~= true then
      break
    end
    local okcur, t = pcall(g.invoke, en, "get_Current", {})
    if okcur and t then
      local wid = number_at(g, t, "WorldMapId")
      local okhp, hp = pcall(g.get, t, "HasRefreshPosition")
      if wid and okhp and hp == true then
        local okp, pos = pcall(g.get, t, "RefreshPosition")
        if okp and pos then
          local x, y, z = read_vec3(g, pos)
          if x and (x ~= 0 or y ~= 0 or z ~= 0) then
            local cid = 0
            local okeh, eh = pcall(g.get, t, "EntityHandle")
            if okeh and eh then
              local oken, ent = pcall(g.get, eh, "<entity>k__BackingField")
              if oken and ent then
                local okdt, dt = pcall(g.get, ent, "data")
                if okdt and dt then
                  local okci, c = pcall(g.invoke, dt, "get_configId", {})
                  if okci and type(c) == "number" and c > 0 then
                    cid = c
                  end
                end
              end
            end
            map[wid] = { x = x, y = y, z = z, cid = cid }
          end
        end
      end
    end
  end
  return map
end

local function current_world_id(g, world_cls)
  -- 优先读取 AzurWorld.Instance.CurWorldId；家园(701) 等场景下 proxyCenter.curProxy
  -- 可能仍保留主城世界 id，不能用它区分当前地图。
  local oki, inst = pcall(g.invoke, world_cls, "get_Instance", {})
  if oki and inst then
    local okc, cid = pcall(g.invoke, inst, "get_CurWorldId", {})
    if okc and type(cid) == "number" and cid > 0 then
      return cid
    end
  end
  local okp, pc = pcall(g.invoke, world_cls, "get_proxyCenter", {})
  if okp and pc then
    local okcw, cw = pcall(g.invoke, pc, "get_curWorldId", {})
    if okcw and type(cw) == "number" and cw > 0 then
      return cw
    end
    local okcp, cp = pcall(g.get, pc, "curProxy")
    if okcp and cp then
      local wid = number_at(g, cp, "<worldId>k__BackingField")
      if wid and wid ~= 0 then
        return wid
      end
    end
  end
  return 0
end

local function format_state_number(v)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return "0"
  end
  return string.format("%.3f", v)
end

local function clean_state_text(v)
  return tostring(v or ""):gsub("[\t\r\n]", " ")
end

-- 把已经发现并缓存过的特殊奇波坐标按地图写入 state/kibo.hudrange/known_targets.txt，
-- 使用「一行一个目标」的 TSV 格式，方便跨游戏重启保留发现记录。
local function save_known_state(ctx)
  if not ctx or type(ctx.write_state) ~= "function" then return end
  local lines = { "# kogyoku.hudrange known targets v1" }
  local wids = {}
  for wid, known in pairs(known_by_world) do
    if type(wid) == "number" and wid > 0 and type(known) == "table" and next(known) ~= nil then
      wids[#wids + 1] = wid
    end
  end
  table.sort(wids)
  for _, wid in ipairs(wids) do
    local known = known_by_world[wid]
    local oids = {}
    for oid, e in pairs(known) do
      if type(oid) == "number" and oid > 0 and type(e) == "table"
        and type(e.x) == "number" and type(e.y) == "number" and type(e.z) == "number" then
        oids[#oids + 1] = oid
      end
    end
    table.sort(oids)
    for _, oid in ipairs(oids) do
      local e = known[oid]
      lines[#lines + 1] = table.concat({
        tostring(wid), tostring(oid),
        clean_state_text(e.kind or "特殊"), clean_state_text(e.name or ""),
        e.name_exact and "1" or "0",
        format_state_number(e.x), format_state_number(e.y), format_state_number(e.z),
      }, "\t")
    end
  end
  pcall(ctx.write_state, STATE_FILE, table.concat(lines, "\n") .. "\n")
end

local function split_state_fields(line)
  local fields, start = {}, 1
  while true do
    local pos = line:find("\t", start, true)
    if not pos then
      fields[#fields + 1] = line:sub(start)
      break
    end
    fields[#fields + 1] = line:sub(start, pos - 1)
    start = pos + 1
  end
  return fields
end

local function read_state_file(g)
  lua_mgr_type = lua_mgr_type or g.find("Lens.Framework.Managers", "LuaManager")
  if not lua_mgr_type then return nil end
  local ok_started, started = pcall(g.invoke, lua_mgr_type, "IsLuaStarted", {})
  if not ok_started or started ~= true then return nil end
  local code = [==[
    local ok, text = pcall(function()
      local sep = "\\"
      local base = CS.System.Environment.GetFolderPath(CS.System.Environment.SpecialFolder.LocalApplicationData)
      local path = base .. sep .. "KogyokuBox" .. sep .. "plugins" .. sep .. "pets" .. sep .. "live" .. sep
        .. "runtime" .. sep .. "state" .. sep .. "kibo.hudrange" .. sep .. "known_targets.txt"
      if not CS.System.IO.File.Exists(path) then return "" end
      return CS.System.IO.File.ReadAllText(path)
    end)
    return ok and tostring(text or "") or ""
  ]==]
  local ok, arr = pcall(g.invoke, lua_mgr_type, "DoString", { "System.String" }, code)
  if not ok or not arr then return nil end
  local okv, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
  if not okv or type(val) ~= "string" then return nil end
  return val
end

-- 启动后从本地状态文件恢复各大地图的发现记录；内存里已有的更新数据优先。
local function load_known_state(ctx, g)
  local raw = read_state_file(g)
  if raw == nil then return false end
  local count = 0
  for line in raw:gmatch("[^\r\n]+") do
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local f = split_state_fields(line)
      local wid = tonumber(f[1])
      local oid = tonumber(f[2])
      local x = tonumber(f[6])
      local y = tonumber(f[7])
      local z = tonumber(f[8])
      if wid and wid > 0 and oid and oid > 0 and x and y and z then
        local known = known_by_world[wid]
        if not known then
          known = {}
          known_by_world[wid] = known
        end
        if not known[oid] then
          local name = f[4]
          if name == "" then name = nil end
          known[oid] = {
            id = oid, kind = (f[3] ~= "" and f[3] or "特殊"), name = name,
            name_exact = f[5] == "1", name_ver = 4, x = x, y = y, z = z,
          }
          count = count + 1
        end
      end
    end
  end
  if count > 0 and ctx and type(ctx.log) == "function" then
    ctx.log(string.format("loaded %d persisted special target(s)", count))
  end
  return true
end

local function clean_lang_name(raw)
  if raw == nil then return nil end
  local s = tostring(raw):gsub(":%s*%-?%d+%s*$", ""):gsub("^%s*(.-)%s*$", "%1")
  if s == "" or s == "nil" or s:sub(1, 1) == ":" or s:match("^%d+$") then
    return nil
  end
  return s
end

-- 返回 name, exact：
-- 1. 优先读运行时已加载实体（SpecialMonsterHudManager.EntityHandle 或 EnemyGroupMgr.EnemyGroupUnit），100% 精准；
-- 2. 远距离未进 AOI 时按 spawner.objectType 区分固定组(50 -> TDWorldEnemyGroupTable)与随机组(51 -> TDWorldEnemyGroupRandomTable)，
--    严禁把 RandomEnemies(51) 的 expandId 误当成 TDWorldEnemyGroupTable ID（否则 4001 会撞车小芽狐）；
-- 3. 远距离随机池有多种候选怪时标记 exact=false，待玩家走近进 AOI 后自动升级为精准名称。
local function lookup_enemy_name(g, wid, oid, sd, tip_cid)
  if not oid or oid <= 0 then return nil, false end
  lua_mgr_type = lua_mgr_type or g.find("Lens.Framework.Managers", "LuaManager")
  if not lua_mgr_type then return nil, false end
  local ok_started, started = pcall(g.invoke, lua_mgr_type, "IsLuaStarted", {})
  if not ok_started or started ~= true then return nil, false end
  local sidx = (sd and number_at(g, sd, "<SpecialIndex>k__BackingField")) or 0
  local code = string.format([[
    local wid, oid, sidx, tip_cid = %d, %d, %d, %d
    local T = CS.Azur.Gameplay.Table
    local AW = CS.Lens.Gameplay.Modules.Azur.AzurWorld
    local function clean(v)
      if v == nil then return nil end
      local s = tostring(v):gsub(":%%s*%%-?%%d+%%s*$", ""):gsub("^%%s*(.-)%%s*$", "%%1")
      if s == "" or s == "nil" or s:sub(1, 1) == ":" or s:match("^%%d+$") then return nil end
      return s
    end
    local function name_from_enemy_id(eid)
      if not eid or eid <= 0 then return nil end
      local oke, en = pcall(function() return T.TDEnemyTable.GetData(eid) end)
      if oke and en then return clean(en.name) end
      return nil
    end
    local function name_from_group(gid)
      if not gid or gid <= 0 then return nil end
      local okg, grp = pcall(function() return T.TDWorldEnemyGroupTable.GetData(gid) end)
      if not okg or not grp or grp.enemyList == nil then return nil end
      local el = grp.enemyList
      local eid = 0
      if type(el) == "string" then
        local ids = {}
        for tok in el:gmatch("%%d+") do ids[#ids + 1] = tonumber(tok) end
        eid = ids[sidx + 1] or ids[1] or 0
      else
        local okc, n = pcall(function() return el.Length or el.Count end)
        if okc and type(n) == "number" and n > 0 then
          local pick = (sidx >= 0 and sidx < n) and sidx or 0
          local oki, v = pcall(function() return el[pick] end)
          if oki and type(v) == "number" then eid = v end
        end
      end
      return name_from_enemy_id(eid)
    end

    -- 1A. 优先读取 HUD 指引已绑定的真实实体 configId（近距离进 AOI 后最准）
    if tip_cid > 0 then
      local nm = name_from_enemy_id(tip_cid)
      if nm then return "E:" .. nm end
    end

    -- 1B. 其次读取已创建的运行时 EnemyGroupUnit（随机池此时已确定真实 GroupID）
    local oku, unitName = pcall(function()
      local egm = AW.EnemyGroupMgr
      local units = egm and egm:GetAllCreateEnemyGroupUnits()
      if not units then return nil end
      local en = units:GetEnumerator()
      while en:MoveNext() do
        local u = en.Current
        if u and u.ObjID == oid and u.GroupID and u.GroupID > 0 then
          local nm = name_from_group(u.GroupID)
          if nm then return nm end
        end
      end
      return nil
    end)
    if oku and unitName then return "E:" .. unitName end

    -- 2. 远距离未进 AOI 时查静态配置表
    local sid, expandId = 0, 0
    local ok1, svc = pcall(function() return AW.service.map end)
    if ok1 and svc then
      local okd, d = pcall(function() return svc:GetDynamicData(oid) end)
      if okd and d then
        if d.spawnerId and d.spawnerId > 0 then sid = d.spawnerId end
        if d.expandId and d.expandId > 0 then expandId = d.expandId end
      end
    end
    if type(L_GameTpl) == "table" and (sid <= 0 or expandId <= 0) then
      local okw, wt = pcall(function() return L_GameTpl:getWorldMapTpl() end)
      if okw and wt then
        local okr, row = pcall(function() return wt:getTplById(wid, oid) end)
        if okr and row then
          if sid <= 0 then
            local oks, v = pcall(function() return wt:getSpawnerId(row) end)
            if oks and type(v) == "number" and v > 0 then sid = v
            elseif row.spawnerId and row.spawnerId > 0 then sid = row.spawnerId end
          end
          if expandId <= 0 then
            local oke, ev = pcall(function() return wt:getExpandId(row) end)
            if oke and type(ev) == "number" and ev > 0 then expandId = ev
            elseif row.expandId and row.expandId > 0 then expandId = row.expandId end
          end
        end
      end
    end

    local sp, objType = nil, 0
    if sid > 0 then
      local oksp, spRow = pcall(function() return T.TDWorldSpawnerTable.GetData(sid) end)
      if oksp and spRow then
        sp = spRow
        objType = tonumber(sp.objectType) or 0
      end
    end

    -- objectType=51 为 RandomEnemies：expandId 指向 TDWorldEnemyGroupRandomTable，而非 TDWorldEnemyGroupTable
    if objType == 51 then
      if expandId > 0 and type(L_GameTpl) == "table" then
        local okrt, rt = pcall(function() return L_GameTpl:getWorldEnemyGroupRandomTpl() end)
        local okrr, rrow = okrt and rt and pcall(function() return rt:getTplById(expandId) end)
        if okrr and rrow and type(rrow.enemyGroupRandom) == "table" then
          local cands, seen = {}, {}
          for k, item in pairs(rrow.enemyGroupRandom) do
            local gid = 0
            if type(item) == "string" then
              gid = tonumber(item:match("^%%s*(%%d+)")) or 0
            elseif type(item) == "table" then
              gid = tonumber(item[1]) or 0
            elseif type(k) == "number" and k %% 2 == 1 then
              gid = tonumber(item) or 0
            end
            local nm = name_from_group(gid)
            if nm and not seen[nm] then
              seen[nm] = true
              cands[#cands + 1] = nm
            end
          end
          if #cands == 1 then return "E:" .. cands[1] end
          if #cands == 2 then return "R:" .. cands[1] .. "/" .. cands[2] end
        end
      end
      return ""
    end

    -- 通用固定刷怪点（如 objectType=50, spawnerId=99010）会把具体怪物组写在 TDWorldmap.expandId 上
    if expandId > 0 then
      local nm = name_from_group(expandId)
      if nm then return "E:" .. nm end
    end
    if not sp or objType == 50 then return "" end
    local spName = clean(sp.name)
    local resId = tonumber(sp.resourceId) or 0
    if resId > 0 then
      local nm = name_from_group(resId)
      if nm then return "E:" .. nm end
    end
    if spName then return "E:" .. spName end
    if resId > 0 then
      local nm = name_from_enemy_id(resId)
      if nm then return "E:" .. nm end
    end
    return ""
  ]], wid or 0, oid, sidx, tip_cid or 0)
  local okr, arr = pcall(g.invoke, lua_mgr_type, "DoString", { "System.String" }, code)
  if not okr or not arr then return nil, false end
  local okv, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
  if not okv or type(val) ~= "string" or val == "" then return nil, false end
  local exact = true
  if val:sub(1, 2) == "E:" then
    val = val:sub(3)
    exact = true
  elseif val:sub(1, 2) == "R:" then
    val = val:sub(3)
    exact = false
  end
  local cleaned = clean_lang_name(val)
  return cleaned, (cleaned ~= nil and exact)
end

local function lookup_server_kind(g, world_cls, wid, oid, tip_cid)
  local oks, svc = pcall(g.invoke, world_cls, "get_service", {})
  if not oks or not svc then return nil, nil, false end
  local okm, map_svc = pcall(g.get, svc, "map")
  if not okm or not map_svc then return nil, nil, false end
  local oksm, srv = pcall(g.get, map_svc, "m_Server")
  if not oksm or not srv then return nil, nil, false end
  local okd, dict = pcall(g.get, srv, "m_ObjectServerDatas")
  if not okd or not dict then return nil, nil, false end
  local oki, obj = pcall(g.invoke, dict, "get_Item", { "System.Int32" }, oid)
  if not oki or not obj then return nil, nil, false end
  local oksd, sd = pcall(g.get, obj, "_syncData")
  if not oksd or not sd then return nil, nil, false end
  local st = number_at(g, sd, "<SpecialType>k__BackingField") or 0
  local sv = number_at(g, sd, "<SpecialValue>k__BackingField") or 0
  local ci = number_at(g, sd, "<ColorfulId>k__BackingField") or 0
  if st ~= 0 or sv ~= 0 or ci ~= 0 then
    local name, exact = lookup_enemy_name(g, wid, oid, sd, tip_cid)
    return special_kind_label(st, ci), name, exact
  end
  return nil, nil, false
end

-- 每 0.25s 捕获一次 SpecialMonsterHudManager.m_MainScreenTipsTargets 的瞬时坐标，
-- 防止传送/回主城时游戏只闪一下指引就清空导致 1 秒轮询漏抓；
-- 同时校验 hadVaildSpecialMon 过滤切图瞬间残留的旧图目标，并立刻查出真实类型（星彩/闪光/异色）。
local function capture_hud_targets(ctx, g, manager, world_cls)
  local hud_pos = hud_target_positions(g, manager)
  local has_any = false
  for _ in pairs(hud_pos) do
    has_any = true
    break
  end
  if not has_any then
    return false
  end
  local wid = current_world_id(g, world_cls)
  local known = known_by_world[wid]
  if not known then
    known = {}
    known_by_world[wid] = known
  end
  local added = false
  for oid, pos in pairs(hud_pos) do
    local okhv, hv = pcall(g.invoke, manager, "hadVaildSpecialMon", { "System.Int32", "System.Boolean" }, oid, false)
    if not (okhv and hv == false) then
      local entry = known[oid]
      if entry then
        entry.x, entry.y, entry.z = pos.x, pos.y, pos.z
      else
        local kind, name, exact = lookup_server_kind(g, world_cls, wid, oid, pos.cid)
        if kind then
          known[oid] = { id = oid, kind = kind, name = name, name_ver = 4, name_exact = exact, x = pos.x, y = pos.y, z = pos.z }
          added = true
          if ctx and ctx.log then
            ctx.log(string.format("cached HUD target world=%d oid=%s kind=%s name=%s exact=%s pos=(%.1f,%.1f,%.1f)", wid, tostring(oid), kind, tostring(name or ""), tostring(exact), pos.x, pos.y, pos.z))
          end
        end
      end
    end
  end
  if added then
    save_known_state(ctx)
  end
  return added
end

-- 扫描当前地图 ServerMap.m_ObjectServerDatas 中所有未完成的特殊奇波（异色/闪光/星彩），
-- 并按 worldId 缓存初次下发的精确坐标（RefreshPosition / bornPosition）：
-- 1. 游戏后续清空指引表或区块卸载时仍保留坐标与方位；
-- 2. 一旦 ServerMap 标为 complete=true 或 hadVaildSpecialMon=false（已抓/已打死）立即核销。
local function scan_server_specials(ctx, g, manager, world_cls)
  local oks, svc = pcall(g.invoke, world_cls, "get_service", {})
  if not oks or not svc then
    return nil, {}
  end
  local okm, map_svc = pcall(g.get, svc, "map")
  if not okm or not map_svc then
    return nil, {}
  end
  local oksm, srv = pcall(g.get, map_svc, "m_Server")
  if not oksm or not srv then
    return nil, {}
  end
  local okd, dict = pcall(g.get, srv, "m_ObjectServerDatas")
  if not okd or not dict then
    return nil, {}
  end
  local okv, vals = pcall(g.invoke, dict, "get_Values", {})
  if not okv or not vals then
    return nil, {}
  end
  local oke, en = pcall(g.invoke, vals, "GetEnumerator", {})
  if not oke or not en then
    return nil, {}
  end

  local wid = current_world_id(g, world_cls)
  local known = known_by_world[wid]
  if not known then
    known = {}
    known_by_world[wid] = known
  end

  local dirty = false
  local scanned_count = 0
  local seen_oids = {}
  local hud_pos = hud_target_positions(g, manager)
  for oid, pos in pairs(hud_pos) do
    local okhv, hv = pcall(g.invoke, manager, "hadVaildSpecialMon", { "System.Int32", "System.Boolean" }, oid, false)
    if not (okhv and hv == false) then
      local entry = known[oid]
      if entry then
        entry.x, entry.y, entry.z = pos.x, pos.y, pos.z
      else
        local kind, name, exact = lookup_server_kind(g, world_cls, wid, oid, pos.cid)
        if kind then
          known[oid] = { id = oid, kind = kind, name = name, name_ver = 4, name_exact = exact, x = pos.x, y = pos.y, z = pos.z }
          dirty = true
          if ctx and ctx.log then
            ctx.log(string.format("cached HUD target world=%d oid=%s kind=%s name=%s exact=%s pos=(%.1f,%.1f,%.1f)", wid, tostring(oid), kind, tostring(name or ""), tostring(exact), pos.x, pos.y, pos.z))
          end
        end
      end
    end
  end

  while true do
    local okmn, more = pcall(g.invoke, en, "MoveNext", {})
    if not okmn or more ~= true then
      break
    end
    local okcur, obj = pcall(g.invoke, en, "get_Current", {})
    if okcur and obj then
      scanned_count = scanned_count + 1
      local oid = number_at(g, obj, "objectId")
      if oid then seen_oids[oid] = true end
      local oksd, sd = pcall(g.get, obj, "_syncData")
      if oksd and sd ~= nil then
        local st = number_at(g, sd, "<SpecialType>k__BackingField") or 0
        local sv = number_at(g, sd, "<SpecialValue>k__BackingField") or 0
        local ci = number_at(g, sd, "<ColorfulId>k__BackingField") or 0
        if st ~= 0 or sv ~= 0 or ci ~= 0 then
          local valid = true
          if oid then
            local okhv, hv = pcall(g.invoke, manager, "hadVaildSpecialMon", { "System.Int32", "System.Boolean" }, oid, false)
            if okhv and type(hv) == "boolean" then
              valid = hv
            end
          else
            local okcomp, comp = pcall(g.get, obj, "complete")
            if okcomp and comp == true then
              valid = false
            end
          end
          if not valid then
            if oid and known[oid] then
              known[oid] = nil
              dirty = true
              if ctx and ctx.log then
                ctx.log(string.format("removed target world=%d oid=%s reason=invalid", wid, tostring(oid)))
              end
            end
          elseif oid then
            local is_new = known[oid] == nil
            local entry = known[oid] or { id = oid }
            local old_kind, old_name, old_exact = entry.kind, entry.name, entry.name_exact
            entry.kind = special_kind_label(st, ci)
            if entry.name_ver ~= 4 or not entry.name_exact then
              local tip_cid = hud_pos[oid] and hud_pos[oid].cid or 0
              local name, exact = lookup_enemy_name(g, wid, oid, sd, tip_cid)
              if name or entry.name_ver ~= 4 then
                entry.name = name
              end
              entry.name_exact = exact
              entry.name_ver = 4
            end
            if is_new or entry.kind ~= old_kind or entry.name ~= old_name or entry.name_exact ~= old_exact then
              dirty = true
            end
            if hud_pos[oid] then
              entry.x, entry.y, entry.z = hud_pos[oid].x, hud_pos[oid].y, hud_pos[oid].z
            else
              local okhb, has_bp = pcall(g.get, obj, "hasBornPositionSet")
              local okbp, bp = pcall(g.get, obj, "bornPosition")
              local got_bp = false
              if okbp and bp then
                local bx, by, bz = read_vec3(g, bp)
                if bx and ((okhb and has_bp == true) or (bx ~= 0 or by ~= 0 or bz ~= 0)) then
                  entry.x, entry.y, entry.z = bx, by, bz
                  got_bp = true
                end
              end
              if not got_bp and entry.x == nil then
                local sx, sy, sz = lookup_static_pos(g, wid, oid)
                if sx then
                  entry.x, entry.y, entry.z = sx, sy, sz
                end
              end
            end
            known[oid] = entry
            if is_new then
              if ctx and ctx.log then
                ctx.log(string.format("cached SRV target world=%d oid=%s kind=%s pos=(%.1f,%.1f,%.1f)",
                  wid, tostring(oid), tostring(entry.kind), entry.x or 0, entry.y or 0, entry.z or 0))
              end
            end
          end
        elseif oid and known[oid] then
          known[oid] = nil
          dirty = true
          if ctx and ctx.log then
            ctx.log(string.format("removed target world=%d oid=%s reason=normal", wid, tostring(oid)))
          end
        end
      end
    end
  end

  -- 当前地图的完整服务器对象列表已读出时，清理本地残留但服务端已不存在的旧目标。
  if scanned_count > 0 then
    for oid, _ in pairs(known) do
      if not seen_oids[oid] and not hud_pos[oid] then
        known[oid] = nil
        dirty = true
        if ctx and ctx.log then
          ctx.log(string.format("removed target world=%d oid=%s reason=missing", wid, tostring(oid)))
        end
      end
    end
  end
  if dirty then
    save_known_state(ctx)
  end

  local list = {}
  for _, entry in pairs(known) do
    list[#list + 1] = entry
  end
  return #list, list
end

local function special_count(ctx, g, manager, world_cls)
  return scan_server_specials(ctx, g, manager, world_cls)
end

local function status_with_count(text, count, hint)
  if type(count) == "number" then
    if count > 0 and type(hint) == "string" and hint ~= "" then
      return text .. "（发现=" .. tostring(count) .. "，目标=" .. hint .. "）"
    end
    return text .. "（发现=" .. tostring(count) .. "）"
  end
  return text
end

local function stamp_of(g, obj)
  local ok, hash = pcall(g.invoke, obj, "GetHashCode", {})
  if ok and type(hash) == "number" then
    return hash
  end
end

local function scene_stamp(g)
  local field = "<service>k__BackingField"
  local ok, scene = pcall(g.get, world_type, field)
  if not ok or not scene then
    local ready, world = pcall(g.invoke, world_type, "get_Instance", {})
    if not ready or not world then
      return nil
    end
    ok, scene = pcall(g.get, world, field)
  end
  if ok and scene then
    return stamp_of(g, scene)
  end
end

local function configured_sq(ctx)
  local meters = ctx.setting("range_m", 5000)
  if type(meters) ~= "number" or meters < 50 then
    meters = 5000
  end
  return meters * meters, meters
end

local function configured_pulse(ctx)
  local seconds = ctx.setting("pulse_sec", 5)
  if type(seconds) ~= "number" or seconds < 1 then
    seconds = 5
  end
  return seconds
end

-- 小玉工具箱热键录制器保存的是 mygo 平台按键枚举（F1=16..F12=27、0=40..9=49、A=50..Z=75），
-- 而 AzurLuaHost 的 key_down 使用 Windows 虚拟键码；这里做一次转换。
local PLATFORM_KEY_TO_VK = {
  [1] = 0x0D, [2] = 0x1B, [3] = 0x08, [4] = 0x09, [5] = 0x20,
  [6] = 0x2E, [7] = 0x2D, [8] = 0x24, [9] = 0x23, [10] = 0x21, [11] = 0x22,
  [12] = 0x25, [13] = 0x27, [14] = 0x26, [15] = 0x28,
  [16] = 0x70, [17] = 0x71, [18] = 0x72, [19] = 0x73, [20] = 0x74, [21] = 0x75,
  [22] = 0x76, [23] = 0x77, [24] = 0x78, [25] = 0x79, [26] = 0x7A, [27] = 0x7B,
  [28] = 0xBD, [29] = 0xBB, [30] = 0xBC, [31] = 0xBE, [32] = 0xBF, [33] = 0xBA,
  [34] = 0xDE, [35] = 0xDB, [36] = 0xDD, [37] = 0xDC, [38] = 0xC0, [39] = 0x5D,
  [40] = 0x30, [41] = 0x31, [42] = 0x32, [43] = 0x33, [44] = 0x34,
  [45] = 0x35, [46] = 0x36, [47] = 0x37, [48] = 0x38, [49] = 0x39,
  [50] = 0x41, [51] = 0x42, [52] = 0x43, [53] = 0x44, [54] = 0x45, [55] = 0x46,
  [56] = 0x47, [57] = 0x48, [58] = 0x49, [59] = 0x4A, [60] = 0x4B, [61] = 0x4C,
  [62] = 0x4D, [63] = 0x4E, [64] = 0x4F, [65] = 0x50, [66] = 0x51, [67] = 0x52,
  [68] = 0x53, [69] = 0x54, [70] = 0x55, [71] = 0x56, [72] = 0x57, [73] = 0x58,
  [74] = 0x59, [75] = 0x5A,
}

local function cfg_bool(ctx, key, def)
  local v = ctx.setting(key, def)
  if type(v) == "boolean" then return v end
  local s = tostring(v or ""):lower()
  if s == "true" or s == "1" or s == "yes" then return true end
  if s == "false" or s == "0" or s == "no" then return false end
  return def == true
end

local function cfg_str(ctx, key, def)
  local v = ctx.setting(key, def)
  if v == nil then return def or "" end
  return tostring(v)
end

local function parse_vk(raw)
  local s = tostring(raw or ""):upper():gsub("%s+", "")
  if s == "" or s == "NONE" or s == "UNBOUND" then return 0 end
  local n = tonumber(s)
  if n and n > 0 and n < 256 then
    n = math.floor(n)
    return PLATFORM_KEY_TO_VK[n] or n
  end
  local map = {
    F1 = 0x70, F2 = 0x71, F3 = 0x72, F4 = 0x73, F5 = 0x74, F6 = 0x75,
    F7 = 0x76, F8 = 0x77, F9 = 0x78, F10 = 0x79, F11 = 0x7A, F12 = 0x7B,
    ENTER = 0x0D, ESC = 0x1B, ESCAPE = 0x1B, SPACE = 0x20, TAB = 0x09, BACKSPACE = 0x08,
    INSERT = 0x2D, DELETE = 0x2E, HOME = 0x24, END = 0x23, PAGEUP = 0x21, PAGEDOWN = 0x22,
    LEFT = 0x25, RIGHT = 0x27, UP = 0x26, DOWN = 0x28,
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

local VK_KEY_NAMES = {
  [0x0D] = "Enter", [0x1B] = "Esc", [0x08] = "Backspace", [0x09] = "Tab", [0x20] = "Space",
  [0x2E] = "Delete", [0x2D] = "Insert", [0x24] = "Home", [0x23] = "End",
  [0x21] = "PageUp", [0x22] = "PageDown", [0x25] = "Left", [0x27] = "Right",
  [0x26] = "Up", [0x28] = "Down", [0xBD] = "-", [0xBB] = "=", [0xBC] = ",",
  [0xBE] = ".", [0xBF] = "/", [0xBA] = ";", [0xDE] = "'", [0xDB] = "[",
  [0xDD] = "]", [0xDC] = "\\", [0xC0] = "`",
}

local function hotkey_label(hk)
  if not hk or hk.vk <= 0 then return "未绑定" end
  local parts = {}
  if hk.ctrl then parts[#parts + 1] = "Ctrl" end
  if hk.alt then parts[#parts + 1] = "Alt" end
  if hk.shift then parts[#parts + 1] = "Shift" end
  local name
  if hk.vk >= 0x70 and hk.vk <= 0x7B then
    name = "F" .. tostring(hk.vk - 0x70 + 1)
  elseif (hk.vk >= 0x41 and hk.vk <= 0x5A) or (hk.vk >= 0x30 and hk.vk <= 0x39) then
    name = string.char(hk.vk)
  else
    name = VK_KEY_NAMES[hk.vk] or ("VK" .. tostring(hk.vk))
  end
  parts[#parts + 1] = name
  return table.concat(parts, "+")
end

local function hotkey_down(ctx, hk)
  if not hk or hk.vk <= 0 or type(ctx.key_down) ~= "function" then return false end
  if ctx.key_down(hk.vk) ~= true then return false end
  if hk.ctrl and ctx.key_down(0x11) ~= true then return false end
  if hk.alt and ctx.key_down(0x12) ~= true then return false end
  if hk.shift and ctx.key_down(0x10) ~= true then return false end
  return true
end

local function configured_aoi(ctx)
  local enabled = ctx.setting("aoi_enabled", false) == true
  local scale = ctx.setting("aoi_scale", 3.0)
  if type(scale) ~= "number" then
    scale = 3.0
  end
  if scale < 1.0 then
    scale = 1.0
  elseif scale > 10.0 then
    scale = 10.0
  end
  return enabled, scale
end

local function release_aoi(g)
  if aoi_cls ~= nil and aoi_original ~= nil then
    local ok, cur = pcall(g.invoke, aoi_cls, "get_AOIRangeScale", {})
    if not ok or type(cur) ~= "number" or math.abs(cur - aoi_original) > 0.001 then
      pcall(g.invoke, aoi_cls, "set_AOIRangeScale", { "System.Single" }, aoi_original)
      if aoi_inst ~= nil then
        pcall(g.invoke, aoi_inst, "RefreshCurGetter", {})
      end
    end
  end
  aoi_applied_scale = nil
  aoi_refresh_pending = false
end

local function sync_aoi(ctx, g)
  local enabled, scale = configured_aoi(ctx)
  if not enabled then
    if aoi_applied_scale ~= nil then
      release_aoi(g)
    end
    return nil
  end
  aoi_cls = aoi_cls or g.find("Lens.Gameplay.Modules.Azur", "WorldAOIMgr")
  if not aoi_cls then
    return nil
  end
  local okc, current = pcall(g.invoke, aoi_cls, "get_AOIRangeScale", {})
  if not okc or type(current) ~= "number" then
    return nil
  end
  if aoi_original == nil then
    aoi_original = current
  end
  local inst, key = nil, nil
  if world_type then
    local oka, val = pcall(g.invoke, world_type, "get_AOI", {})
    if oka and val ~= nil then
      local hash = stamp_of(g, val)
      if hash then
        inst, key = val, hash
      end
    end
  end
  if key ~= aoi_key then
    aoi_inst, aoi_key = inst, key
    aoi_refresh_pending = inst ~= nil
  end
  if math.abs(current - scale) > 0.001 then
    local applied = pcall(g.invoke, aoi_cls, "set_AOIRangeScale", { "System.Single" }, scale)
    if not applied then
      return aoi_applied_scale
    end
    aoi_refresh_pending = aoi_inst ~= nil
  end
  if aoi_refresh_pending and aoi_inst ~= nil then
    aoi_refresh_pending = not pcall(g.invoke, aoi_inst, "RefreshCurGetter", {})
  end
  aoi_applied_scale = scale
  return scale
end

-- 把管理器上的两个距离字段恢复到接管前的值；只在不一致时写一次。
local function release(g)
  if not baseline then
    return
  end
  local outer = number_at(g, baseline.obj, "m_MainScreenOuterDistanceSqr")
  if outer and outer ~= baseline.outer then
    pcall(g.set, baseline.obj, "m_MainScreenOuterDistanceSqr", baseline.outer)
  end
  local hud = number_at(g, baseline.obj, "m_MainScreenHudDistanceSqr")
  if hud and hud > 1e10 then
    pcall(g.set, baseline.obj, "m_MainScreenHudDistanceSqr", baseline.hud)
  end
end

local function drop_target()
  target, target_tag, baseline = nil, nil, nil
  pulse_left, since_sample = 0, 0
  since_count, special_now = 0, nil
  special_list, target_hint = {}, nil
  seen_ids, prev_count = {}, nil
  scan_blocked = true
end

function mod.on_start(ctx)
  world_type, camera_type, lua_mgr_type, worldmap_table_type, target, target_tag, baseline, scene_seen = nil, nil, nil, nil, nil, nil, nil, nil
  aoi_cls, aoi_inst, aoi_key, aoi_original = nil, nil, nil, nil
  aoi_refresh_pending, aoi_applied_scale = false, nil
  pulse_left, since_sample = 0, 0
  since_count, special_now = 0, nil
  special_list, target_hint = {}, nil
  seen_ids, prev_count = {}, nil
  if ctx and type(ctx.session) == "table" then
    ctx.session.known_by_world = ctx.session.known_by_world or {}
    known_by_world = ctx.session.known_by_world
  else
    known_by_world = {}
  end
  state_loaded = false
  pinned = ctx.setting("always_on", false) == true
  -- 工具箱点开关时会写一个带序号的 command，运行时按它切换常驻；
  -- 常驻快捷键仍然只在游戏内切换，不会去改配置文件。
  last_cmd = tostring(ctx.setting("command", ""))
  scan_key, pin_key = false, false
  scan_blocked = true
end

function mod.on_tick(ctx, dt)
  if not ctx.world_ready() then
    if baseline then
      release(ctx.game)
    end
    if aoi_applied_scale ~= nil then
      release_aoi(ctx.game)
    end
    aoi_inst, aoi_key = nil, nil
    drop_target()
    scene_seen = nil
    return
  end

  if not state_loaded then
    state_loaded = load_known_state(ctx, ctx.game)
  end

  local step = math.min(math.max(dt or 0, 0), 0.5)

  -- 工具箱开关写入 command（on/off + 序号）后立即应用；常驻快捷键只切内存，
  -- 不回写配置，所以下一个命令序号变化前不会被覆盖。
  local cmd = tostring(ctx.setting("command", "") or "")
  if cmd ~= "" and cmd ~= last_cmd then
    last_cmd = cmd
    pinned = cmd:sub(1, 2) == "on"
    if not pinned then
      pulse_left = 0
    end
  end

  -- 每帧读取快捷键配置（工具箱改键后立即生效）；默认 V / F9。
  local scan_hk = read_hotkey(ctx, "hotkey_scan", DEFAULT_SCAN_VK)
  local pin_hk = read_hotkey(ctx, "hotkey_pin", DEFAULT_PIN_VK)
  local scan_now, pin_now = false, false
  if type(ctx.key_down) == "function" then
    local ok1, pressed = pcall(hotkey_down, ctx, scan_hk)
    scan_now = ok1 and pressed == true
    local ok2, held = pcall(hotkey_down, ctx, pin_hk)
    pin_now = ok2 and held == true
  end
  if scan_now and not scan_key then
    pulse_left = configured_pulse(ctx)
  end
  scan_key = scan_now
  if pin_now and not pin_key then
    pinned = not pinned
    if not pinned then
      pulse_left = 0
    end
  end
  pin_key = pin_now
  if pulse_left > 0 then
    pulse_left = math.max(0, pulse_left - step)
  end

  since_sample = since_sample + step
  since_count = since_count + step
  if since_sample < SAMPLE_GAP then
    return
  end
  since_sample = 0

  local g = ctx.game
  world_type = world_type or g.find("Lens.Gameplay.Modules.Azur", "AzurWorld")
  if not world_type then
    return
  end

  -- 切图后 HUD 管理器会被复用，靠场景标识判断要不要重新扫一遍。
  local scene = scene_stamp(g)
  if scene then
    if scene_seen and scene ~= scene_seen then
      scan_blocked = true
      special_now = nil
      seen_ids, prev_count = {}, nil
      since_count = COUNT_GAP
    end
    scene_seen = scene
  end

  local ok, manager = pcall(g.invoke, world_type, "get_SpecialMonsterHudManager", {})
  if not ok or not manager then
    scan_blocked = true
    return
  end

  local tag = stamp_of(g, manager)
  if not tag then
    return
  end
  if baseline and tag ~= target_tag then
    release(g)
    baseline = nil
    scan_blocked = true
    special_now = nil
    seen_ids, prev_count = {}, nil
    since_count = COUNT_GAP
  end
  target, target_tag = manager, tag

  if capture_hud_targets(ctx, g, manager, world_type) then
    since_count = COUNT_GAP
  end

  if special_now == nil or since_count >= COUNT_GAP then
    since_count = 0
    special_now, special_list = special_count(ctx, g, manager, world_type)
    local has_new = false
    local next_seen = {}
    for _, item in ipairs(special_list) do
      if item.id ~= nil then
        next_seen[item.id] = true
        if prev_count ~= nil and not seen_ids[item.id] then
          has_new = true
        end
      end
    end
    if not has_new and prev_count ~= nil and type(special_now) == "number" and special_now > prev_count then
      has_new = true
    end
    seen_ids = next_seen
    if type(special_now) == "number" then
      prev_count = special_now
    end
    if has_new and not pinned then
      pulse_left = math.max(pulse_left, configured_pulse(ctx))
    end
  end
  if #special_list > 0 then
    target_hint = compute_target_hint(g, special_list)
  else
    target_hint = nil
  end


  local outer_now = number_at(g, manager, "m_MainScreenOuterDistanceSqr")
  if not outer_now then
    scan_blocked = true
    return
  end
  if not baseline then
    local outer, hud = outer_now, number_at(g, manager, "m_MainScreenHudDistanceSqr")
    if outer > 1e10 or outer == configured_sq(ctx) then
      outer = BASE_OUTER
    end
    if not hud or hud > 1e10 then
      hud = BASE_HUD
    end
    baseline = { obj = manager, outer = outer, hud = hud }
  end

  local sq, meters = configured_sq(ctx)
  local want_scan = scan_blocked and not pinned
  local should_pull = pinned or want_scan or pulse_left > 0
  local outer_goal = should_pull and sq or baseline.outer

  if outer_now ~= outer_goal then
    pcall(g.set, manager, "m_MainScreenOuterDistanceSqr", outer_goal)
  end
  local hud_now = number_at(g, manager, "m_MainScreenHudDistanceSqr")
  if hud_now and hud_now > 1e10 then
    pcall(g.set, manager, "m_MainScreenHudDistanceSqr", baseline.hud)
  end

  local actual = number_at(g, manager, "m_MainScreenOuterDistanceSqr")
  if actual == outer_goal then
    if want_scan then
      pulse_left = math.max(pulse_left, AUTO_SCAN_SEC)
    end
    scan_blocked = false
  end

  local active_aoi = sync_aoi(ctx, g)
  local aoi_tag = active_aoi and string.format(" · AOI x%.1f", active_aoi) or ""

  local scan_label = hotkey_label(scan_hk)
  local pin_label = hotkey_label(pin_hk)
  if pinned then
    ctx.report("active", status_with_count("常驻：特殊奇波 " .. meters .. "m（内存=" .. tostring(actual) .. "，按 " .. pin_label .. " 回安全脉冲）" .. aoi_tag, special_now, target_hint))
  elseif pulse_left > 0 then
    ctx.report("active", status_with_count(string.format("脉冲扫描中：%.1fs 后还原 %d（内存=%s）", pulse_left, BASE_OUTER, tostring(actual)) .. aoi_tag, special_now, target_hint))
  else
    ctx.report("active", status_with_count("待机：已还原 " .. BASE_OUTER .. "（内存=" .. tostring(actual) .. "，按 " .. scan_label .. " 扫 " .. configured_pulse(ctx) .. " 秒 / " .. pin_label .. " 常驻）" .. aoi_tag, special_now, target_hint))
  end
end

function mod.on_stop(ctx)
  if state_loaded then
    save_known_state(ctx)
  end
  if baseline then
    release(ctx.game)
  end
  release_aoi(ctx.game)
  world_type, camera_type, lua_mgr_type, worldmap_table_type, target, target_tag, baseline, scene_seen = nil, nil, nil, nil, nil, nil, nil, nil
  aoi_cls, aoi_inst, aoi_key, aoi_original = nil, nil, nil, nil
  aoi_refresh_pending, aoi_applied_scale = false, nil
  special_list, target_hint = {}, nil
  seen_ids, prev_count = {}, nil
  pulse_left, scan_blocked = 0, true
  return true
end

return mod
