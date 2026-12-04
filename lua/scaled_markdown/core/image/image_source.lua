local URL_SCHEME_PATTERN = '^%a[%w+.-]*:'
local ANGLE_BRACKETED_PATTERN = '^<(.*)>$'
local FRAGMENT_PATTERN = '[#?].*$'
local PERCENT_ESCAPE_PATTERN = '%%(%x%x)'
local REPOSITORY_ROOT_MARKER = '.git'
local FILE_TYPE = 'file'
local VERSION_FORMAT = '%d.%09d:%d'

-- The ImageMagick reader for each file extension that is drawn. The reader is
-- named on the command line, so a file is only ever read as the format its
-- extension says, never as one ImageMagick guesses from its content.
---@type table<string, string>
local READER_BY_EXTENSION = {
  png = 'png',
  jpg = 'jpeg',
  jpeg = 'jpeg',
  gif = 'gif',
  webp = 'webp',
  bmp = 'bmp',
  svg = 'rsvg',
  svgz = 'svgz',
}

-- The ffmpeg demuxer for each video extension, named for the same reason.
---@type table<string, string>
local DEMUXER_BY_EXTENSION = {
  mp4 = 'mov',
  m4v = 'mov',
  mov = 'mov',
  webm = 'matroska',
  mkv = 'matroska',
  ogv = 'ogg',
}

---@class ImageSourceProps
---@field path string
---@field reader string the ImageMagick reader, or for a video the ffmpeg demuxer
---@field version string

---@type table<string, string>
local THEME_BY_FRAGMENT = {
  ['#gh-dark-mode-only'] = 'dark',
  ['#gh-light-mode-only'] = 'light',
}

---@class image_source
local image_source = {}

---@param path string
---@return string
local function extension(path) return vim.fn.fnamemodify(path, ':e'):lower() end

---@param path string
---@return boolean
function image_source.is_video(path)
  return DEMUXER_BY_EXTENSION[extension(path)] ~= nil
end

-- GitHub shows an image whose URL ends in #gh-dark-mode-only only in its dark
-- theme, and #gh-light-mode-only only in its light theme. Here 'background'
-- stands for the theme.
---@param src string?
---@return boolean
function image_source.is_for_other_theme(src)
  local fragment = vim.trim(src or ''):match '#[%w-]+$'
  local theme = fragment and THEME_BY_FRAGMENT[fragment]
  return theme ~= nil and theme ~= vim.o.background
end

---@param src string
---@return string
local function clean(src)
  local unwrapped = vim.trim(src):match(ANGLE_BRACKETED_PATTERN)
    or vim.trim(src)
  return (
    unwrapped:gsub(FRAGMENT_PATTERN, ''):gsub(
      PERCENT_ESCAPE_PATTERN,
      function(hex) return string.char(tonumber(hex, 16)) end
    )
  )
end

---@param buf integer
---@param src string
---@return string?
local function to_absolute(buf, src)
  local buffer_path = vim.api.nvim_buf_get_name(buf)
  if buffer_path == '' then return nil end
  local buffer_dir = vim.fs.dirname(vim.fs.abspath(buffer_path))
  if src:sub(1, 1) == '/' then
    -- GitHub reads a leading slash as the repository root.
    local root = vim.fs.root(buffer_dir, REPOSITORY_ROOT_MARKER)
    return root and vim.fs.joinpath(root, src) or src
  end
  return vim.fs.normalize(vim.fs.joinpath(buffer_dir, src))
end

-- Resolves an image reference to a local file. Remote and data URLs give nil:
-- fetching them would mean network access every time a document is opened.
---@param buf integer
---@param src string?
---@return ImageSourceProps?
function image_source.resolve(buf, src)
  if not src then return nil end
  local cleaned = clean(src)
  if cleaned == '' or cleaned:match(URL_SCHEME_PATTERN) then return nil end
  local path = to_absolute(buf, cleaned)
  local reader = path
    and (
      READER_BY_EXTENSION[extension(path)]
      or DEMUXER_BY_EXTENSION[extension(path)]
    )
  local stat = reader and vim.uv.fs_stat(path --[[@as string]])
  if not stat or stat.type ~= FILE_TYPE then return nil end
  return {
    path = path --[[@as string]],
    reader = reader --[[@as string]],
    -- Nanoseconds and size too: a file rewritten within the same second
    -- must not keep its old picture.
    version = VERSION_FORMAT:format(stat.mtime.sec, stat.mtime.nsec, stat.size),
  }
end

return image_source
