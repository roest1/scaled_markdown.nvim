local magick_limits = require 'scaled_markdown.core.image.magick_limits'
local process_runner = require 'scaled_markdown.core.text_art.process_runner'

-- Caps that keep one animation from taking the editor's memory: a 900x300
-- frame of busy video is about 160 KB of sixel.
local MAX_FRAMES = 300
local VIDEO_FRAMES_PER_SECOND = 12
local MAX_TOTAL_BYTES = 64 * 1024 * 1024
-- Browsers draw a GIF frame with no delay, or a delay of 0.01 s, at 0.1 s.
local DEFAULT_DELAY_MS = 100
local MIN_DECLARED_DELAY_CENTISECONDS = 2
local SIXEL_COLORS = '256'
local FRAME_FILES = 'frame-%04d.six'
local FRAME_FILE_PATTERN = '^frame%-%d+%.six$'
local SOURCE_FILES = 'src-%04d.png'
local SOURCE_FILE_PATTERN = '^src%-%d+%.png$'
local DELAYS_FILE = 'delays.txt'
local EXTRACTED_FRAME_READER = 'png'

---@class MotionEncodeProps
---@field path string
---@field reader string the ImageMagick reader, or for a video the ffmpeg demuxer
---@field is_video boolean
---@field width integer pixels, the size of the still picture
---@field height integer
---@field background string
---@field magick string
---@field ffmpeg string

---@class MotionFramesProps
---@field frames string[]
---@field delays_ms integer[]

---@class motion_frames
local motion_frames = {}

---@param path string
---@return string?
local function read_file(path)
  local file = io.open(path, 'rb')
  if not file then return nil end
  local content = file:read '*a'
  file:close()
  return content
end

---@param directory string
---@param pattern string
---@return string[]
local function list_sorted(directory, pattern)
  ---@type string[]
  local paths = {}
  for name in vim.fs.dir(directory) do
    if name:match(pattern) then
      paths[#paths + 1] = vim.fs.joinpath(directory, name)
    end
  end
  table.sort(paths)
  return paths
end

---@param directory string
---@param frame_count integer
---@param is_video boolean
---@return integer[]
local function read_delays(directory, frame_count, is_video)
  ---@type integer[]
  local delays = {}
  if is_video then
    for index = 1, frame_count do
      delays[index] = math.floor(1000 / VIDEO_FRAMES_PER_SECOND)
    end
    return delays
  end
  for line in
    (read_file(vim.fs.joinpath(directory, DELAYS_FILE)) or ''):gmatch '%d+'
  do
    local centiseconds = tonumber(line) --[[@as integer]]
    delays[#delays + 1] = centiseconds < MIN_DECLARED_DELAY_CENTISECONDS
        and DEFAULT_DELAY_MS
      or centiseconds * 10
  end
  for index = #delays + 1, frame_count do
    delays[index] = DEFAULT_DELAY_MS
  end
  return delays
end

---@param directory string
---@param is_video boolean
---@return MotionFramesProps?
local function collect(directory, is_video)
  ---@type string[]
  local frames = {}
  local total_bytes = 0
  for _, path in ipairs(list_sorted(directory, FRAME_FILE_PATTERN)) do
    local frame = read_file(path)
    if not frame then return nil end
    total_bytes = total_bytes + #frame
    if total_bytes > MAX_TOTAL_BYTES then return nil end
    frames[#frames + 1] = frame
  end
  if #frames < 2 then return nil end
  return {
    frames = frames,
    delays_ms = read_delays(directory, #frames, is_video),
  }
end

---@param props MotionEncodeProps
---@param directory string
---@param inputs string[]
---@return string[]
local function build_sixel_command(props, directory, inputs)
  ---@type string[]
  local command = { props.magick }
  vim.list_extend(command, magick_limits.ARGUMENTS)
  vim.list_extend(command, { '-background', props.background })
  vim.list_extend(command, inputs)
  vim.list_extend(command, {
    '-coalesce',
    '-alpha',
    'remove',
    '-alpha',
    'off',
    '-resize',
    ('%dx%d!'):format(props.width, props.height),
    '-colors',
    SIXEL_COLORS,
  })
  if not props.is_video then
    vim.list_extend(command, {
      '-format',
      '%T\n',
      '-write',
      'info:' .. vim.fs.joinpath(directory, DELAYS_FILE),
    })
  end
  vim.list_extend(command, {
    '+adjoin',
    'sixel:' .. vim.fs.joinpath(directory, FRAME_FILES),
  })
  return command
end

---@param props MotionEncodeProps
---@param directory string
---@return string[]
local function build_extract_command(props, directory)
  return {
    props.ffmpeg,
    '-v',
    'error',
    '-protocol_whitelist',
    'file',
    '-f',
    props.reader,
    '-i',
    props.path,
    '-vf',
    ('fps=%d,scale=%d:%d'):format(
      VIDEO_FRAMES_PER_SECOND,
      props.width,
      props.height
    ),
    '-frames:v',
    tostring(MAX_FRAMES),
    vim.fs.joinpath(directory, SOURCE_FILES),
  }
end

-- Encodes every frame of an animated image or a video as its own sixel, at
-- the still picture's size, so playing it only sends bytes. Calls on_done on
-- the main loop with the frames, or nil when there is nothing to play or the
-- animation is too large to keep.
---@param props MotionEncodeProps
---@param on_done fun(motion: MotionFramesProps?)
function motion_frames.encode(props, on_done)
  local directory = vim.fn.tempname()
  vim.fn.mkdir(directory, 'p')
  ---@param motion MotionFramesProps?
  local function finish(motion)
    vim.fn.delete(directory, 'rf')
    on_done(motion)
  end
  ---@param inputs string[]
  local function encode_sixel(inputs)
    process_runner.run_async(
      build_sixel_command(props, directory, inputs),
      { text = false, timeout = magick_limits.TIMEOUT_MS },
      vim.schedule_wrap(
        ---@param result vim.SystemCompleted
        function(result)
          finish(result.code == 0 and collect(directory, props.is_video) or nil)
        end
      )
    )
  end
  if not props.is_video then
    encode_sixel {
      ('%s:%s[0-%d]'):format(props.reader, props.path, MAX_FRAMES - 1),
    }
    return
  end
  process_runner.run_async(
    build_extract_command(props, directory),
    { text = false, timeout = magick_limits.TIMEOUT_MS },
    vim.schedule_wrap(
      ---@param result vim.SystemCompleted
      function(result)
        local sources = list_sorted(directory, SOURCE_FILE_PATTERN)
        if result.code ~= 0 or #sources < 2 then
          finish(nil)
          return
        end
        encode_sixel(vim.tbl_map(
          ---@param source string
          function(source) return EXTRACTED_FRAME_READER .. ':' .. source end,
          sources
        ))
      end
    )
  )
end

return motion_frames
