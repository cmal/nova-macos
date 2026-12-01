-- wubi_sentences -- Wubi whole-sentence decoding with automatic code splitting.
--
-- Design (matches the plan discussed for "Wubi + GPT-2"):
--   * Codes are typed continuously (`wqntyb`) or with optional Space as a hard
--     boundary (`wq nty b`). Space is a delimiter, never committed.
--   * Every possible 1-4 letter split is looked up in wubi_lm_dict.tsv
--     (code -> words+weights), generated from the local JiDian W86 dictionary.
--   * A beam search emits several whole-sentence candidates per split.
--   * wubi_lm_filter (C++) scores them with GPT-2 and puts the most natural
--     sentence first. Return commits candidate 1; numbers pick alternatives.
--
-- This filter is intentionally encoding-agnostic about the model: it only produces
-- candidate sentences. It never touches charmap or pinyin syllables.

local M = {}

local BEAM = 24           -- sentences kept per step
local WORDS_PER_CODE = 8  -- candidate words per code block
local MAX_BLOCKS = 24     -- guard against pathological input
local DICT = "wubi_lm_dict.tsv"
-- Wubi convention: a longer code is a stronger word boundary. Without this,
-- six 1-letter codes (人我民和主了) outrank wq|nty|b (你改了) on raw frequency.
-- The GPT-2 filter still makes the final semantic choice among emitted sentences.
local LEN_BONUS = { 0, 3, 9, 18, 24 }

local function dbg(...)
  if log and log.info then log.info("wubi_sentences: " .. table.concat({...}, " ")) end
end

local function split(s, sep)
  local out = {}
  local p = 1
  while true do
    local i = s:find(sep, p, true)
    if not i then out[#out+1] = s:sub(p); break end
    out[#out+1] = s:sub(p, i-1)
    p = i + 1
  end
  return out
end

local function load_dict(env)
  if env.dict then return env.dict end
  local dirs = {}
  if rime_api then
    if rime_api.get_user_data_dir then dirs[#dirs+1] = rime_api.get_user_data_dir() end
    if rime_api.get_shared_data_dir then dirs[#dirs+1] = rime_api.get_shared_data_dir() end
  end
  local path
  local f
  for _, dir in ipairs(dirs) do
    if dir and dir ~= "" then
      if not dir:match("/$") then dir = dir .. "/" end
      local candidate = dir .. DICT
      f = io.open(candidate, "r")
      if f then path = candidate break end
      dbg("dict not found:", candidate)
    end
  end
  if not f then
    env.dict = {}
    return env.dict
  end
  dbg("dict loaded from:", path)
  local dict = {}
  for line in f:lines() do
    local tab = line:find("\t", 1, true)
    if tab then
      local code = line:sub(1, tab-1)
      local rest = line:sub(tab+1)
      local words = {}
      for piece in rest:gmatch("[^|]+") do
        local comma = piece:find(",", 1, true)
        if comma then
          local text = piece:sub(1, comma-1)
          local w = tonumber(piece:sub(comma+1)) or 0
          if #words < WORDS_PER_CODE then words[#words+1] = { text, math.log(w + 1) } end
        end
      end
      dict[code] = words
    end
  end
  f:close()
  env.dict = dict
  local count = 0
  for _ in pairs(dict) do count = count + 1 end
  dbg("dict loaded:", tostring(count), "codes")
  return dict
end

-- Exact lookup only. The dynamic-programming splitter below enumerates every
-- 1..4 letter prefix itself, so prefix fallback here would create fake blocks.
local function words_for(env, code)
  local dict = load_dict(env)
  return dict[code]
end

local function keep_best(paths, limit)
  table.sort(paths, function(a, b) return a[2] > b[2] end)
  local seen, out = {}, {}
  for _, p in ipairs(paths) do
    if not seen[p[1]] then
      seen[p[1]] = true
      out[#out + 1] = p
      if #out >= limit then break end
    end
  end
  return out
end

-- Split one run of letters into 1..4 letter Wubi codes automatically.
-- `wqntyb` can be wq|nty|b (你改了) or wqnt|yb (偶然性离); both are emitted and
-- the GPT-2 filter picks the natural one. Space remains an optional hard
-- boundary, but is no longer required between short codes.
local function segment_paths(env, seg)
  local n = #seg
  if n == 0 then return {} end
  local paths = { { "", 0, 0 } }  -- text, score, consumed letters
  local finished = {}
  local guard = 0
  while #paths > 0 and guard < 4 * MAX_BLOCKS do
    guard = guard + 1
    local next_paths = {}
    for _, p in ipairs(paths) do
      if p[3] == n then
        finished[#finished + 1] = { p[1], p[2] }
      else
        for len = 1, math.min(4, n - p[3]) do
          local code = seg:sub(p[3] + 1, p[3] + len)
          local words = words_for(env, code)
          if words then
            for _, w in ipairs(words) do
              next_paths[#next_paths + 1] = {
                p[1] .. w[1], p[2] + w[2] + LEN_BONUS[len], p[3] + len
              }
            end
          end
        end
      end
    end
    if #next_paths == 0 then break end
    paths = keep_best(next_paths, BEAM * 2)
  end
  return keep_best(finished, BEAM)
end

-- Combine segments separated by explicit spaces. Each segment is decoded
-- automatically; spaces only forbid a code from crossing that boundary.
local function beam_sentences(env, blocks)
  local paths = { { "", 0 } }
  for _, block in ipairs(blocks) do
    local words = segment_paths(env, block)
    if #words == 0 then return {} end
    local next_paths = {}
    for _, p in ipairs(paths) do
      for _, w in ipairs(words) do
        next_paths[#next_paths + 1] = { p[1] .. w[1], p[2] + w[2] }
      end
    end
    paths = keep_best(next_paths, BEAM)
  end
  return paths
end

local function init(env)
  env.dict = nil
end

local function func(input, env)
  local ctx = env.engine.context
  local composition = ctx.composition
  local seg = not composition:empty() and composition:back() or nil
  if not seg or not seg:has_tag("abc") then
    for cand in input:iter() do yield(cand) end
    return
  end

  local raw = ctx.input:sub(seg._start + 1, seg._end)
  -- Rime's speller delimiter is stored as "'" in ctx.input, even when the
  -- user pressed Space: schema/key_binder sends apostrophe for Space.
  -- Normalize both forms before splitting. Drop empty blocks.
  local blocks = {}
  for _, b in ipairs(split(raw:gsub("'", " "), " ")) do
    if b ~= "" and b:match("^[a-z]+$") then blocks[#blocks+1] = b end
  end
  if #blocks == 0 or #blocks > MAX_BLOCKS then
    for cand in input:iter() do yield(cand) end
    return
  end

  local sentences = beam_sentences(env, blocks)

  -- Collect translator candidates without emitting them yet. On multi-code
  -- input the raw code contains apostrophes and the table translator usually
  -- has nothing; when it does have a short-code candidate, it must not sit
  -- before the sentences or wubi_lm_filter stops collecting them.
  local translator = {}
  for cand in input:iter() do
    translator[#translator + 1] = cand
  end
  local preedit = translator[1] and translator[1].preedit or raw

  -- Emit whole sentences first: wubi_lm_filter reranks a contiguous run of
  -- `sentence` candidates and treats the first one as the headline candidate.
  -- A table candidate with identical text is suppressed so it cannot take the
  -- headline slot away from the model-scored sentence.
  local seen = {}
  for _, s in ipairs(sentences) do
    if s[1] ~= "" and not seen[s[1]] then
      local extra = Candidate("sentence", seg._start, seg._end, s[1], "")
      extra.preedit = preedit
      yield(extra)
      seen[s[1]] = true
    end
  end
  for _, cand in ipairs(translator) do
    if not cand.text or not seen[cand.text] then yield(cand) end
  end
end

return { init = init, func = func }
