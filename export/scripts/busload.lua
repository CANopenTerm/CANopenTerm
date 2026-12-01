--[[ CAN bus load meter and load generator

Author:  Michael Fitzmayer
License: Public domain

A. Measures the current bus load. Each received frame is converted
   into its exact length on the wire (incl. stuff bits, CRC, ACK, EOF
   and intermission), so the result does not rely on a fixed
   "bits per frame" estimate.

B. Optionally adds artificial load with cyclic PDOs (pdo_add) to reach
   a requested total bus load in percent. The generator only uses
   TPDO COB-IDs (0x181 - 0x4FF) that were neither seen on the bus nor
   belong to a node that was seen on the bus. Highest IDs (lowest
   priority) are used first, so the real traffic always wins
   arbitration.

Notes:
  - CAN interfaces usually do not receive their own frames. The live
    view therefore shows the measured foreign load and adds the
    calculated load of the generator.
  - pdo_add() has a resolution of 1 ms; the actual load depends on the
    timer accuracy of the host OS. Cross-check with a bus analyser when
    the exact value matters.

--]]

local MEASURE_WINDOW_S = 2.0   -- Duration of the initial measurement.
local LIVE_WINDOW_S    = 1.0   -- Update interval of the live view.
local MAX_PERIOD_MS    = 100   -- Longest cycle time used by the generator.
local PAYLOAD          = 0xAA55AA55AA55AA55
local PAYLOAD_LENGTH   = 8

local CAN_EFF_FLAG = 0x80000000
local CAN_RTR_FLAG = 0x40000000
local CAN_EFF_MASK = 0x1FFFFFFF

-- Baud rate identifiers, see can_set_baud_rate().
local baud_rates = {
  [1]  = 1000000, [2]  = 800000, [3]  = 500000, [4]  = 250000,
  [5]  = 125000,  [6]  = 100000, [7]  = 95238,  [8]  = 83333,
  [9]  = 50000,   [10] = 47619,  [11] = 33333,  [12] = 20000,
  [13] = 10000,   [14] = 5000
}

-------------------------------------------------------------------------------
-- Frame length calculation
-------------------------------------------------------------------------------

local function crc15(bits, count)
  local crc = 0

  for i = 1, count do
    local crc_next = bits[i] ~ ((crc >> 14) & 1)
    crc = (crc << 1) & 0x7FFF
    if crc_next == 1 then
      crc = crc ~ 0x4599
    end
  end

  return crc
end

-- Returns the number of bits a classic CAN data/remote frame occupies
-- on the bus, including stuff bits and the 3 bit intermission.
-- bytes: table with data bytes, bytes[1] is transmitted first.
local function frame_bits(raw_id, dlc, bytes)
  local bits  = {}
  local n     = 0
  local ext   = (raw_id & CAN_EFF_FLAG) ~= 0 or (raw_id & CAN_EFF_MASK) > 0x7FF
  local rtr   = (raw_id & CAN_RTR_FLAG) ~= 0 and 1 or 0
  local id    = raw_id & CAN_EFF_MASK

  local function push(value, width)
    for i = width - 1, 0, -1 do
      n = n + 1
      bits[n] = (value >> i) & 1
    end
  end

  push(0, 1)                     -- SOF
  if ext then
    push(id >> 18, 11)           -- Base ID
    push(1, 1)                   -- SRR
    push(1, 1)                   -- IDE
    push(id & 0x3FFFF, 18)       -- ID extension
    push(rtr, 1)                 -- RTR
    push(0, 2)                   -- r1, r0
  else
    push(id, 11)                 -- ID
    push(rtr, 1)                 -- RTR
    push(0, 1)                   -- IDE
    push(0, 1)                   -- r0
  end
  push(dlc & 0x0F, 4)            -- DLC

  if rtr == 0 then
    for i = 1, math.min(dlc, 8) do
      push(bytes[i] or 0, 8)
    end
  end

  push(crc15(bits, n), 15)       -- CRC

  -- Stuff bits (SOF up to and including the CRC sequence).
  local stuff = 0
  local run   = 1
  local prev  = bits[1]

  for i = 2, n do
    if bits[i] == prev then
      run = run + 1
      if run == 5 then
        stuff = stuff + 1
        prev  = 1 - prev         -- The stuff bit starts a new run.
        run   = 1
      end
    else
      prev = bits[i]
      run  = 1
    end
  end

  -- CRC delimiter (1) + ACK slot/delimiter (2) + EOF (7) + IFS (3)
  return n + stuff + 13
end

-- can_read() packs data[0] into the least significant byte.
local function rx_bytes(data, length)
  local bytes = {}
  for i = 0, length - 1 do
    bytes[i + 1] = (data >> (8 * i)) & 0xFF
  end
  return bytes
end

-- pdo_add() sends the most significant byte first.
local function tx_bytes(data, length)
  local bytes = {}
  for i = 0, length - 1 do
    bytes[i + 1] = (data >> (8 * (length - 1 - i))) & 0xFF
  end
  return bytes
end

-------------------------------------------------------------------------------
-- Measurement
-------------------------------------------------------------------------------

local function measure(window_s, seen_ids)
  local total_bits = 0
  local frames     = 0
  local start      = os.clock()
  local elapsed    = 0

  repeat
    local id, length, data = can_read()

    if id ~= nil then
      total_bits = total_bits + frame_bits(id, length, rx_bytes(data, length))
      frames     = frames + 1

      if seen_ids ~= nil then
        seen_ids[id & CAN_EFF_MASK] = true
      end
    end

    elapsed = os.clock() - start
  until elapsed >= window_s

  return total_bits / elapsed, frames / elapsed
end

-------------------------------------------------------------------------------
-- Load generator
-------------------------------------------------------------------------------

local function free_generator_ids(seen_ids)
  local busy_nodes = {}
  local ids        = {}

  -- Node-IDs of devices that were active during the measurement.
  for id in pairs(seen_ids) do
    if id <= 0x7FF then
      local node = id & 0x7F
      local func = id & 0x780
      if node ~= 0 and func ~= 0 then
        busy_nodes[node] = true
      end
    end
  end

  for _, base in ipairs({ 0x480, 0x380, 0x280, 0x180 }) do
    for node = 0x7F, 0x01, -1 do
      local id = base + node
      if not busy_nodes[node] and not seen_ids[id] then
        table.insert(ids, id)
      end
    end
  end

  return ids
end

-- Finds a cycle time and a number of PDOs that approximate the
-- requested additional load as closely as possible.
local function plan_generator(needed_bps, ids)
  local bits = {}
  for i, id in ipairs(ids) do
    bits[i] = frame_bits(id, PAYLOAD_LENGTH, tx_bytes(PAYLOAD, PAYLOAD_LENGTH))
  end

  local best = nil

  for period = 1, MAX_PERIOD_MS do
    local sum = 0
    local prev_sum = 0

    for count = 1, #ids do
      prev_sum = sum
      sum      = sum + bits[count] * 1000 / period

      if sum >= needed_bps or count == #ids then
        -- Take whichever count is closer to the target.
        local use_count, use_sum = count, sum
        if count > 1 and (needed_bps - prev_sum) < (sum - needed_bps) then
          use_count, use_sum = count - 1, prev_sum
        end

        local err = math.abs(use_sum - needed_bps)
        if best == nil or err < best.err - 1e-9 then
          best = { period = period, count = use_count, bps = use_sum, err = err }
        end
        break
      end
    end
  end

  return best
end

local active_pdos = {}

local function start_generator(plan, ids)
  for i = 1, plan.count do
    if pdo_add(ids[i], plan.period, PAYLOAD_LENGTH, PAYLOAD) then
      table.insert(active_pdos, ids[i])
    else
      print(string.format("Could not add PDO 0x%03X.", ids[i]))
    end
  end
end

local function stop_generator()
  for _, id in ipairs(active_pdos) do
    pdo_del(id)
  end
  active_pdos = {}
end

-------------------------------------------------------------------------------
-- User interface
-------------------------------------------------------------------------------

local function prompt(text)
  io.write(text)
  io.flush()
  return io.read()
end

print_heading("CAN bus load")

print("Baud rate identifiers:")
for i = 1, 14 do
  print(string.format("  %2d = %7.3f kBit/s", i, baud_rates[i] / 1000))
end

local baud_id = tonumber(prompt("\nCurrent baud rate identifier [4]: ")) or 4
local bitrate = baud_rates[baud_id]

if bitrate == nil then
  print("Invalid baud rate identifier. Exiting.")
  return
end

local target = tonumber(prompt("Target bus load in % (empty = measure only): "))

if target ~= nil and (target <= 0 or target > 100) then
  print("Target must be between 0 and 100 %. Exiting.")
  return
end

-- A. Measure
print(string.format("\nMeasuring for %.1f s ...", MEASURE_WINDOW_S))

can_flush()

local seen_ids = {}
local bus_bps, fps = measure(MEASURE_WINDOW_S, seen_ids)
local load     = 100 * bus_bps / bitrate

print(string.format("Current bus load: %6.2f %%  (%.0f frames/s, %.1f kBit/s)",
  load, fps, bus_bps / 1000))

-- B. Generate
local generator_bps = 0

if target ~= nil then
  local needed_bps = (target - load) / 100 * bitrate

  if needed_bps <= 0 then
    print(string.format("Bus load already at or above %.2f %%, nothing to add.", target))
  else
    local ids  = free_generator_ids(seen_ids)
    local plan = (#ids > 0) and plan_generator(needed_bps, ids) or nil

    if plan == nil then
      print("No free TPDO COB-IDs available. Exiting.")
      return
    end

    generator_bps = plan.bps

    print(string.format(
      "Adding %d PDO(s) every %d ms (COB-ID 0x%03X ... 0x%03X): +%.2f %%",
      plan.count, plan.period, ids[1], ids[plan.count],
      100 * generator_bps / bitrate))

    if load + 100 * generator_bps / bitrate < target - 0.5 then
      print("Warning: not enough free COB-IDs to reach the target.")
    end

    start_generator(plan, ids)
  end
end

-- Live view
print("\nPress any key to stop.\n")
print("")

while false == key_is_hit() do
  local live_bps, live_fps = measure(LIVE_WINDOW_S)
  local live_load = 100 * live_bps / bitrate
  local line

  if #active_pdos > 0 then
    line = string.format(
      "Bus: %6.2f %%  (%5.0f frames/s)   Generator: %6.2f %%   Total: %6.2f %%",
      live_load, live_fps,
      100 * generator_bps / bitrate,
      live_load + 100 * generator_bps / bitrate)
  else
    line = string.format("Bus: %6.2f %%  (%5.0f frames/s)", live_load, live_fps)
  end

  io.write("\27[A\27[2K\r" .. line .. "\n")
  io.flush()
end

stop_generator()
print("\nDone.")
