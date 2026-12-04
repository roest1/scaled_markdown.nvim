local expect = require 'harness.assertions'
local image_service = require 'scaled_markdown.core.image.image_service'
local plugin_session = require 'helpers.plugin_session'
local spec = require 'harness.spec'
local terminal_capability =
  require 'scaled_markdown.core.terminal.terminal_capability'

local MAX_COLUMNS = 80
local CONVERSION_WAIT_MS = 10000
local CELL_WIDTH = 10
local CELL_HEIGHT = 20
local IMAGE_WIDTH = 40
local IMAGE_HEIGHT = 30

spec.describe('image_service', function()
  spec.it('converts css pixel widths at ten pixels per column', function()
    expect.equal(image_service.parse_width('750', MAX_COLUMNS), 75, 'bare')
    expect.equal(image_service.parse_width('300px', MAX_COLUMNS), 30, 'px')
  end)

  spec.it(
    'converts percentage widths against the available columns',
    function()
      expect.equal(image_service.parse_width('50%', MAX_COLUMNS), 40, 'percent')
    end
  )

  spec.it('ignores widths it cannot read', function()
    expect.is_nil(image_service.parse_width('auto', MAX_COLUMNS), 'auto')
    expect.is_nil(image_service.parse_width(nil, MAX_COLUMNS), 'absent')
  end)

  spec.it('is unavailable when images are turned off', function()
    plugin_session.start { renderer = 'plain', images = { enabled = false } }
    expect.falsy(image_service.is_available(), 'available')
  end)

  spec.it('measures the converted image in cells', function()
    spec.skip_unless(vim.fn.executable 'magick' == 1, 'magick is not installed')
    plugin_session.start {
      renderer = 'plain',
      terminal = {
        cell_width_pixels = CELL_WIDTH,
        cell_height_pixels = CELL_HEIGHT,
      },
    }
    local path = vim.fn.tempname() .. '.png'
    vim
      .system({
        'magick',
        '-size',
        ('%dx%d'):format(IMAGE_WIDTH, IMAGE_HEIGHT),
        'xc:red',
        path,
      })
      :wait()
    ---@type ImageRequestProps
    local request = {
      source = { path = path, modified_seconds = 0 },
      max_columns = MAX_COLUMNS,
      max_rows = MAX_COLUMNS,
    }
    expect.is_nil(image_service.request(request), 'pending at first')
    vim.wait(
      CONVERSION_WAIT_MS,
      function() return image_service.request(request) ~= nil end
    )
    local art = image_service.request(request)
    vim.fn.delete(path)
    expect.truthy(art, 'converted')
    expect.equal(art and art.columns, IMAGE_WIDTH / CELL_WIDTH, 'columns')
    expect.equal(
      art and art.rows,
      math.ceil(IMAGE_HEIGHT / CELL_HEIGHT),
      'rows'
    )
  end)

  spec.it('needs a sixel terminal', function()
    plugin_session.start { renderer = 'plain' }
    spec.skip_unless(
      terminal_capability.protocol() ~= 'sixel',
      'this terminal has sixel'
    )
    expect.falsy(image_service.is_available(), 'available')
  end)
end)
