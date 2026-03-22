local require = require("flash.require")

local Cache = require("flash.cache")
local Config = require("flash.config")
local Hacks = require("flash.hacks")
local Highlight = require("flash.highlight")
local Jump = require("flash.jump")
local Matcher = require("flash.search.matcher")
local Pattern = require("flash.search.pattern")
local Prompt = require("flash.prompt")
local Rainbow = require("flash.rainbow")
local Search = require("flash.search")
local Util = require("flash.util")

---@class Flash.State.Config: Flash.Config
---@field matcher? fun(win: window, state:Flash.State, pos: {from:Pos, to:Pos}): Flash.Match[]
---@field filter? fun(matches:Flash.Match[], state:Flash.State): Flash.Match[]
---@field pattern? string
---@field labeler? fun(matches:Flash.Match[], state:Flash.State)
---@field actions? table<string, string|false|fun(state:Flash.State, char:string):boolean?>

---@class Flash.State
---@field win window
---@field wins window[]
---@field cache Flash.Cache
---@field pos Pos
---@field view any
---@field results Flash.Match[]
---@field target? Flash.Match
---@field pattern Flash.Pattern
---@field opts Flash.State.Config
---@field labeler fun(matches:Flash.Match[], state:Flash.State)
---@field visible boolean
---@field matcher fun(win: window, state:Flash.State): Flash.Matcher
---@field matchers Flash.Matcher[]
---@field restore_windows? fun()
---@field rainbow? Flash.Rainbow
---@field ns number
---@field langmap table<string, string>
---@field _prefix_pattern string|nil
local M = {}
M.__index = M

---@type table<Flash.State, boolean>
M._states = setmetatable({}, { __mode = "k" })

function M.setup()
  if M._did_setup then
    return
  end
  M._did_setup = true
  local ns = vim.api.nvim_create_namespace("flash")
  vim.api.nvim_set_decoration_provider(ns, {
    on_start = function()
      for state in pairs(M._states) do
        if state.visible then
          local ok, err = pcall(state.update, state)
          if not ok then
            vim.schedule(function()
              vim.notify("Flash error during redraw:\n" .. err, vim.log.levels.ERROR, { title = "flash.nvim" })
            end)
          end
        end
      end
    end,
  })
end

---@param char string
function M:lmap(char)
  return vim.bo.iminsert == 1 and self.langmap[char] or char
end

function M:get_char()
  local ret = Util.get_char()
  return ret and self:lmap(ret) or nil
end

function M:labels()
  local labels = self.opts.labels
  if self.opts.label.uppercase then
    labels = labels .. self.opts.labels:upper()
  end
  local list = vim.fn.split(labels, "\\zs")
  local ret = {} ---@type string[]
  local added = {} ---@type table<string, boolean>
  for _, l in ipairs(vim.fn.split(self.opts.label.exclude, "\\zs")) do
    added[l] = true
  end
  for _, l in ipairs(list) do
    if not added[l] then
      added[l] = true
      ret[#ret + 1] = self:lmap(l)
    end
  end
  return ret
end

function M.is_search()
  local t = vim.fn.getcmdtype()
  return t == "/" or t == "?"
end

---@param opts? Flash.State.Config
function M.new(opts)
  M.setup()
  local self = setmetatable({}, M)
  self.opts = Config.get(opts)
  self.langmap = {}
  if vim.bo.iminsert == 1 then
    local lmap = vim.api.nvim_buf_get_keymap(0, "l")
    for _, m in ipairs(lmap) do
      if m.lhs ~= "" then
        self.langmap[m.lhs] = m.rhs
      end
    end
  end
  self.results = {}
  self.matchers = {}
  self.wins = {}
  self.matcher = self.opts.matcher
  if type(self.matcher) == "function" then
    self.matcher = Matcher.from(self.opts.matcher)
  elseif self.matcher == nil then
    self.matcher = Search.new
  end
  self.pattern = Pattern.new(self.opts.pattern, self.opts.search.mode, self.opts.search.trigger)
  self.visible = true
  self.cache = Cache.new(self)
  self.labeler = self.opts.labeler or require("flash.labeler").new(self):labeler()
  self.ns = vim.api.nvim_create_namespace(self.opts.ns or "flash")
  M._states[self] = true
  if self.opts.label.rainbow.enabled then
    self.rainbow = Rainbow.new(self)
  end

  self:update()
  return self
end

---@param target? string|Flash.Match.Find|Flash.Match
---@return Flash.Match?
function M:jump(target)
  local match ---@type Flash.Match?
  if type(target) == "string" then
    match = self:find({ label = target })
  elseif target and target.end_pos then
    match = target
  elseif target then
    match = self:find(target)
  else
    match = self.target
  end
  if match then
    if self.opts.action then
      self.opts.action(match, self)
    else
      Jump.jump(match, self)
      Jump.on_jump(self)
    end
    return match
  end
end

-- Will restore all window views
function M:restore()
  if self.restore_windows then
    self.restore_windows()
  end
end

function M:get_matcher(win)
  self.matchers[win] = self.matchers[win] or self.matcher(win, self)
  return self.matchers[win]
end

---@param opts? Flash.Match.Find | {label?:string, pos?: Pos}
function M:find(opts)
  if opts and opts.label then
    for _, m in ipairs(self.results) do
      if m.label == opts.label then
        return m
      end
    end
    return
  end

  opts = Matcher.defaults({
    forward = self.opts.search.forward,
    wrap = self.opts.search.wrap,
  }, opts)

  local matcher = self:get_matcher(self.win)
  local ret = matcher:find(opts)

  if ret then
    for _, m in ipairs(self.results) do
      if m.pos == ret.pos and m.end_pos == ret.end_pos then
        return m
      end
    end
  end
  return ret
end

-- Checks if the given pattern is a jump label and jumps to it.
---@param pattern string
function M:check_jump(pattern)
  if not self.visible then
    return
  end

  -- When modifier is required, plain keystrokes never trigger label jumps
  if self.opts.label.modifier then
    return
  end

  if self.opts.search.trigger ~= "" and self.pattern():sub(-1) ~= self.opts.search.trigger then
    return
  end
  local chars = vim.fn.strchars(pattern)
  if pattern:find(self.pattern(), 1, true) == 1 and chars == vim.fn.strchars(self.pattern()) + 1 then
    local label = vim.fn.strcharpart(pattern, chars - 1, 1)
    if self:jump(label) then
      return true
    end
  end
end

---@param opts? {pattern:string, force:boolean, check_jump:boolean}
---@return boolean? abort `true` if the search was aborted
function M:update(opts)
  opts = opts or {}

  if opts.pattern then
    -- abort if pattern is a jump label
    if opts.check_jump ~= false and self:check_jump(opts.pattern) then
      return true
    end
    self.pattern:set(opts.pattern)
  end

  if not self.visible then
    return
  end

  if self.cache:update() or opts.force then
    self:_update()
  end
end

function M:hide()
  if self.visible then
    self.visible = false
    Highlight.clear(self.ns)
  end
end

function M:show()
  if not self.visible then
    self.visible = true
    -- force cache to update win and position
    self.win = nil
    self:update({ force = true })
  end
end

function M:_update()
  -- This is needed because we trigger searches during redraw.
  -- We need to save the state of the incsearch so that current match
  -- will still be displayed correctly.
  if M.is_search() then
    Hacks.save_incsearch_state()
  end

  self.results = {}
  local done = {} ---@type table<string, boolean>
  ---@type Flash.Matcher[]
  local matchers = {}
  for _, win in ipairs(self.wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    matchers[win] = self:get_matcher(win)
    local state = self.cache:get_state(win)
    for _, m in ipairs(state and state.matches or {}) do
      local id = m.pos:id(buf) .. m.end_pos:id(buf)
      if not done[id] then
        done[id] = true
        table.insert(self.results, m)
      end
    end
  end
  self.matchers = matchers

  for _, match in ipairs(self.results) do
    vim.api.nvim_win_call(match.win, function()
      local fold = vim.fn.foldclosed(match.pos[1])
      match.fold = fold ~= -1 and fold or nil
    end)
  end

  -- Longest-prefix fallback: when no results and option enabled,
  -- find the longest prefix that has matches and show those instead
  self._prefix_pattern = nil
  if #self.results == 0 and self.opts.search.longest_prefix_fallback and not self.pattern:empty() then
    local prefix = self:_find_longest_prefix()
    if prefix then
      self._prefix_pattern = prefix
      -- Temporarily swap the state's pattern to collect prefix matches
      local orig_pattern = self.pattern
      self.pattern = Pattern.new(prefix, self.opts.search.mode, self.opts.search.trigger)
      -- Clear matchers so they pick up the new pattern
      local orig_matchers = self.matchers
      self.matchers = {}
      self.results = {}
      local prefix_done = {}
      for _, win in ipairs(self.wins) do
        local buf = vim.api.nvim_win_get_buf(win)
        local m = self:get_matcher(win)
        for _, match in ipairs(m:get()) do
          local id = match.pos:id(buf) .. match.end_pos:id(buf)
          if not prefix_done[id] then
            prefix_done[id] = true
            table.insert(self.results, match)
          end
        end
      end
      -- Restore the original pattern and matchers
      self.pattern = orig_pattern
      self.matchers = orig_matchers
    end
  end

  self:update_target()
  self.labeler(self.results, self)

  if M.is_search() then
    Hacks.restore_incsearch_state()
  end

  Highlight.update(self)
end

--- Find the longest prefix of the current pattern that has matches.
---@return string|nil prefix the longest matching prefix, or nil if none
function M:_find_longest_prefix()
  local pat = self.pattern()
  -- Try progressively shorter prefixes
  for len = #pat - 1, 1, -1 do
    local prefix = pat:sub(1, len)
    -- Check if this prefix has any matches using searchpos
    local has_match = false
    for _, win in ipairs(self.wins) do
      vim.api.nvim_win_call(win, function()
        local ok, pos = pcall(vim.fn.searchpos, prefix, "cnw")
        if ok and pos[1] ~= 0 then
          has_match = true
        end
      end)
      if has_match then
        break
      end
    end
    if has_match then
      return prefix
    end
  end
  return nil
end

function M:update_target()
  -- set target to next match.
  -- When not using incremental search,
  -- we need to set the target to the previous match
  self.target = self:find({
    pos = self.pos,
    count = vim.v.count1,
  })

  local info = vim.fn.getwininfo(self.win)[1]
  local function is_visible()
    return self.target and self.target.pos[1] >= info.topline and self.target.pos[1] <= info.botline
  end

  if self.opts.search.incremental then
    -- only update cursor if the target is not visible
    -- and we are not activated
    if self.target and not self.is_search() then
      vim.api.nvim_win_set_cursor(self.win, self.target.pos)
    end
  elseif not is_visible() then
    self.target = self:find({
      pos = self.pos,
      count = vim.v.count1,
      forward = not self.opts.search.forward,
    })
    if not is_visible() then
      self.target = nil
    end
  end
end

---@class Flash.Step.Options
---@field actions? table<string, string|false|fun(state:Flash.State, char:string):boolean?>
---@field restore? boolean
---@field abort? fun()
---@field jump_on_max_length? boolean

---@param opts? Flash.Step.Options
function M:step(opts)
  opts = opts or {}
  if not M.is_search() then
    Prompt.set(self.pattern(), self.opts.prompt.enabled)
  end
  local keys = vim.tbl_keys(opts.actions or {}) ---@type string[]
  vim.list_extend(keys, vim.tbl_keys(self.opts.actions or {}))

  local function get_action(k)
    local action = (opts.actions or {})[k]
    action = action == nil and (self.opts.actions or {})[k] or action
    return action
  end

  local actions = {} ---@type table<string, fun(state:Flash.State, char:string):boolean?>

  for _, k in ipairs(keys) do
    local action = get_action(k)
    if action then
      action = type(action) == "string" and get_action(action) or action
      if type(action) ~= "function" then
        vim.notify(("Invalid action for key '%s'"):format(k), vim.log.levels.ERROR, { title = "flash.nvim" })
        return
      end
      actions[k] = action
      actions[Util.t(k)] = action
    end
  end

  local c = self:get_char()
  if c == nil then
    vim.api.nvim_input("<esc>")
    if opts.restore ~= false then
      self:restore()
    end
    if opts.abort then
      opts.abort()
    end
    return
  elseif actions[c] then
    local ret = actions[c](self, c)
    if ret == nil then
      return true
    end
    return ret
    -- jump to first
  elseif c == Util.CR then
    self:jump()
    return
  end

  -- Modifier-gated label handling for non-search modes
  if self.opts.label.modifier then
    local base, modifier = Util.decode_modifier(c)
    if Util.modifier_matches(modifier, self.opts.label.modifier) then
      -- Modifier+key: try to jump to label
      if self:jump(base) then
        return
      end
      -- Not a valid label, ignore and continue
      return true
    end
    -- Plain key: always extend pattern, never check_jump
    self.pattern:set(self.pattern:extend(c))
    self:update({ force = true })

    -- exit if no results and not in regular search mode (with prefix fallback check)
    if #self.results == 0 and not self.pattern:empty() and self.pattern.mode ~= "search" then
      if not self.opts.search.longest_prefix_fallback or not self._prefix_pattern then
        if self.opts.search.incremental then
          vim.api.nvim_input(c)
        end
        return
      end
    end

    -- autojump if only one result
    if #self.results == 1 and self.opts.jump.autojump then
      self:jump()
      return
    end
    return true
  end

  local orig = self.pattern()

  -- break if we jumped
  if self:update({ pattern = self.pattern:extend(c) }) then
    return
  end

  -- when we exceed max length, either jump to the label,
  -- or input the last key and break
  if self.opts.search.max_length and #self.pattern() > self.opts.search.max_length then
    self:update({ pattern = orig })
    if opts.jump_on_max_length ~= false then
      self:jump()
    end
    vim.api.nvim_input(c)
    return
  end

  -- exit if no results and not in regular search mode
  if #self.results == 0 and not self.pattern:empty() and self.pattern.mode ~= "search" then
    if not self.opts.search.longest_prefix_fallback or not self._prefix_pattern then
      if self.opts.search.incremental then
        vim.api.nvim_input(c)
      end
      return
    end
  end

  -- autojump if only one result
  if #self.results == 1 and self.opts.jump.autojump then
    self:jump()
    return
  end
  return true
end

---@param opts? Flash.Step.Options
function M:loop(opts)
  while self:step(opts) do
  end
  self:hide()
  Prompt.hide()
end

return M
