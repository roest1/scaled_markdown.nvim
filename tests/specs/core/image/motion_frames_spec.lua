local expect = require 'harness.assertions'
local motion_frames = require 'scaled_markdown.core.image.motion_frames'
local spec = require 'harness.spec'

local WAIT_MS = 10000
local WIDTH = 24
local HEIGHT = 12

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
end)
