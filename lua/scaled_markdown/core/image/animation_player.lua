local graphics_image_registry =
  require 'scaled_markdown.core.text_art.graphics_image_registry'
local positioned_image_painter =
  require 'scaled_markdown.core.render.positioned_image_painter'

-- The timer checks every animation this often; each one advances only when
-- its own frame delay has passed.
local TICK_MS = 20
local MIN_FRAME_DELAY_MS = 20

---@class AnimationProps
---@field frames string[]
---@field delays_ms integer[]
---@field loop boolean
---@field index integer
---@field due_ms number

-- Plays animated pictures by sending their cached sixel frames, one at a
-- time, to where the painter last drew the whole picture. A picture that is
-- off screen or clipped is not painted whole, so it pauses on its frame.
---@class animation_player
local animation_player = {}

---@type table<integer, AnimationProps>
local animations_by_image_id = {}
---@type ScreenImagePlacementProps[]
local playing_placements = {}
---@type uv.uv_timer_t?
local timer = nil

---@param image_id integer
---@param frame string
local function show_frame(image_id, frame)
  local image = graphics_image_registry.positioned(image_id)
  if image then image.payload = frame end
end

local function stop_timer()
  if not timer then return end
  timer:stop()
  timer:close()
  timer = nil
end

---@param animation AnimationProps
---@return boolean
local function is_finished(animation)
  return not animation.loop and animation.index == #animation.frames
end

local function tick()
  local now = vim.uv.now()
  ---@type ScreenImagePlacementProps[]
  local due_placements = {}
  local has_running = false
  for _, placement in ipairs(playing_placements) do
    local animation = animations_by_image_id[placement.image_id]
    if animation and not is_finished(animation) then
      has_running = true
      if now >= animation.due_ms then
        animation.index = animation.index % #animation.frames + 1
        animation.due_ms = now + animation.delays_ms[animation.index]
        show_frame(placement.image_id, animation.frames[animation.index])
        due_placements[#due_placements + 1] = placement
      end
    end
  end
  if #due_placements > 0 then
    vim.api.nvim_ui_send(positioned_image_painter.build_output(due_placements))
  end
  if not has_running then stop_timer() end
end

local function start_timer()
  if timer then return end
  timer = vim.uv.new_timer()
  if not timer then return end
  timer:start(TICK_MS, TICK_MS, vim.schedule_wrap(tick))
end

---@param image_id integer
---@param frames string[]
---@param delays_ms integer[]
---@param loop boolean
function animation_player.register(image_id, frames, delays_ms, loop)
  if #frames < 2 then return end
  ---@type integer[]
  local delays = {}
  for index = 1, #frames do
    delays[index] = math.max(MIN_FRAME_DELAY_MS, delays_ms[index] or 0)
  end
  animations_by_image_id[image_id] = {
    frames = frames,
    delays_ms = delays,
    loop = loop,
    index = 1,
    due_ms = vim.uv.now() + delays[1],
  }
  show_frame(image_id, frames[1])
  positioned_image_painter.request_repaint()
end

---@param image_id integer
function animation_player.forget(image_id)
  animations_by_image_id[image_id] = nil
end

---@param image_id integer
---@return boolean
function animation_player.is_animated(image_id)
  return animations_by_image_id[image_id] ~= nil
end

-- Called by the painter with every placement it drew. Only whole pictures
-- play; strips of a clipped picture show the first frame.
---@param screen_placements ScreenImagePlacementProps[]
function animation_player.on_painted(screen_placements)
  playing_placements = {}
  for _, placement in ipairs(screen_placements) do
    if not placement.strip and animations_by_image_id[placement.image_id] then
      playing_placements[#playing_placements + 1] = placement
    end
  end
  if #playing_placements > 0 then
    start_timer()
  else
    stop_timer()
  end
end

function animation_player.reset()
  stop_timer()
  playing_placements = {}
  animations_by_image_id = {}
end

return animation_player
