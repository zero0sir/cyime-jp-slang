-- 日语流行语联想插件 v0.3.0
-- 设计要点（经 Gemini Neon 审计 + 真机实测后定稿）：
--  1) 热路径首字节早退：输入首字节不是平假名的 0xE3 立刻返回，中文/英文输入零打扰。
--  2) 在线词库用「首假名分片 + TSV」存储（host.config 底层是 SharedPreferences，
--     整表 JSON 解码有 15ms 超时/熔断风险）；查表只在 1~3KB 的单个分片里做字面搜索。
--  3) 完全让位：引擎候选里已有的表记，插件不再插入，不干预引擎排序
--     （实测 azooKey 不会从插件直出候选学习，插件只填引擎的空缺）。
--  4) 受控前缀联想：无精确命中时才触发，纯假名且 >=2 字，结果插在引擎前两名之后、上限 2 条。
--  5) 更新带校验：格式或条数不达标绝不覆盖旧词库；主源失败自动切备用 CDN 源。

local plugin = {}

local DEFAULT_DICT_URL = "https://cdn.jsdelivr.net/gh/zero0sir/jp-slang-dict@main/slang.tsv"
local FALLBACK_DICT_URL = "https://raw.githubusercontent.com/zero0sir/jp-slang-dict/main/slang.tsv"
local COMMENT = "流行語"
local MAX_SURFACES = 2
local MAX_PREFIX = 2

-- 内置精选词表：值可为字符串或表记数组（已按正式度离线排序）
local BUILTIN = {
  ["どぱがき"] = "ドパガキ",
  ["かえるか"] = "蛙化",
  ["へびか"] = "蛇化", -- 注：azooKey 已原生收录，运行时由让位规则自动跳过，保留作兜底
  ["いんきゃ"] = "陰キャ",
  ["ようきゃ"] = "陽キャ",
  ["おしかつ"] = "推し活",
  ["おしへん"] = "推し変",
  ["てえてえ"] = "てぇてぇ",
  ["ぴえん"] = "ぴえん🥺",
  ["かいわい"] = "界隈",
  ["がちぜい"] = "ガチ勢",
  ["ばずる"] = "バズる",
  ["えもい"] = "エモい",
  ["きゅんです"] = "きゅんです",
  ["おぢさん"] = "おぢさん",
  ["ちゅきちゅき"] = "ちゅきちゅき",
  ["ぬいかつ"] = "ぬい活",
  ["りあじゅう"] = "リア充",
  ["ぼっち"] = "ぼっち",
  ["つんだく"] = "積読",
  ["おとなかい"] = "大人買い",
  ["ひきにーと"] = "ヒキニート",
  ["めろい"] = "メロい",
  ["くさはえる"] = "草生える",
  ["おはようございまーす"] = "おはようございまーす",
  ["やばい"] = "ヤバい",
  ["まじまんじ"] = "マジ卍",
  ["あげみざわ"] = "あげみざわ",
  ["りょ"] = "りょ",
  ["おけまる"] = "おけまる",
  ["きまず"] = "気まず",
  ["すこ"] = "すこ",
  ["よき"] = "良き",
  ["わかりみ"] = "わかりみ",
  ["つらみ"] = "つらみ",
  ["ねむみ"] = "ねむみ",
  ["しかかたん"] = "鹿ヶ谷たん",
  ["とぅいんくる"] = "トゥインクル",
}

-- ---------- 工具 ----------

local function surfacesOf(v)
  if v == nil then return nil end
  if type(v) == "table" then return v end
  return { v }
end

local function firstKana(s) return s:sub(1, 3) end

-- 纯假名判断：假名 UTF-8 全部 >= 0x80；含任何 ASCII 字节（含未闭合罗马字）即否
local function isPureKana(s)
  for i = 1, #s do
    if s:byte(i) < 128 then return false end
  end
  return #s >= 3 and s:byte(1) == 0xE3
end

-- ---------- 在线词库（分片 TSV） ----------

local shardCache = {}   -- kana -> shard 原文
local shardCacheN = 0

local function getShard(kana)
  local s = shardCache[kana]
  if s ~= nil then return s end
  local v = host.config.get("d:" .. kana)
  if v == nil or v == "" then return nil end
  if shardCacheN >= 16 then shardCache = {}; shardCacheN = 0 end
  shardCache[kana] = v
  shardCacheN = shardCacheN + 1
  return v
end

-- 在分片原文里按行首字面查找 reading，返回其表记数组或 nil
local function shardLookup(shard, reading)
  local hay = "\n" .. shard
  local pos = hay:find("\n" .. reading .. "\t", 1, true)
  if not pos then return nil end
  local start = pos + #reading + 2
  local nl = hay:find("\n", start, true)
  local rest = nl and hay:sub(start, nl - 1) or hay:sub(start)
  local out = {}
  for surf in rest:gmatch("[^\t]+") do out[#out + 1] = surf end
  return out
end

local function remoteSurfaces(reading)
  local shard = getShard(firstKana(reading))
  if not shard then return nil end
  return shardLookup(shard, reading)
end

-- ---------- 前缀索引（内置） ----------

local builtinBuckets = nil
local function getBuiltinBuckets()
  if builtinBuckets then return builtinBuckets end
  builtinBuckets = {}
  for reading in pairs(BUILTIN) do
    local k2 = reading:sub(1, 6)
    local b = builtinBuckets[k2]
    if not b then b = {}; builtinBuckets[k2] = b end
    b[#b + 1] = reading
  end
  return builtinBuckets
end

-- 前缀联想：返回最多 MAX_PREFIX 个表记
local function prefixSurfaces(input)
  local out, seen = {}, {}
  local function push(surf)
    if surf and not seen[surf] and #out < MAX_PREFIX then
      seen[surf] = true; out[#out + 1] = surf
    end
  end
  -- 内置：按前两假名取桶再过滤
  local bucket = getBuiltinBuckets()[input:sub(1, 6)]
  if bucket then
    for _, reading in ipairs(bucket) do
      if reading ~= input and reading:sub(1, #input) == input then
        local ss = surfacesOf(BUILTIN[reading])
        if ss then push(ss[1]) end
      end
    end
  end
  -- 在线：只扫输入首假名的那一个分片
  if #out < MAX_PREFIX then
    local shard = getShard(firstKana(input))
    if shard then
      local hay = "\n" .. shard
      local pos = 1
      while #out < MAX_PREFIX do
        local f = hay:find("\n" .. input, pos, true)
        if not f then break end
        local lineStart = f + 1
        local tab = hay:find("\t", lineStart, true)
        local nl = hay:find("\n", lineStart, true)
        if tab and (not nl or tab < nl) then
          local reading = hay:sub(lineStart, tab - 1)
          if reading ~= input then
            local ss = shardLookup(shard, reading)
            if ss then push(ss[1]) end
          end
        end
        pos = f + 1
      end
    end
  end
  return out
end

-- ---------- 候选变换 ----------


-- ---------- 纠错（0.3.0）：一字之差的读音猜测 ----------
local FUZZY_COMMENT = "もしかして"
local function splitChars(s)
  local out, i = {}, 1
  while i <= #s do
    local b = s:byte(i)
    local len = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
    out[#out + 1] = s:sub(i, i + len - 1)
    i = i + len
  end
  return out
end
-- 编辑距离恰为 1（替换/相邻交换/插入/删除其一），0 或 ≥2 返回 false
local function dist1(A, B)
  local la, lb = #A, #B
  if la == lb then
    local d1, d2 = nil, nil
    for i = 1, la do
      if A[i] ~= B[i] then
        if d1 == nil then d1 = i elseif d2 == nil then d2 = i else return false end
      end
    end
    if d1 == nil then return false end
    if d2 == nil then return true end
    return d2 == d1 + 1 and A[d1] == B[d2] and A[d2] == B[d1]
  elseif lb == la + 1 or la == lb + 1 then
    local L, S = A, B
    if lb == la + 1 then L, S = B, A end
    local i, j, skipped = 1, 1, false
    while j <= #S do
      if L[i] == S[j] then i = i + 1; j = j + 1
      elseif not skipped then skipped = true; i = i + 1
      else return false end
    end
    return true
  end
  return false
end
local DAKUTEN_PAIR = {}
do
  local pairs_ = { "かが", "きぎ", "くぐ", "けげ", "こご", "さざ", "しじ", "すず", "せぜ", "そぞ",
    "ただ", "ちぢ", "つづ", "てで", "とど", "うゔ" }
  for _, p in ipairs(pairs_) do
    local a, b = p:sub(1, 3), p:sub(4, 6)
    DAKUTEN_PAIR[a] = b; DAKUTEN_PAIR[b] = a
  end
  DAKUTEN_PAIR["は"] = "ば"; DAKUTEN_PAIR["ば"] = "ぱ"; DAKUTEN_PAIR["ぱ"] = "は"
  DAKUTEN_PAIR["ひ"] = "び"; DAKUTEN_PAIR["び"] = "ぴ"; DAKUTEN_PAIR["ぴ"] = "ひ"
  DAKUTEN_PAIR["ふ"] = "ぶ"; DAKUTEN_PAIR["ぶ"] = "ぷ"; DAKUTEN_PAIR["ぷ"] = "ふ"
  DAKUTEN_PAIR["へ"] = "べ"; DAKUTEN_PAIR["べ"] = "ぺ"; DAKUTEN_PAIR["ぺ"] = "へ"
  DAKUTEN_PAIR["ほ"] = "ぼ"; DAKUTEN_PAIR["ぼ"] = "ぽ"; DAKUTEN_PAIR["ぽ"] = "ほ"
end
-- 只扫同首假名分片 + 浊音变体分片 + 内置表（热路径预算内）；同长命中优先
local function fuzzySurfaces(reading)
  local target = splitChars(reading)
  local n = #target
  if n < 3 or n > 8 then return {} end
  local sameLen, diffLen = {}, {}
  local function consider(r2, surfaces)
    local B = splitChars(r2)
    if math.abs(#B - n) > 1 then return end
    if dist1(target, B) then
      local bucket = (#B == n) and sameLen or diffLen
      for _, surf in ipairs(surfaces) do bucket[#bucket + 1] = surf end
    end
  end
  for r2, v in pairs(BUILTIN) do consider(r2, surfacesOf(v)) end
  local k1 = firstKana(reading)
  local keys = { k1 }
  if DAKUTEN_PAIR[k1] then keys[#keys + 1] = DAKUTEN_PAIR[k1] end
  for _, k in ipairs(keys) do
    local shard = getShard(k)
    if shard then
      for line in (shard .. "\n"):gmatch("([^\n]*)\n") do
        local r2, rest = line:match("^([^\t]+)\t(.+)$")
        if r2 then
          local surfs = {}
          for surf in rest:gmatch("[^\t]+") do surfs[#surfs + 1] = surf end
          consider(r2, surfs)
        end
      end
    end
  end
  local out = {}
  for _, surf in ipairs(sameLen) do out[#out + 1] = surf end
  for _, surf in ipairs(diffLen) do out[#out + 1] = surf end
  return out
end

function plugin.transformCandidates(request)
  if request == nil then return nil end
  if request.ascii_mode then return nil end
  -- 读音键选择（0.2.0/0.2.1 的教训）：日语罗马字模式下 input_text 是罗马字串
  -- （如 "kaeruka"），preedit 才是假名回显；フリック模式下 input_text 直接是假名。
  -- 依次尝试 input_text 与去分隔符的 preedit，取第一个以假名（首字节 0xE3）开头的。
  -- 两个都不是假名开头（如中文拼音）才早退——守卫不能只看 input_text 一个字段。
  local input = nil
  if request.input_text and request.input_text ~= "" and request.input_text:byte(1) == 0xE3 then
    input = request.input_text
  elseif request.preedit and request.preedit ~= "" then
    local p = request.preedit:gsub("'", ""):gsub(" ", "")
    if p:byte(1) == 0xE3 then input = p end
  end
  if input == nil then return nil end
  -- 尾部未闭合的罗马字（如敲到 pien 的 n、dopagaki 的尾 i）剥掉再查，
  -- 否则 preedit 带着 ASCII 尾巴会让精确/前缀/纠错全部落空
  input = input:gsub("[a-z]+$", "")
  if input == "" then return nil end

  local engine = request.candidates or {}
  -- 引擎排名表：让位只认前 YIELD_TOP 名（0.2.3 的教训：引擎候选列表很长，
  -- 表记排在几十名开外也算「引擎有」会把插件候选误杀——用户根本翻不到那一条）
  local YIELD_TOP = 3
  local engineRank = {}
  for i, c in ipairs(engine) do
    if c and c.text and engineRank[c.text] == nil then engineRank[c.text] = i - 1 end
  end
  local function yielded(surf)
    local r = engineRank[surf]
    return r ~= nil and r < YIELD_TOP
  end

  -- 1) 精确命中：内置 + 在线合并、去重、上限；让位与补位分开记
  local exact, anchored = {}, {}
  local function collect(list)
    if not list then return end
    for _, surf in ipairs(list) do
      if yielded(surf) then
        anchored[surf] = true
      elseif #exact < MAX_SURFACES then
        local dup = false
        for _, e in ipairs(exact) do if e == surf then dup = true break end end
        if not dup then exact[#exact + 1] = surf end
      end
    end
  end
  collect(surfacesOf(BUILTIN[input]))
  collect(remoteSurfaces(input))

  local items = {}
  if #exact > 0 then
    local exactSet = {}
    for _, surf in ipairs(exact) do exactSet[surf] = true end
    local hasAnchor = false
    for _ in pairs(anchored) do hasAnchor = true break end
    if not hasAnchor then
      -- 无让位锚点：插件候选直接置顶，其余引擎候选剔除同名深位副本
      for _, surf in ipairs(exact) do
        items[#items + 1] = { text = surf, comment = COMMENT }
      end
      for i = 0, #engine - 1 do
        if not exactSet[engine[i + 1].text] then items[#items + 1] = { engine_index = i } end
      end
    else
      -- 有让位锚点：引擎原序输出，插件候选紧跟在第一个让位表记之后
      local inserted = false
      for i = 0, #engine - 1 do
        local t = engine[i + 1].text
        if not exactSet[t] then items[#items + 1] = { engine_index = i } end
        if not inserted and anchored[t] then
          for _, surf in ipairs(exact) do
            items[#items + 1] = { text = surf, comment = COMMENT }
          end
          inserted = true
        end
      end
      if not inserted then
        for _, surf in ipairs(exact) do
          items[#items + 1] = { text = surf, comment = COMMENT }
        end
      end
    end
    return { candidates = items }
  end

  -- 2) 前缀联想：守卫（纯假名、2~4 字）+ 插在引擎前两名之后
  local blen = #input
  if blen >= 6 and blen <= 12 and isPureKana(input) then
    local prefs = prefixSurfaces(input)
    local kept = {}
    for _, surf in ipairs(prefs) do
      if not yielded(surf) then kept[#kept + 1] = surf end
    end
    if #kept > 0 and #engine >= 1 then
      local head = math.min(2, #engine)
      for i = 0, head - 1 do items[#items + 1] = { engine_index = i } end
      for _, surf in ipairs(kept) do
        items[#items + 1] = { text = surf, comment = COMMENT }
      end
      local keptSet = {}
      for _, surf in ipairs(kept) do keptSet[surf] = true end
      for i = head, #engine - 1 do
        if not keptSet[engine[i + 1].text] then items[#items + 1] = { engine_index = i } end
      end
      return { candidates = items }
    end
  end

  -- 3) 纠错：精确、前缀都未命中且是纯假名时，猜一字之差的词条，
  --    带「もしかして」注释插在引擎前两名之后，绝不抢首位
  if isPureKana(input) and #engine >= 1 then
    local fuzz = fuzzySurfaces(input)
    local kept, seen = {}, {}
    for _, surf in ipairs(fuzz) do
      if #kept >= MAX_SURFACES then break end
      if not yielded(surf) and not seen[surf] then
        seen[surf] = true
        kept[#kept + 1] = surf
      end
    end
    if #kept > 0 then
      local head = math.min(2, #engine)
      for i = 0, head - 1 do items[#items + 1] = { engine_index = i } end
      for _, surf in ipairs(kept) do
        items[#items + 1] = { text = surf, comment = FUZZY_COMMENT }
      end
      for i = head, #engine - 1 do
        if not seen[engine[i + 1].text] then items[#items + 1] = { engine_index = i } end
      end
      return { candidates = items }
    end
  end

  return nil
end

-- ---------- 设置与在线更新 ----------

local OLD_DEFAULTS = {
  ["https://raw.githubusercontent.com/zero0sir/jp-slang-dict/main/slang.tsv"] = true,
}
local function currentDictUrl()
  local u = host.config.get("dictUrl")
  if u == nil or u == "" or u:find("slang%.json") or OLD_DEFAULTS[u] then return DEFAULT_DICT_URL end
  return u
end

function plugin.getSettingsSchema()
  local u = host.config.get("dictUrl")
  if u == nil or u:find("slang%.json") or OLD_DEFAULTS[u] then
    host.config.set("dictUrl", DEFAULT_DICT_URL)
  end
  -- 契约（LuaPluginContract）：getSettingsSchema 返回 UiNode 数组，
  -- 不是 {fields=...} 包装（0.2.0 及以前写错了包装层，宿主解析为空表单）
  local ver = host.config.get("dictVer") or ""
  local meta = host.config.get("dictMeta") or ""
  local cnt = meta:match(":(%d+)$") or ""
  local verLabel = "在线词库地址（TSV）"
  if ver ~= "" then
    verLabel = verLabel .. "｜当前词库 " .. ver .. (cnt ~= "" and (" · " .. cnt .. " 条") or "")
  end
  return {
    { type = "text", key = "dictUrl", label = verLabel,
      defaultValue = DEFAULT_DICT_URL, placeholder = DEFAULT_DICT_URL },
    { type = "button", key = "updateDict", label = "更新在线词库" },
  }
end

-- 解析并分片；成功返回 shards 表与条数，失败返回 nil
local function parseAndShard(text)
  if text == nil or #text < 100 then return nil end
  local header, extra, rest = text:match("^#v2\t(%d+)\t?([^\n]*)\n(.*)$")
  if not header then return nil end
  local expect = tonumber(header)
  local version = (extra or ""):match("v[%d%.]+") or ""
  local shards, count = {}, 0
  for line in (rest .. "\n"):gmatch("([^\n]*)\n") do
    if line ~= "" then
      local reading = line:match("^([^\t]+)\t")
      if not reading then return nil end
      count = count + 1
      local k = firstKana(reading)
      if shards[k] then shards[k] = shards[k] .. "\n" .. line
      else shards[k] = line end
    end
  end
  if count < 100 or count ~= expect then return nil end
  return shards, count, version
end

function plugin.updateDict()
  local urls = { currentDictUrl(), FALLBACK_DICT_URL }
  local lastErr = "未知错误"
  for _, url in ipairs(urls) do
    local resp, err = host.http.request("GET", url, {}, nil, 15000)
    if resp and resp.status == 200 and resp.text then
      local shards, count, version = parseAndShard(resp.text)
      if shards and version ~= "" and version == (host.config.get("dictVer") or "") then
        return nil -- 版本未变：已是最新，跳过分片重写
      end
      if shards then
        -- 先写新分片，再删旧分片中多余的键，最后落元数据：中途失败不丢旧库
        local oldKeys = host.config.get("shardKeys") or ""
        local newKeys = {}
        for k, v in pairs(shards) do
          host.config.set("d:" .. k, v)
          newKeys[#newKeys + 1] = k
        end
        local newSet = {}
        for _, k in ipairs(newKeys) do newSet[k] = true end
        for k in oldKeys:gmatch("[^,]+") do
          if not newSet[k] then host.config.remove("d:" .. k) end
        end
        host.config.set("shardKeys", table.concat(newKeys, ","))
        host.config.set("dictMeta", "v2:" .. count)
        host.config.set("dictVer", version or "")
        host.config.remove("remoteDict")
        shardCache = {}; shardCacheN = 0
        return nil
      end
      lastErr = "词库格式校验未通过"
    else
      lastErr = err or (resp and ("HTTP " .. tostring(resp.status))) or "网络请求失败（若备用源被拦：其域名需先在上方地址栏填入并保存授权）"
    end
  end
  return "更新失败（旧词库已保留）：" .. tostring(lastErr)
end

return plugin
