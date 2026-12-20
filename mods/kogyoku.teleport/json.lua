-- 极简 JSON 编解码，仅用于点位持久化与 checklist 目录。
local M = {}

local ARRAY_MT = { __jsonarray = true }

function M.array(t)
  return setmetatable(t or {}, ARRAY_MT)
end

local function is_array(t)
  if getmetatable(t) == ARRAY_MT then return true end
  local n = #t
  if n == 0 then return false end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k > n or math.floor(k) ~= k then return false end
    count = count + 1
  end
  return count == n
end

local function escape(s)
  s = tostring(s)
  return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
    if c == '"' then return '\\"' end
    if c == '\\' then return '\\\\' end
    if c == '\n' then return '\\n' end
    if c == '\r' then return '\\r' end
    if c == '\t' then return '\\t' end
    return string.format('\\u%04x', c:byte())
  end) .. '"'
end

local function encode_value(v)
  local tv = type(v)
  if v == nil then return "null" end
  if tv == "boolean" then return v and "true" or "false" end
  if tv == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "0" end
    if math.type(v) == "integer" then return tostring(v) end
    return string.format("%.14g", v)
  end
  if tv == "string" then return escape(v) end
  if tv ~= "table" then return escape(tostring(v)) end
  if is_array(v) then
    local out = {}
    for i = 1, #v do out[i] = encode_value(v[i]) end
    return "[" .. table.concat(out, ",") .. "]"
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  local out = {}
  for _, k in ipairs(keys) do
    out[#out + 1] = escape(k) .. ":" .. encode_value(v[k])
  end
  return "{" .. table.concat(out, ",") .. "}"
end

function M.encode(v)
  return encode_value(v)
end

local function utf8_char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F))
  end
  if cp < 0x10000 then
    return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
  end
  return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
    0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
end

local function skip_ws(s, i)
  local _, j = s:find("^[ \t\r\n]*", i)
  return (j or (i - 1)) + 1
end

local parse_value

local function parse_string(s, i)
  -- s:sub(i,i) == '"'
  i = i + 1
  local out = {}
  while i <= #s do
    local c = s:sub(i, i)
    if c == '"' then return table.concat(out), i + 1 end
    if c == "\\" then
      local e = s:sub(i + 1, i + 1)
      if e == "n" then out[#out + 1] = "\n"; i = i + 2
      elseif e == "r" then out[#out + 1] = "\r"; i = i + 2
      elseif e == "t" then out[#out + 1] = "\t"; i = i + 2
      elseif e == "b" then out[#out + 1] = "\b"; i = i + 2
      elseif e == "f" then out[#out + 1] = "\f"; i = i + 2
      elseif e == '"' or e == "\\" or e == "/" then out[#out + 1] = e; i = i + 2
      elseif e == "u" then
        local hex = s:sub(i + 2, i + 5)
        local cp = tonumber(hex, 16)
        if not cp then error("invalid unicode escape") end
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i, i + 1) == "\\u" then
          local low = tonumber(s:sub(i + 2, i + 5), 16)
          if low and low >= 0xDC00 and low <= 0xDFFF then
            cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00)
            i = i + 6
          end
        end
        out[#out + 1] = utf8_char(cp)
      else
        error("invalid escape")
      end
    else
      local start = i
      local nexts = s:find('[\\"]', i)
      if not nexts then error("unterminated string") end
      out[#out + 1] = s:sub(start, nexts - 1)
      i = nexts
    end
  end
  error("unterminated string")
end

local function parse_number(s, i)
  local start = i
  local _, e = s:find("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
  if not e then error("invalid number") end
  local raw = s:sub(start, e)
  local num = tonumber(raw)
  if not num then error("invalid number") end
  return num, e + 1
end

local function parse_array(s, i)
  local out = {}
  i = skip_ws(s, i + 1)
  if s:sub(i, i) == "]" then return out, i + 1 end
  while true do
    local v
    v, i = parse_value(s, i)
    out[#out + 1] = v
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == "," then i = skip_ws(s, i + 1)
    elseif c == "]" then return out, i + 1
    else error("invalid array") end
  end
end

local function parse_object(s, i)
  local out = {}
  i = skip_ws(s, i + 1)
  if s:sub(i, i) == "}" then return out, i + 1 end
  while true do
    if s:sub(i, i) ~= '"' then error("invalid object key") end
    local key
    key, i = parse_string(s, i)
    i = skip_ws(s, i)
    if s:sub(i, i) ~= ":" then error("missing colon") end
    i = skip_ws(s, i + 1)
    local v
    v, i = parse_value(s, i)
    out[key] = v
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == "," then i = skip_ws(s, i + 1)
    elseif c == "}" then return out, i + 1
    else error("invalid object") end
  end
end

parse_value = function(s, i)
  i = skip_ws(s, i)
  local c = s:sub(i, i)
  if c == '"' then return parse_string(s, i) end
  if c == "[" then return parse_array(s, i) end
  if c == "{" then return parse_object(s, i) end
  if c == "-" or c:match("%d") then return parse_number(s, i) end
  if s:sub(i, i + 3) == "true" then return true, i + 4 end
  if s:sub(i, i + 4) == "false" then return false, i + 5 end
  if s:sub(i, i + 3) == "null" then return nil, i + 4 end
  error("invalid json at " .. tostring(i))
end

function M.decode(text)
  if type(text) ~= "string" then error("json must be a string") end
  local s = text:gsub("^\239\187\191", "")
  local v, i = parse_value(s, 1)
  i = skip_ws(s, i)
  if i <= #s then error("trailing json") end
  return v
end

return M
