-- wubi_sentences -- Wubi whole-sentence decoding with space-delimited codes.
--
-- Design (matches the plan discussed for "Wubi + GPT-2"):
--   * Space is a delimiter, not a commit: the user types `g k l a ...`, each
--     1-4 letter block being one Wubi code. Space only marks a word boundary.
--   * Each code block is looked up in wubi_lm_dict.tsv (code -> words+weights),
--     generated from the local JiDian W86 dictionary.
--   * A beam search assembles the blocks into several whole-sentence candidates.
--   * wubi_lm_filter (C++) then scores those sentences with GPT-2 and reorders
--     them so the most probable one is first. Space on a Rime "sentence flow"
--     editor confirms but does not commit; punctuation / Return commits.
--
-- This filter is intentionally encoding-agnostic about the model: it only produces
-- candidate sentences. It never touches charmap or pinyin syllables.

local M = {}

local BEAM = 8            -- sentences kept per step
local WORDS_PER_CODE = 8  -- candidate words per code block
local MAX_BLOCKS = 24     -- guard against pathological input
local DICT = "wubi_lm_dict.tsv"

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
  local dir = ""
  if rime_api and rime_api.get_user_data_dir then dir = rime_api.get_user_data_dir() end
  if dir == "" or not dir:match("/$") then dir = dir .. "/" end
  local path = dir .. DICT
  local f = io.open(path, "r")
  if not f then
    dbg("dict not found:", path)
    env.dict = {}
    return env.dict
  end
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
  dbg("dict loaded:", tostring(#dict), "codes")
  return dict
end

local function words_for(env, code)
  local dict = load_dict(env)
  local direct = dict[code]
  if direct and #direct > 0 then return direct end
  -- Fallback: try each prefix that is a known code (short code / one-char word).
  local out = {}
  for n = math.min(4, #code), 1, -1 do
    local part = code:sub(1, n)
    local cand = dict[part]
    if cand then
      for _, w in ipairs(cand) do
        if utf8.len(w[1]) == 1 then out[#out+1] = w end
        if #out >= WORDS_PER_CODE then break end
      end
      if #out > 0 then break end
    end
  end
  return out
end

local function beam_sentences(env, blocks)
  local paths = { { "", 0 } }
  for _, code in ipairs(blocks) do
    local words = words_for(env, code)
    if #words == 0 then return {} end
    local next_paths = {}
    for _, p in ipairs(paths) do
      for _, w in ipairs(words) do
        next_paths[#next_paths+1] = { p[1] .. w[1], p[2] + w[2] }
      end
    end
    table.sort(next_paths, function(a, b) return a[2] > b[2] end)
    local seen, kept = {}, {}
    for _, p in ipairs(next_paths) do
      if not seen[p[1]] then
        seen[p[1]] = true
        kept[#kept+1] = p
        if #kept >= BEAM then break end
      end
    end
    paths = kept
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
  -- Split on space (the delimiter). Drop empty blocks.
  local blocks = {}
  for _, b in ipairs(split(raw, " ")) do
    if b ~= "" and b:match("^[a-z]+$") then blocks[#blocks+1] = b end
  end
  if #blocks == 0 or #blocks > MAX_BLOCKS then
    for cand in input:iter() do yield(cand) end
    return
  end

  local sentences = beam_sentences(env, blocks)
  local first = true
  for cand in input:iter() do
    -- Emit the translator's own candidate first so a single code always has a choice.
    yield(cand)
    if first then
      first = false
      for _, s in ipairs(sentences) do
        if s[1] ~= cand.text then
          local extra = Candidate("sentence", seg._start, seg._end, s[1], "")
          extra.preedit = cand.preedit
          yield(extra)
        end
      end
    end
  end
end

return { init = init, func = func }
