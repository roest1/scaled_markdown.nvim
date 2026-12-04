local html_element_renderer =
  require 'scaled_markdown.core.html.html_element_renderer'
local HTML_TAG_KIND_ENUM =
  require 'scaled_markdown.core.enums.html_tag_kind_enum'
local html_tag_parser = require 'scaled_markdown.core.html.html_tag_parser'
local html_tag_scanner =
  require 'scaled_markdown.mods.html_block.html_tag_scanner'

local HTML_TAG_NODE_TYPE = 'html_tag'
local CODE_SPAN_NODE_TYPE = 'code_span'

---@alias HtmlTagContextProps RenderContextProps<HtmlTagConfigProps>

---@class html_tag_render
local html_tag_render = {}

---@param node TSNode
---@param buf integer
---@param tags HtmlTagProps[]
local function collect_tags(node, buf, tags)
  for child in node:iter_children() do
    if child:type() == HTML_TAG_NODE_TYPE then
      local start_row, start_col, end_row, end_col = child:range()
      tags[#tags + 1] = html_tag_parser.parse(
        vim.treesitter.get_node_text(child, buf),
        start_row,
        start_col,
        end_row,
        end_col
      )
    elseif child:named_child_count() > 0 then
      collect_tags(child, buf, tags)
    end
  end
end

---@param node TSNode
---@param row integer
---@param col integer
---@return boolean
local function is_in_code_span(node, row, col)
  for child in node:iter_children() do
    if
      child:type() == CODE_SPAN_NODE_TYPE
      and vim.treesitter.is_in_node_range(child, row, col)
    then
      return true
    end
    if child:named_child_count() > 0 and is_in_code_span(child, row, col) then
      return true
    end
  end
  return false
end

-- Pairs tags like nesting does: walking back, each closing tag of the same
-- name takes the next opening tag, so an opening tag already paired with an
-- earlier closing tag does not count.
---@param tags HtmlTagProps[]
---@param closing_index integer
---@return boolean
local function has_opening(tags, closing_index)
  local name = tags[closing_index].name
  local depth = 0
  for index = closing_index - 1, 1, -1 do
    local tag = tags[index]
    if tag.name == name and tag.kind == HTML_TAG_KIND_ENUM.CLOSING then
      depth = depth + 1
    elseif tag.name == name and tag.kind == HTML_TAG_KIND_ENUM.OPENING then
      if depth == 0 then return true end
      depth = depth - 1
    end
  end
  return false
end

-- A backslash before `<` makes it literal text in CommonMark; an even run of
-- backslashes escapes itself instead.
---@param line string
---@param col integer
---@return boolean
local function is_escaped(line, col)
  local backslashes = line:sub(1, col):match '\\*$'
  return #backslashes % 2 == 1
end

-- The inline markdown parser does not see an opening tag that has a bare
-- attribute before a valued one, such as <video autoplay src="clip.mp4">,
-- though CommonMark allows it; only the closing tag reaches the tree. Find
-- such an opening tag on the closing tag's line, outside code spans.
---@param node TSNode
---@param buf integer
---@param tags HtmlTagProps[]
local function recover_openings(node, buf, tags)
  for closing_index = #tags, 1, -1 do
    local closing_tag = tags[closing_index]
    if
      closing_tag.kind == HTML_TAG_KIND_ENUM.CLOSING
      and not has_opening(tags, closing_index)
    then
      local row = closing_tag.start_row
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ''
      local before = line:sub(1, closing_tag.start_col)
      ---@type HtmlTagProps?
      local opening_tag = nil
      for _, tag in ipairs(html_tag_scanner.scan(before, row, 0)) do
        if
          tag.kind == HTML_TAG_KIND_ENUM.OPENING
          and tag.name == closing_tag.name
          and not is_escaped(line, tag.start_col)
          and not is_in_code_span(node, row, tag.start_col)
        then
          opening_tag = tag
        end
      end
      if opening_tag then table.insert(tags, closing_index, opening_tag) end
    end
  end
end

---@param capture_dto CaptureProps
---@param mod_context_dto RenderContextProps<ModConfigProps>
function html_tag_render.render(capture_dto, mod_context_dto)
  ---@type HtmlTagContextProps
  local context_dto = mod_context_dto
  ---@type HtmlTagProps[]
  local tags = {}
  collect_tags(capture_dto.node, context_dto.buf, tags)
  if #tags == 0 then return end
  recover_openings(capture_dto.node, context_dto.buf, tags)
  html_element_renderer.render(tags, context_dto)
end

return html_tag_render
