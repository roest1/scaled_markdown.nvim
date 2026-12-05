local conversion_warning =
  require 'scaled_markdown.core.image.conversion_warning'
local magick_limits = require 'scaled_markdown.core.image.magick_limits'
local process_runner = require 'scaled_markdown.core.text_art.process_runner'

local MAX_FRAMES = 300
local VIDEO_FRAMES_PER_SECOND = 12
local MAX_TOTAL_BYTES = 64 * 1024 * 1024
local MAX_ANIMATION_PIXELS = 48 * 1000 * 1000
local DEFAULT_DELAY_MS = 100
local MIN_DECLARED_DELAY_CENTISECONDS = 2
local SIXEL_COLORS = '256'
local FRAME_FILES = 'frame-%04d.six'
local FRAME_FILE_PATTERN = '^frame%-%d+%.six$'
local SOURCE_FILES = 'src-%04d.png'
local SOURCE_FILE_PATTERN = '^src%-%d+%.png$'
local MAX_VIDEO_ENCODERS = 8
local VIDEO_BATCH_FRAMES = 6
local MISSING_FRAMES_FAILURE = 'converted frames are missing'
local VIDEO_FRAME_FORMAT = 'six'
local VIDEO_FRAME_EXTENSION = '.six'
local SOURCE_EXTENSION_PATTERN = '%.png$'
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
---@field frames string[] the frames converted since the last update
---@field delays_ms integer[]
---@field is_complete boolean

---@alias MotionUpdateListener fun(motion: MotionFramesProps?, failure: string?): boolean?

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
---@return integer[]
local function read_delays(directory, frame_count)
  ---@type integer[]
  local delays = {}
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
---@return MotionFramesProps?
local function collect_animation(directory)
  ---@type string[]
  local frames = {}
  local total_bytes = 0
  for _, path in ipairs(list_sorted(directory, FRAME_FILE_PATTERN)) do
    local frame = read_file(path)
    if not frame then return nil end
    total_bytes = total_bytes + #frame
    if total_bytes > MAX_TOTAL_BYTES then break end
    frames[#frames + 1] = frame
  end
  if #frames < 2 then return nil end
  return {
    frames = frames,
    delays_ms = read_delays(directory, #frames),
    is_complete = true,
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

---@return integer
local function encoder_count()
  local parallelism = math.floor(vim.uv.available_parallelism() / 2)
  return math.max(1, math.min(MAX_VIDEO_ENCODERS, parallelism))
end

---@param sources string[]
---@return string[][]
local function split_batches(sources)
  ---@type string[][]
  local batches = {}
  for first = 1, #sources, VIDEO_BATCH_FRAMES do
    batches[#batches + 1] =
      vim.list_slice(sources, first, first + VIDEO_BATCH_FRAMES - 1)
  end
  return batches
end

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

---@param props MotionEncodeProps
---@param directory string
---@param on_update MotionUpdateListener
local function encode_animation(props, directory, on_update)
  local measure_command = build_measure_command(props)
  process_runner.run_async(
    measure_command,
    { text = true, timeout = magick_limits.TIMEOUT_MS },
    vim.schedule_wrap(
      ---@param measured vim.SystemCompleted
      function(measured)
        if measured.code ~= 0 then
          on_update(nil, conversion_warning.describe(measure_command, measured))
          return
        end
        local pixels = sum_pixels(measured.stdout or '')
        if not pixels or pixels > MAX_ANIMATION_PIXELS then
          on_update(nil, nil)
          return
        end
        local command = build_animation_command(props, directory)
        process_runner.run_async(
          command,
          { text = false, timeout = magick_limits.TIMEOUT_MS },
          vim.schedule_wrap(
            ---@param result vim.SystemCompleted
            function(result)
              if result.code ~= 0 then
                on_update(nil, conversion_warning.describe(command, result))
                return
              end
              on_update(collect_animation(directory), nil)
            end
          )
        )
      end
    )
  )
end

---@param batch string[]
---@return string[]?
local function read_batch(batch)
  ---@type string[]
  local frames = {}
  for _, source in ipairs(batch) do
    local encoded = source:gsub(SOURCE_EXTENSION_PATTERN, VIDEO_FRAME_EXTENSION)
    local frame = read_file(encoded)
    if not frame then return nil end
    frames[#frames + 1] = frame
    vim.fn.delete(source)
    vim.fn.delete(encoded)
  end
  return frames
end

---@param props MotionEncodeProps
---@param directory string
---@param sources string[]
---@param on_update MotionUpdateListener
---@param on_stopped fun()
local function encode_video_batches(
  props,
  directory,
  sources,
  on_update,
  on_stopped
)
  local batches = split_batches(sources)
  ---@type table<integer, string[]>
  local frames_by_batch = {}
  local next_batch = 1
  local delivered_batches = 0
  local delivered_bytes = 0
  local is_stopped = false
  local frame_delay_ms = math.floor(1000 / VIDEO_FRAMES_PER_SECOND)

  ---@param motion MotionFramesProps?
  ---@param failure string?
  local function stop(motion, failure)
    is_stopped = true
    on_update(motion, failure)
    on_stopped()
  end

  local function deliver()
    ---@type string[]
    local frames = {}
    local is_truncated = false
    while frames_by_batch[delivered_batches + 1] and not is_truncated do
      delivered_batches = delivered_batches + 1
      for _, frame in ipairs(frames_by_batch[delivered_batches]) do
        if delivered_bytes + #frame > MAX_TOTAL_BYTES then
          is_truncated = true
          break
        end
        delivered_bytes = delivered_bytes + #frame
        frames[#frames + 1] = frame
      end
      frames_by_batch[delivered_batches] = nil
    end
    if #frames == 0 and not is_truncated then return end
    ---@type integer[]
    local delays = {}
    for index = 1, #frames do
      delays[index] = frame_delay_ms
    end
    local is_complete = is_truncated or delivered_batches == #batches
    ---@type MotionFramesProps
    local motion =
      { frames = frames, delays_ms = delays, is_complete = is_complete }
    if is_complete then
      stop(motion, nil)
    elseif on_update(motion, nil) == false then
      is_stopped = true
      on_stopped()
    end
  end

  local function dispatch()
    if is_stopped or next_batch > #batches then return end
    local index = next_batch
    next_batch = next_batch + 1
    local command = build_video_command(props, directory, batches[index])
    process_runner.run_async(
      command,
      { text = false, timeout = magick_limits.TIMEOUT_MS },
      vim.schedule_wrap(
        ---@param result vim.SystemCompleted
        function(result)
          if is_stopped then return end
          local frames = result.code == 0 and read_batch(batches[index])
          if not frames then
            stop(
              nil,
              result.code == 0 and MISSING_FRAMES_FAILURE
                or conversion_warning.describe(command, result)
            )
            return
          end
          frames_by_batch[index] = frames
          deliver()
          dispatch()
        end
      )
    )
  end

  for _ = 1, encoder_count() do
    dispatch()
  end
end

---@param props MotionEncodeProps
---@param on_update MotionUpdateListener
function motion_frames.encode(props, on_update)
  local directory = vim.fn.tempname()
  vim.fn.mkdir(directory, 'p')
  local function remove_directory() vim.fn.delete(directory, 'rf') end
  if not props.is_video then
    encode_animation(props, directory, function(motion, failure)
      remove_directory()
      return on_update(motion, failure)
    end)
    return
  end
  local extract_command = build_extract_command(props, directory)
  process_runner.run_async(
    extract_command,
    { text = false, timeout = magick_limits.TIMEOUT_MS },
    vim.schedule_wrap(
      ---@param result vim.SystemCompleted
      function(result)
        local sources = list_sorted(directory, SOURCE_FILE_PATTERN)
        if result.code ~= 0 or #sources < 2 then
          remove_directory()
          on_update(
            nil,
            result.code ~= 0
                and conversion_warning.describe(extract_command, result)
              or nil
          )
          return
        end
        encode_video_batches(
          props,
          directory,
          sources,
          on_update,
          remove_directory
        )
      end
    )
  )
end

return motion_frames
