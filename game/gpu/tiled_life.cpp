#include "gpu/tiled_life.h"

#include <cmath>
#include <vector>

#include "gpu/shader_recipes.h"
#include "grassland/util/log.h"

namespace life_demo {
using namespace grassland::rhi;

namespace {
const std::vector<uint32_t> &LookupWords() {
  static const auto words = [] {
    std::vector<uint32_t> table(65536 / 8);
    for (uint32_t pattern = 0; pattern < 65536; ++pattern) {
      uint32_t result = 0;
      for (uint32_t y = 1; y <= 2; ++y)
        for (uint32_t x = 1; x <= 2; ++x) {
          uint32_t sum = 0;
          for (uint32_t row = y - 1; row <= y + 1; ++row)
            for (uint32_t col = x - 1; col <= x + 1; ++col)
              sum += (pattern >> (row * 4 + col)) & 1;
          const bool old = (pattern >> (y * 4 + x)) & 1;
          result |= uint32_t(sum == 3 || (old && sum == 4)) << ((y - 1) * 2 + x - 1);
        }
      table[pattern / 8] |= result << ((pattern % 8) * 4);
    }
    return table;
  }();
  return words;
}
}  // namespace

bool TiledLife::Initialize(IDevice *device,
                           const std::string &shader_source,
                           uint32_t tiles_per_axis,
                           uint32_t compute_tile_size,
                           UpdateMethod method,
                           bool sparse_updates,
                           bool allow_subgroup_vote) {
  if (!device || !tiles_per_axis || tiles_per_axis > kTilesPerAxis || (tiles_per_axis & (tiles_per_axis - 1)))
    return false;
  if (compute_tile_size < 32 || compute_tile_size > 256 || (compute_tile_size & (compute_tile_size - 1)))
    return false;
  if (method != UpdateMethod::BitPlanes && method != UpdateMethod::Lookup2x2)
    return false;
  device_ = ObjPtr<IDevice>::Retain(device);
  temporal_ = device->CreateBuffer({32});
  temporal_cells_ = temporal_samples_ = 0;
  lookup_.Release();
  lookup_uploaded_ = false;
  last_periodic_ = true;
  generation_ = 0;
  sparse_updates_ = sparse_updates;
  if (method == UpdateMethod::Lookup2x2) {
    lookup_ = device->CreateBuffer({32768});
    if (!lookup_)
      return false;
  }
  tile_count_ = tiles_per_axis * tiles_per_axis;
  compute_axis_ = tiles_per_axis * 256 / compute_tile_size;
  compute_count_ = compute_axis_ * compute_axis_;
  halo_groups_ = (compute_count_ * (compute_tile_size / 8) + 127) / 128;
  activity_ = device->CreateBuffer({uint64_t(compute_count_) * 12});
  tile_levels_ = world_levels_ = 0;
  for (uint32_t side = compute_tile_size; side > 1; side >>= 1)
    ++tile_levels_;
  for (uint32_t side = tiles_per_axis * 256; side > 1; side >>= 1)
    ++world_levels_;
  uint64_t local_words = 0;
  for (uint32_t level = 1; level <= tile_levels_; ++level) {
    const uint32_t side = compute_tile_size >> level;
    const uint32_t bits = level == 1 ? 4 : level <= 3 ? 8 : level <= 7 ? 16 : 32;
    local_words += (side * side * bits + 31) / 32;
  }
  uint64_t mip_words = local_words * compute_count_;
  for (uint32_t level = tile_levels_ + 1; level <= world_levels_; ++level) {
    const uint32_t side = (tiles_per_axis * 256) >> level;
    mip_words += side * side;
  }
  view_offset_ = uint32_t(mip_words);
  mipmaps_ = device->CreateBuffer({(mip_words + 1 + kMaxViewGroups + 5) * 4});
  mips_invalid_ = true;
  mips_current_ = false;
  view_current_ = false;
  contrast_initialized_ = false;
  contrast_remaining_ = 0;
  batch_ = device->CreateBuffer({256});
  cells_ = device->CreateBuffer({uint64_t(WordCount()) * 4});
  halos_ = device->CreateBuffer({uint64_t(compute_count_) * (4 * (compute_tile_size / 32) + 1) * 4});
  auto layout = shaders::TiledLayout(bool(lookup_));
  bindings_ = device->CreateBindingGroup(layout.groups[0]);
  if (!cells_ || !halos_ || !batch_ || !activity_ || !mipmaps_ || !bindings_) {
    grassland::LogError("Allocate tiled GPU resources failed");
    return false;
  }
  IBuffer *buffers[] = {cells_.Get(), halos_.Get(), batch_.Get(), activity_.Get(), lookup_.Get()};
  for (uint32_t i = 0; i < (lookup_ ? 5u : 4u); ++i)
    if (!bindings_->BindResource(i, buffers[i])) {
      grassland::LogError("Bind tiled resource {} failed", i);
      return false;
    }
  if (!temporal_ || !bindings_->BindResource(6, temporal_.Get()) || !bindings_->BindResource(5, mipmaps_.Get()))
    return false;
  for (uint32_t i = 0; i < programs_.size(); ++i) {
    ObjPtr<IShader> shader = device->CreateShaderFromSource(
        shader_source, shaders::TiledEntry(i, bool(lookup_)), SHADER_STAGE_COMPUTE, {},
        shaders::TiledDefines(local_words, tile_levels_, world_levels_,
                              allow_subgroup_vote && device->SupportComputeSubgroupVote(), sparse_updates,
                              bool(lookup_), compute_axis_, tiles_per_axis, compute_tile_size));
    if (!shader) {
      grassland::LogError("Create tiled shader {} failed", shaders::TiledEntry(i, bool(lookup_)));
      return false;
    }
    programs_[i] = device->CreateComputeProgram({shader.Get(), layout});
    if (!programs_[i]) {
      grassland::LogError("Create tiled compute pipeline {} failed", shaders::TiledEntry(i, bool(lookup_)));
      return false;
    }
  }
  return true;
}

uint32_t TiledLife::NextGeneration() {
  // Zero is reserved for cleared/uploaded metadata. A stamp collision after
  // wrap only causes a conservative extra update; it cannot hide a change.
  mips_current_ = false;
  view_current_ = false;
  if (++generation_ == 0) {
    ++generation_;
    mips_invalid_ = true;
  }
  return generation_;
}

bool TiledLife::Dispatch(ICommandContext *commands, uint32_t phase, uint32_t count) {
  if (!commands || !programs_[phase])
    return false;
  if (!commands->CmdBindComputeProgram(programs_[phase].Get())) {
    grassland::LogError("Bind tiled pipeline {} failed", phase);
    return false;
  }
  if (!commands->CmdBindGroup(0, bindings_.Get())) {
    grassland::LogError("Bind tiled resources {} failed", phase);
    return false;
  }
  if (!(phase >= 5   ? commands->CmdDispatch(count, 1, 1)
        : phase == 1 ? commands->CmdDispatch(halo_groups_, 1, 1)
                     : commands->CmdDispatch(count == compute_count_ ? compute_axis_ : count,
                                             count == compute_count_ ? compute_axis_ : 1, 1))) {
    grassland::LogError("Dispatch tiled phase {} failed", phase);
    return false;
  }
  return true;
}

bool TiledLife::Upload(ICommandContext *commands, const std::vector<uint32_t> &packed) {
  if (!commands || !cells_ || packed.size() != WordCount()) {
    grassland::LogError("Invalid upload {} expected {}", packed.size(), WordCount());
    return false;
  }
  if (!commands->CmdUploadBuffer(cells_.Get(), 0, packed.data(), packed.size() * sizeof(uint32_t))) {
    grassland::LogError("Upload tiled grid failed");
    return false;
  }
  mips_invalid_ = true;
  const std::array<uint32_t, 5> batch{2, 0, 0, 0, NextGeneration()};
  return commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) &&
         Dispatch(commands, 1, compute_count_);
}

bool TiledLife::BeginTemporalFrame(ICommandContext *commands, glm::uvec4 region) {
  const uint32_t side = uint32_t(std::sqrt(tile_count_)) * kTileSize;
  if (!commands || region.x > side || region.y > side || region.z > side - region.x || region.w > side - region.y)
    return false;
  temporal_cells_ = region.z * region.w;
  temporal_samples_ = 0;
  const uint64_t bytes = 32 + uint64_t(temporal_cells_) * 4;
  if (temporal_->GetDesc().size < bytes) {
    temporal_ = device_->CreateBuffer({bytes});
    if (!temporal_ || !bindings_->BindResource(6, temporal_.Get()))
      return false;
  }
  const std::array<uint32_t, 8> header{region.x, region.y, region.z, region.w, 0, 0, 0, 0};
  return commands->CmdUploadBuffer(temporal_.Get(), 0, header.data(), sizeof(header));
}

bool TiledLife::Step(ICommandContext *commands, bool periodic) {
  if (!commands)
    return false;
  if (lookup_ && !lookup_uploaded_) {
    const auto &table = LookupWords();
    if (!commands->CmdUploadBuffer(lookup_.Get(), 0, table.data(), table.size() * sizeof(uint32_t)))
      return false;
    lookup_uploaded_ = true;
  }
  const std::array<uint32_t, 5> batch{periodic != last_periodic_ ? 1u : 0u, 0, 0, periodic ? 1u : 0u, NextGeneration()};
  last_periodic_ = periodic;
  // The RHI storage dependency makes all main writes visible before pulling
  // the new borders into each tile's input halo. No CPU wait or global interior scratch buffer is needed.
  if (!commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) ||
      !Dispatch(commands, 0, compute_count_) || !Dispatch(commands, 1, compute_count_))
    return false;
  if (!temporal_cells_)
    return true;
  ++temporal_samples_;
  return commands->CmdUploadBuffer(batch_.Get(), 20, &temporal_samples_, sizeof(temporal_samples_)) &&
         Dispatch(commands, 9, (temporal_cells_ + 255) / 256);
}

bool TiledLife::Toggle(ICommandContext *commands, uint32_t x, uint32_t y) {
  const std::array<uint32_t, 5> batch{8, x, y, 0, NextGeneration()};
  return commands && commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) &&
         Dispatch(commands, 2, 1) && Dispatch(commands, 1, compute_count_);
}

bool TiledLife::Fill(ICommandContext *commands, bool random, uint32_t seed) {
  mips_invalid_ = true;
  const std::array<uint32_t, 5> batch{random ? 2u : 4u, seed, 0, random ? 1u : 0u, NextGeneration()};
  return commands && commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) &&
         Dispatch(commands, 3, compute_count_) && Dispatch(commands, 1, compute_count_);
}

bool TiledLife::UpdateMipmaps(ICommandContext *commands) {
  if (!commands)
    return false;
  if (mips_current_)
    return true;
  std::array<uint32_t, 5> batch{mips_invalid_ || !sparse_updates_ ? 1u : 0u, 0, 0, 0, 0};
  if (!commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) ||
      !Dispatch(commands, 4, compute_count_))
    return false;
  for (uint32_t level = tile_levels_ + 1; level <= world_levels_; ++level) {
    batch[1] = level;
    const uint32_t side = (1u << world_levels_) >> level;
    if (!commands->CmdUploadBuffer(batch_.Get(), 0, batch.data(), sizeof(batch)) ||
        !Dispatch(commands, 5, (side * side + 127) / 128))
      return false;
  }
  mips_invalid_ = false;
  mips_current_ = true;
  return true;
}

bool TiledLife::UpdateViewContrast(ICommandContext *commands,
                                   glm::vec2 origin,
                                   float pitch,
                                   glm::uvec4 region,
                                   float elapsed) {
  if (!commands || !std::isfinite(origin.x) || !std::isfinite(origin.y) || !std::isfinite(pitch) || pitch <= 0 ||
      !std::isfinite(elapsed) || elapsed < 0 || !region.z || !region.w ||
      uint64_t(region.z) * region.w > uint64_t(kMaxViewGroups) * 256)
    return false;
  const glm::vec3 view{origin, pitch};
  const bool changed = !view_current_ || view != last_view_ || region != last_region_;
  if (!changed && !ContrastAnimating())
    return true;
  if (pitch < 1.0f && !UpdateMipmaps(commands))
    return false;

  struct ViewBatch {
    uint32_t padding[8]{};
    float origin_x, origin_y, pitch;
    uint32_t width, x, y, height, groups;
    float elapsed;
    uint32_t initialize, reserved[2]{};
  } batch{};

  static_assert(sizeof(ViewBatch) == 80);
  batch.origin_x = origin.x;
  batch.origin_y = origin.y;
  batch.pitch = pitch;
  batch.width = region.z;
  batch.x = region.x;
  batch.y = region.y;
  batch.height = region.w;
  batch.groups = (region.z * region.w + 255) / 256;
  // Limit a resume after suspension to one animation frame, not a sudden jump.
  batch.elapsed = std::min(elapsed, 0.1f);
  batch.initialize = !contrast_initialized_;
  if (!commands->CmdUploadBuffer(batch_.Get(), 0, &batch, sizeof(batch)) ||
      (changed && (!Dispatch(commands, 6, batch.groups) || !Dispatch(commands, 7, 1))) || !Dispatch(commands, 8, 1))
    return false;
  contrast_initialized_ = true;
  // At tau=0.12s, the normalized step residual after 2s is below 1e-5.
  // Keep idle/paused views rendering until then.
  contrast_remaining_ = changed ? 2.0f : std::max(0.0f, contrast_remaining_ - batch.elapsed);
  last_view_ = view;
  last_region_ = region;
  view_current_ = true;
  return true;
}

}  // namespace life_demo
