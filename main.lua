-- 日语流行语联想插件 v0.5.2（0.5.0 并入颜文字打字轨；0.5.1 补触发词；0.5.2 颜文字改位到流行语词条之后）
-- 设计要点（经两轮 Gemini Neon 审计 + 真机实测后定稿）：
--  1) 热路径首字节早退：输入首字节不是平假名的 0xE3 立刻返回，中文/英文输入零打扰。
--  2) 存储（0.4.0 重构）：在线词库整表存单个 config 键 dictTsv；onLoad（IO 线程、
--     180s 预算）一次性解析建内存索引，热路径只查内存、零 config 读取
--     （config 每值走 Keystore AES-GCM，旧分片方案每键解密且拖慢设置页）。
--     每 50 次变换廉价核对一次版本戳，跨实例更新也能跟上。
--  3) 完全让位：引擎前三名里已有的表记，插件不再插入；若精确词条全部让位，
--     直接不干预（0.4.0 修：此前会穿透进前缀/纠错路白跑甚至误插）。
--  4) 受控前缀联想：无精确命中时才触发，纯假名且 2~4 字，插在引擎前两名之后、上限 2 条。
--  5) 纠错（0.3.0）：精确/前缀都未命中时猜一字之差，带「もしかして」插第 3 位；
--     已知社死源（如 あへがお）列入黑名单，永不作为纠错猜测出现（正常打对仍可出）。
--  6) 更新带校验：格式或条数不达标绝不覆盖旧词库；失败原因取 host.http.lastError()。

local plugin = {}

local DEFAULT_DICT_URL = "https://cdn.jsdelivr.net/gh/zero0sir/jp-slang-dict@main/slang.tsv"
local COMMENT = "流行語"
local MAX_SURFACES = 2
local MAX_PREFIX = 2
local MAX_OUT = 20 -- 宿主硬截断 TRANSFORM_MAX_CANDIDATES

-- 内置精选词表：值可为字符串或表记数组（已按正式度离线排序）
-- 0.4.0 修错：つんどく（旧误 つんだく）、しか勝たん（旧误 鹿ヶ谷たん）；
-- 删除表记与读音完全相同（引擎必出、插件插了也无用且扰乱前缀流）的条目。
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
  ["ぬいかつ"] = "ぬい活",
  ["りあじゅう"] = "リア充",
  ["つんどく"] = "積読",
  ["おとなかい"] = "大人買い",
  ["ひきにーと"] = "ヒキニート",
  ["めろい"] = "メロい",
  ["くさはえる"] = "草生える",
  ["やばい"] = "ヤバい",
  ["まじまんじ"] = "マジ卍",
  ["きまず"] = "気まず",
  ["よき"] = "良き",
  ["しかかたん"] = "しか勝たん",
  ["とぅいんくる"] = "トゥインクル",
}

-- 纠错黑名单：这些读音本身是正经词条（打对了照常出），但绝不作为
-- 「もしかして」猜测塞给别的输入（あさがお→アヘ顔 类社死防护）
local FUZZY_BLOCK = {
  ["あへがお"] = true,
  ["でんま"] = true,
  ["おんなざこ"] = true,
}

-- [KAOMOJI-BEGIN] 由 kaomoji-panel/build_triggers.py 从面板词库 dict.json 生成，勿手改
-- 打字轨（v0.5.0 并入）：触发词 -> 颜文字（与流行顔文字面板插件同源，面板 v1.1.0 词库）
local KAOMOJI = {
  ["あいさつ"] = { "(՞•֊•՞)", "₍ᐢ..ᐢ₎⊹" },
  ["あいしてる"] = { "(˶ᵔ ᵕ ᵔ˶)♡", "(⌯˃̶᷄ ⁻̫ ˂̶᷄⌯)" },
  ["あせ"] = { "(;ŏ﹏ŏ)", "(・_・;)" },
  ["あせる"] = { "(;ŏ﹏ŏ)", "(￣▽￣;)" },
  ["ありがとう"] = { "(*_ _)ﾍﾟｺﾘ", "( *¯ ꒳¯*)ﾉｼ" },
  ["いかり"] = { "(#｀皿´)", "(ง'̀-'́)ง" },
  ["いただきます"] = { "(๑´ڡ`๑)" },
  ["いぬ"] = { "₍ᐢ•ﻌ•ᐢ₎", "ฅ^•ﻌ•^ฅ", "(ᐡ • ﻌ • ᐡ)" },
  ["いらいら"] = { "(#｀皿´)", "( ･̆⤙･̆ )" },
  ["うさぎ"] = { "₍ᐢ•ﻌ•ᐢ₎", "(ᐢ • ˕ • ᐢ)" },
  ["うれしい"] = { "(*ˊᵕˋ*)♡", "⸜( ´ ꒳ ` )⸝" },
  ["おいしい"] = { "(๑´ڡ`๑)" },
  ["おかえり"] = { "(՞•֊•՞)", "( *¯ ꒳¯*)ﾉｼ" },
  ["おこ"] = { "( ｀Д´)", "(๑•̀д•́๑)" },
  ["おこる"] = { "( ｀Д´)", "(๑•̀д•́๑)" },
  ["おつかれ"] = { "₍ᐢ..ᐢ₎⊹", "( *¯ ꒳¯*)ﾉｼ" },
  ["おはよう"] = { "(՞•֊•՞)", "₍ᐢ.ˬ.ᐢ₎" },
  ["おめでとう"] = { "(๑•̀ㅂ•́)و✧", "(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧" },
  ["おやすみ"] = { "(∪｡∪)｡｡｡zzZ", "(－ω－) zzZ", "(－_－) Zzz" },
  ["かお"] = { "( ˶ˆᗜˆ˵ )", "₍ᐢ. .ᐢ₎" },
  ["かおもじ"] = { "( ˶ˆᗜˆ˵ )", "ദ്ദി(˵ •̀ ᴗ - ˵ ) ✧", "( ᴗ ̫ ᴗ )" },
  ["かなしい"] = { "( ´•̥̥̥ω•̥̥̥` )", "(ᗒᗣᗕ)՞" },
  ["かわいい"] = { "( ˶ ᷇𖥦 ᷆ ˵ )", "(⁄ ⁄•⁄ω⁄•⁄ ⁄)" },
  ["がっかり"] = { "(՞߹ - ߹՞)", "🫶( ; ; )" },
  ["がんばって"] = { "(๑•̀ㅂ•́)و✧", "٩( 'ω' )و", "( •̀ᴗ•́ )و" },
  ["がんばる"] = { "(๑•̀ㅂ•́)و✧", "٩( 'ω' )و", "( •̀ᴗ•́ )و" },
  ["がんばれ"] = { "(๑•̀ㅂ•́)و✧", "٩( 'ω' )و", "( •̀ᴗ•́ )و" },
  ["きゅん"] = { "(˶ᵔ ᵕ ᵔ˶)♡", "(˶ˊᵕˋ)੭♡" },
  ["くさ"] = { "草", "ꉂ(ˊᗜˋ*)", "ꉂꉂ(ᵔᗜᵔ*)" },
  ["くま"] = { "ʕ•ᴥ•ʔ", "ʕっ•ᴥ•ʔっ", "ʕ ꈍᴥꈍʔ" },
  ["ごめん"] = { "(*_ _)ﾍﾟｺﾘ", "(ᴗ͈ˬᴗ͈)", "(;ŏ﹏ŏ)" },
  ["ごめんなさい"] = { "(*_ _)ﾍﾟｺﾘ", "(ᴗ͈ˬᴗ͈)" },
  ["しあわせ"] = { "٩(ˊᗜˋ*)و ✧", "(*ˊᵕˋ*)♡" },
  ["しょんぼり"] = { "( ᵕ̩̩ㅅᵕ̩̩ )", "(⸝⸝o̴̶̷᷄ o̴̶̷̥᷅⸝⸝)" },
  ["すき"] = { "(˶ᵔ ᵕ ᵔ˶)♡", "_(┐「ε:)_" },
  ["たすけて"] = { "(;ŏ﹏ŏ)", "(；´Д｀)" },
  ["ただいま"] = { "₍ᐢ.ˬ.ᐢ₎", "(｡･ω･)ﾉﾞ" },
  ["だいすき"] = { "(˶ᵔ ᵕ ᵔ˶)♡", "(*´艸`*)" },
  ["つかれた"] = { "(;ŏ﹏ŏ)", "(・_・;)" },
  ["てれる"] = { "(⁄ ⁄•⁄ω⁄•⁄ ⁄)", "(〃▽〃)", "(〃ﾟ3ﾟ〃)" },
  ["どきどき"] = { "(⌯˃̶᷄ ⁻̫ ˂̶᷄⌯)", "_(┐「ε:)_" },
  ["どんまい"] = { "( ᵕᴗᵕ )", "(・_・;)" },
  ["ないて"] = { "。°(°´ᯅ`°)°。", "( ´•̥̥̥ω•̥̥̥` )", "(ᗒᗣᗕ)՞" },
  ["なき"] = { "。°(°´ᯅ`°)°。", "(´；ω；｀)" },
  ["なみだ"] = { "( ´•̥̥̥ω•̥̥̥` )", "(*꒦ິ꒳꒦ີ)" },
  ["にゃん"] = { "(=^･ω･^=)", "ฅ^•ﻌ•^ฅ", "(=^-ω-^=)" },
  ["ねこ"] = { "(=^･ω･^=)", "ฅ^•ﻌ•^ฅ", "(=^-ω-^=)" },
  ["ねたい"] = { "(∪｡∪)｡｡｡zzZ", "(－ω－) zzZ", "(¦3[▓▓]" },
  ["ねむい"] = { "(∪｡∪)｡｡｡zzZ", "(－ω－) zzZ", "(－_－) Zzz" },
  ["はずかしい"] = { "(⁄ ⁄•⁄ω⁄•⁄ ⁄)", "(〃▽〃)", "(〃ﾟ3ﾟ〃)" },
  ["びっくり"] = { "Σ(ﾟДﾟ)", "Σ(･ω･ﾉ)ﾉ", "(๑°ㅁ°๑)‼" },
  ["ぴえん"] = { "( ᵕ̩̩ㅅᵕ̩̩ )", "(՞߹ - ߹՞)", "。°(°´ᯅ`°)°。" },
  ["ふぁいと"] = { "(๑•̀ㅂ•́)و✧", "٩( 'ω' )و", "( •̀ᴗ•́ )و" },
  ["ぷんぷん"] = { "(`-´ )プン" },
  ["ゆるして"] = { "(*_ _)ﾍﾟｺﾘ", "( ᵕᴗᵕ )" },
  ["わくわく"] = { "(๑˃̵ᴗ˂̵)و", "( ˙꒳˙ᐢ )" },
  ["わら"] = { "٩(ˊᗜˋ*)و ✧", "(ˊᗜˋ)" },
  ["わらう"] = { "٩(ˊᗜˋ*)و ✧", "(*ˊᵕˋ*)♡", "٩(ˊᗜˋ*)و" },
  ["わんわん"] = { "ʕ•ᴥ•ʔ", "(ᵔᴥᵔ)", "ʕっ•ᴥ•ʔっ" },
}
local function kaomojiFaces(input)
  local v = KAOMOJI[input]
  if v == nil then return {} end
  return v
end
-- [KAOMOJI-END]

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

-- ---------- 在线词库：单键存储 + 内存索引 ----------

local dictMap = nil       -- reading -> 表记数组
local dictBuckets = nil   -- 前两假名 -> reading 数组（前缀联想用）
local dictStamp = nil     -- 索引对应的词库版本戳
local stampCounter = 0

local function buildBuckets(map)
  local buckets = {}
  for reading in pairs(map) do
    local k2 = reading:sub(1, 6)
    local b = buckets[k2]
    if not b then b = {}; buckets[k2] = b end
    b[#b + 1] = reading
  end
  return buckets
end

-- 解析 TSV 全文；成功返回 map, count, version，失败返回 nil
local function parseDictText(text)
  if text == nil or #text < 100 then return nil end
  local header, extra, rest = text:match("^#v2\t(%d+)\t?([^\n]*)\n(.*)$")
  if not header then return nil end
  local expect = tonumber(header)
  local version = (extra or ""):match("v[%d%.]+") or ""
  local map, count = {}, 0
  for raw in (rest .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if line ~= "" then
      local reading, surfRest = line:match("^([^\t]+)\t(.+)$")
      if not reading or reading:byte(1) ~= 0xE3 then return nil end
      local surfs = {}
      for surf in surfRest:gmatch("[^\t]+") do surfs[#surfs + 1] = surf end
      if #surfs == 0 then return nil end
      map[reading] = surfs
      count = count + 1
    end
  end
  if count < 100 or count ~= expect then return nil end
  return map, count, version
end

-- 从 config 建索引：优先 dictTsv；无则从 0.3.x 的旧分片迁移（拼回全文、写单键、删旧键）
local function buildIndexFromConfig()
  local text = host.config.get("dictTsv")
  if text and text ~= "" then
    local map, _, version = parseDictText(text)
    if map then
      dictMap = map
      dictBuckets = buildBuckets(map)
      dictStamp = version
      return true
    end
  end
  local oldKeys = host.config.get("shardKeys")
  if oldKeys and oldKeys ~= "" then
    local lines = {}
    for k in oldKeys:gmatch("[^,]+") do
      local shard = host.config.get("d:" .. k)
      if shard and shard ~= "" then lines[#lines + 1] = shard end
    end
    if #lines > 0 then
      local ver = host.config.get("dictVer") or ""
      local meta = host.config.get("dictMeta") or ""
      local cnt = meta:match(":(%d+)$") or "0"
      local full = "#v2\t" .. cnt .. "\t" .. ver .. "\n" .. table.concat(lines, "\n") .. "\n"
      local map, count, version = parseDictText(full)
      if map then
        host.config.set("dictTsv", full)
        for k in oldKeys:gmatch("[^,]+") do host.config.remove("d:" .. k) end
        host.config.remove("shardKeys")
        dictMap = map
        dictBuckets = buildBuckets(map)
        dictStamp = version
        return true
      end
    end
  end
  dictMap = nil
  dictBuckets = nil
  return false
end

local function ensureIndex()
  if dictMap then
    -- 每 50 次变换核对一次版本戳：若另一实例刚更新过词库，跟随重建
    stampCounter = stampCounter + 1
    if stampCounter >= 50 then
      stampCounter = 0
      local v = host.config.get("dictVer") or ""
      if dictStamp ~= nil and v ~= "" and v ~= dictStamp then buildIndexFromConfig() end
    end
    return
  end
  buildIndexFromConfig()
end

function plugin.onLoad()
  buildIndexFromConfig()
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

-- 前缀联想：返回最多 MAX_PREFIX 个表记（内置优先，在线其次）
local function prefixSurfaces(input)
  local out, seen = {}, {}
  local function push(surf)
    if surf and not seen[surf] and #out < MAX_PREFIX then
      seen[surf] = true; out[#out + 1] = surf
    end
  end
  local k2 = input:sub(1, 6)
  local bucket = getBuiltinBuckets()[k2]
  if bucket then
    for _, reading in ipairs(bucket) do
      if reading ~= input and reading:sub(1, #input) == input then
        local ss = surfacesOf(BUILTIN[reading])
        if ss then push(ss[1]) end
      end
    end
  end
  if #out < MAX_PREFIX and dictBuckets then
    local db = dictBuckets[k2]
    if db then
      for _, reading in ipairs(db) do
        if reading ~= input and reading:sub(1, #input) == input then
          local ss = dictMap[reading]
          if ss then push(ss[1]) end
        end
        if #out >= MAX_PREFIX then break end
      end
    end
  end
  return out
end

-- ---------- 纠错：一字之差的读音猜测 ----------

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
-- 清音→浊音/半浊音的邻居表（は行有两个邻居，0.3.0 的单向环已修）
local DAKUTEN_GROUP = {}
do
  local pairs_ = { "かが", "きぎ", "くぐ", "けげ", "こご", "さざ", "しじ", "すず", "せぜ", "そぞ",
    "ただ", "ちぢ", "つづ", "てで", "とど", "うゔ" }
  for _, p in ipairs(pairs_) do
    local a, b = p:sub(1, 3), p:sub(4, 6)
    DAKUTEN_GROUP[a] = { b }; DAKUTEN_GROUP[b] = { a }
  end
  local function trio(x, y, z)
    DAKUTEN_GROUP[x] = { y, z }; DAKUTEN_GROUP[y] = { x, z }; DAKUTEN_GROUP[z] = { x, y }
  end
  trio("は", "ば", "ぱ"); trio("ひ", "び", "ぴ"); trio("ふ", "ぶ", "ぷ")
  trio("へ", "べ", "ぺ"); trio("ほ", "ぼ", "ぽ")
end
-- 只考虑同首假名（含浊音邻居）的词条 + 内置表；同长命中优先
local function fuzzySurfaces(reading)
  local target = splitChars(reading)
  local n = #target
  if n < 3 or n > 8 then return {} end
  local sameLen, diffLen = {}, {}
  local function consider(r2, surfaces)
    if FUZZY_BLOCK[r2] then return end
    if math.abs(#r2 - #reading) > 3 then return end
    local B = splitChars(r2)
    if math.abs(#B - n) > 1 then return end
    if dist1(target, B) then
      local bucket = (#B == n) and sameLen or diffLen
      for _, surf in ipairs(surfaces) do bucket[#bucket + 1] = surf end
    end
  end
  for r2, v in pairs(BUILTIN) do consider(r2, surfacesOf(v)) end
  if dictMap then
    local k1 = firstKana(reading)
    local firsts = { [k1] = true }
    local grp = DAKUTEN_GROUP[k1]
    if grp then for _, k in ipairs(grp) do firsts[k] = true end end
    for r2, surfs in pairs(dictMap) do
      if firsts[firstKana(r2)] then consider(r2, surfs) end
    end
  end
  local out = {}
  for _, surf in ipairs(sameLen) do out[#out + 1] = surf end
  for _, surf in ipairs(diffLen) do out[#out + 1] = surf end
  return out
end

-- ---------- 候选变换 ----------

function plugin.transformCandidates(request)
  if request == nil then return nil end
  if request.ascii_mode then return nil end
  ensureIndex()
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
  input = input:gsub("[A-Za-z]+$", "")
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
  if dictMap then collect(dictMap[input]) end

  local hasAnchor = false
  for _ in pairs(anchored) do hasAnchor = true break end
  -- 精确词条被引擎前三全部收录：插件无事可做，直接不干预
  -- （0.3.0 会穿透到前缀/纠错路：白扫一遍，还可能给打对的词塞猜测）
  if #exact == 0 and hasAnchor and #kaomojiFaces(input) == 0 then return nil end

  local items = {}
  if #exact > 0 then
    local exactSet = {}
    for _, surf in ipairs(exact) do exactSet[surf] = true end
    -- 颜文字联动（0.5.2 改位）：紧跟在流行语词条之后出（第 2~3 位），不再附末尾
    -- （0.5.0 附末尾时，引擎候选一多就被挤出 20 条上限、真机根本看不到）
    local faces = kaomojiFaces(input)
    local function appendFaces()
      local n = 0
      for _, f in ipairs(faces) do
        if n >= 2 or #items >= MAX_OUT then break end
        if not exactSet[f] then
          local dup = false
          for _, it in ipairs(items) do if it.text == f then dup = true break end end
          if not dup then
            items[#items + 1] = { text = f, comment = "顔文字" }
            n = n + 1
          end
        end
      end
    end
    if not hasAnchor then
      -- 无让位锚点：插件候选置顶，颜文字紧随其后，其余引擎候选剔除同名深位副本
      for _, surf in ipairs(exact) do
        items[#items + 1] = { text = surf, comment = COMMENT }
      end
      appendFaces()
      for i = 0, #engine - 1 do
        if #items >= MAX_OUT then break end
        if not exactSet[engine[i + 1].text] then items[#items + 1] = { engine_index = i } end
      end
    else
      -- 有让位锚点：引擎原序输出，插件候选+颜文字紧跟在第一个让位表记之后
      local inserted = false
      for i = 0, #engine - 1 do
        if #items >= MAX_OUT then break end
        local t = engine[i + 1].text
        if not exactSet[t] then items[#items + 1] = { engine_index = i } end
        if not inserted and anchored[t] then
          for _, surf in ipairs(exact) do
            items[#items + 1] = { text = surf, comment = COMMENT }
          end
          appendFaces()
          inserted = true
        end
      end
      if not inserted then
        for _, surf in ipairs(exact) do
          items[#items + 1] = { text = surf, comment = COMMENT }
        end
        appendFaces()
      end
    end
    return { candidates = items }
  end

  -- 1.5) 颜文字单独命中：无流行语精确命中时，引擎前两名之后出颜文字，绝不抢首位
  do
    local faces = kaomojiFaces(input)
    if #faces > 0 and #engine >= 1 then
      local items = {}
      local head = math.min(2, #engine)
      for i = 0, head - 1 do items[#items + 1] = { engine_index = i } end
      local faceSet = {}
      for _, f in ipairs(faces) do
        faceSet[f] = true
        items[#items + 1] = { text = f, comment = "顔文字" }
      end
      for i = head, #engine - 1 do
        if #items >= MAX_OUT then break end
        if not faceSet[engine[i + 1].text] then items[#items + 1] = { engine_index = i } end
      end
      return { candidates = items }
    end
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
        if #items >= MAX_OUT then break end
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
        if #items >= MAX_OUT then break end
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
  -- 注意：不在这里盲写默认 dictUrl——Keystore 瞬时不可读时 get 返回 nil 并不代表
  -- 键不存在，盲写会覆盖用户自定义地址（宿主有专门的回归测试记录此坑）。
  -- 地址缺省由 currentDictUrl() 在读取时兜底，表单 defaultValue 负责展示。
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

function plugin.updateDict()
  local url = currentDictUrl()
  -- 宿主 http.request 只返回单个值（成功 table / 失败 nil），错误原因走 lastError()
  local resp = host.http.request("GET", url, {}, nil, 15000)
  if not (resp and resp.status == 200 and resp.text) then
    local why = nil
    if host.http.lastError then why = host.http.lastError() end
    if (why == nil or why == "") and resp then why = "HTTP " .. tostring(resp.status) end
    if why == nil or why == "" then why = "网络请求失败" end
    if host.logError then host.logError("jp-slang updateDict failed: " .. tostring(why)) end
    return "更新失败（旧词库已保留）：" .. tostring(why)
  end
  local map, count, version = parseDictText(resp.text)
  if not map then
    if host.logError then host.logError("jp-slang updateDict: dict validation failed") end
    return "更新失败（旧词库已保留）：词库格式校验未通过"
  end
  if version ~= "" and version == (host.config.get("dictVer") or "")
      and host.config.get("dictTsv") then
    return nil -- 版本未变：已是最新，跳过重写
  end
  -- 单键写入（原子），再清旧分片键，最后刷新内存索引
  host.config.set("dictTsv", resp.text)
  host.config.set("dictMeta", "v2:" .. count)
  host.config.set("dictVer", version or "")
  local oldKeys = host.config.get("shardKeys") or ""
  for k in oldKeys:gmatch("[^,]+") do host.config.remove("d:" .. k) end
  host.config.remove("shardKeys")
  host.config.remove("remoteDict")
  dictMap = map
  dictBuckets = buildBuckets(map)
  dictStamp = version
  return nil
end

return plugin
