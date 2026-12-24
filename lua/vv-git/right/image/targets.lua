-- Git 右栏图片对比目标构建器：将 VVGitRightPlan 纯函数映射为单侧或双侧 VVGitImageSideTarget

local M = {}

---@param rev string
---@return string
function M.rev_display(rev)
  if rev == ':0' then return 'index' end
  if rev == ':2' then return 'ours' end
  if rev == ':3' then return 'theirs' end
  if #rev == 40 and rev:find('^%x+$') then return rev:sub(1, 7) end
  return rev
end

---@param mode 'single'|'dual'
---@param side 'old'|'new'
---@param rev? string
---@return string
local function side_title(mode, side, rev)
  local label = rev and M.rev_display(rev) or 'worktree'
  if mode == 'dual' then
    if rev == ':2' then return 'Ours (:2)' end
    if rev == ':3' then return 'Theirs (:3)' end
    return (side == 'old' and 'Before' or 'After') .. ' (' .. label .. ')'
  end
  if side == 'old' then
    return 'Deleted image (' .. label .. ')'
  end
  return 'Image file (' .. label .. ')'
end

---@param plan VVGitRightPlan
---@param owner string
---@param node table
---@return 'single'|'dual' mode
---@return VVGitImageSideTarget left_or_single
---@return VVGitImageSideTarget? right_target
function M.build(plan, owner, node)
  local kind = plan.kind
  if kind == 'single_worktree' or kind == 'single_worktree_inline' then
    local rel = plan.path or node.relpath
    return 'single', {
      kind = 'worktree',
      side = 'new',
      title = side_title('single', 'new', nil),
      relpath = rel,
      abspath = owner .. '/' .. rel,
    }
  end

  if kind == 'single_rev' then
    local rel = assert(plan.path)
    local side = plan.side or 'new'
    return 'single', {
      kind = 'rev',
      rev = assert(plan.rev),
      side = side,
      title = side_title('single', side, plan.rev),
      relpath = rel,
      abspath = owner .. '/' .. rel,
    }
  end

  if kind == 'single_rev_inline' then
    local rel = assert(plan.b_path)
    return 'single', {
      kind = 'rev',
      rev = assert(plan.b_rev),
      side = 'new',
      title = side_title('single', 'new', plan.b_rev),
      relpath = rel,
      abspath = owner .. '/' .. rel,
    }
  end

  if kind == 'dual_rev_worktree' then
    local a_rel = assert(plan.a_path)
    local b_rel = assert(plan.path)
    return 'dual',
      {
        kind = 'rev',
        rev = assert(plan.a_rev),
        side = 'old',
        title = side_title('dual', 'old', plan.a_rev),
        relpath = a_rel,
        abspath = owner .. '/' .. a_rel,
      },
      {
        kind = 'worktree',
        side = 'new',
        title = side_title('dual', 'new', nil),
        relpath = b_rel,
        abspath = owner .. '/' .. b_rel,
      }
  end

  local a_rel = assert(plan.a_path)
  local b_rel = assert(plan.b_path)
  return 'dual',
    {
      kind = 'rev',
      rev = assert(plan.a_rev),
      side = 'old',
      title = side_title('dual', 'old', plan.a_rev),
      relpath = a_rel,
      abspath = owner .. '/' .. a_rel,
    },
    {
      kind = 'rev',
      rev = assert(plan.b_rev),
      side = 'new',
      title = side_title('dual', 'new', plan.b_rev),
      relpath = b_rel,
      abspath = owner .. '/' .. b_rel,
    }
end

return M
