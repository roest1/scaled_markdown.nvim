local environment = require 'helpers.environment'
local expect = require 'harness.assertions'
local source_frame_rate = require 'scaled_markdown.core.image.source_frame_rate'
local spec = require 'harness.spec'

---@type string[]
local TOOLS = { 'ffmpeg' }
local TOLERANCE = 0.001

---@param rate string
---@return number?
local function read_rate(rate)
  local directory = vim.fn.tempname()
  vim.fn.mkdir(directory, 'p')
  local command =
    { 'ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc=rate=' .. rate }
  vim.list_extend(command, source_frame_rate.output_arguments(directory))
  local result = vim.system(command):wait()
  expect.equal(result.code, 0, 'converted')
  local frame_rate = source_frame_rate.read(directory)
  vim.fn.delete(directory, 'rf')
  return frame_rate
end

spec.describe('source_frame_rate', function()
  spec.it('reads the rate of a video', function()
    spec.skip_unless(
      environment.has_executables(TOOLS),
      environment.missing_reason(TOOLS)
    )
    expect.equal(read_rate '25', 25, 'whole')
    local film_rate = read_rate '24000/1001' or 0
    expect.truthy(math.abs(film_rate - 24000 / 1001) < TOLERANCE, 'not rounded')
  end)

  spec.it(
    'has no rate without a header',
    function()
      expect.is_nil(source_frame_rate.read(vim.fn.tempname()), 'unknown')
    end
  )
end)
