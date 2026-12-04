-- Any file a document points at gets converted, including files from a
-- repository you just cloned, so ImageMagick runs with limits: a small file
-- that declares a huge picture fails instead of taking memory and disk.
-- There is no memory limit: past it ImageMagick moves the picture to disk,
-- and ImageMagick 7.1 then aborts while resizing it, so a large photo would
-- never be drawn. The area limit bounds the memory instead.
---@class magick_limits
local magick_limits = {
  ---@type string[]
  ARGUMENTS = {
    '-limit',
    'disk',
    '1GiB',
    '-limit',
    'width',
    '16KP',
    '-limit',
    'height',
    '16KP',
    '-limit',
    'area',
    '128MP',
    '-limit',
    'time',
    '60',
  },
  TIMEOUT_MS = 60000,
}

return magick_limits
