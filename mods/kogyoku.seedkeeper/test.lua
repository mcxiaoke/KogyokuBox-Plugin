-- 离线行为测试：用假 LuaManager 跑种子仓托管状态机，不依赖游戏。
local path = arg and arg[0] and arg[0]:gsub("test%.lua$", "main.lua") or "main.lua"
local mod = assert(loadfile(path))()

local META = {
  [310001] = { crop = 1, star = 1, name = "金麦" },
  [310002] = { crop = 1, star = 2, name = "金麦" },
  [310003] = { crop = 1, star = 3, name = "金麦" },
  [310004] = { crop = 1, star = 4, name = "金麦" },
  [310005] = { crop = 1, star = 5, name = "金麦" },
  [311909] = { crop = 8, star = 1, name = "派派" },
  [311910] = { crop = 8, star = 2, name = "派派" },
  [311911] = { crop = 8, star = 3, name = "派派" },
  [311912] = { crop = 8, star = 4, name = "派派" },
  [311913] = { crop = 8, star = 5, name = "派派" },
  [310026] = { crop = 6, star = 1, name = "红茄" },
  [310027] = { crop = 6, star = 2, name = "红茄" },
  [310030] = { crop = 6, star = 5, name = "红茄" },
  [310016] = { crop = 4, star = 1, name = "新月薯" },
  [310017] = { crop = 4, star = 2, name = "新月薯" },
  [310020] = { crop = 4, star = 5, name = "新月薯" },
  [310006] = { crop = 2, star = 1, name = "丰盈玉米" },
  [310007] = { crop = 2, star = 2, name = "丰盈玉米" },
  [310008] = { crop = 2, star = 3, name = "丰盈玉米" },
  [310009] = { crop = 2, star = 4, name = "丰盈玉米" },
  [310031] = { crop = 9, star = 1, name = "水灵瓜" },
  [310032] = { crop = 9, star = 2, name = "水灵瓜" },
  [310033] = { crop = 9, star = 3, name = "水灵瓜" },
  [310046] = { crop = 10, star = 1, name = "金沙南瓜" },
  [310011] = { crop = 3, star = 1, name = "脆心红萝" },
  [310012] = { crop = 3, star = 2, name = "脆心红萝" },
  [310901] = { crop = 11, star = 0, name = "月麻" },
  [310902] = { crop = 12, star = 0, name = "云棉" },
}

local function new_env(opts)
  opts = opts or {}
  local settings = {
    target_crops = opts.target_crops or "1,8,6,4",
    fallback_crops = opts.fallback_crops or "",
    star_priority = opts.star_priority,
    auto_harvest = opts.auto_harvest,
    auto_claim = opts.auto_claim,
    harvest_interval_sec = opts.harvest_interval_sec,
    claim_interval_sec = opts.claim_interval_sec,
  }
  local state = {
    helper_loaded = false,
    field_guid = 6672,
    max_slots = opts.max_slots or 12,
    warehouse = {},
    bag = {},
    rewards = 0,
    mature = {},
    next_guid = 500,
    calls = { harvest = 0, claim = 0, add = 0, del = 0, exchange = 0 },
    files = {},
    fail_add = false,
    fail_harvest = false,
    inject_budget_once = false,
    budget_errors = 0,
    harvest_guid = opts.harvest_guid or 9001,
    daily_claim_target = opts.claim_target,
    deny_add_ids = opts.deny_add_ids,
    net_code = opts.net_code or 0,
  }
  if opts.warehouse then
    for _, e in ipairs(opts.warehouse) do
      local g = e[3] or state.next_guid
      state.warehouse[#state.warehouse + 1] = { id = e[1], num = e[2], guid = g }
      if g >= state.next_guid then
        state.next_guid = g + 1
      else
        state.next_guid = state.next_guid + 1
      end
    end
  end
  if opts.bag then
    for id, num in pairs(opts.bag) do
      state.bag[id] = num
    end
  end
  if opts.rewards then state.rewards = opts.rewards end
  if opts.mature then
    for _, guid in ipairs(opts.mature) do state.mature[guid] = true end
  end
  if opts.mature and #opts.mature > 0 then
    state.harvest_guid = opts.mature[1]
  end

  local function serialize()
    local out = {}
    if state.server_now then
      out[#out + 1] = string.format("F|%d|%d|%d", state.field_guid, state.max_slots, state.server_now)
    else
      out[#out + 1] = string.format("F|%d|%d", state.field_guid, state.max_slots)
    end
    for _, e in ipairs(state.warehouse) do
      local m = META[e.id] or { crop = 0, star = 0, name = "未知" }
      out[#out + 1] = string.format("W|%d|%d|%d|%d|%d|%s", e.id, e.num, e.guid, m.crop, m.star, m.name)
    end
    out[#out + 1] = "R|" .. tostring(state.rewards)
    local mature_ids = {}
    for guid, on in pairs(state.mature) do if on then mature_ids[#mature_ids + 1] = guid end end
    table.sort(mature_ids)
    for _, guid in ipairs(mature_ids) do out[#out + 1] = "H|" .. tostring(guid) end
    for _, c in ipairs(opts.crops or {}) do
      out[#out + 1] = string.format("C|%d|%d|%d", c[1] or 0, c[2] or 0, c[3] or 0)
    end
    local bag_ids = {}
    for id, num in pairs(state.bag) do if num > 0 then bag_ids[#bag_ids + 1] = id end end
    table.sort(bag_ids)
    for _, id in ipairs(bag_ids) do
      local m = META[id] or { crop = 0, star = 0, name = "未知" }
      out[#out + 1] = string.format("B|%d|%d|%d|%d|%s", id, state.bag[id], m.crop, m.star, m.name)
    end
    return table.concat(out, "\n")
  end

  local function wh_find(guid)
    for i, e in ipairs(state.warehouse) do
      if e.guid == guid then return i, e end
    end
    return nil
  end

  local mgr = { tag = "LuaManager" }
  local g = {
    find = function(ns, name)
      if name == "LuaManager" then return mgr end
    end,
    invoke = function(obj, method, sig, arg1)
      if method == "IsLuaStarted" then return true end
      if method == "GetValue" then return obj[1] end
      if method == "DoString" then
        local code = tostring(arg1 or "")
        if code:find('package.loaded["__kogyoku_seedkeeper"] = M', 1, true) then
          state.helper_loaded = true
          return { "ok" }
        end
        if code:find('M._ver == 11', 1, true) or code:find('M._ver == 10', 1, true) or code:find('M._ver == 9', 1, true) or code:find('M._ver == 8', 1, true) or code:find('M._ver == 7', 1, true) or code:find('M._ver == 6', 1, true) then
          return { state.helper_loaded and "1" or "0" }
        end
        if code:find("M.net_status()", 1, true) then
          return { "1|" .. tostring(state.net_code or 0) }
        end
        if code:find("M.state()", 1, true) then
          state.state_calls = (state.state_calls or 0) + 1
          return { serialize() }
        end
        local hlist = code:match('M%.harvest_list%("([^"]+)"%)')
        if hlist then
          state.calls.harvest_list = (state.calls.harvest_list or 0) + 1
          state.calls.harvest = state.calls.harvest + 1
          if state.fail_harvest then return { "0|mock-harvest-fail" } end
          for gs in hlist:gmatch("(%d+)") do
            local gn = tonumber(gs)
            if state.mature[gn] then
              state.mature[gn] = nil
              state.rewards = state.rewards + 1
            end
          end
          return { "1" }
        end
        local hguid = code:match("M%.harvest%((%d+)%)")
        if hguid then
          state.calls.harvest = state.calls.harvest + 1
          if state.fail_harvest then return { "0|mock-harvest-fail" } end
          state.mature[tonumber(hguid)] = nil
          state.rewards = state.rewards + 1
          return { "1" }
        end
        if code:find("M.claim()", 1, true) then
          state.calls.claim = state.calls.claim + 1
          if state.rewards > 0 then
            state.rewards = 0
            if state.daily_claim_target then
              local id = state.daily_claim_target
              state.bag[id] = (state.bag[id] or 0) + 5
            end
            return { "1" }
          end
          return { "0|no-rewards" }
        end
        local op, item, num, guid = code:match("M%.operate%((%d+),(%d+),(%d+),(%d+)%)")
        if op then
          op, item, num, guid = tonumber(op), tonumber(item), tonumber(num), tonumber(guid)
          if op == 1 then
            state.calls.add = state.calls.add + 1
            if state.fail_add then return { "0|mock-add-fail" } end
            if guid > 0 and state.reject_topup_guids and state.reject_topup_guids[guid] then
              -- 模拟单格堆叠到上限时服务端静默拒收（发包成功但仓库不变）。
              return { "1" }
            end
            if guid == 0 and state.deny_add_ids and state.deny_add_ids[item] then
              -- 模拟新槽入仓被服务端静默拒收（发包成功但仓库不变）。
              return { "1" }
            end
            if (state.bag[item] or 0) < num then return { "0|bag-short" } end
            state.bag[item] = state.bag[item] - num
            if state.bag[item] <= 0 then state.bag[item] = nil end
            if guid > 0 then
              -- 带槽位 guid 的添加：叠加到已有槽位数量，不新建槽位。
              local _, slot = wh_find(guid)
              if not slot then return { "0|slot-missing" } end
              slot.num = slot.num + num
            else
              state.warehouse[#state.warehouse + 1] = { id = item, num = num, guid = state.next_guid }
              state.next_guid = state.next_guid + 1
            end
            if state.mock_fallback_tag then return { "1|fallback:" .. state.mock_fallback_tag } end
            return { "1" }
          else
            state.calls.del = state.calls.del + 1
            local idx, e = wh_find(guid)
            if not e then return { "0|slot-missing" } end
            table.remove(state.warehouse, idx)
            state.bag[e.id] = (state.bag[e.id] or 0) + e.num
            return { "1" }
          end
        end
        local g1, g2 = code:match("M%.exchange%((%d+),(%d+)%)")
        if g1 then
          state.calls.exchange = state.calls.exchange + 1
          local i1, e1 = wh_find(tonumber(g1))
          local i2, e2 = wh_find(tonumber(g2))
          if not e1 or not e2 then return { "0|slot-missing" } end
          state.warehouse[i1], state.warehouse[i2] = state.warehouse[i2], state.warehouse[i1]
          return { "1" }
        end
        return { "" }
      end
    end,
  }
  local ctx
  ctx = {
    game = g,
    world_ready = function()
      if state.inject_budget_once then
        state.inject_budget_once = false
        state.budget_errors = state.budget_errors + 1
        error("kogyoku.seedkeeper/main.lua:483: Lua callback exceeded its 100 ms execution budget")
      end
      return opts.ready ~= false
    end,
    setting = function(key, default)
      if settings[key] == nil then return default end
      return settings[key]
    end,
    log = function(msg) state.last_log = msg end,
    report = function(st, msg) state.last_status = msg end,
    write_state = function(name, text) state.files[name] = text end,
  }
  return ctx, state, settings, serialize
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

local function wh_ids(state)
  local out = {}
  for _, e in ipairs(state.warehouse) do out[#out + 1] = e.id end
  return out
end

local function same_list(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

-- 0. 内嵌游戏 Lua helper 语法正确
do
  local f = assert(io.open(path, "r"))
  local src = f:read("*a")
  f:close()
  local helper = src:match("local GAME_HELPER_SRC = %[%[(.-)%]%]")
  check("helper 源码可提取", type(helper) == "string" and #helper > 100)
  local chunk, err = load(helper, "seedkeeper-helper")
  check("helper 源码语法正确: " .. tostring(err or ""), chunk ~= nil)
  if chunk then
    package.loaded["__kogyoku_seedkeeper"] = nil
    local ok = pcall(chunk)
    check("helper 可加载并注册模块", ok and package.loaded["__kogyoku_seedkeeper"] ~= nil)
    package.loaded["__kogyoku_seedkeeper"] = nil
  end
end

-- 1. 清理非目标种子，按全局星级 → 作物优先级补入并排列槽位
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = {
      { 310027, 2, 101 }, -- 红茄 2★
      { 310006, 5, 102 }, -- 玉米（非目标）
      { 310016, 1, 103 }, -- 新月薯 1★
    },
    bag = {
      [310001] = 10, -- 金麦 1★
      [310005] = 3,  -- 金麦 5★
      [311909] = 7,  -- 派派 1★
      [310046] = 4,  -- 金沙南瓜（非目标）
    },
  })
  mod.on_start(ctx)
  ticks(ctx, 8.0)
  -- 期望顺序：5★金麦 → 2★红茄 → 1★金麦 → 1★派派 → 1★新月薯
  check("只保留目标种子并按优先级排序",
    same_list(wh_ids(st), { 310005, 310027, 310001, 311909, 310016 }))
  check("非目标玉米退回背包", (st.bag[310006] or 0) == 5)
  check("非目标南瓜从未入仓", st.bag[310046] == 4)
  check("金麦5★ 入仓数量取自背包", st.warehouse[1] and st.warehouse[1].num == 3)
end

-- 2. 仓库满时更高优先级种子插队：退回最低优先级目标种子再入仓
do
  local wh = {}
  local guid = 200
  local function add(id, num)
    wh[#wh + 1] = { id, num, guid }
    guid = guid + 1
  end
  -- 12 种目标种子：金麦 1-5★、派派 1-5★、红茄 1-2★
  for _, id in ipairs({ 310001, 310002, 310003, 310004, 310005 }) do add(id, 5) end
  for _, id in ipairs({ 311909, 311910, 311911, 311912, 311913 }) do add(id, 5) end
  add(310026, 5)
  add(310027, 5)
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = wh,
    bag = { [310030] = 4, [310020] = 2 }, -- 红茄 5★、新月薯 5★
  })
  mod.on_start(ctx)
  ticks(ctx, 12.0)
  local ids = wh_ids(st)
  -- 最高优先级应为 5★ 的 金麦/派派/红茄/新月薯，原 1★ 红茄与 1★ 派派被挤回背包
  check("满仓时高星种子成功插队", ids[1] == 310005 and ids[2] == 311913 and ids[3] == 310030 and ids[4] == 310020)
  check("被挤出的低优先级种子回到背包", (st.bag[310026] or 0) == 5 and (st.bag[311909] or 0) == 5)
  check("满仓仍保持 12 格", #ids == 12)
end

-- 3. 目标种子耗尽后启用兜底；目标种子重新出现时目标排第一位，不高于目标星级的已在仓兜底保留不动
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "9", -- 水灵瓜
    warehouse = {},
    bag = { [310031] = 8, [310046] = 3 },
  })
  mod.on_start(ctx)
  ticks(ctx, 3.0)
  check("无目标种子时启用兜底", same_list(wh_ids(st), { 310031 }))
  check("未配置的南瓜不会进入仓库", (st.bag[310046] or 0) == 3)
  st.bag[310001] = 2 -- 收获/购买得到 1★ 金麦（目标）
  ticks(ctx, 4.0)
  check("目标种子重新出现后排第一位且同星兜底保留在后", same_list(wh_ids(st), { 310001, 310031 }))
  check("同星兜底未触发多余退仓", st.calls.del == 0)
end

-- 4. 暂存奖励未领取前先领取再判断；领出高星目标后放第一位且不误退低星在仓兜底
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "9",
    warehouse = { { 310031, 2, 501 } },
    bag = { [310031] = 3 },
    rewards = 2,
    claim_target = 310005, -- 模拟暂存里有 5★ 金麦
  })
  mod.on_start(ctx)
  ticks(ctx, 6.0)
  check("领取暂存后目标排第一位，低星兜底留在后方不动", same_list(wh_ids(st), { 310005, 310031 }))
  check("低星兜底零退仓且背包兜底不额外补仓", st.calls.del == 0 and (st.bag[310031] or 0) == 3)
end

-- 5. 自动收获成熟作物并领取暂存
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = {},
    bag = {},
    mature = { 9001, 9002 },
  })
  mod.on_start(ctx)
  ticks(ctx, 2.0)
  check("自动收获成熟作物", st.calls.harvest >= 1)
  check("收获后自动领取暂存", st.calls.claim >= 1)
  check("成熟列表已处理", next(st.mature) == nil)
end

-- 6. 关闭自动收获 / 自动领取时不应发对应请求
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "9",
    warehouse = { { 310031, 1, 600 } },
    bag = { [310031] = 1 },
    rewards = 1,
    mature = { 9100 },
    auto_harvest = false,
    auto_claim = false,
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  check("关闭自动收获不发收获请求", st.calls.harvest == 0)
  check("关闭自动领取不发领取请求", st.calls.claim == 0)
  check("有暂存奖励时不启用兜底", #st.warehouse == 0)
end

-- 7. 目标作物配置支持名称和顺序切换
do
  local ctx, st = new_env({
    target_crops = "新月薯，红茄",
    warehouse = {},
    bag = { [310016] = 1, [310026] = 1, [310001] = 1 },
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  -- 同为 1★，新月薯在配置中排在红茄前；金麦不是目标留在背包
  check("名称配置与自定义优先级生效", same_list(wh_ids(st), { 310016, 310026 }))
  check("非目标金麦留在背包", (st.bag[310001] or 0) == 1)
end

-- 8. 单帧回调超出 100ms 预算时只跳过该帧，不让整个模组失败
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = {},
    bag = { [310001] = 3 },
  })
  mod.on_start(ctx)
  st.inject_budget_once = true
  ticks(ctx, 0.6) -- 首个执行帧触发预算错误
  check("预算错误被捕获并计数", st.budget_errors == 1)
  check("预算错误后模组保持运行", st.last_status ~= nil and st.last_status:find("跳过", 1, true) ~= nil)
  ticks(ctx, 4.0)
  check("下一帧恢复并正常维护种子仓", same_list(wh_ids(st), { 310001 }))
  check("预算错误日志已记录", type(st.last_log) == "string" and st.last_log:find("100ms", 1, true) ~= nil)
end

-- 9. 星级优先顺序可配置为低星优先；同星仍按作物列表顺序
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    star_priority = "low",
    warehouse = {},
    bag = {
      [310005] = 3, -- 金麦 5★
      [310001] = 2, -- 金麦 1★
      [311909] = 1, -- 派派 1★
      [310027] = 1, -- 红茄 2★
      [310016] = 1, -- 新月薯 1★
    },
  })
  mod.on_start(ctx)
  ticks(ctx, 6.0)
  -- 低星优先：1★ 金麦/派派/新月薯（按作物列表顺序）→ 2★ 红茄 → 5★ 金麦
  check("低星优先按星级从低到高排序",
    same_list(wh_ids(st), { 310001, 311909, 310016, 310027, 310005 }))
end

-- 10. 未配置 star_priority 时默认保持高星优先
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = {},
    bag = { [310001] = 2, [310005] = 3 },
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  check("默认保持高星优先", same_list(wh_ids(st), { 310005, 310001 }))
end

-- 11. 清空 target_crops 时保持空仓，不再回退默认 1,8,6,4
do
  local ctx, st = new_env({
    target_crops = "",
    fallback_crops = "",
    warehouse = { { 310001, 4, 701 } },
    bag = { [310005] = 2 },
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  check("清空目标作物后种子仓保持空仓", #st.warehouse == 0)
  check("原有种子退回背包", (st.bag[310001] or 0) == 4)
end

-- 12. 60 FPS 下运行中修改配置应在 RULES_GAP（约 2 秒）内生效
do
  local ctx, st, settings = new_env({
    target_crops = "1",
    star_priority = "high",
    warehouse = {},
    bag = { [310001] = 2, [310005] = 3 },
  })
  mod.on_start(ctx)
  ticks(ctx, 3.0)
  check("初始按高星优先排列", same_list(wh_ids(st), { 310005, 310001 }))
  settings.star_priority = "low"
  -- 模拟 60 FPS 下推进 4 秒（远小于原 bug 的 60 秒）
  for _ = 1, 240 do
    mod.on_tick(ctx, 1 / 60)
  end
  check("60 FPS 下改配置在数秒内生效", same_list(wh_ids(st), { 310001, 310005 }))
end

-- 13. 新版双时钟宿主提供 budget_info 时，超时错误交由宿主处理，不在模组侧吞掉
do
  local ctx, st = new_env({
    target_crops = "1",
    warehouse = {},
    bag = { [310001] = 2 },
  })
  ctx.budget_info = function() return 0, 100, 0, 300 end
  mod.on_start(ctx)
  st.inject_budget_once = true
  local ok, err = pcall(mod.on_tick, ctx, 0.5)
  check("新宿主下预算错误向宿主传播", not ok and tostring(err):find("100 ms", 1, true) ~= nil)
  check("传播超时后下一帧可继续执行", (function()
    ticks(ctx, 2.0)
    return same_list(wh_ids(st), { 310001 })
  end)())
end

-- 14. 仓库已有同类型目标种子时，背包里的额外种子应叠加到已有槽位
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = { { 310017, 3, 901 } }, -- 新月薯 2★ 已有 3 颗
    bag = { [310017] = 4 },             -- 背包还有 4 颗同类型
  })
  mod.on_start(ctx)
  ticks(ctx, 3.0)
  check("同类型种子叠加到已有槽位且不新建重复槽位",
    #st.warehouse == 1 and st.warehouse[1].guid == 901 and st.warehouse[1].num == 7)
  check("背包中的同类种子已全部补入", (st.bag[310017] or 0) == 0)
end

-- 15. 已有槽位叠加被服务端拒收（如单格堆叠达上限）时进入槽位退避，不死循环也不阻塞后续操作
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    warehouse = { { 310005, 999, 950 } },
    bag = { [310005] = 10, [310001] = 2 },
    rewards = 1,
    mature = { 9501 },
  })
  st.reject_topup_guids = { [950] = true }
  mod.on_start(ctx)
  -- 推进 20 秒：足够完成新槽位补入、1 次满格叠加超时、以及后续领暂存与收获
  ticks(ctx, 20.0)
  check("满格叠加超时后进入 60s 退避，不会每 5 秒重复发包", st.calls.add == 2)
  check("其他目标种子正常补入仓库", same_list(wh_ids(st), { 310005, 310001 }))
  check("不阻塞自动领取暂存奖励", st.calls.claim >= 1 and st.rewards == 0)
  check("不阻塞自动收获成熟作物", st.calls.harvest >= 1 and next(st.mature) == nil)
  -- 模拟该槽位被消耗掉 1 颗且服务端恢复可叠加：应立刻解除退避完成补入
  st.warehouse[1].num = 998
  st.reject_topup_guids[950] = nil
  ticks(ctx, 2.0)
  check("槽位数量减少后立即解除退避并完成补入", st.warehouse[1].num == 1008 and (st.bag[310005] or 0) == 0)
end

-- 16. runtime.json (schema 2) 应输出实时仓库/背包明细、在种田地完成时间及生效规则
do
  local ctx, st = new_env({
    target_crops = "1,8",
    fallback_crops = "9",
    star_priority = "low",
    auto_claim = true,
    warehouse = { { 310001, 12, 960 } },
    bag = { [310031] = 25 },
    crops = { { 20331, 1766301200, 2 }, { 20161, 1766300600, 2 } },
  })
  mod.on_start(ctx)
  ticks(ctx, 1.5)
  local rt = st.files["runtime.json"] or ""
  check("runtime.json 升级到 schema 2", rt:find('"schema":2', 1, true) ~= nil)
  check("runtime.json 包含 warehouse_items 明细", rt:find('"warehouse_items":[[310001,12,1,1]]', 1, true) ~= nil)
  check("runtime.json 包含 bag_items 明细", rt:find('"bag_items":[[310031,25,9,1]]', 1, true) ~= nil)
  check("runtime.json 包含排序后的在种田地 crops", rt:find('"crops":[[20161,1766300600,2],[20331,1766301200,2]]', 1, true) ~= nil)
  check("runtime.json 包含生效托管规则", rt:find('"star_priority":"low"', 1, true) ~= nil and rt:find('"target_crops":["1","8"]', 1, true) ~= nil and rt:find('"fallback_crops":["9"]', 1, true) ~= nil)
end

-- 17. 高星优先下，回流 2★ 目标种子时只退高于 2★ 的兜底，2★/1★ 兜底原地保留，目标放第 1 位
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "2,9",
    star_priority = "high",
    warehouse = {
      { 310009, 2, 1001 }, -- 4★ 玉米（高于 2★，需退）
      { 310008, 5, 1002 }, -- 3★ 玉米（高于 2★，需退）
      { 310007, 9, 1003 }, -- 2★ 玉米（<=2★，保留）
      { 310006, 20, 1004 }, -- 1★ 玉米（<=2★，保留）
    },
    bag = {
      [310017] = 1, -- 2★ 新月薯（回流目标）
      [310006] = 50, -- 背包里的 1★ 玉米不应在目标模式额外补仓
      [310031] = 10, -- 背包里原本不在仓的 1★ 水灵瓜不应在目标模式主动塞入
    },
  })
  mod.on_start(ctx)
  ticks(ctx, 6.0)
  local ids = wh_ids(st)
  check("回流 2★ 目标排在第 1 位", ids[1] == 310017)
  check("仅退回 4★/3★ 兜底，保留 2★/1★ 兜底且不主动塞入背包兜底", #ids == 3 and st.calls.del == 2)
  check("被退回的 4★/3★ 兜底回到背包", (st.bag[310009] or 0) == 2 and (st.bag[310008] or 0) == 5)
  check("背包里原有兜底未在目标模式额外搬运", (st.bag[310006] or 0) == 50 and (st.bag[310031] or 0) == 10)
end

-- 18. 高星优先下，回流 5★ 目标种子时 1★~4★ 兜底零退仓，直接放第 1 位（仅 1 次 add + 1 次 exchange）
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "2",
    star_priority = "high",
    warehouse = {
      { 310009, 2, 1101 },
      { 310008, 5, 1102 },
      { 310006, 20, 1103 },
    },
    bag = { [310005] = 1 }, -- 5★ 金麦
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  local ids = wh_ids(st)
  check("回流 5★ 目标零退仓且放第 1 位", ids[1] == 310005 and #ids == 4 and st.calls.del == 0)
  check("仅需 1 次入仓 + 1 次交换，不重排后方兜底", st.calls.add == 1 and st.calls.exchange == 1)
end

-- 19. 兜底模式下收获产生不含目标种子的暂存奖励时，先领暂存且零清仓
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "2",
    warehouse = {
      { 310009, 2, 1201 },
      { 310006, 20, 1202 },
    },
    rewards = 1,
    -- claim_target 为 nil，模拟暂存里只有普通作物没有目标种子
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  check("自动领取了暂存奖励", st.calls.claim == 1 and st.rewards == 0)
  check("无目标种子时兜底仓零清仓零补仓零交换", st.calls.del == 0 and st.calls.add == 0 and st.calls.exchange == 0)
  check("兜底仓库保持原样", same_list(wh_ids(st), { 310009, 310006 }))
end

-- 20. 低星优先模式下，回流 1★ 目标种子不退高星兜底，直接放第 1 位
do
  local ctx, st = new_env({
    target_crops = "1,8,6,4",
    fallback_crops = "2",
    star_priority = "low",
    warehouse = {
      { 310006, 20, 1301 },
      { 310009, 2, 1302 },
    },
    bag = { [310016] = 1 }, -- 1★ 新月薯
  })
  mod.on_start(ctx)
  ticks(ctx, 4.0)
  local ids = wh_ids(st)
  check("低星优先回流目标零退仓且放第 1 位", ids[1] == 310016 and #ids == 3 and st.calls.del == 0)
end

-- 21. 无星云棉按 1★ 同档并按列表位置排序：列表里排在玉米之后、水灵瓜/红萝/南瓜之前；月麻即使列表第一也固定垫底
do
  local function fallback_case(star_priority)
    local ctx, st = new_env({
      target_crops = "",
      fallback_crops = "11,2,12,3,10,9", -- 月麻 → 玉米 → 云棉 → 红萝 → 南瓜 → 水灵瓜
      star_priority = star_priority,
      bag = {
        [310902] = 1, -- 云棉 0★
        [310901] = 1, -- 月麻 0★
        [310006] = 1, -- 玉米 1★
        [310007] = 1, -- 玉米 2★
        [310011] = 1, -- 红萝 1★
        [310046] = 1, -- 南瓜 1★
        [310031] = 1, -- 水灵瓜 1★
        [310032] = 1, -- 水灵瓜 2★
      },
    })
    mod.on_start(ctx)
    ticks(ctx, 30.0)
    return wh_ids(st)
  end
  check("高星优先时云棉排在列表前面的 1★ 玉米之后、后面的 1★ 红萝/南瓜/水灵瓜之前，月麻垫底",
    same_list(fallback_case("high"), {
      310007, 310032,                   -- 2★：玉米、水灵瓜
      310006, 310902, 310011, 310046, 310031, -- 1★ 档：玉米、云棉、红萝、南瓜、水灵瓜
      310901,                           -- 月麻固定垫底
    }))
  check("低星优先时同样按列表顺序：玉米 → 云棉 → 红萝/南瓜/水灵瓜，月麻仍固定垫底",
    same_list(fallback_case("low"), {
      310006, 310902, 310011, 310046, 310031, -- 1★ 档
      310007, 310032,                   -- 2★：玉米、水灵瓜
      310901,                           -- 月麻固定垫底
    }))
end

-- 22. 空闲稳态自动退避到 2.5s 轮询，临近成熟（<= 6s）时自动切回 0.5s 高频轮询
do
  local ctx, st = new_env({
    target_crops = "1",
    warehouse = { { 310005, 5, 2001 } },
    crops = { { 20161, 1000 + 300, 1 } }, -- 距离成熟还有 300s (bid, finish_time, state)
  })
  st.server_now = 1000
  mod.on_start(ctx)
  ticks(ctx, 10.0)
  -- 10 秒内在 2.5s 稳态退避下应只有 ~5 次 state() 轮询（远低于 0.5s 下的 20 次）
  check("空闲稳态退避至 2.5s 节拍", (st.state_calls or 0) <= 7)

  local ctx2, st2 = new_env({
    target_crops = "1",
    warehouse = { { 310005, 5, 2002 } },
    crops = { { 20161, 1000 + 3, 1 } }, -- 距离成熟仅剩 3s
  })
  st2.server_now = 1000
  mod.on_start(ctx2)
  ticks(ctx2, 5.0)
  check("临近成熟保持 0.5s 高频检测", (st2.state_calls or 0) >= 8)
end

-- 23. 内嵌 helper 的 harvest/claim/operate 复用单例回调，避免反复分配 xLua 委托闭包
do
  local f = assert(io.open(path, "r"))
  local src = f:read("*a")
  f:close()
  local helper = assert(src:match("local GAME_HELPER_SRC = %[%[(.-)%]%]"))
  local net_cbs, act_cbs = {}, {}
  local old_cs, old_home = _G.CS, _G.L_HomeStore
  local auto_obj = {
    rewards = { Count = 1 },
    harvestPetGuid = 0,
    Req_GetReward = function(_, cb) act_cbs[#act_cbs + 1] = cb end,
    Req_OperateSeed = function(_, _, _, _, _, cb) net_cbs[#net_cbs + 1] = cb end,
  }
  local fh_build = {
    guid = 6672,
    auto = auto_obj,
    IsFieldHouseBuild = function() return true end,
  }
  local crop_build = {
    guid = 9001,
    crop = {
      Req_Harvest = function(_, cb) net_cbs[#net_cbs + 1] = cb end,
    },
  }
  local builds = { fh_build, crop_build }
  local dict = {
    GetEnumerator = function()
      local i = 0
      local enum = {}
      function enum:MoveNext()
        i = i + 1
        if builds[i] then
          self.Current = { Value = builds[i] }
          return true
        end
        return false
      end
      function enum:Dispose() end
      return enum
    end,
  }
  _G.L_HomeStore = {
    getCsHomeStore = function()
      return { GetBuildDatas = function() return dict end }
    end,
  }
  _G.CS = {
    Azur = { Gameplay = { Core = { Net = {
      OnNetMsgCallback = function(fn) return { kind = "net", fn = fn } end,
    } } } },
    Protocal = { Cs = {
      HomeOperateAutoWorkType = { HoawtAdd = 1, HoawtDel = 2 },
      CSHomeHarvest = function() return {} end,
      CSHomeHarvestList = function() return {} end,
      CSUint32 = function() return {} end,
      CSOperateSeedStorehouse = function() return {} end,
      CSExchangeSeedLoc = function() return {} end,
      CommonItem = function() return {} end,
    } },
    System = { Action = function(fn) return { kind = "act", fn = fn } end },
  }
  package.loaded["__kogyoku_seedkeeper"] = nil
  assert(load(helper, "seedkeeper-cb-test"))()
  local h = assert(package.loaded["__kogyoku_seedkeeper"])
  local r1, r2 = h.harvest(9001), h.harvest(9001)
  local r3, r4 = h.claim(), h.claim()
  local r5, r6 = h.operate(1, 310001, 1, 0), h.operate(2, 310001, 1, 100)
  package.loaded["__kogyoku_seedkeeper"] = nil
  _G.CS, _G.L_HomeStore = old_cs, old_home
  check("无 NetManager 时优雅回退并携带 fallback 诊断标记",
    r1:find("^1|fallback:harvest:") ~= nil and r3:find("^1|fallback:claim:") ~= nil and r5:find("^1|fallback:operate:") ~= nil
    and r2:find("^1|fallback:") ~= nil and r4:find("^1|fallback:") ~= nil and r6:find("^1|fallback:") ~= nil)
  check("回退原因保留具体失败细节而非 unavailable",
    r1:find("no%-NetManager", 1) ~= nil and r5:find("no%-NetManager", 1) ~= nil)
  check("claim 复用同一 System.Action 单例",
    #act_cbs == 2 and act_cbs[1] ~= nil and act_cbs[1] == act_cbs[2])
  check("harvest/operate 复用同一 OnNetMsgCallback 单例",
    #net_cbs == 4 and net_cbs[1] ~= nil and net_cbs[1] == net_cbs[2]
    and net_cbs[2] == net_cbs[3] and net_cbs[3] == net_cbs[4])
end

-- 24. 无遮罩静默发包：5 条协议全部经 NetManager.Instance:SendMessage(..., isMask=false, Main)，不触发高层 Req_* 遮罩
do
  local f = assert(io.open(path, "r"))
  local src = f:read("*a")
  f:close()
  local helper = assert(src:match("local GAME_HELPER_SRC = %[%[(.-)%]%]"))
  local sent = {}
  local high_level_calls = 0
  local old_cs, old_home, old_typeof = _G.CS, _G.L_HomeStore, _G.typeof
  local auto_obj = {
    rewards = { Count = 2 },
    harvestPetGuid = 777,
    Req_GetReward = function() high_level_calls = high_level_calls + 1 end,
    Req_OperateSeed = function() high_level_calls = high_level_calls + 1 end,
    Req_ExchangeSeed = function() high_level_calls = high_level_calls + 1 end,
  }
  local fh_build = { guid = 6672, auto = auto_obj, IsFieldHouseBuild = function() return true end }
  local crop_build = { guid = 9001, crop = { Req_Harvest = function() high_level_calls = high_level_calls + 1 end } }
  local builds = { fh_build, crop_build }
  local dict = {
    GetEnumerator = function()
      local i = 0
      local enum = {}
      function enum:MoveNext()
        i = i + 1
        if builds[i] then self.Current = { Value = builds[i] }; return true end
        return false
      end
      function enum:Dispose() end
      return enum
    end,
  }
  _G.typeof = function(x) return x end
  _G.L_HomeStore = { getCsHomeStore = function() return { GetBuildDatas = function() return dict end } end }
  _G.CS = {
    System = {
      UInt32 = "UInt32",
      Array = { CreateInstance = function(_, n) return { Length = n } end },
      Action = function(fn) return { kind = "act", fn = fn } end,
    },
    Lens = { Framework = { Managers = { NetChannel = { Main = "MainChannel" } } } },
    Protocal = {
      ProtoID = {
        CSProtoIDType = {
          CSProtoFieldHarvest = 6117,
          CSProtoFieldHarvestList = 6119,
          CSProtoOperateSeedStorehouse = 6154,
          CSProtoExchangeSeedLoc = 6155,
          CSProtoGetAutoWorkCropReward = 6157,
        },
      },
      Cs = {
        CSHomeHarvest = function() return {} end,
        CSHomeHarvestList = function() return {} end,
        CSUint32 = function() return {} end,
        CSOperateSeedStorehouse = function() return {} end,
        CSExchangeSeedLoc = function() return {} end,
        CommonItem = function() return {} end,
      },
    },
    Azur = {
      Gameplay = {
        Core = {
          Net = {
            OnNetMsgCallback = function(fn) return { kind = "net", fn = fn } end,
            NetManager = {
              SendMessage = function(pid, req, cb, isMask, ch)
                sent[#sent + 1] = { pid = pid, req = req, cb = cb, isMask = isMask, ch = ch }
              end,
            },
          },
        },
      },
    },
  }
  package.loaded["__kogyoku_seedkeeper"] = nil
  assert(load(helper, "seedkeeper-silent-test"))()
  local h = assert(package.loaded["__kogyoku_seedkeeper"])
  assert(h.harvest(9001) == "1")
  assert(h.harvest_list("9001,9002,9003") == "1")
  assert(h.claim() == "1")
  assert(h.operate(1, 310001, 5, 0) == "1")
  assert(h.exchange(101, 102) == "1")
  package.loaded["__kogyoku_seedkeeper"] = nil
  _G.CS, _G.L_HomeStore, _G.typeof = old_cs, old_home, old_typeof

  check("无遮罩模式下零调用高层 Req_* 接口", high_level_calls == 0)
  check("5 条协议全部走 SendMessage 且 isMask=false",
    #sent == 5
    and sent[1].pid == 6117 and sent[1].isMask == false and sent[1].req.buildGuid == 9001 and sent[1].req.isPet == true
    and sent[2].pid == 6119 and sent[2].isMask == false and sent[2].req.buildGuids.Length == 3 and sent[2].req.buildGuids[2] == 9003
    and sent[3].pid == 6157 and sent[3].isMask == false and sent[3].req.u32 == 6672
    and sent[4].pid == 6154 and sent[4].isMask == false and sent[4].req.operateType == 1 and sent[4].req.seed.itemid == 310001 and sent[4].req.seed.itemtype == 3
    and sent[5].pid == 6155 and sent[5].isMask == false and sent[5].req.guid == 101 and sent[5].req.targetGuid == 102)
end

-- 25. 多块作物同时成熟时合并为一次批量收获请求
do
  local ctx, st = new_env({
    target_crops = "1",
    warehouse = { { 310005, 5, 3001 } },
    mature = { 9101, 9102, 9103 },
    auto_claim = "false",
  })
  mod.on_start(ctx)
  ticks(ctx, 2.0)
  check("3 块同时成熟仅发 1 次 harvest_list 且全部收完",
    (st.calls.harvest_list or 0) == 1 and st.calls.harvest == 1 and next(st.mature) == nil and st.rewards == 3)
end

-- 26. 静默协议回退到原生接口时，宿主侧记录告警日志并照常推进 pending（不会误判失败）
do
  local ctx, st = new_env({
    target_crops = "1",
    warehouse = {},
    bag = { [310005] = 2 },
  })
  st.mock_fallback_tag = "operate:proto-changed"
  mod.on_start(ctx)
  ticks(ctx, 2.0)
  check("回退告警日志已输出且入仓正常完成",
    type(st.last_log) == "string" and st.last_log:find("静默无遮罩发包回退", 1, true) ~= nil
    and st.last_log:find("proto-changed", 1, true) ~= nil
    and #st.warehouse == 1 and st.warehouse[1].id == 310005)
end

-- 27. 单种新槽种子入仓超时/被拒时进入冷却退避，不阻塞仓库里其他目标种子的槽位排序
do
  local ctx, st = new_env({
    target_crops = "1,4",
    fallback_crops = "2",
    warehouse = { { 310006, 50, 2001 }, { 310016, 20, 2002 } }, -- 1号位兜底，2号位目标土豆
    bag = { [310001] = 10 }, -- 目标1在背包里，模拟服务端拒收入仓
    deny_add_ids = { [310001] = true },
  })
  mod.on_start(ctx)
  ticks(ctx, 8.0)
  check("新槽入仓被拒后自动冷却并继续把在仓目标排到最前",
    st.warehouse[1] and st.warehouse[1].id == 310016 and st.warehouse[2] and st.warehouse[2].id == 310006)
end

-- 28. 收获作物间隔：首次立即收获，冷却期间陆续成熟的田地攒批不收，到点走 harvest_list 一包全收
do
  local ctx, st = new_env({
    target_crops = "1",
    warehouse = { { 310005, 10, 2001 } },
    mature = { 9101 },
    auto_harvest = true,
    auto_claim = false,
    harvest_interval_sec = 30,
  })
  mod.on_start(ctx)
  ticks(ctx, 2.0)
  check("配置收获间隔后首次成熟仍立即收获", st.calls.harvest == 1 and not st.mature[9101])
  -- 冷却期内陆续熟两块田：应攒住不收且状态提示倒计时
  st.mature[9102] = true
  st.mature[9103] = true
  ticks(ctx, 10.0)
  check("收获冷却期内不重复发包且显示倒计时",
    st.calls.harvest == 1 and st.mature[9102] and st.mature[9103]
    and type(st.last_status) == "string" and st.last_status:find("后收", 1, true) ~= nil)
  -- 满 30 秒后一次性批量收获两块田
  ticks(ctx, 25.0)
  check("收获冷却到期后走批量收获一次全收完",
    st.calls.harvest == 2 and (st.calls.harvest_list or 0) == 1
    and not st.mature[9102] and not st.mature[9103])
end

-- 29. 领取暂存间隔：无论目标模式还是兜底模式均严格按配置间隔节流，不提前领奖弹经验；冷却期内缺目标时先正常切入兜底补种
do
  local ctx, st = new_env({
    target_crops = "1",
    fallback_crops = "2",
    warehouse = { { 310005, 10, 2001 } },
    bag = { [310006] = 50 },
    rewards = 2,
    auto_harvest = false,
    auto_claim = true,
    claim_interval_sec = 40,
  })
  mod.on_start(ctx)
  ticks(ctx, 2.0)
  check("配置领奖间隔后首次暂存仍立即领取", st.calls.claim == 1 and st.rewards == 0)
  -- 目标种子充足时新产生的暂存应按 40 秒冷却等待
  st.rewards = 3
  ticks(ctx, 10.0)
  check("领奖冷却期内目标充足时不提前领且显示倒计时",
    st.calls.claim == 1 and st.rewards == 3
    and type(st.last_status) == "string" and st.last_status:find("后领", 1, true) ~= nil)
  -- 满 40 秒后正常领取
  ticks(ctx, 35.0)
  check("领奖冷却到期后自动领取暂存", st.calls.claim == 2 and st.rewards == 0)
  -- 刚领完不久，目标种子耗尽进入兜底模式：应严格遵守 40 秒间隔不提前领奖，且先正常补入兜底种子不卡住
  st.warehouse = {}
  st.rewards = 1
  st.daily_claim_target = 310005
  ticks(ctx, 10.0)
  check("兜底模式下仍在领奖冷却期内不提前领暂存，且正常切入兜底补种并显示倒计时",
    st.calls.claim == 2 and st.rewards == 1
    and #st.warehouse == 1 and st.warehouse[1].id == 310006
    and type(st.last_status) == "string" and st.last_status:find("后领", 1, true) ~= nil)
  -- 满 40 秒后才领取暂存并切回目标种子
  ticks(ctx, 35.0)
  check("兜底模式下冷却到期后再领取暂存并回流目标种子",
    st.calls.claim == 3 and st.rewards == 0
    and st.warehouse[1] and st.warehouse[1].id == 310005)
end

if failed > 0 then
  error(failed .. " 项失败")
end
print("全部通过")
