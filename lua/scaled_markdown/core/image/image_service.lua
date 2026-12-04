local GRAPHICS_PROTOCOL_ENUM =
  require 'scaled_markdown.core.enums.graphics_protocol_enum'
local animation_player = require 'scaled_markdown.core.image.animation_player'
local config_store = require 'scaled_markdown.core.config.config_store'
local graphics_image_registry =
  require 'scaled_markdown.core.text_art.graphics_image_registry'
local image_source = require 'scaled_markdown.core.image.image_source'
local magick_limits = require 'scaled_markdown.core.image.magick_limits'
local process_runner = require 'scaled_markdown.core.text_art.process_runner'
local terminal_capability =
  require 'scaled_markdown.core.terminal.terminal_capability'
local terminal_cell_size =
  require 'scaled_markdown.core.terminal.terminal_cell_size'
local terminal_image_background =
  require 'scaled_markdown.core.terminal.terminal_image_background'
local motion_frames = require 'scaled_markdown.core.image.motion_frames'

-- GitHub's text column is about 890 CSS pixels, close to 90 terminal columns,
-- so a `width` attribute converts at ten CSS pixels per column.
local CSS_PIXELS_PER_COLUMN = 10
-- Vector images are drawn at three times their nominal size and scaled down,
-- so they stay sharp when a width attribute enlarges them.
local VECTOR_DENSITY = '288'
---@type table<string, boolean>
local VECTOR_READERS = { rsvg = true, svgz = true }
-- Formats that can hold more than one frame. Anything else draws still.
---@type table<string, boolean>
local ANIMATED_EXTENSIONS = { gif = true, webp = true }
local POSTER_FILE = 'poster.png'
local POSTER_READER = 'png'
local FIRST_FRAME_SUFFIX = '[0]'
-- Pictures are kept as sixel, often a few MB each, and a window resize asks
-- for every visible one again at its new size. The least recently used go
-- first once either limit is passed.
local CACHE_CAPACITY = 64
local CACHE_BYTE_BUDGET = 128 * 1024 * 1024
local WHOLE_IMAGE_FILE = 'whole.six'
local STRIP_FILES = 'strip-%04d.six'
local STRIP_FILE_PATTERN = '^strip%-%d+%.six$'
-- Sixel holds at most 256 colors. Reducing once, before the image is cut into
-- strips, gives every strip the same colors as the whole image.
local SIXEL_COLORS = '256'
local RASTER_ATTRIBUTES_PATTERN = '^\27P[%d;]*q"%d+;%d+;(%d+);(%d+)'
local KEY_SEPARATOR = '\31'
local PENDING_RESULT = nil
local FAILED_RESULT = false

---@class ImageArtProps
---@field positioned_image_id integer
---@field columns integer
---@field rows integer
---@field byte_count integer

---@class MotionProps
---@field loop boolean

---@class ImageRequestProps
---@field source ImageSourceProps
---@field max_columns integer
---@field max_rows integer
---@field width_columns? integer
---@field motion? MotionProps play it, when it has more than one frame

---@class image_service
local image_service = {}

---@type table<string, ImageArtProps|false>
local cached_art_by_key = {}
---@type table<string, integer>
local last_use_by_key = {}
local use_counter = 0
local cached_count = 0
local cached_bytes = 0
---@type table<string, boolean>
local pending_keys = {}
---@type (fun())?
local ready_listener = nil

---@return ImagesProps
local function images_config()
  return config_store.get().images --[[@as ImagesProps]]
end

---@param path string
---@return string
local function extension(path) return vim.fn.fnamemodify(path, ':e'):lower() end

---@param path string
---@return boolean
function image_service.is_video(path)
  return image_source.is_video(path)
end

---@param path string
---@return boolean
function image_service.is_animated_format(path)
  return ANIMATED_EXTENSIONS[extension(path)] == true
end

-- A video's picture comes from ffmpeg, so it needs ffmpeg as well.
---@param path string
---@return boolean
function image_service.can_draw(path)
  return not image_service.is_video(path)
    or vim.fn.executable(images_config().ffmpeg) == 1
end

---@return boolean
function image_service.is_available()
  local images = images_config()
  return images.enabled == true
    and terminal_capability.protocol() == GRAPHICS_PROTOCOL_ENUM.SIXEL
    and vim.fn.executable(images.command) == 1
end

---@param value string?
---@param max_columns integer
---@return integer?
function image_service.parse_width(value, max_columns)
  if not value then return nil end
  local percent = value:match '^%s*(%d+%.?%d*)%s*%%%s*$'
  if percent then
    return math.max(1, math.floor(max_columns * tonumber(percent) / 100))
  end
  local pixels = value:match '^%s*(%d+%.?%d*)%s*p?x?%s*$'
  if not pixels then return nil end
  return math.max(1, math.floor(tonumber(pixels) / CSS_PIXELS_PER_COLUMN + 0.5))
end

-- Writes the whole image, and the same image cut into one strip per cell row,
-- so a picture that is partly scrolled off can still show its visible rows.
---@param request ImageRequestProps
---@param cell_size CellSizeProps
---@param directory string
---@param path string the image file, or a video's first frame
---@param reader string the ImageMagick reader for that file
---@return string[]
local function build_command(request, cell_size, directory, path, reader)
  local columns =
    math.min(request.width_columns or math.huge, request.max_columns)
  local geometry = ('%dx%d'):format(
    columns * cell_size.width,
    request.max_rows * cell_size.height
  )
  -- Without a width attribute an image keeps its own size and only shrinks.
  if not request.width_columns then geometry = geometry .. '>' end
  ---@type string[]
  local command = { images_config().command }
  vim.list_extend(command, magick_limits.ARGUMENTS)
  if VECTOR_READERS[reader] then
    vim.list_extend(command, { '-density', VECTOR_DENSITY })
  end
  -- Flatten onto the color of the cells around the image, as the heading
  -- images do: sixel has no partial transparency, so antialiased edges would
  -- otherwise be blended against black.
  vim.list_extend(command, {
    '-background',
    terminal_image_background.resolve(),
    reader .. ':' .. path .. FIRST_FRAME_SUFFIX,
    '-flatten',
    '-resize',
    geometry,
    '-colors',
    SIXEL_COLORS,
    '-write',
    'sixel:' .. vim.fs.joinpath(directory, WHOLE_IMAGE_FILE),
    '-crop',
    ('%dx%d'):format(columns * cell_size.width, cell_size.height),
    '+repage',
    '+adjoin',
    'sixel:' .. vim.fs.joinpath(directory, STRIP_FILES),
  })
  return command
end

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
---@return string[]
local function read_strips(directory)
  ---@type string[]
  local names = {}
  for name in vim.fs.dir(directory) do
    if name:match(STRIP_FILE_PATTERN) then names[#names + 1] = name end
  end
  table.sort(names)
  ---@type string[]
  local strips = {}
  for _, name in ipairs(names) do
    strips[#strips + 1] = read_file(vim.fs.joinpath(directory, name))
  end
  return strips
end

---@param directory string
---@param cell_size CellSizeProps
---@return ImageArtProps|false
local function register(directory, cell_size)
  local payload = read_file(vim.fs.joinpath(directory, WHOLE_IMAGE_FILE))
  local width, height = (payload or ''):match(RASTER_ATTRIBUTES_PATTERN)
  if not width then return FAILED_RESULT end
  local columns = math.ceil(tonumber(width) / cell_size.width)
  local rows = math.ceil(tonumber(height) / cell_size.height)
  local strips = read_strips(directory)
  local byte_count = #payload --[[@as string]]
  for _, strip in ipairs(strips) do
    byte_count = byte_count + #strip
  end
  return {
    positioned_image_id = graphics_image_registry.register_positioned(
      payload --[[@as string]],
      columns,
      rows,
      #strips == rows and strips or nil
    ),
    columns = columns,
    rows = rows,
    byte_count = byte_count,
  }
end

---@param key string
local function mark_used(key)
  use_counter = use_counter + 1
  last_use_by_key[key] = use_counter
end

---@param art ImageArtProps
local function release(art)
  animation_player.forget(art.positioned_image_id)
  graphics_image_registry.release(art)
end

---@param key string
local function forget(key)
  local art = cached_art_by_key[key]
  if art == nil then return end
  if art then
    release(art)
    cached_bytes = cached_bytes - art.byte_count
  end
  cached_art_by_key[key] = nil
  last_use_by_key[key] = nil
  cached_count = cached_count - 1
end

---@param kept_key string
local function evict_over_budget(kept_key)
  while cached_count > CACHE_CAPACITY or cached_bytes > CACHE_BYTE_BUDGET do
    ---@type string?
    local oldest_key = nil
    local oldest_use = math.huge
    for key, last_use in pairs(last_use_by_key) do
      if key ~= kept_key and last_use < oldest_use then
        oldest_key, oldest_use = key, last_use
      end
    end
    if not oldest_key then return end
    forget(oldest_key)
  end
end

---@param key string
---@param art ImageArtProps|false
local function store(key, art)
  forget(key)
  cached_art_by_key[key] = art
  cached_count = cached_count + 1
  if art then cached_bytes = cached_bytes + art.byte_count end
  mark_used(key)
  evict_over_budget(key)
end

-- Encodes the frames after the still picture is drawn, so the picture shows
-- at once and starts to move when its frames are ready.
---@param key string
---@param request ImageRequestProps
---@param art ImageArtProps
local function animate(key, request, art)
  local images = images_config()
  local motion = request.motion
  if not (motion and images.animate) then return end
  local image = graphics_image_registry.positioned(art.positioned_image_id)
  local width, height = (image and image.payload or ''):match(
    RASTER_ATTRIBUTES_PATTERN
  )
  if not width then return end
  motion_frames.encode({
    path = request.source.path,
    reader = request.source.reader,
    is_video = image_service.is_video(request.source.path),
    width = tonumber(width) --[[@as integer]],
    height = tonumber(height) --[[@as integer]],
    background = terminal_image_background.resolve(),
    magick = images.command,
    ffmpeg = images.ffmpeg,
  }, function(frames)
    if not frames or cached_art_by_key[key] ~= art then return end
    animation_player.register(
      art.positioned_image_id,
      frames.frames,
      frames.delays_ms,
      motion.loop
    )
    -- The frames count toward the cache's byte budget, so many animations
    -- evict older pictures instead of adding up without a limit.
    local frame_bytes = 0
    for _, frame in ipairs(frames.frames) do
      frame_bytes = frame_bytes + #frame
    end
    art.byte_count = art.byte_count + frame_bytes
    cached_bytes = cached_bytes + frame_bytes
    evict_over_budget(key)
  end)
end

---@param key string
---@param request ImageRequestProps
---@param cell_size CellSizeProps
local function start(key, request, cell_size)
  pending_keys[key] = true
  local directory = vim.fn.tempname()
  vim.fn.mkdir(directory, 'p')
  ---@param result vim.SystemCompleted
  local function on_converted(result)
    pending_keys[key] = nil
    local art = result.code == 0 and register(directory, cell_size)
      or FAILED_RESULT
    store(key, art)
    vim.fn.delete(directory, 'rf')
    if art then animate(key, request, art) end
    if ready_listener then ready_listener() end
  end
  ---@param path string
  ---@param reader string
  local function convert(path, reader)
    process_runner.run_async(
      build_command(request, cell_size, directory, path, reader),
      { text = false, timeout = magick_limits.TIMEOUT_MS },
      vim.schedule_wrap(on_converted)
    )
  end
  if not image_service.is_video(request.source.path) then
    convert(request.source.path, request.source.reader)
    return
  end
  -- A video's still picture is its first frame.
  local poster = vim.fs.joinpath(directory, POSTER_FILE)
  process_runner.run_async(
    {
      images_config().ffmpeg,
      '-v',
      'error',
      -- Local files only, read as the container the extension names: a
      -- playlist disguised as a video cannot make ffmpeg reach the network.
      '-protocol_whitelist',
      'file',
      '-f',
      request.source.reader,
      '-i',
      request.source.path,
      '-frames:v',
      '1',
      poster,
    },
    { text = false, timeout = magick_limits.TIMEOUT_MS },
    vim.schedule_wrap(function(result)
      if result.code ~= 0 then
        on_converted(result)
        return
      end
      convert(poster, POSTER_READER)
    end)
  )
end

-- Returns the drawn image, nil while it is being converted, or false when it
-- cannot be drawn.
---@param request ImageRequestProps
---@return ImageArtProps|false|nil
function image_service.request(request)
  local cell_size = terminal_cell_size.resolve()
  local key = table.concat({
    request.source.path,
    request.source.version,
    request.max_columns,
    request.max_rows,
    request.width_columns or '',
    request.motion and tostring(request.motion.loop) or '',
    cell_size.width,
    cell_size.height,
    terminal_image_background.resolve(),
  }, KEY_SEPARATOR)
  ---@type ImageArtProps|false|nil
  local cached_art = cached_art_by_key[key]
  -- A picture released from the registry behind this cache's back (the
  -- refresh and renderer commands release every image) is converted again.
  if
    cached_art
    and not graphics_image_registry.positioned(cached_art.positioned_image_id)
  then
    forget(key)
    cached_art = nil
  end
  if cached_art ~= nil then
    mark_used(key)
    return cached_art
  end
  if not pending_keys[key] then start(key, request, cell_size) end
  return PENDING_RESULT
end

---@param listener fun()
function image_service.set_ready_listener(listener) ready_listener = listener end

function image_service.clear_cache()
  for key in pairs(cached_art_by_key) do
    forget(key)
  end
  animation_player.reset()
end

---@return integer count
---@return integer bytes
function image_service.cache_usage() return cached_count, cached_bytes end

return image_service
