-- 日语流行语联想插件 v0.1.3
--
-- 原理（已用探针插件在日语 azooKey 模式下实测通过）：
--   candidate_transform 在候选渲染前被宿主同步调用（15ms 硬超时），
--   所以这里只查内存词表：内置词表 + 设置页联网更新回来的远程词表（存 host.config）。
--   命中就把流行语表记塞到候选第一位，其余引擎候选原样保留。
--   联网只发生在设置页点「更新在线词库」时，不在打字路径上。
--
-- 在线词库 JSON 格式：对象，键=平假名读音，值=表记。
--   例：{"どぱがき":"ドパガキ","かえるか":"蛙化"}

local plugin = {}

-- ================= 内置词表（读音 -> 表记） =================
local BUILTIN = {
  ["どぱがき"] = "ドパガキ",
  ["どーぱみん"] = "ドーパミン",
  ["かえるか"] = "蛙化",
  ["へびか"] = "蛇化",
  ["いんきゃ"] = "陰キャ",
  ["ようきゃ"] = "陽キャ",
  ["りあじゅう"] = "リア充",
  ["えもい"] = "エモい",
  ["ばずる"] = "バズる",
  ["ちるい"] = "チルい",
  ["ぐぐる"] = "ググる",
  ["たぴる"] = "タピる",
  ["わろた"] = "ワロタ",
  ["くさ"] = "草",
  ["かみかい"] = "神回",
  ["おし"] = "推し",
  ["おしかつ"] = "推し活",
  ["とうとい"] = "尊い",
  ["がちこい"] = "ガチ恋",
  ["どうたんきょひ"] = "同担拒否",
  ["ゆめじょし"] = "夢女子",
  ["じらいけい"] = "地雷系",
  ["りょうさんがた"] = "量産型",
  ["かいわい"] = "界隈",
  ["ちーぎゅう"] = "チー牛",
  ["のうじる"] = "脳汁",
  ["てえてえ"] = "てぇてぇ",
  ["なあぜなあぜ"] = "なぁぜなぁぜ",
  ["まじまんじ"] = "マジ卍",
  ["めんへら"] = "メンヘラ",
  ["やみかわ"] = "病みかわ",
  ["むりげー"] = "無理ゲー",
  ["きしょい"] = "キショい",
  ["えぐい"] = "エグい",
  ["ひよってる"] = "ヒヨってる",
  ["ぴえん"] = "ぴえん🥺",
  ["きゅん"] = "キュン",
}

-- ================= 远程词表（懒加载，会话内缓存） =================
local remoteCache = nil
local function loadRemote()
  if remoteCache ~= nil then return remoteCache end
  remoteCache = {}
  if host ~= nil and host.config ~= nil and host.json ~= nil then
    local ok, raw = pcall(function() return host.config.get("remoteDict") end)
    if ok and type(raw) == "string" and raw ~= "" then
      local ok2, data = pcall(function() return host.json.decode(raw) end)
      if ok2 and type(data) == "table" then remoteCache = data end
    end
  end
  return remoteCache
end

local DEFAULT_URL = "https://raw.githubusercontent.com/zero0sir/jp-slang-dict/main/slang.json"

-- 返回表记列表：内置与在线词库都有且表记不同时两个都出（内置在前），用户自己选
local function lookupList(reading)
  local out = {}
  local b = BUILTIN[reading]
  if b ~= nil then out[#out + 1] = b end
  local remote = loadRemote()
  local v = remote[reading]
  if type(v) == "string" and v ~= "" and v ~= b then out[#out + 1] = v end
  return out
end

-- ================= 候选变换（打字热路径，只查内存） =================
function plugin.transformCandidates(request)
  if type(request) ~= "table" then return nil end
  local input = request.input_text or ""
  local preedit = (request.preedit or ""):gsub("'", ""):gsub(" ", "")
  local surfaces = {}
  if input ~= "" then surfaces = lookupList(input) end
  if #surfaces == 0 and preedit ~= "" and preedit ~= input then
    surfaces = lookupList(preedit)
  end
  if #surfaces == 0 then return nil end
  local isPluginSurface = {}
  local out = {}
  for _, surface in ipairs(surfaces) do
    out[#out + 1] = { text = surface, comment = "流行語" }
    isPluginSurface[surface] = true
  end
  local cands = request.candidates or {}
  for i = 1, #cands do
    if #out >= 20 then break end
    -- 引擎候选里已有同名表记就不重复引用，避免候选栏出现两条一样的
    if cands[i] == nil or not isPluginSurface[cands[i].text] then
      out[#out + 1] = { engine_index = i - 1 }
    end
  end
  return { candidates = out }
end

-- ================= 设置 =================
local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function plugin.getSettingsSchema()
  if host ~= nil and host.config ~= nil then
    local ok, v = pcall(function() return host.config.get("dictUrl") end)
    if ok and (v == nil or v == "") then
      pcall(function() host.config.set("dictUrl", DEFAULT_URL) end)
    end
  end
  return {
    { type = "section", label = "在线词库" },
    {
      key = "dictUrl",
      label = "在线词库地址",
      type = "text",
      placeholder = "https://…/slang.json",
      helpText = "JSON 格式：{\"どぱがき\":\"ドパガキ\"} 这样读音→表记的对象。留空就只用内置词表。",
    },
    { key = "updateDict", label = "更新在线词库", type = "button" },
  }
end

-- 设置页按钮：nil = 成功，字符串 = 提示/失败原因（宿主按钮契约，与官方插件一致）
function plugin.updateDict()
  local url = trim(host.config.get("dictUrl") or "")
  if url == "" then url = DEFAULT_URL end
  local resp = host.http.request("GET", url, {}, nil, 15000)
  if resp == nil then
    return "连不上词库：" .. (host.http.lastError() or "未知错误")
  end
  if resp.status ~= 200 then
    return "词库返回 " .. tostring(resp.status)
  end
  local data = host.json.decode(resp.text or "")
  if type(data) ~= "table" then return "词库格式看不懂，要 JSON 对象" end
  local n = 0
  for k, v in pairs(data) do
    if type(k) == "string" and type(v) == "string" then n = n + 1 end
  end
  if n == 0 then return "词库里没有可用的词条" end
  host.config.set("remoteDict", resp.text)
  remoteCache = nil
  return nil
end

return plugin
