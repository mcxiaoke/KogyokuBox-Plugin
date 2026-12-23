-- kogyoku.seedkeeper / 种子仓托管
-- 自动收获成熟作物、领取耕作小屋暂存奖励，并维护只含目标种子的 12 格种子仓库。
-- 排序规则：全局星级优先（可配置高星优先或低星优先，无星级云棉按 1★ 同档，月麻固定垫底），同星按作物配置优先级；目标种子耗尽后才启用兜底作物。

local mod = { manages_status = true }

local TICK_GAP = 0.5
local IDLE_TICK_GAP = 2.5
local IMMINENT_MATURE_SEC = 6
local HELPER_VER = 11
local RELOAD_SENTINEL = "__KOGYOKU_SEEDKEEPER_RELOAD__"
local RULES_GAP = 2.0
local STATE_WRITE_GAP = 1.0
local OP_GAP = 0.30
local OP_TIMEOUT = 2.5
local FAIL_RETRY = 2.5
local HARVEST_COOLDOWN = 2.0
local CLAIM_COOLDOWN = 1.5
local TOPUP_FAIL_COOLDOWN = 60.0
local DEFAULT_MAX_SLOTS = 12
local DEFAULT_TARGETS = "1,8,6,4"

local GAME_HELPER_SRC = [[
local M = {}
local seed_tpl_cache = nil
local meta_cache = {}
local known_seed_ids = {}
local known_seed_set = {}
local last_bag_count = -1
local last_bag_full_scan = -100
local BAG_FULL_SCAN_GAP = 8.0
local meta_pending = {}
local meta_pending_set = {}
local meta_pending_head = 1
local meta_pending_tail = 0
local META_CHUNK = 20

local function mark_known_seed(id)
  if id > 0 and not known_seed_set[id] then
    known_seed_set[id] = true
    known_seed_ids[#known_seed_ids + 1] = id
  end
end

local function seed_lua_tpl()
  if seed_tpl_cache == nil then
    local ok, tpl = pcall(function() return L_GameTpl:getHomeSeedsTpl() end)
    if ok and type(tpl) == "table" then seed_tpl_cache = tpl else seed_tpl_cache = false end
  end
  return seed_tpl_cache or nil
end

local function read_meta(itemId)
  itemId = tonumber(itemId) or 0
  if itemId <= 0 then return false end
  local ok, row = pcall(function()
    return CS.Azur.Gameplay.Table.TDHomeSeedsTable.GetConfigByItemId(itemId)
  end)
  if not ok then return nil end
  if row == nil then return false end
  local row_id, cid, star, name = 0, 0, 0, ""
  pcall(function() row_id = tonumber(row.id) or 0 end)
  pcall(function() star = tonumber(row.cropStar) or 0 end)
  pcall(function()
    local n = row.cropName
    if type(n) == "userdata" or type(n) == "table" then
      name = tostring(n.value or "")
    elseif n ~= nil then
      name = tostring(n)
    end
  end)
  -- xLua 的 TDHomeSeeds 包装没有直接暴露 cropID，改走 Lua 侧种子表按行 id 读取。
  local tpl = seed_lua_tpl()
  if tpl ~= nil and row_id > 0 then
    local okR, r2 = pcall(function() return tpl.getTplById(tpl, row_id) end)
    if okR and type(r2) == "table" then
      pcall(function() cid = tonumber(r2.cropID) or 0 end)
      pcall(function() local s = tonumber(r2.cropStar); if s and s > 0 then star = s end end)
      local okN, cn = pcall(function() return tpl:getCropName(r2) end)
      if okN and type(cn) == "string" and cn ~= "" then name = cn end
    end
  end
  if cid <= 0 then
    pcall(function() cid = tonumber(row:get_cropID()) or 0 end)
  end
  if cid and cid > 0 then
    return { crop_id = cid, star = star or 0, name = name or "" }
  end
  return false
end

local function queue_meta(itemId)
  itemId = tonumber(itemId) or 0
  if itemId <= 0 then return end
  if meta_cache[itemId] == nil and not meta_pending_set[itemId] then
    meta_pending_set[itemId] = true
    meta_pending_tail = meta_pending_tail + 1
    meta_pending[meta_pending_tail] = itemId
  end
end

-- 每次 state 调用最多解析 META_CHUNK 个新物品 ID，避免一次遍历上百个背包物品触发 100ms 预算上限。
-- 必须使用显式 meta_pending_tail 而不是 #meta_pending，否则头部置 nil 产生空洞后 #meta_pending 会提前返回 0，
-- 导致剩余背包种子尚未建立索引就被提前输出残缺列表。
local function resolve_pending_meta()
  local resolved = 0
  while meta_pending_head <= meta_pending_tail and resolved < META_CHUNK do
    local id = meta_pending[meta_pending_head]
    meta_pending[meta_pending_head] = nil
    meta_pending_head = meta_pending_head + 1
    meta_pending_set[id] = nil
    if meta_cache[id] == nil then
      local m = read_meta(id)
      meta_cache[id] = m
      if m then mark_known_seed(id) end
    elseif meta_cache[id] then
      mark_known_seed(id)
    end
    resolved = resolved + 1
  end
  if meta_pending_head > meta_pending_tail then
    meta_pending = {}
    meta_pending_set = {}
    meta_pending_head = 1
    meta_pending_tail = 0
  end
  return meta_pending_head <= meta_pending_tail
end

local function field_house()
  if type(L_HomeStore) ~= "table" then return nil, nil end
  local ok, cs = pcall(function() return L_HomeStore:getCsHomeStore() end)
  if not ok or cs == nil then return nil, nil end
  local okD, dict = pcall(function() return cs:GetBuildDatas() end)
  if not okD or dict == nil then return nil, nil end
  local e = dict:GetEnumerator()
  local found = nil
  while e:MoveNext() do
    local b = e.Current.Value
    if b.auto ~= nil then
      local okF, isField = pcall(function() return b:IsFieldHouseBuild() end)
      if okF and isField then found = b; break end
    end
  end
  pcall(function() e:Dispose() end)
  return found, dict
end

-- 游戏服务端的「无匹配种子」提示走 pageNetCommonTip 弹窗；种子仓托管操作期间
-- 可能瞬间触发多条同类提示。只关闭内容包含该文案的提示页，不影响其他网络错误提示。
local function dismiss_no_seed_tip()
  local l_ui = rawget(_G, "L_UI")
  if type(l_ui) ~= "table" then return end
  local ok_open, open = pcall(function() return l_ui:checkPageOpen("pageNetCommonTip") end)
  if not ok_open or open ~= true then return end
  local ok_page, page = pcall(function() return l_ui:getPage("pageNetCommonTip") end)
  if not ok_page or page == nil then return end
  local matched = false
  pcall(function()
    local ok_go, go = pcall(function() return page.gameObject end)
    if (not ok_go or go == nil) then
      ok_go, go = pcall(function() return page:get_gameObject() end)
    end
    if not ok_go or go == nil then return end
    local comps = go:GetComponentsInChildren(typeof(CS.TMPro.TMP_Text), true)
    if comps == nil then return end
    local n = tonumber(comps.Length) or 0
    for i = 0, math.min(n - 1, 127) do
      local text = comps[i].text
      if type(text) == "string" and text:find("无匹配种子", 1, true) then
        matched = true
        break
      end
    end
  end)
  if matched then
    pcall(function() l_ui:close("pageNetCommonTip") end)
  end
end

function M.state()
  dismiss_no_seed_tip()
  if type(L_HomeStore) ~= "table" or C_BagMgr == nil then
    return "ERR|no-store"
  end
  local fh, dict = field_house()
  if fh == nil then return "ERR|no-field-house" end

  -- 一次遍历 BuildDatas：同时收集成熟作物、在种田地完成时间与种子仓原始条目。
  local mature = {}
  local crops = {}
  if dict ~= nil then
    local e = dict:GetEnumerator()
    while e:MoveNext() do
      local b = e.Current.Value
      local crop = b.crop
      if crop ~= nil then
        local st = tostring(crop.state)
        local stn = tonumber(st:match("(%d+)%s*$")) or 0
        if stn == 4 then mature[#mature + 1] = tonumber(b.guid) or 0 end
        local is_tree = false
        pcall(function() is_tree = crop.homeBuildCropTreeData ~= nil end)
        if not is_tree then
          local bid = 0
          pcall(function() bid = tonumber(b.buildId) or tonumber(b.build_id) or tonumber(b.id) or 0 end)
          if bid == 20161 or bid == 20331 then
            local sid = 0
            pcall(function() sid = tonumber(crop.seedId) or tonumber(crop.seed_id) or 0 end)
            if sid > 0 then
              local fin = 0
              pcall(function() fin = tonumber(crop.finishTime) or tonumber(crop.stateFinishTime) or tonumber(crop.state_finish_time) or 0 end)
              crops[#crops + 1] = { bid = bid, fin = math.floor(fin), st = stn }
            end
          end
        end
      end
    end
    pcall(function() e:Dispose() end)
  end

  local wraw = {}
  local reward_count = 0
  local auto = fh.auto
  if auto ~= nil then
    pcall(function() reward_count = tonumber(auto.rewards.Count) or 0 end)
    local seeds = auto.seeds
    if seeds ~= nil then
      local n = 0
      pcall(function() n = tonumber(seeds.Count) or 0 end)
      for i = 0, n - 1 do
        local ok, s = pcall(function() return seeds[i] end)
        if ok and s ~= nil then
          local id = tonumber(s.itemId) or 0
          local num = tonumber(s.itemNum) or 0
          local guid = tonumber(s.guid) or 0
          if id > 0 and num > 0 and guid > 0 then
            wraw[#wraw + 1] = { id = id, num = num, guid = guid }
            queue_meta(id)
          end
        end
      end
    end
  end

  local bag_ids = {}
  local okD, bd = pcall(function() return C_BagMgr:getAllItem() end)
  if okD and bd ~= nil then
    local now_t = os.clock()
    local cur_cnt = -1
    pcall(function() cur_cnt = tonumber(bd.Count) or -1 end)
    -- 仅在首次、背包物品种数变化、超过 8 秒或仍有待解析元数据时全量遍历背包；
    -- 常规 tick 只查询已识别的种子 ID，避免每拍扫几百件非种子物品。
    local need_full = (#known_seed_ids == 0)
      or (cur_cnt < 0)
      or (cur_cnt ~= last_bag_count)
      or ((now_t - last_bag_full_scan) >= BAG_FULL_SCAN_GAP)
      or (meta_pending_head <= meta_pending_tail)
    if need_full then
      local e = bd:GetEnumerator()
      while e:MoveNext() do
        local id = tonumber(e.Current.Key) or 0
        if id > 0 then
          local m = meta_cache[id]
          if m == nil then
            queue_meta(id)
            bag_ids[#bag_ids + 1] = id
          elseif m then
            mark_known_seed(id)
            bag_ids[#bag_ids + 1] = id
          end
        end
      end
      pcall(function() e:Dispose() end)
      last_bag_count = cur_cnt
      last_bag_full_scan = now_t
    else
      for i = 1, #known_seed_ids do
        bag_ids[i] = known_seed_ids[i]
      end
    end
  end

  if resolve_pending_meta() then
    return string.format("INIT|%d", math.max(0, meta_pending_tail - meta_pending_head + 1))
  end

  local out = {}
  local function add(s) out[#out + 1] = s end
  local max_slots = 12
  pcall(function()
    local v = tonumber(CS.Lens.Gameplay.UI.PageHomeCropBox.MaxBoxItemCount)
    if v and v > 0 then max_slots = v end
  end)
  local srv_now = 0
  pcall(function()
    if type(os) == "table" and type(os.time) == "function" then
      srv_now = tonumber(os.time()) or 0
    end
  end)
  add(string.format("F|%d|%d|%d", tonumber(fh.guid) or 0, max_slots, math.floor(srv_now)))
  for _, w in ipairs(wraw) do
    local meta = meta_cache[w.id]
    if meta then
      add(string.format("W|%d|%d|%d|%d|%d|%s", w.id, w.num, w.guid, meta.crop_id, meta.star, meta.name))
    end
  end
  add("R|" .. tostring(reward_count))
  for _, guid in ipairs(mature) do add("H|" .. tostring(guid)) end
  for _, c in ipairs(crops) do add(string.format("C|%d|%d|%d", c.bid, c.fin, c.st)) end
  for _, id in ipairs(bag_ids) do
    local meta = meta_cache[id]
    if meta then
      local num = 0
      pcall(function() num = tonumber(C_BagMgr:getItemNumByItemId(id)) or 0 end)
      if num > 0 then
        add(string.format("B|%d|%d|%d|%d|%s", id, num, meta.crop_id, meta.star, meta.name))
      end
    end
  end
  return table.concat(out, "\n")
end

local noop_net_cb = nil
local noop_action_cb = nil
local last_net_code = 0
local last_net_seq = 0

local function make_callback()
  if noop_net_cb ~= nil then return noop_net_cb end
  local ok, cb = pcall(function()
    return CS.Azur.Gameplay.Core.Net.OnNetMsgCallback(function(code, _msg)
      last_net_code = tonumber(code) or 0
      last_net_seq = last_net_seq + 1
    end)
  end)
  if ok and cb ~= nil then
    noop_net_cb = cb
    return cb
  end
  return nil
end

function M.net_status()
  return string.format("%d|%d", last_net_seq, last_net_code)
end

local function make_action_callback()
  if noop_action_cb ~= nil then return noop_action_cb end
  local ok, cb = pcall(function()
    return CS.System.Action(function() end)
  end)
  if ok and cb ~= nil then
    noop_action_cb = cb
    return cb
  end
  return nil
end

-- 静默无遮罩发包：直接走 NetManager.SendMessage(..., isMask=false, Main)（C# public static 方法），
-- 彻底避免高层 Req_* 默认 ShowNetMask 弹出全屏透明防点击遮罩拦截玩家鼠标点击与拖拽。
-- 客户端数据由服务端 SCHomeSync 推送自动刷新。
M._silent_sent = 0
M._fallback_sent = 0
M._last_silent_err = ""

local function send_silent(proto_name, req_obj, refresh_bag)
  local ok, sent_or_err, err_detail = pcall(function()
    local nm = CS.Azur.Gameplay.Core.Net.NetManager
    if nm == nil then return false, "no-NetManager" end
    local pid = CS.Protocal.ProtoID.CSProtoIDType[proto_name]
    if pid == nil then return false, "no-proto-" .. tostring(proto_name) end
    local ch = CS.Lens.Framework.Managers.NetChannel.Main
    if type(nm.SendMessage) == "function" then
      nm.SendMessage(pid, req_obj, make_callback(), false, ch)
      return true
    end
    local inst = nm.Instance
    if inst ~= nil and type(inst.SendMessage) == "function" then
      inst:SendMessage(pid, req_obj, make_callback(), false, ch)
      return true
    end
    return false, "no-SendMessage"
  end)
  if ok and sent_or_err == true then
    M._silent_sent = M._silent_sent + 1
    M._last_silent_err = ""
    if refresh_bag then
      last_bag_full_scan = -100 -- 仅在领暂存/退仓等可能产生新背包种类的操作后主动全扫背包
    end
    return true
  end
  if not ok then
    M._last_silent_err = tostring(sent_or_err)
  elseif err_detail ~= nil and tostring(err_detail) ~= "" then
    M._last_silent_err = tostring(proto_name) .. ":" .. tostring(err_detail)
  else
    M._last_silent_err = tostring(proto_name) .. ":unavailable"
  end
  return false
end

local function fallback_reply(tag)
  M._fallback_sent = M._fallback_sent + 1
  local reason = tostring(M._last_silent_err or "unknown"):gsub("[\r\n|]+", " ")
  return "1|fallback:" .. tostring(tag) .. ":" .. reason
end

function M.harvest(guid)
  local fh, dict = field_house()
  if fh == nil or dict == nil then return "0|no-field-house" end
  local by_pet = false
  if fh.auto ~= nil then
    pcall(function() by_pet = (tonumber(fh.auto.harvestPetGuid) or 0) > 0 end)
  end
  local gnum = tonumber(guid) or 0
  if gnum <= 0 then return "0|bad-guid" end
  local silent_ok = false
  local ok_req, err_req = pcall(function()
    local req = CS.Protocal.Cs.CSHomeHarvest()
    req.buildGuid = gnum
    req.isPet = by_pet
    silent_ok = send_silent("CSProtoFieldHarvest", req, false)
  end)
  if silent_ok then return "1" end
  if not ok_req then M._last_silent_err = tostring(err_req) end
  -- 兼容回退（如离线单测或游戏更新导致直发失败）
  local target = nil
  local e = dict:GetEnumerator()
  while e:MoveNext() do
    local b = e.Current.Value
    if tonumber(b.guid) == gnum then target = b; break end
  end
  pcall(function() e:Dispose() end)
  if target == nil or target.crop == nil then return "0|no-crop" end
  local ok, err = pcall(function()
    target.crop:Req_Harvest(make_callback(), by_pet)
  end)
  if not ok then return "0|" .. tostring(err) end
  return fallback_reply("harvest")
end

function M.harvest_list(guids_csv)
  local fh = field_house()
  if fh == nil then return "0|no-field-house" end
  local by_pet = false
  if fh.auto ~= nil then
    pcall(function() by_pet = (tonumber(fh.auto.harvestPetGuid) or 0) > 0 end)
  end
  local list = {}
  for s in tostring(guids_csv or ""):gmatch("(%d+)") do
    local gnum = tonumber(s) or 0
    if gnum > 0 then list[#list + 1] = gnum end
  end
  if #list == 0 then return "0|empty-list" end
  if #list == 1 then return M.harvest(list[1]) end
  local silent_ok = false
  local ok_req, err_req = pcall(function()
    local req = CS.Protocal.Cs.CSHomeHarvestList()
    local arr = CS.System.Array.CreateInstance(typeof(CS.System.UInt32), #list)
    for i = 1, #list do arr[i - 1] = list[i] end
    req.buildGuids = arr
    req.isPet = by_pet
    silent_ok = send_silent("CSProtoFieldHarvestList", req, false)
  end)
  if silent_ok then return "1" end
  if not ok_req then M._last_silent_err = tostring(err_req) end
  return M.harvest(list[1])
end

function M.claim()
  local fh = field_house()
  if fh == nil then return "0|no-field-house" end
  local auto = fh.auto
  if auto == nil then return "0|no-auto-data" end
  local n = 0
  pcall(function() n = tonumber(auto.rewards.Count) or 0 end)
  if n <= 0 then return "0|no-rewards" end
  local fh_guid = tonumber(fh.guid) or 0
  local silent_ok = false
  if fh_guid > 0 then
    local ok_req, err_req = pcall(function()
      local req = CS.Protocal.Cs.CSUint32()
      req.u32 = fh_guid
      silent_ok = send_silent("CSProtoGetAutoWorkCropReward", req, true)
    end)
    if not ok_req then M._last_silent_err = tostring(err_req) end
  end
  if silent_ok then return "1" end
  local ok, err = pcall(function()
    auto:Req_GetReward(make_action_callback())
  end)
  if not ok then return "0|" .. tostring(err) end
  last_bag_full_scan = -100
  return fallback_reply("claim")
end

function M.operate(op, itemId, itemNum, guid)
  local fh = field_house()
  if fh == nil then return "0|no-field-house" end
  local auto = fh.auto
  if auto == nil then return "0|no-auto-data" end
  local op_num = tonumber(op) == 2 and 2 or 1
  local fh_guid = tonumber(fh.guid) or 0
  local silent_ok = false
  if fh_guid > 0 then
    local ok_req, err_req = pcall(function()
      local req = CS.Protocal.Cs.CSOperateSeedStorehouse()
      req.operateType = op_num
      req.buildGuid = fh_guid
      local item = CS.Protocal.Cs.CommonItem()
      local item_type = 3
      pcall(function()
        if type(L_Const) == "table" and type(L_Const.resType) == "table" then
          local t = tonumber(L_Const.resType.commonItem)
          if t and t > 0 then item_type = t end
        end
      end)
      item.itemtype = item_type
      item.itemid = tonumber(itemId) or 0
      item.itemnum = tonumber(itemNum) or 0
      item.guid = tonumber(guid) or 0
      req.seed = item
      -- 仅退仓（op_num == 2）会把仓库种子放回背包，需要刷新背包全量扫描
      silent_ok = send_silent("CSProtoOperateSeedStorehouse", req, op_num == 2)
    end)
    if not ok_req then M._last_silent_err = tostring(err_req) end
  end
  if silent_ok then return "1" end
  local kind = nil
  if op_num == 2 then
    local ok, v = pcall(function() return CS.Protocal.Cs.HomeOperateAutoWorkType.HoawtDel end)
    if ok then kind = v end
    if kind == nil then
      local okc, cv = pcall(function() return CS.Protocal.Cs.HomeOperateAutoWorkType.__CastFrom(2) end)
      if okc then kind = cv end
    end
  else
    local ok, v = pcall(function() return CS.Protocal.Cs.HomeOperateAutoWorkType.HoawtAdd end)
    if ok then kind = v end
    if kind == nil then
      local okc, cv = pcall(function() return CS.Protocal.Cs.HomeOperateAutoWorkType.__CastFrom(1) end)
      if okc then kind = cv end
    end
  end
  if kind == nil then return "0|no-enum" end
  local ok, err = pcall(function()
    auto:Req_OperateSeed(kind, tonumber(itemId), tonumber(itemNum), tonumber(guid) or 0, make_callback())
  end)
  if not ok then return "0|" .. tostring(err) end
  if op_num == 2 then last_bag_full_scan = -100 end
  return fallback_reply("operate")
end

function M.exchange(guid1, guid2)
  local fh = field_house()
  if fh == nil then return "0|no-field-house" end
  local auto = fh.auto
  if auto == nil then return "0|no-auto-data" end
  local fh_guid = tonumber(fh.guid) or 0
  local silent_ok = false
  if fh_guid > 0 then
    local ok_req, err_req = pcall(function()
      local req = CS.Protocal.Cs.CSExchangeSeedLoc()
      req.buildGuid = fh_guid
      req.guid = tonumber(guid1) or 0
      req.targetGuid = tonumber(guid2) or 0
      silent_ok = send_silent("CSProtoExchangeSeedLoc", req, false)
    end)
    if not ok_req then M._last_silent_err = tostring(err_req) end
  end
  if silent_ok then return "1" end
  local ok, err = pcall(function()
    auto:Req_ExchangeSeed(tonumber(guid1), tonumber(guid2))
  end)
  if not ok then return "0|" .. tostring(err) end
  return fallback_reply("exchange")
end

M._ver = 11
package.loaded["__kogyoku_seedkeeper"] = M
return "ok"
]]

local now = 0
local tick_acc = 0
local next_tick_gap = TICK_GAP
local rules_acc = 0
local last_action_at = -OP_GAP
local retry_at = 0
local lua_mgr = nil
local helper_ready = false
local last_report = ""
local last_state_json = ""
local pending_state_json = nil
local last_state_write_at = -STATE_WRITE_GAP
local pending = nil
local harvest_due = {}
local topup_due = {}
local last_harvest_at = -1e9
local last_claim_at = -1e9
local state = nil
local rules = nil
local last_error = ""
local tick_stage = "idle"
local last_budget_log_at = -10
local fallback_logged_at = {}
local FALLBACK_LOG_GAP = 300.0

local function log_error(ctx, text)
  if text ~= last_error then
    last_error = text
    ctx.log(text)
  end
end

local function report(ctx, text)
  if text ~= last_report then
    last_report = text
    ctx.report("active", text)
  end
end

local function cfg_bool(ctx, key, def)
  local v = ctx.setting(key, def)
  if type(v) == "boolean" then return v end
  local s = tostring(v or ""):lower()
  if s == "true" or s == "1" or s == "yes" then return true end
  if s == "false" or s == "0" or s == "no" then return false end
  return def == true
end

local function cfg_text(ctx, key, def)
  local v = ctx.setting(key, def)
  if v == nil then return def or "" end
  return tostring(v)
end

local function cfg_num(ctx, key, def, lo, hi)
  local v = tonumber(ctx.setting(key, def))
  if v == nil then v = def end
  if lo ~= nil and v < lo then v = lo end
  if hi ~= nil and v > hi then v = hi end
  return math.floor(v)
end

local function split_tokens(raw)
  local out = {}
  -- 先把中文逗号/分号与竖线统一成 ASCII 逗号，避免多字节字符放进 Lua 字符集时按字节误拆。
  local s = tostring(raw or "")
  s = s:gsub("，", ","):gsub("；", ","):gsub(";", ","):gsub("|", ",")
  for token in s:gmatch("[^,]+") do
    local t = token:match("^%s*(.-)%s*$")
    if t ~= "" then out[#out + 1] = t end
  end
  return out
end

local function parse_star_priority(ctx)
  local raw = tostring(cfg_text(ctx, "star_priority", "high"))
  raw = raw:match("^%s*(.-)%s*$") or ""
  raw = raw:lower()
  if raw == "low" or raw == "asc" or raw == "ascending" or raw == "低星" or raw == "低星优先" then
    return "low"
  end
  return "high"
end

local function parse_rules(ctx)
  local targets = split_tokens(cfg_text(ctx, "target_crops", DEFAULT_TARGETS))
  local fallback = split_tokens(cfg_text(ctx, "fallback_crops", ""))
  return {
    targets = targets,
    fallback = fallback,
    star_priority = parse_star_priority(ctx),
    auto_harvest = cfg_bool(ctx, "auto_harvest", true),
    auto_claim = cfg_bool(ctx, "auto_claim", true),
    harvest_interval = cfg_num(ctx, "harvest_interval_sec", 0, 0, 3600),
    claim_interval = cfg_num(ctx, "claim_interval_sec", 0, 0, 3600),
  }
end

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

local function install_helper(g)
  local res = lua_exec(g, GAME_HELPER_SRC)
  if res == "ok" then
    helper_ready = true
    return true
  end
  helper_ready = false
  return false
end

-- 正常情况下每帧只做一次 DoString；不再每帧先发一次版本探测。
-- 如果游戏 Lua 侧被清空或版本升级导致取不到最新 helper，再重新安装并重试一次。
local function call_helper(g, expr)
  if not helper_ready and not install_helper(g) then return nil end
  local code = 'local M=package.loaded["__kogyoku_seedkeeper"]; if not M or M._ver~=' .. HELPER_VER .. ' then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
  local res = lua_exec(g, code)
  if (res == nil or res == "" or res == RELOAD_SENTINEL) and install_helper(g) then
    res = lua_exec(g, code)
  end
  if res == RELOAD_SENTINEL then return nil end
  return res
end

local function parse_state(raw)
  local st = {
    field_guid = 0, max_slots = DEFAULT_MAX_SLOTS, server_now = 0, warehouse = {}, bag = {}, bag_by_id = {},
    rewards = 0, mature = {}, mature_set = {}, crops = {}, warehouse_sig = "", full_sig = "",
    error = nil, initializing = false, init_remaining = 0,
  }
  if type(raw) ~= "string" or raw == "" then
    st.error = "状态读取失败"
    return st
  end
  if raw:sub(1, 5) == "INIT|" then
    st.initializing = true
    st.init_remaining = tonumber(raw:match("^INIT|(%d+)")) or 0
    return st
  end
  if raw:sub(1, 4) == "ERR|" then
    st.error = raw
    return st
  end
  local wparts = {}
  local bparts = {}
  local mparts = {}
  for line in raw:gmatch("[^\n]+") do
    local tag = line:sub(1, 1)
    if tag == "F" then
      local guid, maxSlots, srvNow = line:match("^F|(%d+)|(%d+)|(%d+)$")
      if not guid then
        guid, maxSlots = line:match("^F|(%d+)|(%d+)$")
      end
      if guid then st.field_guid = tonumber(guid) or 0 end
      if maxSlots and tonumber(maxSlots) and tonumber(maxSlots) > 0 then
        st.max_slots = tonumber(maxSlots)
      end
      if srvNow then st.server_now = tonumber(srvNow) or 0 end
    elseif tag == "W" then
      local sid, snum, sguid, cid, star, name = line:match("^W|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)|(.*)$")
      if sid then
        local num = tonumber(snum) or 0
        local guid = tonumber(sguid) or 0
        if num > 0 and guid > 0 then
          local entry = {
            id = tonumber(sid), num = num, guid = guid,
            crop_id = tonumber(cid) or 0, star = tonumber(star) or 0, name = name or "",
          }
          st.warehouse[#st.warehouse + 1] = entry
          wparts[#wparts + 1] = string.format("%d:%d:%d", entry.id, entry.num, entry.guid)
        end
      end
    elseif tag == "B" then
      local sid, snum, cid, star, name = line:match("^B|(%d+)|(%d+)|(%d+)|(%d+)|(.*)$")
      if sid then
        local entry = {
          id = tonumber(sid), num = tonumber(snum) or 0,
          crop_id = tonumber(cid) or 0, star = tonumber(star) or 0, name = name or "",
        }
        st.bag[#st.bag + 1] = entry
        st.bag_by_id[entry.id] = entry
        bparts[#bparts + 1] = string.format("%d:%d", entry.id, entry.num)
      end
    elseif tag == "R" then
      local n = line:match("^R|(%d+)$")
      if n then st.rewards = tonumber(n) or 0 end
    elseif tag == "H" then
      local guid = line:match("^H|(%d+)$")
      if guid then
        local gval = tonumber(guid) or 0
        if gval > 0 and not st.mature_set[gval] then
          st.mature_set[gval] = true
          st.mature[#st.mature + 1] = gval
          mparts[#mparts + 1] = tostring(gval)
        end
      end
    elseif tag == "C" then
      local bid, fin, stn = line:match("^C|(%d+)|(%d+)|(%d+)$")
      if bid then
        st.crops[#st.crops + 1] = {
          build_id = tonumber(bid) or 0,
          finish_time = tonumber(fin) or 0,
          state = tonumber(stn) or 0,
        }
      end
    end
  end
  table.sort(mparts)
  st.warehouse_sig = table.concat(wparts, ";")
  st.full_sig = st.warehouse_sig .. "|" .. table.concat(bparts, ";") .. "|" .. tostring(st.rewards) .. "|" .. table.concat(mparts, ",")
  return st
end

local function norm_name(s)
  return tostring(s or ""):match("^%s*(.-)%s*$")
end

local function token_matches(token, rec)
  local t = norm_name(token)
  if t == "" then return false end
  if t:match("^%d+$") then
    return rec.crop_id == tonumber(t)
  end
  local name = norm_name(rec.name)
  if name == "" then return false end
  return name == t or name:lower() == t:lower()
end

local function resolve_rank(tokens, rec)
  for i, token in ipairs(tokens or {}) do
    if token_matches(token, rec) then return i end
  end
  return nil
end

local function collect_types(st)
  local types = {}
  for _, e in ipairs(st.warehouse) do
    if not types[e.id] then
      types[e.id] = { id = e.id, crop_id = e.crop_id, star = e.star, name = e.name, in_wh = true }
    else
      types[e.id].in_wh = true
    end
  end
  for _, e in ipairs(st.bag) do
    if not types[e.id] then
      types[e.id] = { id = e.id, crop_id = e.crop_id, star = e.star, name = e.name, in_bag = true }
    else
      types[e.id].in_bag = true
    end
  end
  return types
end

-- 月麻（cropID=11，无星级且最低需求）始终固定排在最后，不受星级模式与列表顺序影响。
local BOTTOM_CROP_ID = 11

-- 其他无星级作物（cropStar=0，如云棉）与 1★ 同档参与排序：
-- 高星优先时排在 2★ 及以上之后，低星优先时与 1★ 同属最低档；同档再按作物配置列表顺序，
-- 因此把云棉放在列表里 1★ 作物前面即可让它先于 1★ 水灵瓜、红萝、南瓜等播种。
local function star_tier(star)
  local n = tonumber(star) or 0
  if n <= 0 then return 1 end
  return n
end

local function priority_less(a, b, low_first)
  local a_bottom = tonumber(a.crop_id) == BOTTOM_CROP_ID
  local b_bottom = tonumber(b.crop_id) == BOTTOM_CROP_ID
  if a_bottom ~= b_bottom then return b_bottom end
  local as, bs = star_tier(a.star), star_tier(b.star)
  if as ~= bs then
    if low_first then return as < bs end
    return as > bs
  end
  if a.rank ~= b.rank then return a.rank < b.rank end
  return a.id < b.id
end

local function build_plan(st, rules, wait_claim)
  local types = collect_types(st)
  local target_list, fallback_list = {}, {}
  for _, rec in pairs(types) do
    local trank = resolve_rank(rules.targets, rec)
    if trank ~= nil then
      target_list[#target_list + 1] = {
        id = rec.id, crop_id = rec.crop_id, star = rec.star, name = rec.name, rank = trank,
      }
    else
      local frank = resolve_rank(rules.fallback, rec)
      if frank ~= nil then
        fallback_list[#fallback_list + 1] = {
          id = rec.id, crop_id = rec.crop_id, star = rec.star, name = rec.name, rank = frank,
          in_wh = rec.in_wh == true,
        }
      end
    end
  end
  local low_first = rules.star_priority == "low"
  table.sort(target_list, function(a, b) return priority_less(a, b, low_first) end)
  table.sort(fallback_list, function(a, b) return priority_less(a, b, low_first) end)

  local desired_ids, desired_set, active_ids, preserve_set = {}, {}, {}, {}
  local mode

  if #target_list > 0 then
    mode = "target"
    local min_target_star = nil
    for i, rec in ipairs(target_list) do
      if i > st.max_slots then break end
      desired_ids[#desired_ids + 1] = rec.id
      active_ids[#active_ids + 1] = rec.id
      desired_set[rec.id] = true
      local star = star_tier(rec.star)
      if min_target_star == nil or star < min_target_star then
        min_target_star = star
      end
    end
    -- 仓库里原本已有的兜底种子中，不会抢占目标播种顺序的直接保留在目标后面，
    -- 避免零星回流 1 颗目标种子时反复清空再塞满整仓。
    -- 高星优先（游戏按星级→槽位取种）：仅剔除星级严格高于最低目标星级的兜底；
    -- 低星优先（游戏关闭优先高星，按槽位 1→12 取种）：只需不超最大槽位数，目标放最前即可。
    local slots_left = st.max_slots - #desired_ids
    if slots_left > 0 then
      local kept = 0
      for _, rec in ipairs(fallback_list) do
        if kept >= slots_left then break end
        if rec.in_wh then
          local fstar = star_tier(rec.star)
          local can_keep
          if low_first then
            can_keep = true
          else
            can_keep = (min_target_star ~= nil and fstar <= min_target_star)
          end
          if can_keep then
            desired_ids[#desired_ids + 1] = rec.id
            desired_set[rec.id] = true
            preserve_set[rec.id] = true
            kept = kept + 1
          end
        end
      end
    end
    return {
      mode = mode,
      desired_ids = desired_ids,
      desired_set = desired_set,
      active_ids = active_ids,
      preserve_set = preserve_set,
      sort_count = #active_ids,
      has_target = true,
    }
  end

  if st.rewards > 0 and (not rules.auto_claim or wait_claim ~= false) then
    mode = "target"
    if rules.auto_claim then
      -- 即将先领取暂存奖励：暂不清空已在仓库里的兜底，待领完确认是否真的掉了目标种子再调仓。
      for _, rec in ipairs(fallback_list) do
        if #desired_ids >= st.max_slots then break end
        if rec.in_wh then
          desired_ids[#desired_ids + 1] = rec.id
          desired_set[rec.id] = true
          preserve_set[rec.id] = true
        end
      end
    end
    return {
      mode = mode,
      desired_ids = desired_ids,
      desired_set = desired_set,
      active_ids = active_ids,
      preserve_set = preserve_set,
      sort_count = 0,
      has_target = false,
    }
  end

  if #fallback_list > 0 then
    mode = "fallback"
    for i, rec in ipairs(fallback_list) do
      if i > st.max_slots then break end
      desired_ids[#desired_ids + 1] = rec.id
      active_ids[#active_ids + 1] = rec.id
      desired_set[rec.id] = true
    end
  else
    mode = "idle"
  end
  return {
    mode = mode,
    desired_ids = desired_ids,
    desired_set = desired_set,
    active_ids = active_ids,
    preserve_set = preserve_set,
    sort_count = #desired_ids,
    has_target = false,
  }
end

local function next_warehouse_action(st, plan)
  local desired_set = plan.desired_set
  local active_ids = plan.active_ids or plan.desired_ids
  local wh_by_id = {}
  for _, e in ipairs(st.warehouse) do
    if desired_set[e.id] and not wh_by_id[e.id] then
      wh_by_id[e.id] = e
    else
      -- 不在目标/保留集合内、或同类型重复槽位：退回背包
      return {
        kind = "del", key = "del:" .. tostring(e.id) .. ":" .. tostring(e.guid),
        item_id = e.id, item_num = e.num, guid = e.guid,
        text = string.format("退回种子 %s ×%d", e.name ~= "" and e.name or tostring(e.id), e.num),
      }
    end
  end
  -- 先把需要入仓的新种子类型补成新槽位（仅补主动列表，不给保留兜底额外搬运）。
  for _, id in ipairs(active_ids) do
    if not wh_by_id[id] then
      local bag = st.bag_by_id[id]
      if bag and bag.num > 0 then
        local key = "add:" .. tostring(id) .. ":0"
        local cd = topup_due[key]
        if cd and cd.bag_num ~= nil and bag.num ~= cd.bag_num then
          topup_due[key] = nil
          cd = nil
        end
        if not cd or now >= cd.until_at then
          return {
            kind = "add", key = key,
            item_id = id, item_num = bag.num, guid = 0, bag_num = bag.num,
            text = string.format("补入种子 %s ×%d", bag.name ~= "" and bag.name or tostring(id), bag.num),
          }
        end
      end
    end
  end
  -- 再把背包里同类型的种子合并到已有槽位（带槽位 guid 的 HoawtAdd 由服务端叠加数量）。
  for _, id in ipairs(active_ids) do
    local slot = wh_by_id[id]
    local bag = st.bag_by_id[id]
    if slot and bag and bag.num > 0 then
      local key = "add:" .. tostring(id) .. ":" .. tostring(slot.guid)
      local cd = topup_due[key]
      if cd and slot.num < cd.slot_num then
        topup_due[key] = nil
        cd = nil
      end
      if not cd or now >= cd.until_at then
        return {
          kind = "add", key = key,
          item_id = id, item_num = bag.num, guid = slot.guid, slot_num = slot.num,
          text = string.format("补入种子 %s ×%d", bag.name ~= "" and bag.name or tostring(id), bag.num),
        }
      end
    end
  end
  -- 集合一致后检查前 sort_count 个槽位顺序（目标混编时只把已在仓库里的目标按优先级排到最前，
  -- 不重排后方保留兜底，也不因个别新槽种子暂时入仓冷却而阻塞已在仓目标排序）。
  local sort_count = plan.sort_count or #plan.desired_ids
  if sort_count > 0 and #st.warehouse > 1 then
    local present_targets = {}
    for i = 1, sort_count do
      local want = plan.desired_ids[i]
      if want and wh_by_id[want] then
        present_targets[#present_targets + 1] = want
      end
    end
    for i = 1, #present_targets do
      local want = present_targets[i]
      local cur = st.warehouse[i]
      if cur and cur.id ~= want then
        local target = wh_by_id[want]
        if target and cur.guid ~= target.guid then
          return {
            kind = "exchange", key = "ex:" .. tostring(cur.guid) .. ":" .. tostring(target.guid),
            guid1 = cur.guid, guid2 = target.guid,
            text = "调整种子仓槽位顺序",
          }
        end
        break
      end
    end
  end
  return nil
end

local function flush_runtime_state(ctx, payload, force)
  if payload == nil then return end
  if not force and now - last_state_write_at < STATE_WRITE_GAP then return end
  pending_state_json = nil
  last_state_json = payload
  last_state_write_at = now
  pcall(ctx.write_state, "runtime.json", payload)
end

local function json_quote(s)
  return '"' .. tostring(s or ""):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("\n", "\\n") .. '"'
end

local function json_str_array(list)
  local out = {}
  for _, v in ipairs(list or {}) do out[#out + 1] = json_quote(v) end
  return "[" .. table.concat(out, ",") .. "]"
end

local function write_runtime_state(ctx, info)
  if not ctx or type(ctx.write_state) ~= "function" or not state then return end
  local wh_ids = {}
  local wh_items = {}
  for _, e in ipairs(state.warehouse) do
    wh_ids[#wh_ids + 1] = tostring(e.id)
    wh_items[#wh_items + 1] = string.format("[%d,%d,%d,%d]", e.id, e.num, e.crop_id, e.star)
  end
  local bag_sorted = {}
  for _, e in ipairs(state.bag) do bag_sorted[#bag_sorted + 1] = e end
  table.sort(bag_sorted, function(a, b) return a.id < b.id end)
  local bag_items = {}
  for _, e in ipairs(bag_sorted) do
    bag_items[#bag_items + 1] = string.format("[%d,%d,%d,%d]", e.id, e.num, e.crop_id, e.star)
  end
  local crops_sorted = {}
  for _, c in ipairs(state.crops or {}) do crops_sorted[#crops_sorted + 1] = c end
  table.sort(crops_sorted, function(a, b)
    if a.build_id ~= b.build_id then return a.build_id < b.build_id end
    if a.finish_time ~= b.finish_time then return a.finish_time < b.finish_time end
    return a.state < b.state
  end)
  local crop_items = {}
  for _, c in ipairs(crops_sorted) do
    crop_items[#crop_items + 1] = string.format("[%d,%d,%d]", c.build_id, c.finish_time, c.state)
  end
  local r = rules or {}
  local payload = string.format(
    '{"schema":2,"mode":%s,"warehouse":%d,"max_slots":%d,"rewards":%d,"mature":%d,"warehouse_ids":[%s],"warehouse_items":[%s],"bag_items":[%s],"crops":[%s],"star_priority":%s,"auto_claim":%s,"target_crops":%s,"fallback_crops":%s,"status":%s}',
    json_quote(info.mode or "unknown"),
    #state.warehouse,
    state.max_slots,
    state.rewards,
    #state.mature,
    table.concat(wh_ids, ","),
    table.concat(wh_items, ","),
    table.concat(bag_items, ","),
    table.concat(crop_items, ","),
    json_quote(r.star_priority or "high"),
    (r.auto_claim == false) and "false" or "true",
    json_str_array(r.targets),
    json_str_array(r.fallback),
    json_quote(info.text or "")
  )
  if payload == last_state_json then
    pending_state_json = nil
    return
  end
  pending_state_json = payload
  -- 状态文件写入走同步落盘，限制频率，避免频繁切换文案时在回调内触发磁盘抖动。
  flush_runtime_state(ctx, pending_state_json, false)
end

local function set_pending(action, sig_kind)
  pending = {
    base_wh = state and state.warehouse_sig or "",
    base_rewards = state and state.rewards or 0,
    base_mature = (state and action.guid and state.mature_set[action.guid]) and true or false,
    started_at = now,
    deadline = now + OP_TIMEOUT,
    sig_kind = sig_kind,
  }
  for k, v in pairs(action) do pending[k] = v end
  last_action_at = now
end

local function pending_resolved()
  if not pending or not state then return false end
  if pending.kind == "harvest" then
    return not state.mature_set[pending.guid]
  elseif pending.kind == "harvest_list" then
    local done_cnt = 0
    for _, guid in ipairs(pending.guids or {}) do
      if not state.mature_set[guid] then done_cnt = done_cnt + 1 end
    end
    return done_cnt == #(pending.guids or {}) or (done_cnt > 0 and (now - (pending.started_at or now)) >= 0.8)
  elseif pending.kind == "claim" then
    return state.rewards < pending.base_rewards or state.rewards == 0
  else
    return state.warehouse_sig ~= pending.base_wh
  end
end

local function send_action(ctx, g, action)
  local expr
  if action.kind == "harvest" then
    expr = string.format("harvest(%d)", action.guid)
  elseif action.kind == "harvest_list" then
    local parts = {}
    for i, guid in ipairs(action.guids or {}) do parts[i] = tostring(guid) end
    expr = string.format("harvest_list(%q)", table.concat(parts, ","))
  elseif action.kind == "claim" then
    expr = "claim()"
  elseif action.kind == "add" then
    expr = string.format("operate(1,%d,%d,%d)", action.item_id, action.item_num, tonumber(action.guid) or 0)
  elseif action.kind == "del" then
    expr = string.format("operate(2,%d,%d,%d)", action.item_id, action.item_num, action.guid)
  elseif action.kind == "exchange" then
    expr = string.format("exchange(%d,%d)", action.guid1, action.guid2)
  else
    return false
  end
  -- 先登记 pending 再发请求：即使本帧在请求返回后被预算保护中断，
  -- 下一帧也会按已发出来等待状态变化，不会重复发同一个操作。
  set_pending(action, action.kind)
  local res = call_helper(g, expr)
  if res == "1" then
    return true
  end
  if type(res) == "string" and res:sub(1, 11) == "1|fallback:" then
    local detail = res:sub(12)
    local tag = detail:match("^([^:]+)") or action.kind
    local last_t = fallback_logged_at[tag]
    if last_t == nil or (now - last_t) >= FALLBACK_LOG_GAP then
      fallback_logged_at[tag] = now
      ctx.log(string.format("静默无遮罩发包回退[%s]：%s（已退回游戏原生接口，若频繁出现请检查协议变更）",
        action.text or tag, detail))
    end
    return true
  end
  pending = nil
  if action.kind == "add" and action.key then
    topup_due[action.key] = {
      until_at = now + TOPUP_FAIL_COOLDOWN,
      slot_num = action.slot_num or 0,
      bag_num = action.bag_num,
    }
  end
  local msg = tostring(res or "helper nil")
  log_error(ctx, string.format("操作失败[%s]：%s", action.text or action.kind, msg))
  retry_at = now + FAIL_RETRY
  return false
end

local function effective_claim_cooldown()
  local iv = (rules and rules.claim_interval) or 0
  if iv > CLAIM_COOLDOWN then return iv end
  return CLAIM_COOLDOWN
end

local function harvest_interval_remaining()
  local iv = (rules and rules.harvest_interval) or 0
  if iv <= 0 then return 0 end
  local rem = (last_harvest_at + iv) - now
  if rem > 0 then return rem end
  return 0
end

local function claim_interval_remaining()
  local cd = effective_claim_cooldown()
  local rem = (last_claim_at + cd) - now
  if rem > 0 then return rem end
  return 0
end

local function should_wait_claim_before_fallback()
  return claim_interval_remaining() <= CLAIM_COOLDOWN
end

local function choose_action(ctx, st, plan)
  if now < retry_at then return nil end
  -- 1. 尚无目标种子且暂存领奖冷却已到时，先领暂存再决定是否动仓，避免空跑清仓再回填；
  --    若配置了领取暂存间隔且尚在冷却期内，严格遵守间隔，不提前领奖弹经验。
  if not plan.has_target and rules.auto_claim and st.rewards > 0 and claim_interval_remaining() <= 0 then
    return { kind = "claim", key = "claim", text = string.format("领取暂存奖励（%d 项）", st.rewards) }
  end
  -- 2. 种子仓库清理/补入/排序优先级最高，避免错误种子被种下。
  local wh = next_warehouse_action(st, plan)
  if wh then return wh end
  -- 3. 暂存奖励里有收获产物/种子时按配置间隔领取。
  if rules.auto_claim and st.rewards > 0 and claim_interval_remaining() <= 0 then
    return { kind = "claim", key = "claim", text = string.format("领取暂存奖励（%d 项）", st.rewards) }
  end
  -- 4. 自动收获成熟作物（配置了收获间隔时攒批到点用批量收获协议一次收完，大幅减少经验弹窗刷屏）。
  if rules.auto_harvest and #st.mature > 0 and harvest_interval_remaining() <= 0 then
    local ready = {}
    for _, guid in ipairs(st.mature) do
      local due = harvest_due[guid] or 0
      if now >= due then
        ready[#ready + 1] = guid
        if #ready >= 32 then break end
      end
    end
    if #ready == 1 then
      local guid = ready[1]
      return { kind = "harvest", key = "harvest:" .. tostring(guid), guid = guid, text = "收获成熟作物" }
    elseif #ready > 1 then
      return {
        kind = "harvest_list",
        key = "harvest_list:" .. tostring(ready[1]) .. ":" .. tostring(#ready),
        guids = ready,
        text = string.format("批量收获成熟作物（%d 块）", #ready),
      }
    end
  end
  return nil
end

local function status_text(st, plan, action_text)
  local mode_text
  if plan.mode == "target" then
    if st.rewards > 0 then mode_text = "目标模式（有待领取暂存）"
    else mode_text = "目标模式" end
  elseif plan.mode == "fallback" then
    mode_text = "兜底模式（目标种子已耗尽）"
  else
    mode_text = "空闲"
  end
  local text = string.format("%s · 种子仓 %d/%d", mode_text, #st.warehouse, st.max_slots)
  if st.rewards > 0 then
    local c_rem = rules and rules.auto_claim and claim_interval_remaining() or 0
    if c_rem >= 1 and (rules and (rules.claim_interval or 0) > 0) then
      text = text .. string.format(" · 暂存 %d 项（%ds后领）", st.rewards, math.ceil(c_rem))
    else
      text = text .. string.format(" · 暂存 %d 项", st.rewards)
    end
  end
  if #st.mature > 0 then
    local h_rem = rules and rules.auto_harvest and harvest_interval_remaining() or 0
    if h_rem >= 1 and (rules and (rules.harvest_interval or 0) > 0) then
      text = text .. string.format(" · 待收获 %d（%ds后收）", #st.mature, math.ceil(h_rem))
    else
      text = text .. string.format(" · 待收获 %d", #st.mature)
    end
  end
  if action_text and action_text ~= "" then text = text .. " · " .. action_text end
  if now < retry_at and last_error ~= "" then text = text .. " · 重试中" end
  return text
end

function mod.on_start(ctx)
  now = 0
  tick_acc = 0
  next_tick_gap = TICK_GAP
  rules_acc = 0
  last_action_at = -OP_GAP
  retry_at = 0
  lua_mgr = nil
  helper_ready = false
  last_report = ""
  last_state_json = ""
  pending_state_json = nil
  last_state_write_at = -STATE_WRITE_GAP
  pending = nil
  harvest_due = {}
  topup_due = {}
  last_harvest_at = -1e9
  last_claim_at = -1e9
  state = nil
  rules = parse_rules(ctx)
  last_error = ""
  tick_stage = "idle"
  last_budget_log_at = -10
  fallback_logged_at = {}
  report(ctx, "等待进入大世界")
end

local function tick_body(ctx, step)
  rules_acc = rules_acc + step
  tick_stage = "config"
  if rules == nil or rules_acc >= RULES_GAP then
    rules = parse_rules(ctx)
    rules_acc = 0
  end

  tick_stage = "world"
  if not ctx.world_ready() then
    pending = nil
    state = nil
    report(ctx, "等待进入大世界")
    return
  end

  tick_stage = "state"
  local g = ctx.game
  local raw = call_helper(g, "state()")
  if raw == nil then
    report(ctx, "等待游戏 Lua 环境")
    return
  end
  tick_stage = "parse"
  state = parse_state(raw)
  if state.error then
    pending = nil
    report(ctx, "等待耕作小屋数据")
    return
  end
  if state.initializing then
    pending = nil
    report(ctx, string.format("建立种子索引中（剩余 %d 项）", state.init_remaining))
    return
  end

  tick_stage = "pending"
  if pending then
    if pending_resolved() then
      if pending.kind == "harvest" then
        harvest_due[pending.guid] = now + HARVEST_COOLDOWN
        last_harvest_at = now
      elseif pending.kind == "harvest_list" then
        for _, guid in ipairs(pending.guids or {}) do
          harvest_due[guid] = now + HARVEST_COOLDOWN
        end
        last_harvest_at = now
      elseif pending.kind == "claim" then
        last_claim_at = now
      elseif pending.kind == "add" and pending.key then
        topup_due[pending.key] = nil
      end
      pending = nil
      last_error = ""
    elseif now >= pending.deadline then
      if pending.kind == "harvest" then
        harvest_due[pending.guid or 0] = now + HARVEST_COOLDOWN
        last_harvest_at = now
      elseif pending.kind == "harvest_list" then
        for _, guid in ipairs(pending.guids or {}) do
          harvest_due[guid] = now + HARVEST_COOLDOWN
        end
        last_harvest_at = now
      elseif pending.kind == "claim" then
        last_claim_at = now
      elseif pending.kind == "add" and pending.key then
        topup_due[pending.key] = {
          until_at = now + TOPUP_FAIL_COOLDOWN,
          slot_num = pending.slot_num or 0,
          bag_num = pending.bag_num,
        }
      end
      local code_note = ""
      local ns = call_helper(g, "net_status()")
      if type(ns) == "string" then
        local _, code_s = ns:match("^(%d+)|(-?%d+)$")
        local code_n = tonumber(code_s) or 0
        if code_n ~= 0 then code_note = string.format("（服务端返回 code=%d）", code_n) end
      end
      log_error(ctx, string.format("操作超时[%s]%s，稍后重试", pending.text or pending.kind, code_note))
      pending = nil
      retry_at = now + FAIL_RETRY
    else
      tick_stage = "plan"
      local plan = build_plan(state, rules, should_wait_claim_before_fallback())
      local text = status_text(state, plan, pending.text)
      tick_stage = "write"
      write_runtime_state(ctx, { mode = plan.mode, text = text })
      report(ctx, text)
      return
    end
  end

  -- 清理过期的作物冷却表与叠加补入退避表
  for guid, until_at in pairs(harvest_due) do
    if until_at <= now and not state.mature_set[guid] then harvest_due[guid] = nil end
  end
  for key, cd in pairs(topup_due) do
    if cd.until_at <= now then topup_due[key] = nil end
  end

  tick_stage = "plan"
  local plan = build_plan(state, rules, should_wait_claim_before_fallback())
  local action = choose_action(ctx, state, plan)
  if action and now - last_action_at >= OP_GAP then
    tick_stage = "action:" .. tostring(action.kind)
    if send_action(ctx, g, action) then
      local text = status_text(state, plan, action.text)
      tick_stage = "write"
      write_runtime_state(ctx, { mode = plan.mode, text = text })
      report(ctx, text)
      return
    end
    action = nil
  end

  tick_stage = "write"
  local text = status_text(state, plan, nil)
  write_runtime_state(ctx, { mode = plan.mode, text = text })
  report(ctx, text)
  -- 空闲稳态自适应降频：无在途操作、无待立即执行的收获/领奖/重排、且 6 秒内无作物即将成熟（且未处于长间隔等待）时退避到 2.5s，减少游戏 GC 压力。
  local harvest_waiting = rules.auto_harvest and #state.mature > 0 and harvest_interval_remaining() <= 0
  local claim_waiting = rules.auto_claim and state.rewards > 0 and claim_interval_remaining() <= 0
  local busy = pending ~= nil or action ~= nil or harvest_waiting or claim_waiting or now < retry_at
  if not busy and rules.auto_harvest and harvest_interval_remaining() <= IMMINENT_MATURE_SEC and (state.server_now or 0) > 0 and state.crops then
    for _, c in ipairs(state.crops) do
      local fin = c.finish_time or 0
      local rem = fin - state.server_now
      if fin > 0 and (c.state or 0) ~= 4 and rem >= -10 and rem <= IMMINENT_MATURE_SEC then
        busy = true
        break
      end
    end
  end
  next_tick_gap = busy and TICK_GAP or IDLE_TICK_GAP
end

function mod.on_tick(ctx, dt)
  local step = math.min(math.max(dt or 0, 0), 1.0)
  now = now + step
  tick_acc = tick_acc + step
  if tick_acc < next_tick_gap then return end
  local elapsed = tick_acc
  tick_acc = 0
  next_tick_gap = TICK_GAP

  -- 新版双时钟宿主（提供 budget_info）已在 bootstrap 层区分 wall/cpu 超时并容错，直接交由宿主处理，
  -- 避免在模组侧吞掉错误导致宿主的 CPU 连续超时计数被清零。
  if type(ctx.budget_info) == "function" then
    tick_body(ctx, elapsed)
    return
  end

  -- 兼容旧版单时钟宿主：把单帧 100ms 预算超时收敛为“跳过这一帧”，保留 pending/状态。
  local ok, err = xpcall(function() tick_body(ctx, elapsed) end, function(e) return tostring(e) end)
  if not ok then
    local msg = tostring(err or "unknown error")
    if msg:find("100 ms execution budget", 1, true) then
      if now - last_budget_log_at >= 5 then
        last_budget_log_at = now
        ctx.log(string.format("回调超出 100ms 预算，已跳过本帧并继续运行（阶段：%s）", tostring(tick_stage)))
      end
      report(ctx, "本帧超出回调预算，已自动跳过并继续运行")
    else
      error(msg, 0)
    end
  end
end

function mod.on_stop(ctx)
  pending = nil
  lua_mgr = nil
  helper_ready = false
  state = nil
  pending_state_json = nil
  if ctx and type(ctx.write_state) == "function" then
    pcall(ctx.write_state, "runtime.json",
      '{"schema":1,"mode":"stopped","warehouse":0,"max_slots":12,"rewards":0,"mature":0,"warehouse_ids":[],"status":"已停止"}')
  end
  return true
end

return mod
