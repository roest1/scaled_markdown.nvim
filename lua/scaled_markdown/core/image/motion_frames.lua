local magick_limits = require 'scaled_markdown.core.image.magick_limits'
local process_runner = require 'scaled_markdown.core.text_art.process_runner'

-- Caps that keep one animation from taking the editor's memory: a 900x300
-- frame of busy video is about 160 KB of sixel.
local MAX_FRAMES = 300
local VIDEO_FRAMES_PER_SECOND = 12
local MAX_TOTAL_BYTES = 64 * 1024 * 1024
-- An animated image is read whole, since each frame builds on the one before
-- it, and ImageMagick holds about 23 bytes per pixel while it does: frames
-- adding up to 48 megapixels (100 frames of 800x600) take about 1.1 GB.
-- Larger animations stay still. Video frames are encoded one at a time.
local MAX_ANIMATION_PIXELS = 48 * 1000 * 1000
-- Browsers draw a GIF frame with no delay, or a delay of 0.01 s, at 0.1 s.
local DEFAULT_DELAY_MS = 100
local MIN_DECLARED_DELAY_CENTISECONDS = 2
local SIXEL_COLORS = '256'
local FRAME_FILES = 'frame-%04d.six'
local FRAME_FILE_PATTERN = '^frame%-%d+%.six$'
local SOURCE_FILES = 'src-%04d.png'
local SOURCE_FILE_PATTERN = '^src%-%d+%.png$'
-- mogrify keeps each source's name and changes its extension.
-- A video frame takes about 0.1 s to encode, so 300 frames in one process
-- take half a minute. Split across processes they are ready in seconds.
local MAX_VIDEO_ENCODERS = 8
local VIDEO_FRAME_FORMAT = 'six'
local VIDEO_FRAME_FILE_PATTERN = '^src%-%d+%.six$'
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
  local pattern = is_video and VIDEO_FRAME_FILE_PATTERN or FRAME_FILE_PATTERN
  for _, path in ipairs(list_sorted(directory, pattern)) do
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
---@return string[]
local function build_frame_options(props)
  return {
    '-alpha',
    'remove',
    '-alpha',
    'off',
    '-resize',
    ('%dx%d!'):format(props.width, props.height),
    '-colors',
    SIXEL_COLORS,
  }
end

---@param props MotionEncodeProps
---@return string
local function animation_input(props)
  return ('%s:%s[0-%d]'):format(props.reader, props.path, MAX_FRAMES - 1)
end

---@param props MotionEncodeProps
---@return string[]
local function build_measure_command(props)
  ---@type string[]
  local command = { props.magick, 'identify' }
  vim.list_extend(command, magick_limits.ARGUMENTS)
  vim.list_extend(
    command,
    { '-ping', '-format', '%W %H\n', animation_input(props) }
  )
  return command
end

-- Whole animation in one process: -coalesce needs every frame.
---@param props MotionEncodeProps
---@param directory string
---@return string[]
local function build_animation_command(props, directory)
  ---@type string[]
  local command = { props.magick }
  vim.list_extend(command, magick_limits.ARGUMENTS)
  vim.list_extend(command, {
    '-background',
    props.background,
    animation_input(props),
    '-coalesce',
  })
  vim.list_extend(command, build_frame_options(props))
  vim.list_extend(command, {
    '-format',
    '%T\n',
    '-write',
    'info:' .. vim.fs.joinpath(directory, DELAYS_FILE),
    '+adjoin',
    'sixel:' .. vim.fs.joinpath(directory, FRAME_FILES),
  })
  return command
end

-- One frame at a time, so memory stays at about one frame however long the
-- video is.
---@param props MotionEncodeProps
---@param directory string
---@param sources string[]
---@return string[]
local function build_video_command(props, directory, sources)
  ---@type string[]
  local command = { props.magick, 'mogrify' }
  vim.list_extend(command, magick_limits.ARGUMENTS)
  vim.list_extend(command, { '-background', props.background })
  vim.list_extend(command, build_frame_options(props))
  vim.list_extend(command, {
    '-path',
    directory,
    '-format',
    VIDEO_FRAME_FORMAT,
  })
  for _, source in ipairs(sources) do
    command[#command + 1] = EXTRACTED_FRAME_READER .. ':' .. source
  end
  return command
end

-- Contiguous runs of the sources, one per encoder.
---@param sources string[]
---@return string[][]
local function split_sources(sources)
  local parallelism = math.floor(vim.uv.available_parallelism() / 2)
  local count = math.max(1, math.min(MAX_VIDEO_ENCODERS, parallelism))
  local size = math.ceil(#sources / count)
  ---@type string[][]
  local chunks = {}
  for first = 1, #sources, size do
    chunks[#chunks + 1] = vim.list_slice(sources, first, first + size - 1)
  end
  return chunks
end

-- The pixels of every frame the animation would decode, or nil when they
-- cannot be read.
---@param output string
---@return integer?
local function sum_pixels(output)
  local total = 0
  local found = false
  for width, height in output:gmatch '(%d+) (%d+)' do
    total = total + tonumber(width) * tonumber(height)
    found = true
  end
  return found and total or nil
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
  ---@param command string[]
  local function encode_sixel(command)
    process_runner.run_async(
      command,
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
    process_runner.run_async(
      build_measure_command(props),
      { text = true, timeout = magick_limits.TIMEOUT_MS },
      vim.schedule_wrap(
        ---@param result vim.SystemCompleted
        function(result)
          local pixels = result.code == 0 and sum_pixels(result.stdout or '')
          if not pixels or pixels > MAX_ANIMATION_PIXELS then
            finish(nil)
            return
          end
          encode_sixel(build_animation_command(props, directory))
        end
      )
    )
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
        local chunks = split_sources(sources)
        local remaining = #chunks
        local has_failed = false
        for _, chunk in ipairs(chunks) do
          process_runner.run_async(
            build_video_command(props, directory, chunk),
            { text = false, timeout = magick_limits.TIMEOUT_MS },
            vim.schedule_wrap(
              ---@param encoded vim.SystemCompleted
              function(encoded)
                has_failed = has_failed or encoded.code ~= 0
                remaining = remaining - 1
                if remaining > 0 then return end
                finish(not has_failed and collect(directory, true) or nil)
              end
            )
          )
        end
      end
    )
  )
end

return motion_frames
