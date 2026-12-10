// The world stays bit-packed in fixed 256x256 storage pages. Compute tiles
// may be smaller, without changing rendering or the sparse save format.
#ifndef TILES_AXIS
#define TILES_AXIS 64
#endif
#ifndef STORAGE_TILES_AXIS
#define STORAGE_TILES_AXIS 64
#endif
#ifndef TILE_SIZE
#define TILE_SIZE 256
#endif
#define WORDS_PER_ROW (TILE_SIZE / 32)
#define WORDS_PER_TILE (TILE_SIZE * TILE_SIZE / 32)
#define HALO_WORDS (4 * WORDS_PER_ROW + 1)
#ifndef GROUP_THREADS
#define GROUP_THREADS 256
#endif
struct Batch {
  uint flags;
  uint x;
  uint y;
  uint value;
  uint generation;
  uint pad0, pad1, pad2;
  float2 view_origin;
  float view_pitch;
  uint view_width;
  uint view_x, view_y, view_height, view_groups;
  float view_elapsed;
  uint view_initialize;
  uint2 view_reserved;
};

RHI_UNIFORM(0, 2, Batch, batch);
RHI_RW_BYTE_ADDRESS_BUFFER(0, 0, cells);
RHI_RW_BYTE_ADDRESS_BUFFER(0, 1, halos);
RHI_RW_BYTE_ADDRESS_BUFFER(0, 3, activity);
RHI_RW_BYTE_ADDRESS_BUFFER(0, 5, mipmaps);
RHI_RW_BYTE_ADDRESS_BUFFER(0, 6, temporal);
#if USE_LOOKUP
RHI_BYTE_ADDRESS_BUFFER(0, 4, lookup_table);
#endif

uint Tile(uint x, uint y) {
  return (y & (TILES_AXIS - 1)) * TILES_AXIS + (x & (TILES_AXIS - 1));
}

uint Address(uint tile, uint x, uint y) {
  uint wx = (tile % TILES_AXIS) * TILE_SIZE + x * 32;
  uint wy = (tile / TILES_AXIS) * TILE_SIZE + y;
  uint page = (wy / 256) * STORAGE_TILES_AXIS + wx / 256;
  return (page * 2048 + (wy & 255) * 8 + (wx & 255) / 32) * 4;
}

uint Load(uint tile, uint x, uint y) {
  return cells.Load(Address(tile, x, y));
}

// Each tile owns a last-change generation stamp and an active word.
// Step writes only the stamp;
// RefreshHalo reads changed and writes active after the global RHI dependency.
uint Changed(uint tile) {
#if USE_SPARSE
  if ((batch.flags & 2) == 0)
    return activity.Load(tile * 12) == batch.generation;
#endif
  return 1;
}

bool StartTile(uint tile) {
#if USE_SPARSE
  if ((batch.flags & 1) == 0 && activity.Load(tile * 12 + 4) == 0) {
    return false;
  }
#endif
  return true;
}

groupshared uint tile_changed[((GROUP_THREADS + 31) / 32)];

void FinishTile(uint tile, uint lane, uint changed) {
#if USE_SPARSE
#if USE_SUBGROUP_VOTE
  bool any_changed = WaveActiveAnyTrue(changed != 0);
  // Keep the collective first: short-circuiting on the first lane would
  // execute the vote with only that lane active after SPIR-V/MSL lowering.
  if (any_changed && WaveIsFirstLane()) {
    uint previous;
    activity.InterlockedExchange(tile * 12, batch.generation, previous);
  }
#else
  if (changed != 0)
    InterlockedOr(tile_changed[lane / 32], 1);
  GroupMemoryBarrierWithGroupSync();
  if (lane == 0) {
    uint combined = 0;
    for (uint i = 0; i < ((GROUP_THREADS + 31) / 32); ++i)
      combined |= tile_changed[i];
    if (combined != 0)
      activity.Store(tile * 12, batch.generation);
  }
#endif
#endif
}

// After the whole generation finishes, each tile pulls its own input halo
// from neighboring main tiles. Update kernels read only their own halo record.
[numthreads(128, 1, 1)] void RefreshHalo(uint3 thread
                                         : SV_DispatchThreadID) {
  uint tile = thread.x / (4 * WORDS_PER_ROW);
  uint lane = thread.x % (4 * WORDS_PER_ROW);
  if (tile >= TILES_AXIS * TILES_AXIS)
    return;
#if USE_SPARSE
  if ((batch.flags & 4) != 0) {
    halos.Store((tile * HALO_WORDS + lane) * 4, 0u);
    if (lane == 0) {
      halos.Store((tile * HALO_WORDS + HALO_WORDS - 1) * 4, 0u);
      activity.Store(tile * 12, 0u);
      activity.Store(tile * 12 + 4, 0u);
    }
    return;
  }
#endif
  uint2 owner = uint2(tile % TILES_AXIS, tile / TILES_AXIS);
  if (lane == 0) {
#if USE_SPARSE
    uint active = 0;
    if ((batch.flags & 2) != 0) {
      activity.Store(tile * 12, 0u);
      active = 1;
    } else {
      for (int dy = -1; dy <= 1; ++dy)
        for (int dx = -1; dx <= 1; ++dx)
          active |= Changed(Tile(owner.x + dx, owner.y + dy));
    }
    if ((batch.flags & 8) != 0)
      active |= activity.Load(tile * 12 + 4);
    activity.Store(tile * 12 + 4, active);
#endif
  }
  uint value = 0, neighbor;
  if (lane < WORDS_PER_ROW) {
    neighbor = Tile(owner.x, owner.y - 1);
    if (Changed(neighbor)) {
      value = Load(neighbor, lane, TILE_SIZE - 1);
      halos.Store((tile * HALO_WORDS + lane) * 4, value);
    }
  } else if (lane < 2 * WORDS_PER_ROW) {
    neighbor = Tile(owner.x, owner.y + 1);
    if (Changed(neighbor)) {
      value = Load(neighbor, lane - WORDS_PER_ROW, 0);
      halos.Store((tile * HALO_WORDS + lane) * 4, value);
    }
  } else {
    uint side = lane >= 3 * WORDS_PER_ROW ? 0 : WORDS_PER_ROW - 1;
    uint shift = lane >= 3 * WORDS_PER_ROW ? 0 : 31;
    neighbor = Tile(owner.x + (lane >= 3 * WORDS_PER_ROW ? 1 : -1), owner.y);
    if (Changed(neighbor)) {
      for (uint i = 0; i < 32; ++i)
        value |= ((Load(neighbor, side, (lane % WORDS_PER_ROW) * 32 + i) >> shift) & 1) << i;
      halos.Store((tile * HALO_WORDS + lane) * 4, value);
    }
  }
  if (lane == 0 && (Changed(Tile(owner.x - 1, owner.y - 1)) | Changed(Tile(owner.x + 1, owner.y - 1)) |
                    Changed(Tile(owner.x - 1, owner.y + 1)) | Changed(Tile(owner.x + 1, owner.y + 1)))) {
    // Keep corner addresses in world coordinates. The equivalent neighbor-tile
    // addressing path misreads right corners on Maleoon 920 for 64x64 tiles.
    uint corners = 0;
    for (uint corner = 0; corner < 4; ++corner) {
      uint right = corner & 1;
      uint bottom = corner >> 1;
      uint x = (owner.x * TILE_SIZE + (right != 0 ? TILE_SIZE : -1)) & (TILES_AXIS * TILE_SIZE - 1);
      uint y = (owner.y * TILE_SIZE + (bottom != 0 ? TILE_SIZE : -1)) & (TILES_AXIS * TILE_SIZE - 1);
      uint page = (y / 256) * STORAGE_TILES_AXIS + x / 256;
      uint address = (page * 2048 + (y & 255) * 8 + (x & 255) / 32) * 4;
      corners |= ((cells.Load(address) >> (x & 31)) & 1) << corner;
    }
    halos.Store((tile * HALO_WORDS + HALO_WORDS - 1) * 4, corners);
  }
}

uint Halo(uint tile, uint index) {
  return halos.Load((tile * HALO_WORDS + index) * 4);
}

uint EdgeCell(uint2 tile, int x, int y) {
  int dx = x < 0 ? -1 : (x >= TILE_SIZE ? 1 : 0);
  int dy = y < 0 ? -1 : (y >= TILE_SIZE ? 1 : 0);
  if (batch.value == 0 && (int(tile.x) + dx < 0 || int(tile.y) + dy < 0 || int(tile.x) + dx >= TILES_AXIS ||
                           int(tile.y) + dy >= TILES_AXIS))
    return 0;
  uint owner = Tile(tile.x, tile.y);
  if (dx == 0)
    return (Halo(owner, (dy < 0 ? 0 : WORDS_PER_ROW) + (uint(x) >> 5)) >> (uint(x) & 31)) & 1;
  if (dy == 0)
    return (Halo(owner, (dx < 0 ? 2 * WORDS_PER_ROW : 3 * WORDS_PER_ROW) + (uint(y) >> 5)) >> (uint(y) & 31)) & 1;
  uint corner = (dy < 0 ? 0 : 2) + (dx < 0 ? 0 : 1);
  return (Halo(owner, HALO_WORDS - 1) >> corner) & 1;
}

// Bit planes decode each tile into old states and two horizontal-count bits.
// A uint holds the same bit for 32 cells, so the vertical scan updates all
// 32 cells together without expanding and repacking eight-cell nibbles.
// Three bits per cell use 24 KiB for 256x256 or 1.5 KiB for 64x64.
groupshared uint old_states[WORDS_PER_TILE];
groupshared uint horizontal_low[WORDS_PER_TILE];
groupshared uint horizontal_high[WORDS_PER_TILE];

uint2 HorizontalBits(uint center, uint left, uint right) {
  return uint2(center ^ left ^ right, (center & left) | (right & (center | left)));
}

uint2 HorizontalAt(uint index) {
  return uint2(horizontal_low[index], horizontal_high[index]);
}

uint NextWord(uint2 a, uint2 b, uint2 c, uint old) {
  uint ones = a.x ^ b.x ^ c.x;
  uint carry = (a.x & b.x) | (c.x & (a.x | b.x));
  uint twos = a.y ^ b.y ^ c.y;
  uint fours = ((a.y & b.y) | (c.y & (a.y | b.y))) ^ (twos & carry);
  twos ^= carry;
  // Inclusive sums 8 and 9 alias 0 and 1 in these three planes. All four
  // totals imply death, so the unused eight's bit cannot affect the rule.
  return (ones & twos & ~fours) | (~(ones | twos) & fours & old);
}

// Read a whole old top/bottom border word once, before expanding its cells.
uint HaloRowWord(uint2 tile, uint word, int y) {
  if (batch.value == 0 && ((y < 0 && tile.y == 0) || (y >= TILE_SIZE && tile.y + 1 == TILES_AXIS)))
    return 0;
  return Halo(Tile(tile.x, tile.y), (y < 0 ? 0 : WORDS_PER_ROW) + word);
}

[numthreads(GROUP_THREADS, 1, 1)] void Step(uint3 group
                                            : SV_GroupID, uint lane
                                            : SV_GroupIndex) {
  uint tile_index = group.y * TILES_AXIS + group.x;
  if (!StartTile(tile_index))
    return;
#if USE_SPARSE && !USE_SUBGROUP_VOTE
  if (lane < ((GROUP_THREADS + 31) / 32))
    tile_changed[lane] = 0;
#endif
  uint changed = 0;
  uint2 tile = uint2(group.x, group.y);
  // Fuse decoding with the horizontal scan. All main reads complete at the
  // barrier before any thread writes a new generation into this tile.
  for (uint i = lane; i < WORDS_PER_TILE; i += GROUP_THREADS) {
    uint xword = i % WORDS_PER_ROW, y = i / WORDS_PER_ROW;
    uint bits = Load(tile_index, xword, y);
    uint left = xword > 0 ? Load(tile_index, xword - 1, y) >> 31 : EdgeCell(tile, -1, int(y));
    uint right = xword + 1 < WORDS_PER_ROW ? Load(tile_index, xword + 1, y) & 1 : EdgeCell(tile, TILE_SIZE, int(y));
    uint shiftedLeft = (bits << 1) | left;
    uint shiftedRight = (bits >> 1) | (right << 31);
    uint2 count = HorizontalBits(bits, shiftedLeft, shiftedRight);
    old_states[i] = bits;
    horizontal_low[i] = count.x;
    horizontal_high[i] = count.y;
  }
  GroupMemoryBarrierWithGroupSync();
  // Interior rows have no halo branches. Reuse the center read for state
  // and count instead of routing every packet through the generic accessor.
  for (uint index = lane + WORDS_PER_ROW; index < WORDS_PER_TILE - WORDS_PER_ROW; index += GROUP_THREADS) {
    uint result = NextWord(HorizontalAt(index - WORDS_PER_ROW), HorizontalAt(index),
                           HorizontalAt(index + WORDS_PER_ROW), old_states[index]);
    changed |= result ^ old_states[index];
    cells.Store(Address(tile_index, index % WORDS_PER_ROW, index / WORDS_PER_ROW), result);
  }
  // Only the two boundary rows consult old neighboring halos.
  if (lane < 2 * WORDS_PER_ROW) {
    uint word = lane % WORDS_PER_ROW;
    int y = lane < WORDS_PER_ROW ? 0 : TILE_SIZE - 1;
    int outerY = lane < WORDS_PER_ROW ? -1 : TILE_SIZE;
    uint innerY = lane < WORDS_PER_ROW ? 1 : TILE_SIZE - 2;
    uint index = uint(y) * WORDS_PER_ROW + word;
    uint bits = HaloRowWord(tile, word, outerY);
    uint left = word > 0 ? HaloRowWord(tile, word - 1, outerY) >> 31 : EdgeCell(tile, -1, outerY);
    uint right = word + 1 < WORDS_PER_ROW ? HaloRowWord(tile, word + 1, outerY) & 1 : EdgeCell(tile, TILE_SIZE, outerY);
    uint shiftedLeft = (bits << 1) | left;
    uint shiftedRight = (bits >> 1) | (right << 31);
    uint result = NextWord(HorizontalBits(bits, shiftedLeft, shiftedRight), HorizontalAt(index),
                           HorizontalAt(innerY * WORDS_PER_ROW + word), old_states[index]);
    changed |= result ^ old_states[index];
    cells.Store(Address(tile_index, word, uint(y)), result);
  }
  FinishTile(tile_index, lane, changed);
}
#if USE_LOOKUP
// Old words needed by the 4x4 window: cached interior or this tile's halo.
uint LookupRowWord(uint2 tile, int word, int y) {
  if (word < 0)
    return EdgeCell(tile, -1, y) << 31;
  if (word >= WORDS_PER_ROW)
    return EdgeCell(tile, TILE_SIZE, y);
  if (y < 0 || y >= TILE_SIZE)
    return HaloRowWord(tile, uint(word), y);
  return old_states[uint(y) * WORDS_PER_ROW + uint(word)];
}

uint WindowNibble(uint row, uint left, uint right, uint pair) {
  if (pair == 0)
    return ((row << 1) | (left >> 31)) & 15;
  if (pair == 15)
    return ((row >> 29) | (right << 3)) & 15;
  return (row >> (pair * 2 - 1)) & 15;
}

[numthreads(GROUP_THREADS, 1, 1)] void StepLookup(uint3 group
                                                  : SV_GroupID, uint lane
                                                  : SV_GroupIndex) {
  uint tile_index = group.y * TILES_AXIS + group.x;
  if (!StartTile(tile_index))
    return;
#if USE_SPARSE && !USE_SUBGROUP_VOTE
  if (lane < ((GROUP_THREADS + 31) / 32))
    tile_changed[lane] = 0;
#endif
  uint changed = 0;
  uint2 tile = uint2(group.x, group.y);
  for (uint i = lane; i < WORDS_PER_TILE; i += GROUP_THREADS)
    old_states[i] = Load(tile_index, i % WORDS_PER_ROW, i / WORDS_PER_ROW);
  GroupMemoryBarrierWithGroupSync();
  for (uint index = lane; index < WORDS_PER_TILE / 2; index += GROUP_THREADS) {
    int word = int(index % WORDS_PER_ROW), y = int(index / WORDS_PER_ROW) * 2;
    uint4 rows = uint4(LookupRowWord(tile, word, y - 1), LookupRowWord(tile, word, y), LookupRowWord(tile, word, y + 1),
                       LookupRowWord(tile, word, y + 2));
    uint4 left = uint4(LookupRowWord(tile, word - 1, y - 1), LookupRowWord(tile, word - 1, y),
                       LookupRowWord(tile, word - 1, y + 1), LookupRowWord(tile, word - 1, y + 2));
    uint4 right = uint4(LookupRowWord(tile, word + 1, y - 1), LookupRowWord(tile, word + 1, y),
                        LookupRowWord(tile, word + 1, y + 1), LookupRowWord(tile, word + 1, y + 2));
    uint upper = 0, lower = 0;
    for (uint pair = 0; pair < 16; ++pair) {
      uint key = WindowNibble(rows.x, left.x, right.x, pair) | (WindowNibble(rows.y, left.y, right.y, pair) << 4) |
                 (WindowNibble(rows.z, left.z, right.z, pair) << 8) |
                 (WindowNibble(rows.w, left.w, right.w, pair) << 12);
      uint value = (lookup_table.Load((key >> 3) * 4) >> ((key & 7) * 4)) & 15;
      upper |= (value & 3) << (pair * 2);
      lower |= (value >> 2) << (pair * 2);
    }
    changed |= upper ^ old_states[uint(y) * WORDS_PER_ROW + uint(word)];
    changed |= lower ^ old_states[(uint(y) + 1) * WORDS_PER_ROW + uint(word)];
    cells.Store(Address(tile_index, uint(word), uint(y)), upper);
    cells.Store(Address(tile_index, uint(word), uint(y + 1)), lower);
  }
  FinishTile(tile_index, lane, changed);
}
#endif

    [numthreads(1, 1, 1)] void Toggle() {
  uint tile = Tile(batch.x / TILE_SIZE, batch.y / TILE_SIZE);
  uint address = Address(tile, (batch.x % TILE_SIZE) / 32, batch.y % TILE_SIZE);
  cells.Store(address, cells.Load(address) ^ (1u << (batch.x & 31)));
#if USE_SPARSE
  activity.Store(tile * 12, batch.generation);
#endif
}

uint Hash(uint v) {
  v ^= v >> 16;
  v *= 0x7feb352d;
  v ^= v >> 15;
  v *= 0x846ca68b;
  return v ^ (v >> 16);
}

[numthreads(GROUP_THREADS, 1, 1)] void Fill(uint3 group
                                            : SV_GroupID, uint lane
                                            : SV_GroupIndex) {
  for (uint index = lane; index < WORDS_PER_TILE; index += GROUP_THREADS) {
    uint word = (group.y * TILES_AXIS + group.x) * WORDS_PER_TILE + index;
    cells.Store(word * 4, batch.value == 0 ? 0 : Hash(word ^ batch.x));
  }
}

// Exact population mipmaps, packed per compute tile. Small levels use 4/8/16
// bits per count; each tile owns whole words, including its one-cell top level.
uint MipBits(uint level) {
  return level == 1 ? 4 : level <= 3 ? 8 : level <= 7 ? 16 : 32;
}

uint MipLocalOffset(uint level) {
  uint offset = 0;
  if (level > 1)
    offset += (((TILE_SIZE >> 1) * (TILE_SIZE >> 1) * 4) + 31) / 32;
  if (level > 2)
    offset += (((TILE_SIZE >> 2) * (TILE_SIZE >> 2) * 8) + 31) / 32;
  if (level > 3)
    offset += (((TILE_SIZE >> 3) * (TILE_SIZE >> 3) * 8) + 31) / 32;
  if (level > 4)
    offset += (((TILE_SIZE >> 4) * (TILE_SIZE >> 4) * 16) + 31) / 32;
  if (level > 5)
    offset += (((TILE_SIZE >> 5) * (TILE_SIZE >> 5) * 16) + 31) / 32;
  if (level > 6)
    offset += (((TILE_SIZE >> 6) * (TILE_SIZE >> 6) * 16) + 31) / 32;
  if (level > 7)
    offset += (((TILE_SIZE >> 7) * (TILE_SIZE >> 7) * 16) + 31) / 32;
  if (level > 8)
    offset += (((TILE_SIZE >> 8) * (TILE_SIZE >> 8) * 32) + 31) / 32;
  return offset;
}

uint MipStride() {
  return MIP_LOCAL_WORDS;
}

uint MipGlobalOffset(uint level) {
  uint offset = TILES_AXIS * TILES_AXIS * MipStride();
  for (uint l = TILE_LEVELS + 1; l < level; ++l) {
    uint side = (TILES_AXIS * TILE_SIZE) >> l;
    offset += side * side;
  }
  return offset;
}

uint MipLocalLoad(uint tile, uint level, uint2 cell) {
  uint side = TILE_SIZE >> level;
  uint bits = MipBits(level);
  uint index = cell.y * side + cell.x;
  uint value = mipmaps.Load((tile * MipStride() + MipLocalOffset(level) + index / (32 / bits)) * 4);
  return (value >> ((index % (32 / bits)) * bits)) & (0xffffffffu >> (32 - bits));
}

uint MipLoad(uint level, uint2 cell) {
  if (level <= TILE_LEVELS) {
    uint side = TILE_SIZE >> level;
    return MipLocalLoad((cell.y / side) * TILES_AXIS + cell.x / side, level, cell % side);
  }
  uint side = (TILES_AXIS * TILE_SIZE) >> level;
  return mipmaps.Load((MipGlobalOffset(level) + cell.y * side + cell.x) * 4);
}

groupshared uint mip_scratch[MIP_LOCAL_WORDS];

// Spread eight 2-bit pairs into eight 4-bit lanes, then count each pair.
uint PairNibbles(uint value) {
  value &= 0xffffu;
  value = (value | (value << 8)) & 0x00ff00ffu;
  value = (value | (value << 4)) & 0x0f0f0f0fu;
  value = (value | (value << 2)) & 0x33333333u;
  return (value & 0x11111111u) + ((value >> 1) & 0x11111111u);
}

void BuildMipLevel(uint tile, uint lane, uint level) {
  uint side = TILE_SIZE >> level;
  uint bits = MipBits(level);
  uint per_word = 32 / bits;
  uint words = (side * side + per_word - 1) / per_word;
  for (uint word = lane; word < words; word += GROUP_THREADS) {
    uint cell = word * per_word;
    uint x = (cell % side) * 2, y = (cell / side) * 2;
    uint packed;
    if (level == 1) {
      uint upper = Load(tile, x / 32, y) >> (x & 31);
      uint lower = Load(tile, x / 32, y + 1) >> (x & 31);
      packed = PairNibbles(upper) + PairNibbles(lower);
    } else {
      uint previous_bits = MipBits(level - 1);
      uint previous_per_word = 32 / previous_bits;
      uint row_words = (side * 2 + previous_per_word - 1) / previous_per_word;
      uint base = MipLocalOffset(level - 1) + y * row_words + x / previous_per_word;
      uint upper = mip_scratch[base], lower = mip_scratch[base + row_words];
      if (bits == 2 * previous_bits) {
        uint mask = previous_bits == 4 ? 0x0f0f0f0fu : previous_bits == 8 ? 0x00ff00ffu : 0x0000ffffu;
        packed =
            (upper & mask) + ((upper >> previous_bits) & mask) + (lower & mask) + ((lower >> previous_bits) & mask);
      } else if (bits == 8) {
        uint first =
            (upper & 0x00ff00ffu) + ((upper >> 8) & 0x00ff00ffu) + (lower & 0x00ff00ffu) + ((lower >> 8) & 0x00ff00ffu);
        upper = mip_scratch[base + 1];
        lower = mip_scratch[base + row_words + 1];
        uint second =
            (upper & 0x00ff00ffu) + ((upper >> 8) & 0x00ff00ffu) + (lower & 0x00ff00ffu) + ((lower >> 8) & 0x00ff00ffu);
        packed = (first & 255) | ((first >> 8) & 0xff00u) | ((second & 255) << 16) | ((second & 0xff0000u) << 8);
      } else {
        packed = (upper & 65535) + (upper >> 16) + (lower & 65535) + (lower >> 16);
        if (side > 1) {
          upper = mip_scratch[base + 1];
          lower = mip_scratch[base + row_words + 1];
          packed |= ((upper & 65535) + (upper >> 16) + (lower & 65535) + (lower >> 16)) << 16;
        }
      }
    }
    mip_scratch[MipLocalOffset(level) + word] = packed;
  }
  GroupMemoryBarrierWithGroupSync();
}

[numthreads(GROUP_THREADS, 1, 1)] void MipLocal(uint3 group
                                                : SV_GroupID, uint lane
                                                : SV_GroupIndex) {
  uint tile = group.y * TILES_AXIS + group.x;
  uint stamp = activity.Load(tile * 12);
  if (batch.flags == 0 && activity.Load(tile * 12 + 8) == stamp)
    return;
#if TILE_LEVELS >= 1
  BuildMipLevel(tile, lane, 1);
#endif
#if TILE_LEVELS >= 2
  BuildMipLevel(tile, lane, 2);
#endif
#if TILE_LEVELS >= 3
  BuildMipLevel(tile, lane, 3);
#endif
#if TILE_LEVELS >= 4
  BuildMipLevel(tile, lane, 4);
#endif
#if TILE_LEVELS >= 5
  BuildMipLevel(tile, lane, 5);
#endif
#if TILE_LEVELS >= 6
  BuildMipLevel(tile, lane, 6);
#endif
#if TILE_LEVELS >= 7
  BuildMipLevel(tile, lane, 7);
#endif
#if TILE_LEVELS >= 8
  BuildMipLevel(tile, lane, 8);
#endif
  for (uint word = lane; word < MIP_LOCAL_WORDS; word += GROUP_THREADS)
    mipmaps.Store((tile * MIP_LOCAL_WORDS + word) * 4, mip_scratch[word]);
  if (lane == 0)
    activity.Store(tile * 12 + 8, stamp);
}[numthreads(128, 1, 1)] void MipGlobal(uint3 thread
                                        : SV_DispatchThreadID) {
  uint level = batch.x;
  uint side = (TILES_AXIS * TILE_SIZE) >> level;
  if (thread.x >= side * side)
    return;
  uint2 p = uint2(thread.x % side, thread.x / side) * 2;
  uint count = MipLoad(level - 1, p) + MipLoad(level - 1, p + uint2(1, 0)) + MipLoad(level - 1, p + uint2(0, 1)) +
               MipLoad(level - 1, p + 1);
  mipmaps.Store((MipGlobalOffset(level) + thread.x) * 4, count);
}

uint ViewPeakOffset() {
  uint offset = TILES_AXIS * TILES_AXIS * MIP_LOCAL_WORDS;
  for (uint level = TILE_LEVELS + 1; level <= WORLD_LEVELS; ++level) {
    uint side = (TILES_AXIS * TILE_SIZE) >> level;
    offset += side * side;
  }
  return offset;
}

uint ViewMipCount(uint level, int2 position) {
  uint side = (TILES_AXIS * TILE_SIZE) >> level;
  uint2 p = uint2(clamp(position, int2(0), int2(side - 1)));
  if (level == 0) {
    uint page = (p.y / 256) * STORAGE_TILES_AXIS + p.x / 256;
    return (cells.Load((page * 2048 + (p.y & 255) * 8 + (p.x & 255) / 32) * 4) >> (p.x & 31)) & 1;
  }
  return MipLoad(level, p);
}

float ViewMipSample(uint level, float2 grid) {
  float2 p = grid / float(1u << level) - 0.5;
  int2 origin = int2(floor(p));
  float2 f = frac(p);
  float a = lerp(float(ViewMipCount(level, origin)), float(ViewMipCount(level, origin + int2(1, 0))), f.x);
  float b = lerp(float(ViewMipCount(level, origin + int2(0, 1))), float(ViewMipCount(level, origin + 1)), f.x);
  return lerp(a, b, f.y) / float(1u << (level * 2));
}

groupshared uint view_peak[256];

void ReduceViewPeak(uint lane) {
  GroupMemoryBarrierWithGroupSync();
  for (uint stride = 128; stride > 0; stride >>= 1) {
    if (lane < stride)
      view_peak[lane] = max(view_peak[lane], view_peak[lane + stride]);
    GroupMemoryBarrierWithGroupSync();
  }
}

[numthreads(256, 1, 1)] void ViewPeak(uint3 group
                                      : SV_GroupID, uint lane
                                      : SV_GroupIndex) {
  uint index = group.x * 256 + lane;
  float density = 0;
  if (index < batch.view_width * batch.view_height) {
    float2 pixel = float2(batch.view_x + index % batch.view_width, batch.view_y + index / batch.view_width) + 0.5;
    float2 grid = (pixel - batch.view_origin) / batch.view_pitch;
    if (all(grid >= 0) && all(grid < float(TILES_AXIS * TILE_SIZE))) {
      float lod = clamp(log2(1.0 / batch.view_pitch), 0.0, float(WORLD_LEVELS));
      uint level = uint(floor(lod));
      density = ViewMipSample(level, grid);
      if (lod > 0)
        density = lerp(density, ViewMipSample(min(level + 1, uint(WORLD_LEVELS)), grid), frac(lod));
    }
  }
  // Nonnegative IEEE floats preserve ordering as uints; storage is explicitly
  // bit-cast, never accessed through conflicting typed aliases.
  view_peak[lane] = asuint(density);
  ReduceViewPeak(lane);
  if (lane == 0)
    mipmaps.Store((ViewPeakOffset() + 1 + group.x) * 4, view_peak[0]);
}[numthreads(256, 1, 1)] void ViewPeakReduce(uint lane
                                             : SV_GroupIndex) {
  uint largest = 0;
  for (uint index = lane; index < batch.view_groups; index += 256)
    largest = max(largest, mipmaps.Load((ViewPeakOffset() + 1 + index) * 4));
  view_peak[lane] = largest;
  ReduceViewPeak(lane);
  if (lane == 0)
    mipmaps.Store(ViewPeakOffset() * 4, view_peak[0]);
}

// Three cascaded equal-pole filters have a C2 output even when their target
// jumps each generation: z'=w(y-z), z''=w^2(x-2y+z). Target only enters x'.
// Integrate exactly for each frame's constant target, in log-gain space so the
// gain stays positive and sparse/dense scenes adapt on the same time scale.
[numthreads(1, 1, 1)] void ViewGainSmooth() {
  uint offset = (ViewPeakOffset() + 1 + 262144) * 4;
  float peak = asfloat(mipmaps.Load(ViewPeakOffset() * 4));
  float target =
      peak > 0 ? -log2(max(peak, 1e-12)) : (batch.view_initialize != 0 ? 0.0 : asfloat(mipmaps.Load(offset + 16)));
  float3 state;
  if (batch.view_initialize != 0) {
    state = float3(target);
  } else {
    float3 old = float3(asfloat(mipmaps.Load(offset + 4)), asfloat(mipmaps.Load(offset + 8)),
                        asfloat(mipmaps.Load(offset + 12))) -
                 target;
    float t = batch.view_elapsed / 0.12;
    state = target + exp(-t) * float3(old.x, old.y + t * old.x, old.z + t * old.y + 0.5 * t * t * old.x);
  }
  mipmaps.Store(offset, asuint(exp2(state.z)));
  mipmaps.Store(offset + 4, asuint(state.x));
  mipmaps.Store(offset + 8, asuint(state.y));
  mipmaps.Store(offset + 12, asuint(state.z));
  mipmaps.Store(offset + 16, asuint(target));
}

// Sample every completed generation, including unchanged/sleeping tiles.
[numthreads(256, 1, 1)] void TemporalAccumulate(uint3 thread : SV_DispatchThreadID) {
  // Match the scalar view used by Load/Store below (no aliased descriptors).
  uint4 region = uint4(temporal.Load(0), temporal.Load(4), temporal.Load(8), temporal.Load(12));
  uint index = thread.x;
  if (index >= region.z * region.w) return;
  uint2 cell = region.xy + uint2(index % region.z, index / region.z);
  uint page = (cell.y / 256) * STORAGE_TILES_AXIS + cell.x / 256;
  uint address = (page * 2048 + (cell.y & 255) * 8 + (cell.x & 255) / 32) * 4;
  uint alive = (cells.Load(address) >> (cell.x & 31)) & 1;
  uint count = batch.pad0 == 1 ? 0 : temporal.Load(32 + index * 4);
  temporal.Store(32 + index * 4, count + alive);
  if (index == 0) temporal.Store(16, batch.pad0);
}
