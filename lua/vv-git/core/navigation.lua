-- 左侧树导航的纯计算：筛选、排序并返回目标条目，不读取或修改运行时状态

local TreeModel = require('vv-utils.tree_panel.model')

local M = {}

---@class VVGitNavigationEntry
---@field lnum integer
---@field id table

---@param id_by_line table<integer, table>
---@param predicate? fun(id:table):boolean
---@return VVGitNavigationEntry[]
local function entries(id_by_line, predicate)
  local result = {}
  for lnum, id in pairs(id_by_line or {}) do
    if not predicate or predicate(id) then
      result[#result + 1] = { lnum = lnum, id = id }
    end
  end
  table.sort(result, function(a, b) return a.lnum < b.lnum end)
  return result
end

---@param id_by_line table<integer, table>
---@param current_lnum integer
---@param direction 1|-1
---@param predicate? fun(id:table):boolean
---@param count? integer @default 1
---@return VVGitNavigationEntry?
function M.move(id_by_line, current_lnum, direction, predicate, count)
  local candidates = entries(id_by_line, predicate)
  if #candidates == 0 then return nil end

  local lines = {}
  local by_line = {}
  for _, entry in ipairs(candidates) do
    lines[#lines + 1] = entry.lnum
    by_line[entry.lnum] = entry
  end

  local target = TreeModel.move_target(lines, current_lnum, direction > 0 and 1 or -1, count)
  return target and by_line[target] or nil
end

---@param id_by_line table<integer, table>
---@param edge 'first'|'last'
---@param predicate? fun(id:table):boolean
---@return VVGitNavigationEntry?
function M.edge(id_by_line, edge, predicate)
  local candidates = entries(id_by_line, predicate)
  if #candidates == 0 then return nil end
  return edge == 'first' and candidates[1] or candidates[#candidates]
end

return M
