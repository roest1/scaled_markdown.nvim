local expect = require 'harness.assertions'
local motion_frames = require 'scaled_markdown.core.image.motion_frames'
local spec = require 'harness.spec'

local WAIT_MS = 10000
local WIDTH = 24
local HEIGHT = 12
local VIDEO_FRAMES = 12
local VIDEO_FRAME_MS = 83
-- Two frames on this canvas add up to 50 megapixels, past the 48 allowed.
local HUGE_CANVAS = '5000x5000+0+0'

---@param props MotionEncodeProps
---@return MotionFramesProps?
local function encode(props)
  ---@type MotionFramesProps?
  local motion
  local is_done = false
  motion_frames.encode(props, function(result)
    motion = result
    is_done = true
  end)
  vim.wait(WAIT_MS, function() return is_done end)
  return motion
end

---@param path string
---@param reader string
---@param is_video boolean
---@return MotionEncodeProps
local function encode_props(path, reader, is_video)
  return {
    path = path,
    reader = reader,
    is_video = is_video,
    width = WIDTH,
    height = HEIGHT,
    background = '#000000',
    magick = 'magick',
    ffmpeg = 'ffmpeg',
  }
end

spec.describe('motion_frames', function()
  spec.it('encodes each frame of an animated GIF with its delay', function()
    spec.skip_unless(vim.fn.executable 'magick' == 1, 'magick is not installed')
    local path = vim.fn.tempname() .. '.gif'
    vim
      .system({
        'magick',
        '-delay',
        '20',
        '-size',
        ('%dx%d'):format(WIDTH, HEIGHT),
        'xc:red',
        'xc:blue',
        'xc:green',
        path,
      })
      :wait()
    ---@type MotionFramesProps?
    local motion
    local is_done = false
    motion_frames.encode({
      path = path,
      reader = 'gif',
      is_video = false,
      width = WIDTH,
      height = HEIGHT,
      background = '#000000',
      magick = 'magick',
      ffmpeg = 'ffmpeg',
    }, function(result)
      motion = result
      is_done = true
    end)
    vim.wait(WAIT_MS, function() return is_done end)
    vim.fn.delete(path)
    expect.truthy(motion, 'encoded')
    expect.equal(motion and #motion.frames, 3, 'frames')
    expect.deep_equal(motion and motion.delays_ms, { 200, 200, 200 }, 'delays')
    expect.matches(
      motion and motion.frames[1] or '',
      ('"1;1;%d;%d'):format(WIDTH, HEIGHT),
      'frame size'
    )
  end)

  spec.it('encodes each frame of a video, one at a time', function()
    spec.skip_unless(
      vim.fn.executable 'magick' == 1 and vim.fn.executable 'ffmpeg' == 1,
      'magick or ffmpeg is not installed'
    )
    local path = vim.fn.tempname() .. '.mp4'
    local made = vim
      .system({
        'ffmpeg',
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc=size=64x48:rate=12',
        '-t',
        '1',
        '-pix_fmt',
        'yuv420p',
        path,
      })
      :wait()
    expect.equal(made.code, 0, 'test video made')
    local motion = encode(encode_props(path, 'mov', true))
    vim.fn.delete(path)
    expect.truthy(motion, 'encoded')
    expect.equal(motion and #motion.frames, VIDEO_FRAMES, 'frames')
    expect.equal(motion and motion.delays_ms[1], VIDEO_FRAME_MS, 'delay')
    expect.matches(
      motion and motion.frames[VIDEO_FRAMES] or '',
      ('"1;1;%d;%d'):format(WIDTH, HEIGHT),
      'frame size'
    )
  end)

  spec.it('keeps an animation still when it is too large to read', function()
    spec.skip_unless(vim.fn.executable 'magick' == 1, 'magick is not installed')
    local path = vim.fn.tempname() .. '.gif'
    local made = vim
      .system({
        'magick',
        '-delay',
        '20',
        '-size',
        '10x10',
        'xc:red',
        'xc:blue',
        '-set',
        'page',
        HUGE_CANVAS,
        path,
      })
      :wait()
    expect.equal(made.code, 0, 'test animation made')
    local started = vim.uv.hrtime()
    local motion = encode(encode_props(path, 'gif', false))
    local elapsed_ms = (vim.uv.hrtime() - started) / 1e6
    vim.fn.delete(path)
    expect.is_nil(motion, 'stays still')
    expect.truthy(elapsed_ms < WAIT_MS, 'answered')
  end)
end)
