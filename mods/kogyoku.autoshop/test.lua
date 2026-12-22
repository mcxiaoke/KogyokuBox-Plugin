-- 离线行为测试：用假 LuaManager 跑一遍自动购买状态机，不依赖游戏。
local path = arg and arg[0] and arg[0]:gsub("test%.lua$", "main.lua") or "main.lua"
local mod = assert(loadfile(path))()

local SAMPLE_CATALOG = '{"schema":1,"currencies":{"home":"家园币","uni":"尤尼"},"shops":['
  .. '{"id":101,"tab":"home","name":"杂货铺","goods":['
  .. '{"id":1001,"name":"小麦种子","price":100,"currency":103,"limit":5},'
  .. '{"id":1002,"name":"高级肥料","price":500,"currency":103,"limit":10}'
  .. ']},'
  .. '{"id":201,"tab":"uni","name":"尤尼小店","goods":['
  .. '{"id":2001,"name":"强化石","price":200,"currency":2,"limit":3}'
  .. ']}]}'

local function new_env(opts)
  opts = opts or {}
  local state = {
    helper_loaded = false,
    cached = {},
    stock = {
      ["101:1001"] = 5,
      ["101:1002"] = 10,
      ["201:2001"] = 3,
    },
    bal_home = opts.bal_home or 12000,
    bal_uni = opts.bal_uni or 12000,
    player_state = opts.player_state or "ready",
    purchases = {},
    files = {},
    delay_balance_sync = opts.delay_balance_sync or false,
  }
  local settings = {
    goods = opts.goods or "1001,1002,2001",
    keep_home = opts.keep_home or 10000,
    keep_uni = opts.keep_uni or 10000,
    buy_on_login = opts.buy_on_login or false,
    action = "",
    revision = "",
  }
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
        if code:find('package.loaded["__kogyoku_autoshop"] = M', 1, true) then
          state.helper_loaded = true
          return { "ok" }
        end
        if code:find('__KOGYOKU_AUTOSHOP_RELOAD__', 1, true) and not state.helper_loaded then
          return { "__KOGYOKU_AUTOSHOP_RELOAD__" }
        end
        if code:find("M.scan_catalog()", 1, true) then
          return { SAMPLE_CATALOG }
        end
        if code:find("M.player_state()", 1, true) then
          return { state.player_state }
        end
        if code:find("M.balances()", 1, true) then
          return { string.format("%.0f|%.0f", state.bal_home, state.bal_uni) }
        end
        local sid = code:match("M%.is_cached%((%d+)%)")
        if sid then
          return { state.cached[tonumber(sid)] and "1" or "0" }
        end
        local lsid = code:match("M%.req_list%((%d+)%)")
        if lsid then
          state.cached[tonumber(lsid)] = true
          return { "1" }
        end
        local gsid, ggid = code:match("M%.get_stock%((%d+),(%d+)%)")
        if gsid and ggid then
          return { tostring(state.stock[gsid .. ":" .. ggid] or 0) }
        end
        local psid, pgid, ptimes = code:match("M%.purchase%((%d+),(%d+),(%d+)%)")
        if psid and pgid and ptimes then
          local t = tonumber(ptimes)
          local key = psid .. ":" .. pgid
          state.purchases[#state.purchases + 1] = { shop = tonumber(psid), goods = tonumber(pgid), times = t }
          state.stock[key] = math.max(0, (state.stock[key] or 0) - t)
          if not state.delay_balance_sync then
            if pgid == "1001" then state.bal_home = state.bal_home - t * 100 end
            if pgid == "1002" then state.bal_home = state.bal_home - t * 500 end
            if pgid == "2001" then state.bal_uni = state.bal_uni - t * 200 end
          end
          return { "1" }
        end
        return { "" }
      end
    end,
  }
  local ctx
  ctx = {
    game = g,
    world_ready = function() return opts.ready ~= false end,
    setting = function(key, default)
      if settings[key] == nil then return default end
      return settings[key]
    end,
    report = function(st, msg) ctx.last = msg end,
    write_state = function(name, text) state.files[name] = text end,
  }
  return ctx, state, settings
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

-- 1. 进游戏自动扫表写出 catalog.json，手动触发串行购买并遵守保留余额
local ctx, st, cfg = new_env({ bal_home = 11600, bal_uni = 11000, keep_home = 10000, keep_uni = 10000 })
mod.on_start(ctx)
ticks(ctx, 0.5)
check("扫表写出 catalog.json", st.files["catalog.json"] == SAMPLE_CATALOG)
cfg.action = "start"
cfg.revision = "rev-1"
ticks(ctx, 5.0)
-- 家园币可用 1600：1001 买 5 次花 500（剩 1100），1002 单价 500 买 2 次花 1000（剩 100）
-- 尤尼可用 1000：2001 单价 200 限购 3 买 3 次花 600
check("共发起 3 笔购买", #st.purchases == 3)
check("1001 买满 5 次", st.purchases[1] and st.purchases[1].goods == 1001 and st.purchases[1].times == 5)
check("1002 受保留余额限制仅买 2 次", st.purchases[2] and st.purchases[2].goods == 1002 and st.purchases[2].times == 2)
check("2001 买满 3 次", st.purchases[3] and st.purchases[3].goods == 2001 and st.purchases[3].times == 3)
check("完成后余额不低于保留线", st.bal_home >= 10000 and st.bal_uni >= 10000)

-- 2. 余额同步延迟时，balance_cap 防止花穿保留线
local ctx2, st2, cfg2 = new_env({ bal_home = 10600, keep_home = 10000, goods = "1001,1002", delay_balance_sync = true })
mod.on_start(ctx2)
ticks(ctx2, 0.4)
cfg2.action = "start"
cfg2.revision = "rev-2"
ticks(ctx2, 4.0)
-- 1001 买 5 次花 500，理论仅剩 100，虽然服务端余额还没同步，cap 应阻止买 1002（单价 500）
check("余额延迟同步时 cap 阻止超买", #st2.purchases == 1 and st2.purchases[1].goods == 1001)

-- 3. 上线自动购买等进图稳定 5 秒后触发一次，在线不重触发
local ctx3, st3 = new_env({ bal_home = 12000, goods = "1001", buy_on_login = true })
mod.on_start(ctx3)
ticks(ctx3, 3.0)
check("进图未满 5 秒不提前触发", #st3.purchases == 0)
ticks(ctx3, 4.0)
check("进图稳定 5 秒后自动购买触发", #st3.purchases == 1 and st3.purchases[1].goods == 1001)
st3.stock["101:1001"] = 5
ticks(ctx3, 4.0)
check("在线期间不会重复触发", #st3.purchases == 1)

-- 4. 游戏内把 buy_on_login 从关切到开，不立刻误买
local ctx4, st4, cfg4 = new_env({ bal_home = 12000, goods = "1001", buy_on_login = false })
mod.on_start(ctx4)
ticks(ctx4, 6.0)
cfg4.buy_on_login = true
ticks(ctx4, 4.0)
check("大世界内开启开关不立刻误买", #st4.purchases == 0)

if failed > 0 then
  error(failed .. " 项失败")
end
print("全部通过")
