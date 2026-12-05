local graphics_image_registry =
  require 'scaled_markdown.core.text_art.graphics_image_registry'
local positioned_image_painter =
  require 'scaled_markdown.core.render.positioned_image_painter'
local screen_image_geometry =
  require 'scaled_markdown.core.render.screen_image_geometry'

local TICK_MS = 20
local MIN_FRAME_DELAY_MS = 20
local PLACEMENT_KEY_FORMAT = '%d@%d,%d'
---@type table<string, boolean>
local OVERDRAWING_MODE_PREFIXES = { c = true, r = true }

---@class AnimationProps
---@field frames string[]
---@field delays_ms integer[]
---@field loop boolean
---@field index integer
---@field due_ms number
---@field is_complete boolean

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
  return not animation.loop
    and animation.is_complete
    and animation.index == #animation.frames
end

---@param animation AnimationProps
---@return boolean
local function is_waiting_for_frames(animation)
  return not animation.is_complete and animation.index == #animation.frames
end

---@param delays_ms integer[]
---@return integer[]
local function clamp_delays(delays_ms)
  ---@type integer[]
  local delays = {}
  for index = 1, #delays_ms do
    delays[index] = math.max(MIN_FRAME_DELAY_MS, delays_ms[index])
  end
  return delays
end

---@param placement ScreenImagePlacementProps
---@return string
local function placement_key(placement)
  return PLACEMENT_KEY_FORMAT:format(
    placement.image_id,
    placement.screen_row,
    placement.screen_col
  )
end

---@return boolean
local function is_screen_overdrawn()
  if vim.fn.pumvisible() == 1 then return true end
  return OVERDRAWING_MODE_PREFIXES[vim.api.nvim_get_mode().mode:sub(1, 1)]
    == true
end

---@return table<string, boolean>
local function collect_visible_keys()
  ---@type table<string, boolean>
  local keys = {}
  for _, placement in ipairs(screen_image_geometry.collect()) do
    if not placement.strip then keys[placement_key(placement)] = true end
  end
  return keys
end

local function tick()
  local now = vim.uv.now()
  ---@type table<integer, boolean>
  local is_due_by_image_id = {}
  local has_running = false
  local has_due = false
  for _, placement in ipairs(playing_placements) do
    local animation = animations_by_image_id[placement.image_id]
    if animation and not is_finished(animation) then
      has_running = true
      if is_due_by_image_id[placement.image_id] == nil then
        is_due_by_image_id[placement.image_id] = now >= animation.due_ms
          and not is_waiting_for_frames(animation)
      end
      has_due = has_due or is_due_by_image_id[placement.image_id]
    end
  end
  if not has_running then
    stop_timer()
    return
  end
  if not has_due or is_screen_overdrawn() then return end
  for image_id, is_due in pairs(is_due_by_image_id) do
    local animation = animations_by_image_id[image_id]
    if is_due then
      animation.index = animation.index % #animation.frames + 1
      animation.due_ms = now + animation.delays_ms[animation.index]
      show_frame(image_id, animation.frames[animation.index])
    end
  end
  local visible_keys = collect_visible_keys()
  ---@type ScreenImagePlacementProps[]
  local due_placements = {}
  for _, placement in ipairs(playing_placements) do
    if
      is_due_by_image_id[placement.image_id]
      and visible_keys[placement_key(placement)]
    then
      due_placements[#due_placements + 1] = placement
    end
  end
  if #due_placements > 0 then
    vim.api.nvim_ui_send(positioned_image_painter.build_output(due_placements))
  end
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
---@param is_complete boolean
function animation_player.register(
  image_id,
  frames,
  delays_ms,
  loop,
  is_complete
)
  if #frames < 2 and is_complete then return end
  local delays = clamp_delays(delays_ms)
  animations_by_image_id[image_id] = {
    frames = vim.list_slice(frames),
    delays_ms = delays,
    loop = loop,
    index = 1,
    due_ms = vim.uv.now() + delays[1],
    is_complete = is_complete,
  }
  show_frame(image_id, frames[1])
  positioned_image_painter.request_repaint()
end

---@param image_id integer
---@param frames string[]
---@param delays_ms integer[]
---@param is_complete boolean
function animation_player.append(image_id, frames, delays_ms, is_complete)
  local animation = animations_by_image_id[image_id]
  if not animation then return end
  vim.list_extend(animation.frames, frames)
  vim.list_extend(animation.delays_ms, clamp_delays(delays_ms))
  animation.is_complete = is_complete
end

---@param image_id integer
function animation_player.stop(image_id)
  local animation = animations_by_image_id[image_id]
  if not animation then return end
  animations_by_image_id[image_id] = nil
  show_frame(image_id, animation.frames[1])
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
