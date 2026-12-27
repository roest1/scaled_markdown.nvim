local file_reader = require 'scaled_markdown.core.file.file_reader'

local HEADER_FILE = 'frame_rate.y4m'
local SMALLEST_FRAME_FILTER = 'scale=2:2,format=yuv420p'
local RATE_PATTERN = '^YUV4MPEG2[^\n]* F(%d+):(%d+)'

---@class source_frame_rate
local source_frame_rate = {}

---@param directory string
---@return string[]
function source_frame_rate.output_arguments(directory)
  return {
    '-an',
    '-frames:v',
    '1',
    '-vf',
    SMALLEST_FRAME_FILTER,
    '-f',
    'yuv4mpegpipe',
    vim.fs.joinpath(directory, HEADER_FILE),
  }
end

---@param directory string
---@return number?
function source_frame_rate.read(directory)
  local header = file_reader.read(vim.fs.joinpath(directory, HEADER_FILE))
  local frames, seconds = (header or ''):match(RATE_PATTERN)
  local frame_count, second_count = tonumber(frames), tonumber(seconds)
  if not frame_count or not second_count then return nil end
  if frame_count == 0 or second_count == 0 then return nil end
  return frame_count / second_count
end

return source_frame_rate
