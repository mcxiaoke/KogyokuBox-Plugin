-- kogyoku.autoshop / 商店自动购买（家园币 + 尤尼 NPC 商店）
-- 通过游戏原生配置表扫描 NPC 限购商品，通过 L_ShopStore / L_PlayerStore 串行购买。
-- 同一时刻最多 1 个在途请求，带余额封顶保护、停止冷却与下单节流间隔。

local mod = { manages_status = true }

local CURRENCY_HOME = 103
local CURRENCY_UNI = 2
local TICK_GAP = 0.2
local BALANCE_GAP = 2.0
local REPLY_TIMEOUT = 6.0
local LOGIN_SETTLE_SEC = 5.0
local COOLDOWN_BASE = 0.35
local COOLDOWN_SPAN = 0.25

local GAME_HELPER_SRC = [[
local M = {}

local function esc(s)
  s = tostring(s or "")
  s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", "\\r"):gsub("\n", "\\n"):gsub("\t", "\\t")
  return '"' .. s .. '"'
end

local function lang_val(obj)
  if obj == nil then return "" end
  local ok, v = pcall(function() return obj.value end)
  if ok and v ~= nil then return tostring(v) end
  return ""
end

local function safe_num(v)
  local n = tonumber(v)
  if not n or n ~= n or n == math.huge or n == -math.huge then return 0 end
  return n
end

local function to_list(col)
  local out = {}
  if col == nil then return out end
  local ok_cnt, cnt = pcall(function() return col.Count end)
  if ok_cnt and type(cnt) == "number" then
    for i = 0, cnt - 1 do
      local ok_v, val = pcall(function() return col[i] end)
      if ok_v and val ~= nil then out[#out + 1] = val end
    end
    return out
  end
  local ok_len, len = pcall(function() return col.Length end)
  if ok_len and type(len) == "number" then
    for i = 0, len - 1 do
      local ok_v, val = pcall(function() return col[i] end)
      if ok_v and val ~= nil then out[#out + 1] = val end
    end
    return out
  end
  return out
end

function M.scan_catalog()
  local tbl = CS.Azur.Gameplay.Table
  local group_tbl = tbl.TDShopGroupTable
  local shop_tbl = tbl.TDShopTable
  local goods_tbl = tbl.TDGoodsTable
  local cur_tbl = tbl.TDCurrencyTable
  local inst = group_tbl.GetInstance(false)
  if not inst then return "" end
  local en = inst:GetKeysEnumerator()
  if not en then return "" end

  local home_name, uni_name = "家园币", "尤尼"
  local ok_h, row_h = pcall(function() return cur_tbl.GetData(103, false) end)
  if ok_h and row_h then
    local n = lang_val(row_h.name)
    if n ~= "" then home_name = n end
  end
  local ok_u, row_u = pcall(function() return cur_tbl.GetData(2, false) end)
  if ok_u and row_u then
    local n = lang_val(row_u.name)
    if n ~= "" then uni_name = n end
  end

  local seen_shops = {}
  local shops_json = {}
  local count_rows = 0

  while count_rows < 100000 and en:MoveNext() do
    count_rows = count_rows + 1
    local gid = en.Current
    local ok_g, group = pcall(function() return group_tbl.GetData(gid, false) end)
    if ok_g and group and not group.isMall and group.shopType == 2 then
      local slist = to_list(group.shopList)
      for _, sid in ipairs(slist) do
        sid = tonumber(sid)
        if sid and not seen_shops[sid] then
          seen_shops[sid] = true
          local ok_s, shop = pcall(function() return shop_tbl.GetData(sid, false) end)
          if ok_s and shop then
            local sname = lang_val(shop.shopName)
            local home_goods, uni_goods = {}, {}
            local seen_goods = {}
            for _, goods_id in ipairs(to_list(shop.goodsList)) do
              goods_id = tonumber(goods_id)
              if goods_id and not seen_goods[goods_id] then
                seen_goods[goods_id] = true
                local ok_gd, gd = pcall(function() return goods_tbl.GetData(goods_id, false) end)
                if ok_gd and gd and not gd.isDelete then
                  local limit = tonumber(gd.goodsNum) or 0
                  if limit > 0 then
                    local costs = to_list(gd.costId)
                    if #costs == 1 then
                      local entry = to_list(costs[1])
                      if #entry == 3 and tonumber(entry[1]) == 10 then
                        local cid = tonumber(entry[2]) or 0
                        local price = tonumber(entry[3]) or -1
                        if price >= 0 and (cid == 103 or cid == 2) then
                          local gname = lang_val(gd.goodsName)
                          local rtype = tonumber(gd.refreshType) or 0
                          local item_json = string.format(
                            '{"id":%d,"name":%s,"price":%d,"currency":%d,"limit":%d,"refresh_type":%d}',
                            goods_id, esc(gname), price, cid, limit, rtype
                          )
                          if cid == 103 then
                            home_goods[#home_goods + 1] = item_json
                          else
                            uni_goods[#uni_goods + 1] = item_json
                          end
                        end
                      end
                    end
                  end
                end
              end
            end
            if #home_goods > 0 then
              shops_json[#shops_json + 1] = string.format(
                '{"id":%d,"tab":"home","name":%s,"goods":[%s]}',
                sid, esc(sname), table.concat(home_goods, ",")
              )
            end
            if #uni_goods > 0 then
              shops_json[#shops_json + 1] = string.format(
                '{"id":%d,"tab":"uni","name":%s,"goods":[%s]}',
                sid, esc(sname), table.concat(uni_goods, ",")
              )
            end
          end
        end
      end
    end
  end

  return string.format(
    '{"schema":1,"currencies":{"home":%s,"uni":%s},"shops":[%s]}',
    esc(home_name), esc(uni_name), table.concat(shops_json, ",")
  )
end

local function stores()
  if type(L_StoreManager) ~= "table" or type(L_StoreManager._stores) ~= "table" then
    return nil, nil
  end
  return L_StoreManager._stores.L_ShopStore, L_StoreManager._stores.L_PlayerStore
end

function M.player_state()
  local _, player = stores()
  if type(player) ~= "table" then return "offline" end
  local ok, info = pcall(function() return player:getPlayerBaseInfo() end)
  if not ok or type(info) ~= "table" then return "offline" end
  if info.home_lv == nil then return "unknown" end
  return "ready"
end

function M.balances()
  local _, player = stores()
  if type(player) ~= "table" then return "" end
  local ok1, h = pcall(function() return player:getCurrencyNum(103) end)
  local ok2, u = pcall(function() return player:getCurrencyNum(2) end)
  if not ok1 or not ok2 or h == nil or u == nil then return "" end
  return string.format("%.0f|%.0f", safe_num(h), safe_num(u))
end

function M.is_cached(shop_id)
  local shop = stores()
  if type(shop) ~= "table" or type(shop.data) ~= "table" or type(shop.data.shopList) ~= "table" then
    return "0"
  end
  return shop.data.shopList[shop_id] ~= nil and "1" or "0"
end

function M.req_list(shop_id)
  local shop = stores()
  if type(shop) ~= "table" then return "0" end
  local ok = pcall(function() shop:req_listShopItems(shop_id) end)
  return ok and "1" or "0"
end

function M.get_stock(shop_id, goods_id)
  local shop = stores()
  if type(shop) ~= "table" then return "-1" end
  local ok, v = pcall(function() return shop:getStock(shop_id, goods_id) end)
  if not ok then return "-1" end
  return string.format("%.0f", safe_num(v))
end

function M.cached_stocks(pairs_str)
  local shop = stores()
  if type(shop) ~= "table" or type(shop.data) ~= "table" or type(shop.data.shopList) ~= "table" then
    return "{}"
  end
  local shop_list = shop.data.shopList
  local out = {}
  for sid_s, gid_s in tostring(pairs_str or ""):gmatch("(%d+):(%d+)") do
    local sid = tonumber(sid_s)
    local gid = tonumber(gid_s)
    if sid and gid and shop_list[sid] ~= nil then
      local ok, v = pcall(function() return shop:getStock(sid, gid) end)
      if ok and v ~= nil then
        out[#out + 1] = string.format('"%d":%.0f', gid, safe_num(v))
      end
    end
  end
  return "{" .. table.concat(out, ",") .. "}"
end

function M.purchase(shop_id, goods_id, times)
  local shop = stores()
  if type(shop) ~= "table" then return "0" end
  local param = {
    shop_id = shop_id,
    items = {
      { goods_id = goods_id, slot_id = goods_id, times = times }
    },
    sign = 0,
  }
  local ok = pcall(function() shop:req_purchaseShopItem(param) end)
  return ok and "1" or "0"
end

package.loaded["__kogyoku_autoshop"] = M
return "ok"
]]

-- 简易目录解析：仅解析我们自己产出的固定格式 JSON，提取购买所需字段。
local function parse_catalog_jobs(raw)
  local jobs = {}
  if type(raw) ~= "string" or raw == "" then
    return jobs
  end
  local pos = 1
  while true do
    local s, e, sid, tab = raw:find('{"id":(%d+),"tab":"(%a+)","name":', pos)
    if not s then break end
    local gs = raw:find('"goods":%[', e)
    if not gs then break end
    local ge = raw:find('%]}', gs)
    if not ge then break end
    local block = raw:sub(gs, ge)
    local shop_id = tonumber(sid)
    for gid, price, cid, limit in block:gmatch('{"id":(%d+),"name":".-","price":(%d+),"currency":(%d+),"limit":(%d+)') do
      jobs[#jobs + 1] = {
        shop = shop_id,
        tab = tab,
        goods = tonumber(gid),
        price = tonumber(price),
        currency = tonumber(cid),
        limit = tonumber(limit),
      }
    end
    pos = ge + 2
  end
  return jobs
end

local function parse_selected_goods(raw)
  local set, count = {}, 0
  if type(raw) ~= "string" then
    return set, 0
  end
  for token in raw:gmatch("%d+") do
    local id = tonumber(token)
    if id and id > 0 and not set[id] then
      set[id] = true
      count = count + 1
    end
  end
  return set, count
end

local function escape_json(s)
  s = tostring(s or "")
  s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", "\\r"):gsub("\n", "\\n")
  return '"' .. s .. '"'
end

-- 运行期状态
local now_sec = 0
local tick_acc = 0
local balance_acc = 0
local lua_mgr = nil
local helper_ready = false
local catalog_raw = ""
local catalog_items = {}
local catalog_pairs = ""
local stocks_json = "{}"
local prefetch_queue = {}
local prefetch_head = 1
local prefetch_wait_shop = nil
local prefetch_deadline = 0
local prefetch_next_at = 0
local scan_pending = true
local last_revision = ""
local login_handled = false
local login_check_at = 0
local world_ready_since = nil
local last_buy_on_login = false
local settle_until = 0
local bal_home, bal_uni = nil, nil
local last_report = ""
local last_state_json = ""
local last_result = ""

local run = {
  active = false,
  jobs = {},
  head = 1,
  listed = {},
  wait = "none", -- none | list | purchase | cooldown
  stock_before = 0,
  balance_after = nil,
  balance_cap = {},
  deadline = 0,
  purchased = 0,
  skipped = 0,
  total = 0,
}

local function reset_run()
  run.active = false
  run.jobs = {}
  run.head = 1
  run.listed = {}
  run.wait = "none"
  run.stock_before = 0
  run.balance_after = nil
  run.balance_cap = {}
  run.deadline = 0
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

local RELOAD_SENTINEL = "__KOGYOKU_AUTOSHOP_RELOAD__"

local function install_helper(g)
  local res = lua_exec(g, GAME_HELPER_SRC)
  if res == "ok" then
    helper_ready = true
    return true
  end
  helper_ready = false
  return false
end

-- 单次 DoString 调用 helper，仅在游戏重载清空 package.loaded 时才重新安装并重试一次。
local function call_helper(g, expr)
  if not helper_ready and not install_helper(g) then return nil end
  local code = 'local M=package.loaded["__kogyoku_autoshop"]; if not M then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
  local res = lua_exec(g, code)
  if res == RELOAD_SENTINEL then
    helper_ready = false
    if install_helper(g) then
      res = lua_exec(g, code)
    else
      return nil
    end
  end
  if res == RELOAD_SENTINEL then return nil end
  return res
end

local function write_runtime_state(ctx)
  if not ctx or type(ctx.write_state) ~= "function" then return end
  local pending = run.active and math.max(0, #run.jobs - run.head + 1) or 0
  local bh = bal_home ~= nil and string.format("%.0f", bal_home) or "null"
  local bu = bal_uni ~= nil and string.format("%.0f", bal_uni) or "null"
  local payload = string.format(
    '{"schema":1,"buying":%s,"purchased":%d,"pending":%d,"skipped":%d,"catalog_count":%d,"balances":{"home":%s,"uni":%s},"stocks":%s,"last_result":%s}',
    run.active and "true" or "false",
    run.purchased,
    pending,
    run.skipped,
    #catalog_items,
    bh,
    bu,
    stocks_json,
    escape_json(last_result)
  )
  if payload ~= last_state_json then
    last_state_json = payload
    pcall(ctx.write_state, "runtime.json", payload)
  end
end

local function report_status(ctx, text)
  if text ~= last_report then
    last_report = text
    ctx.report("active", text)
  end
  write_runtime_state(ctx)
end

local function configured_keep(ctx, tab)
  local key = tab == "home" and "keep_home" or "keep_uni"
  local v = tonumber(ctx.setting(key, 10000)) or 10000
  if v < 0 then v = 0 end
  return v
end

local function refresh_balances(g)
  local raw = call_helper(g, "balances()")
  if type(raw) ~= "string" or raw == "" then return false end
  local h, u = raw:match("^(%-?%d+)|(%-?%d+)$")
  if not h or not u then return false end
  bal_home = tonumber(h)
  bal_uni = tonumber(u)
  return true
end

local function refresh_stocks(g)
  if catalog_pairs == "" then return false end
  local raw = call_helper(g, string.format('cached_stocks(%q)', catalog_pairs))
  if type(raw) == "string" and raw:sub(1, 1) == "{" then
    stocks_json = raw
    return true
  end
  return false
end

local function lower_cap(currency)
  if run.balance_after == nil then return end
  local cur = run.balance_cap[currency]
  if cur == nil or run.balance_after < cur then
    run.balance_cap[currency] = run.balance_after
  end
end

local function finish_run(ctx, reason)
  local purchased, skipped = run.purchased, run.skipped
  reset_run()
  if reason == "stopped" then
    last_result = string.format("已停止（已购 %d · 跳过 %d）", purchased, skipped)
  elseif reason == "error" then
    last_result = string.format("购买中断（已购 %d · 跳过 %d）", purchased, skipped)
  else
    last_result = string.format("已完成（已购 %d · 跳过 %d）", purchased, skipped)
  end
  report_status(ctx, last_result)
end

local function begin_run(ctx, automatic)
  if automatic and (ctx.setting("buy_on_login", false) ~= true or login_handled) then
    return false
  end
  local selected, selected_count = parse_selected_goods(ctx.setting("goods", ""))
  login_handled = true
  if selected_count == 0 or #catalog_items == 0 then
    if not automatic then
      last_result = selected_count == 0 and "未勾选任何商品" or "商店目录尚未就绪"
      report_status(ctx, last_result)
    end
    return false
  end
  reset_run()
  for _, item in ipairs(catalog_items) do
    if selected[item.goods] then
      run.jobs[#run.jobs + 1] = item
    end
  end
  run.purchased = 0
  run.skipped = 0
  run.total = #run.jobs
  if run.total == 0 then
    if not automatic then
      last_result = "所选商品不在当前 NPC 商店目录中"
      report_status(ctx, last_result)
    end
    return false
  end
  run.active = true
  last_result = string.format("准备购买 %d 件商品", run.total)
  report_status(ctx, string.format("自动购买中 · 已购 0 · 待购 %d · 跳过 0", run.total))
  return true
end

local function cooldown_duration()
  -- 确定性微抖动（0.35s ~ 0.60s），避免固定节拍连发。
  local frac = (run.purchased * 37 + run.skipped * 17 + math.floor(now_sec * 10)) % 100
  return COOLDOWN_BASE + (frac / 100.0) * COOLDOWN_SPAN
end

local function step_run(ctx, g)
  if not run.active then return end
  local job = run.jobs[run.head]
  if not job then
    finish_run(ctx, "completed")
    return
  end

  if run.wait == "cooldown" then
    if now_sec < run.deadline then return end
    run.wait = "none"
  end

  if run.wait == "purchase" then
    local after = tonumber(call_helper(g, string.format("get_stock(%d,%d)", job.shop, job.goods)))
    if after ~= nil and after >= 0 and after < run.stock_before then
      lower_cap(job.currency)
      settle_until = 0
      run.purchased = run.purchased + 1
      run.head = run.head + 1
      run.wait = "cooldown"
      run.deadline = now_sec + cooldown_duration()
      refresh_balances(g)
      refresh_stocks(g)
      local pending = math.max(0, #run.jobs - run.head + 1)
      report_status(ctx, string.format("自动购买中 · 已购 %d · 待购 %d · 跳过 %d", run.purchased, pending, run.skipped))
      return
    end
    if now_sec < run.deadline then return end
    lower_cap(job.currency)
    run.skipped = run.skipped + 1
    run.head = run.head + 1
    run.wait = "none"
    local pending = math.max(0, #run.jobs - run.head + 1)
    report_status(ctx, string.format("自动购买中 · 已购 %d · 待购 %d · 跳过 %d", run.purchased, pending, run.skipped))
    return
  end

  local cached = call_helper(g, string.format("is_cached(%d)", job.shop))
  if cached ~= "1" then
    if run.wait == "list" then
      if now_sec < run.deadline then return end
      -- 拉取库存超时：跳过该商店全部待购商品
      run.wait = "none"
      local shop_id = job.shop
      while run.jobs[run.head] and run.jobs[run.head].shop == shop_id do
        run.skipped = run.skipped + 1
        run.head = run.head + 1
      end
      local pending = math.max(0, #run.jobs - run.head + 1)
      report_status(ctx, string.format("自动购买中 · 已购 %d · 待购 %d · 跳过 %d", run.purchased, pending, run.skipped))
      return
    end
    if run.listed[job.shop] then
      run.skipped = run.skipped + 1
      run.head = run.head + 1
      return
    end
    run.listed[job.shop] = true
    call_helper(g, string.format("req_list(%d)", job.shop))
    run.wait = "list"
    run.deadline = now_sec + REPLY_TIMEOUT
    return
  end
  run.wait = "none"

  -- 购买过程中若用户取消勾选，立即跳过
  local selected = parse_selected_goods(ctx.setting("goods", ""))
  if not selected[job.goods] then
    run.skipped = run.skipped + 1
    run.head = run.head + 1
    return
  end

  local raw_stock = tonumber(call_helper(g, string.format("get_stock(%d,%d)", job.shop, job.goods))) or 0
  local stock = math.min(raw_stock, job.limit)
  if stock < 1 then
    run.skipped = run.skipped + 1
    run.head = run.head + 1
    return
  end

  run.balance_after = nil
  local times = math.floor(stock)
  if job.price > 0 then
    refresh_balances(g)
    local balance = job.currency == CURRENCY_HOME and (bal_home or 0) or (bal_uni or 0)
    local cap = run.balance_cap[job.currency]
    if cap ~= nil and cap < balance then
      balance = cap
    end
    local keep = configured_keep(ctx, job.tab)
    local affordable = math.floor(math.max(0, balance - keep) / job.price)
    times = math.min(times, affordable)
    if times < 1 then
      run.skipped = run.skipped + 1
      run.head = run.head + 1
      return
    end
    run.balance_after = balance - times * job.price
  end

  run.stock_before = raw_stock
  local sent = call_helper(g, string.format("purchase(%d,%d,%d)", job.shop, job.goods, times))
  if sent ~= "1" then
    run.skipped = run.skipped + 1
    run.head = run.head + 1
    return
  end
  run.wait = "purchase"
  run.deadline = now_sec + REPLY_TIMEOUT
  settle_until = run.deadline
end

local function reset_prefetch(shop_ids)
  prefetch_queue = shop_ids or {}
  prefetch_head = 1
  prefetch_wait_shop = nil
  prefetch_deadline = 0
  prefetch_next_at = now_sec + 0.35
end

local function step_prefetch(ctx, g)
  if run.active or prefetch_head > #prefetch_queue then return end
  if prefetch_wait_shop ~= nil then
    if call_helper(g, string.format("is_cached(%d)", prefetch_wait_shop)) == "1" then
      prefetch_wait_shop = nil
      prefetch_head = prefetch_head + 1
      prefetch_next_at = now_sec + 0.35
      if refresh_stocks(g) then
        write_runtime_state(ctx)
      end
      return
    end
    if now_sec < prefetch_deadline then return end
    prefetch_wait_shop = nil
    prefetch_head = prefetch_head + 1
    prefetch_next_at = now_sec + 0.35
    return
  end
  if now_sec < prefetch_next_at then return end
  while prefetch_head <= #prefetch_queue do
    local sid = prefetch_queue[prefetch_head]
    if call_helper(g, string.format("is_cached(%d)", sid)) == "1" then
      prefetch_head = prefetch_head + 1
      if refresh_stocks(g) then
        write_runtime_state(ctx)
      end
    else
      call_helper(g, string.format("req_list(%d)", sid))
      prefetch_wait_shop = sid
      prefetch_deadline = now_sec + REPLY_TIMEOUT
      return
    end
  end
end

local function do_scan(ctx, g)
  local raw = call_helper(g, "scan_catalog()")
  if type(raw) == "string" and raw ~= "" then
    catalog_raw = raw
    catalog_items = parse_catalog_jobs(raw)
    local pairs_buf = {}
    local seen_shop, shop_ids = {}, {}
    for _, it in ipairs(catalog_items) do
      pairs_buf[#pairs_buf + 1] = tostring(it.shop) .. ":" .. tostring(it.goods)
      if not seen_shop[it.shop] then
        seen_shop[it.shop] = true
        shop_ids[#shop_ids + 1] = it.shop
      end
    end
    catalog_pairs = table.concat(pairs_buf, ",")
    reset_prefetch(shop_ids)
    refresh_stocks(g)
    if ctx and type(ctx.write_state) == "function" then
      pcall(ctx.write_state, "catalog.json", raw)
    end
    return true
  end
  return false
end

function mod.on_start(ctx)
  now_sec = 0
  tick_acc = 0
  balance_acc = BALANCE_GAP
  lua_mgr = nil
  helper_ready = false
  catalog_raw = ""
  catalog_items = {}
  catalog_pairs = ""
  stocks_json = "{}"
  reset_prefetch({})
  scan_pending = true
  last_revision = tostring(ctx.setting("revision", "") or "")
  login_handled = false
  login_check_at = 0
  world_ready_since = nil
  last_buy_on_login = ctx.setting("buy_on_login", false) == true
  settle_until = 0
  bal_home, bal_uni = nil, nil
  last_report = ""
  last_state_json = ""
  last_result = ""
  reset_run()
  report_status(ctx, "等待进入大世界")
end

function mod.on_tick(ctx, dt)
  local step = math.min(math.max(dt or 0, 0), 1.0)
  now_sec = now_sec + step
  tick_acc = tick_acc + step
  if tick_acc < TICK_GAP then return end
  local elapsed = tick_acc
  tick_acc = 0

  -- 检查工具箱发来的动作指令（action + revision）
  local rev = tostring(ctx.setting("revision", "") or "")
  local pending_action = nil
  if rev ~= "" and rev ~= last_revision then
    last_revision = rev
    pending_action = tostring(ctx.setting("action", "") or "")
  end

  if pending_action == "stop" then
    login_handled = true
    if run.active then
      finish_run(ctx, "stopped")
    end
    return
  end
  if pending_action == "scan" then
    scan_pending = true
  end

  if not ctx.world_ready() then
    if run.active then
      finish_run(ctx, "error")
    end
    world_ready_since = nil
    login_handled = false
    last_buy_on_login = ctx.setting("buy_on_login", false) == true
    report_status(ctx, "等待进入大世界")
    return
  end

  if world_ready_since == nil then
    world_ready_since = now_sec
  end

  -- 在大世界内把「上线后自动购买」从关切到开时，不立刻当场误买，等下次重新进图/登录再触发。
  local buy_on_login_now = ctx.setting("buy_on_login", false) == true
  if buy_on_login_now and not last_buy_on_login then
    login_handled = true
  end
  last_buy_on_login = buy_on_login_now

  local g = ctx.game
  if scan_pending or #catalog_items == 0 then
    if do_scan(ctx, g) then
      scan_pending = false
      write_runtime_state(ctx)
    end
  end

  -- 定期刷新货币余额与已缓存商店库存（空闲且预拉完成后降频到 10s，减少无谓 DoString）
  balance_acc = balance_acc + elapsed
  local bal_gap = (run.active or prefetch_wait_shop ~= nil or prefetch_head <= #prefetch_queue) and BALANCE_GAP or 10.0
  if balance_acc >= bal_gap then
    balance_acc = 0
    local changed = refresh_balances(g)
    if refresh_stocks(g) then changed = true end
    if changed then
      write_runtime_state(ctx)
    end
  end

  if pending_action == "start" then
    if now_sec < settle_until then
      report_status(ctx, string.format("等待上一笔订单确认（%.1fs）", settle_until - now_sec))
      -- 保留待启动：下一次 tick 再试
      last_revision = ""
      return
    end
    refresh_balances(g)
    begin_run(ctx, false)
  end

  -- 上线自动购买检查：等进大世界稳定 5 秒后再触发（在采集插件 15 秒同步前买完）
  if not run.active and buy_on_login_now and now_sec >= settle_until and now_sec >= login_check_at and
     world_ready_since ~= nil and (now_sec - world_ready_since) >= LOGIN_SETTLE_SEC then
    login_check_at = now_sec + (login_handled and 1.0 or 3.0)
    local pstate = call_helper(g, "player_state()")
    if pstate == "offline" then
      login_handled = false
    elseif pstate == "ready" and not login_handled and #catalog_items > 0 then
      if refresh_balances(g) then
        begin_run(ctx, true)
      end
    end
  end

  if run.active then
    step_run(ctx, g)
    return
  end

  step_prefetch(ctx, g)

  local _, sel_cnt = parse_selected_goods(ctx.setting("goods", ""))
  if last_result ~= "" then
    report_status(ctx, last_result)
  else
    report_status(ctx, string.format("待机 · 已选 %d 件商品", sel_cnt))
  end
end

function mod.on_stop(ctx)
  reset_run()
  lua_mgr = nil
  helper_ready = false
  write_runtime_state(ctx)
  return true
end

return mod
