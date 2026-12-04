local CORE_CONSTANTS = require 'scaled_markdown.core.constants'
local concealed_range = require 'scaled_markdown.core.render.concealed_range'
local image_placement_registry =
  require 'scaled_markdown.core.render.image_placement_registry'
local image_service = require 'scaled_markdown.core.image.image_service'
local image_source = require 'scaled_markdown.core.image.image_source'
local utf8_text = require 'scaled_markdown.core.text.utf8_text'

local WHITESPACE_ONLY_PATTERN = '^%s*$'
local HIDDEN_LINE = ''
-- Rows kept free above and below the image, so an image as tall as the window
-- still fits inside it and gets drawn.
local WINDOW_ROW_MARGIN = 2

---@class ImageBlockProps
---@field row integer
---@field start_col integer
---@field end_col integer
---@field src? string
---@field width? string
---@field is_centered? boolean

---@type [string, string][]
local BLANK_VIRTUAL_LINE = {}

---@class image_block
local image_block = {}

---@param line string
---@param block ImageBlockProps
---@return boolean
local function stands_alone(line, block)
  return line:sub(1, block.start_col):match(WHITESPACE_ONLY_PATTERN) ~= nil
    and line:sub(block.end_col + 1):match(WHITESPACE_ONLY_PATTERN) ~= nil
end

-- Screen columns before the image: a tab is one byte but several columns.
---@param line string
---@param block ImageBlockProps
---@return integer
local function indent_width(line, block)
  return vim.fn.strdisplaywidth(line:sub(1, block.start_col))
end

-- A line wider than the window wraps onto more screen rows, which the
-- overlay that blanks it does not cover. Concealing its text keeps it on one
-- row; without conceal the picture is not drawn.
---@param context_dto RenderContextProps<ModConfigProps>
---@param line string
---@return boolean? wraps
---@return boolean? can_unwrap
local function check_wrap(context_dto, line)
  local wo = vim.wo[context_dto.win]
  if not wo.wrap then return false, true end
  if utf8_text.display_width(line) <= context_dto.text_area_width then
    return false, true
  end
  return true, wo.conceallevel > 0
end

---@param context_dto RenderContextProps<ModConfigProps>
---@param block ImageBlockProps
---@param indent integer
---@return ImageArtProps?
local function request_art(context_dto, block, indent)
  local source = image_source.resolve(context_dto.buf, block.src)
  if not source then return nil end
  local max_columns = math.max(1, context_dto.text_area_width - indent)
  local art = image_service.request {
    source = source,
    max_columns = max_columns,
    max_rows = math.max(
      1,
      vim.api.nvim_win_get_height(context_dto.win) - WINDOW_ROW_MARGIN
    ),
    width_columns = image_service.parse_width(block.width, max_columns),
  }
  return art or nil
end

-- Draws an image that is alone on its line in place of that line: the line is
-- blanked with an overlay, and virtual lines below it make room for the rest
-- of the picture. An image meant for the other theme hides its line, picture
-- or not. Returns false when the image cannot be drawn (yet), so the caller
-- shows its label instead.
---@param context_dto RenderContextProps<ModConfigProps>
---@param block ImageBlockProps
---@return boolean
function image_block.render(context_dto, block)
  local line = context_dto.line_at(block.row)
  if not stands_alone(line, block) then return false end
  if image_source.is_for_other_theme(block.src) then
    context_dto.writer.set_extmark(
      block.row,
      0,
      { conceal_lines = HIDDEN_LINE }
    )
    return true
  end
  if not image_service.is_available() then return false end
  local wraps, can_unwrap = check_wrap(context_dto, line)
  if not can_unwrap then return false end
  local indent = indent_width(line, block)
  local art = request_art(context_dto, block, indent)
  if not art then return false end
  ---@type [string, string][][]
  local extra_lines = {}
  for line_index = 1, art.rows - 1 do
    extra_lines[line_index] = BLANK_VIRTUAL_LINE
  end
  local col_offset = block.is_centered
      and math.max(
        0,
        math.floor((context_dto.text_area_width - art.columns) / 2)
      )
    or nil
  local cover_width = math.max(
    utf8_text.display_width(line),
    (col_offset or indent) + art.columns
  )
  local writer = context_dto.writer
  if wraps then concealed_range.hide(writer, block.row, 0, block.row, #line) end
  writer.set_extmark(block.row, 0, {
    virt_text = {
      { string.rep(' ', cover_width), CORE_CONSTANTS.PADDING_HIGHLIGHT },
    },
    virt_text_pos = 'overlay',
    virt_lines = extra_lines,
  })
  if not writer.is_revealed(block.row) then
    image_placement_registry.add(context_dto.buf, {
      row = block.row,
      col = block.start_col,
      col_offset = col_offset,
      image_id = art.positioned_image_id,
    })
  end
  return true
end

return image_block
