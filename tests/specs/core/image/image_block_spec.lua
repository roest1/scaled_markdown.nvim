local expect = require 'harness.assertions'
local extmark_reader = require 'helpers.extmark_reader'
local image_block = require 'scaled_markdown.core.image.image_block'
local image_placement_registry =
  require 'scaled_markdown.core.render.image_placement_registry'
local image_service = require 'scaled_markdown.core.image.image_service'
local image_source = require 'scaled_markdown.core.image.image_source'
local plugin_session = require 'helpers.plugin_session'
local render_context_builder =
  require 'scaled_markdown.core.render.render_context_builder'
local extmark_writer = require 'scaled_markdown.core.render.extmark_writer'
local render_pipeline = require 'scaled_markdown.core.render.render_pipeline'
local buffer_factory = require 'helpers.buffer_factory'
local spec = require 'harness.spec'

local LINE = '  ![A cat](cat.png)'
local START_COL = 2
local END_COL = #LINE
---@type ImageArtProps
local ART = { positioned_image_id = 7, columns = 30, rows = 4 }

local original = {
  is_available = image_service.is_available,
  request = image_service.request,
  resolve = image_source.resolve,
}

---@param lines string[]
---@param revealed_rows? table<integer, boolean>
---@return RenderContextProps<ModConfigProps>
local function build_context(lines, revealed_rows)
  local buf = buffer_factory.from_lines(lines)
  local writer = extmark_writer.new(
    buf,
    render_pipeline.namespace_id(),
    revealed_rows or {},
    0
  )
  return render_context_builder.build(
    buf,
    vim.api.nvim_get_current_win(),
    writer
  )
end

---@param context_dto RenderContextProps<ModConfigProps>
---@return boolean
local function render(context_dto)
  return image_block.render(context_dto, {
    row = 0,
    start_col = START_COL,
    end_col = END_COL,
    src = 'cat.png',
  })
end

spec.describe('image_block', function()
  spec.before_each(function()
    -- Not attached to buffers, so only these calls write extmarks.
    plugin_session.start { renderer = 'plain', enabled = false }
    image_service.is_available = function() return true end
    image_service.request = function() return ART end
    image_source.resolve = function()
      return { path = '/cat.png', modified_seconds = 0 }
    end
  end)

  spec.after_each(function()
    image_service.is_available = original.is_available
    image_service.request = original.request
    image_source.resolve = original.resolve
  end)

  spec.it('covers the line and reserves rows for the picture', function()
    local context_dto = build_context { LINE }
    expect.truthy(render(context_dto), 'drawn')
    local extmark = extmark_reader.list(context_dto.buf)[1]
    expect.equal(extmark.details.virt_text_pos, 'overlay', 'overlay')
    expect.equal(
      vim.fn.strdisplaywidth(extmark_reader.virt_text_string(extmark.details)),
      START_COL + ART.columns,
      'covered width'
    )
    expect.equal(#extmark.details.virt_lines, ART.rows - 1, 'extra rows')
    expect.deep_equal(
      image_placement_registry.list(context_dto.buf),
      { { row = 0, col = START_COL, image_id = ART.positioned_image_id } },
      'placement'
    )
  end)

  spec.it('leaves an image that shares its line with text', function()
    local context_dto = build_context { LINE .. ' and more' }
    expect.falsy(render(context_dto), 'drawn')
    expect.equal(#extmark_reader.list(context_dto.buf), 0, 'extmarks')
  end)

  spec.it('keeps the rows but draws nothing on a revealed line', function()
    local context_dto = build_context({ LINE }, { [0] = true })
    expect.truthy(render(context_dto), 'handled')
    expect.equal(
      #image_placement_registry.list(context_dto.buf),
      0,
      'placements'
    )
  end)

  spec.it('hides the line of an image meant for the other theme', function()
    local background = vim.o.background
    vim.o.background = 'dark'
    image_service.is_available = function() return false end
    local line = '![Card](card.svg#gh-light-mode-only)'
    local context_dto = build_context { line }
    local is_handled = image_block.render(context_dto, {
      row = 0,
      start_col = 0,
      end_col = #line,
      src = 'card.svg#gh-light-mode-only',
    })
    vim.o.background = background
    expect.truthy(is_handled, 'handled')
    expect.equal(
      extmark_reader.list(context_dto.buf)[1].details.conceal_lines,
      '',
      'line hidden'
    )
  end)

  spec.it('shows the label while the picture is converting', function()
    image_service.request = function() return nil end
    expect.falsy(render(build_context { LINE }), 'drawn')
  end)
end)
