#include "Host.h"

#include <rapidjson/document.h>
#include <rapidjson/stringbuffer.h>
#include <rapidjson/writer.h>
#include <rawfile/raw_file.h>

#include <cmath>
#include <fstream>
#include <future>

#include "grassland/rhi/backend/backend_shader_cache.h"
#include "grassland/util/sha256.h"

namespace longmarch::harmony {
namespace {
std::string Text(const rapidjson::Value &v, const char *key, const char *fallback = "") {
  return v.IsObject() && v.HasMember(key) && v[key].IsString() ? v[key].GetString() : fallback;
}

double Number(const rapidjson::Value &v, const char *key, double fallback = 0) {
  double result = v.IsObject() && v.HasMember(key) && v[key].IsNumber() ? v[key].GetDouble() : fallback;
  return std::isfinite(result) ? result : fallback;
}

bool Boolean(const rapidjson::Value &v, const char *key, bool fallback = false) {
  return v.IsObject() && v.HasMember(key) && v[key].IsBool() ? v[key].GetBool() : fallback;
}

std::string Raw(NativeResourceManager *manager, const std::string &name) {
  auto *file = OH_ResourceManager_OpenRawFile(manager, name.c_str());
  if (!file)
    throw std::runtime_error("Missing bundled resource " + name);
  std::unique_ptr<RawFile, decltype(&OH_ResourceManager_CloseRawFile)> owner(file, OH_ResourceManager_CloseRawFile);
  const long length = OH_ResourceManager_GetRawFileSize(file);
  if (length < 0 || length > 256 * 1024 * 1024)
    throw std::runtime_error("Invalid resource size " + name);
  std::string data(static_cast<size_t>(length), '\0');
  size_t offset = 0;
  while (offset < data.size()) {
    int count =
        OH_ResourceManager_ReadRawFile(file, data.data() + offset, std::min(size_t(1 << 20), data.size() - offset));
    if (count <= 0)
      throw std::runtime_error("Cannot read bundled resource " + name);
    offset += count;
  }
  return data;
}

std::string Digest(const std::string &data) {
  grassland::SHA256 hash;
  hash.Update(data);
  return hash.Finish();
}
}  // namespace

Host &Host::Get() {
  static Host host;
  return host;
}

Host::Host() {
  thread_ = std::thread([this] { Run(); });
}

Host::~Host() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    quit_ = true;
  }
  changed_.notify_one();
  thread_.join();
}

void Host::Post(std::function<void()> work) {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    commands_.push_back(std::move(work));
  }
  changed_.notify_one();
}

void Host::Initialize(NativeResourceManager *manager, std::string directory) {
  Post([this, manager, directory] {
    std::unique_ptr<NativeResourceManager, decltype(&OH_ResourceManager_ReleaseNativeResourceManager)> owner(
        manager, OH_ResourceManager_ReleaseNativeResourceManager);
    Extract(manager, directory);
  });
}

void Host::Extract(NativeResourceManager *manager, const std::string &directory) {
  if (!manager)
    throw std::runtime_error("Resource manager is unavailable");
  auto manifest = Raw(manager, "Resources/manifest.json");
  rapidjson::Document document;
  document.Parse(manifest.c_str());
  if (document.HasParseError() || !document.IsObject() || !document.HasMember("files") || !document["files"].IsArray())
    throw std::runtime_error("Invalid resource manifest");
  session_path_ = std::filesystem::path(directory) / "LastCanvas.gol";
  auto root = std::filesystem::path(directory) / ("resources-" + Digest(manifest).substr(0, 20));
  if (!std::filesystem::exists(root / ".complete")) {
    for (auto &entry : document["files"].GetArray()) {
      auto path = std::filesystem::path(Text(entry, "path"));
      if (path.empty() || path.is_absolute())
        throw std::runtime_error("Invalid bundled path");
      for (const auto &part : path)
        if (part == "..")
          throw std::runtime_error("Invalid bundled path");
      auto data = Raw(manager, "Resources/" + path.generic_string());
      if (Digest(data) != Text(entry, "sha256"))
        throw std::runtime_error("Resource digest mismatch: " + path.string());
      std::filesystem::create_directories((root / path).parent_path());
      std::ofstream file(root / path, std::ios::binary | std::ios::trunc);
      file.write(data.data(), data.size());
      file.close();
      if (!file)
        throw std::runtime_error("Cannot extract " + path.string());
    }
    std::ofstream complete(root / ".complete");
    complete << Digest(manifest);
    complete.close();
    if (!complete)
      throw std::runtime_error("Cannot finish resource extraction");
  }
  resources_ = root;
  ready_ = true;
  error_.clear();
}

void Host::Command(std::string json) {
  Post([this, json = std::move(json)] { Execute(json); });
}

void Host::Attach(OHNativeWindow *window, uint32_t width, uint32_t height) {
  OH_NativeWindow_NativeObjectReference(window);
  Post([this, window, width, height] {
    surface_.reset();
    if (window_)
      OH_NativeWindow_NativeObjectUnreference(window_);
    window_ = window;
    width_ = width;
    height_ = height;
    Resize();
    dirty_ = true;
  });
}

void Host::Detach() {
  auto done = std::make_shared<std::promise<void>>();
  auto wait = done->get_future();
  Post([this, done] {
    surface_.reset();
    if (window_)
      OH_NativeWindow_NativeObjectUnreference(window_);
    window_ = nullptr;
    done->set_value();
  });
  wait.get();
}

void Host::Checkpoint() {
  if (!game_ || transient_session_ || session_path_.empty())
    return;
  const auto error = game_->SaveSession(session_path_.string());
  if (!error.empty())
    fprintf(stderr, "Canvas checkpoint: %s\n", error.c_str());
}

void Host::Background() {
  auto done = std::make_shared<std::promise<void>>();
  auto wait = done->get_future();
  Post([this, done] {
    try {
      Execute("{\"type\":\"active\",\"value\":false}");
      Checkpoint();
    } catch (const std::exception &error) {
      fprintf(stderr, "Canvas checkpoint: %s\n", error.what());
    }
    done->set_value();
  });
  wait.get();
}

void Host::Stop() {
  Checkpoint();
  surface_.reset();
  game_.reset();
  dirty_ = false;
  frames_ = 0;
  size_axis_ = 0;
  fps_ = 0;
  last_present_ = {};
}

void Host::Resize() {
  if (game_ && width_ && height_) {
    game_->Resize(width_, height_);
    game_->SetBottomControlInset(bottom_inset_);
    game_->SetControlPixelSize(control_pixel_size_);
    game_->SetTabletDevice(tablet_device_);
    game_->SetCaptureCellPixels(capture_cell_pixels_);
    game_->SetCutoutInsets(cutout_insets_.x, cutout_insets_.y, cutout_insets_.z);
  }
}

void Host::Execute(const std::string &json) {
  rapidjson::Document c;
  c.Parse(json.c_str());
  if (c.HasParseError() || !c.IsObject())
    throw std::runtime_error("Invalid native command");
  const auto type = Text(c, "type");
  if (type == "agent") {
    const int request = int(Number(c, "request"));
    const auto reply = game_ ? game_->AgentCommand(Text(c, "payload")) : R"({"ok":false,"error":"canvas_not_ready"})";
    if (reply.find("awaiting_user_confirmation") != std::string::npos) {
      agent_confirmation_id_ = request;
    } else {
      agent_id_ = request;
      agent_reply_ = reply;
    }
    dirty_ = true;
  } else if (type == "agentCancel") {
    if (game_ && agent_confirmation_id_) {
      game_->CompleteConfirmation(false);
      agent_id_ = agent_confirmation_id_;
      agent_confirmation_id_ = 0;
      agent_reply_ = R"({"ok":false,"applied":false,"error":"cancelled"})";
      dirty_ = true;
    }
  } else if (type == "active") {
    active_ = Boolean(c, "value");
    last_present_ = {};
    if (game_) {
      game_->Window()->SendFocus(active_);
      game_->ResetClock();
    }
    dirty_ = true;
  } else if (type == "stop") {
    Stop();
    error_.clear();
  } else if (type == "open") {
    Stop();
    error_.clear();
    if (!ready_)
      throw std::runtime_error("Resources are still being prepared");
    // The app only reads the SPIR-V prepared offline (prepare_resources.py).
    if (!grassland::rhi::backend::ConfigureShaderCache(
            {resources_ / "shaders", true, false, grassland::rhi::backend::ShaderTargetPlatform::OHOS}))
      throw std::runtime_error("Cannot configure shader cache");
    game_ = std::make_unique<DesktopGameSession>(grassland::rhi::BACKEND_API_VULKAN);
    // Agent templates are user-authored; no bundled construction library.
    game_->EnableNativeSizeControls();
    auto patternDirectory = session_path_.parent_path() / "patterns";
    if (Boolean(c, "diagnostic")) {
      const auto diagnosticRoot = session_path_.parent_path() / "agent-diagnostic";
      patternDirectory = diagnosticRoot / "patterns";
      std::error_code error;
      std::filesystem::remove_all(diagnosticRoot, error);
      if (error)
        throw std::runtime_error("Cannot reset diagnostic pattern directory");
    }
    game_->SetAgentPatternDirectory(patternDirectory);
    transient_session_ = Boolean(c, "value");
    if (!transient_session_) {
      const auto error = game_->RestoreSession(session_path_.string());
      if (!error.empty())
        fprintf(stderr, "Canvas restore: %s\n", error.c_str());
    }
    Resize();
    dirty_ = true;
  } else if (type == "confirm" && game_) {
    // Ignore callbacks from an obsolete dialog, never approve a newer request.
    if (!game_->ConfirmationRequest() || uint64_t(Number(c, "request")) != game_->ConfirmationRevision())
      return;
    const bool accepted = Boolean(c, "value");
    game_->CompleteConfirmation(accepted);
    if (agent_confirmation_id_) {
      agent_id_ = agent_confirmation_id_;
      agent_confirmation_id_ = 0;
      agent_reply_ = accepted ? R"({"ok":true,"applied":true,"confirmed":true})"
                              : R"({"ok":false,"applied":false,"error":"user_declined"})";
    }
    dirty_ = true;
  } else if (type == "size" && game_) {
    size_value_ = int(std::clamp(Number(c, "value", 64), 2.0, 256.0));
    game_->SetGridDimension(int(Number(c, "axis")), size_value_);
    dirty_ = true;
  } else if (type == "captureLightning" && game_ && capture_cell_pixels_ > 0) {
    if (!game_->CaptureLightning(uint32_t(Number(c, "value")), uint32_t(Number(c, "frames"))))
      error_ = "Lightning capture failed";
    dirty_ = true;
  } else if (type == "layout") {
    tablet_device_ = c.HasMember("tablet") && c["tablet"].IsBool() && c["tablet"].GetBool();
    capture_cell_pixels_ = float(std::clamp(Number(c, "captureCellPixels"), 0.0, 128.0));
    control_pixel_size_ = float(std::clamp(Number(c, "value"), 0.0, 512.0));
    cutout_insets_ = glm::clamp(glm::vec3{Number(c, "x"), Number(c, "y"), Number(c, "right")}, 0.0f, 0.25f);
    Resize();
    dirty_ = true;
  } else if (type == "bottomInset") {
    bottom_inset_ = float(std::clamp(Number(c, "value"), 0.0, 0.25));
    Resize();
    dirty_ = true;
  } else if (type == "dismissSize") {
    size_axis_ = 0;
  } else if (type == "requestFile" && game_) {
    // Use the normal shortcut path so native pickers and file state stay in sync.
    const int key = int(Number(c, "value")) == 2 ? GLFW_KEY_S : GLFW_KEY_O;
    game_->PrepareInput(delay_ < 0);
    game_->Window()->SendKey(key, GLFW_PRESS, GLFW_MOD_CONTROL);
    game_->Window()->SendKey(key, GLFW_RELEASE, GLFW_MOD_CONTROL);
    dirty_ = true;
  } else if (type == "file" && game_) {
    file_revision_ = int(Number(c, "request"));
    // User file errors must not stop the rendering loop.
    file_error_ = game_->CompleteFile(Text(c, "path"));
    dirty_ = true;
  } else if (type == "icons" && game_) {
    game_->SetIconOrientation(Number(c, "angle"));
    dirty_ = true;
  } else if (type == "input" && game_) {
    auto *game = game_.get();
    game->PrepareInput(delay_ < 0);
    auto *window = game->Window();
    const int kind = int(Number(c, "kind")), value = int(Number(c, "value"));
    double x = Number(c, "x") * width_, y = Number(c, "y") * height_;
    window->SendPointer(x, y);
    if (kind == 1) {
      window->CursorEnterEvent().InvokeCallbacks(true);
      window->SendMouseButton(value, 1);
    }
    if (kind == 2) {
      window->SendMouseButton(value, 0);
      window->CursorEnterEvent().InvokeCallbacks(false);
    }
    if (kind == 5) {
      window->SendFocus(value != 0);
      if (value)
        game->ResetClock();
    }
    if (kind == 6)
      window->MagnifyEvent().InvokeCallbacks(grassland::rhi::MagnifyGesture{
          std::clamp(Number(c, "value", 1), .1, 10.0), x, y, grassland::rhi::MagnifyPhase::kUpdate});
    dirty_ = true;
  }
}

void Host::Frame() {
  auto start = std::chrono::steady_clock::now();
  const bool scheduled = !dirty_ && delay_ >= 0;
  if (!surface_)
    surface_ = Surface::Create(game_->Device(), window_, error_);
  if (!surface_)
    return;
  if (!surface_->Resize(width_, height_)) {
    error_ = surface_->Error();
    return;
  }
  game_->Render();
  auto size = game_->TakeSizeControlRequest();
  if (size.x) {
    size_axis_ = size.x;
    size_value_ = size.y;
  }
  const bool presented = surface_->Present(game_->Image());
  if (!surface_->Error().empty()) {
    error_ = surface_->Error();
    return;
  }
  const auto presented_at = std::chrono::steady_clock::now();
  if (presented) {
    const double interval =
        std::chrono::duration<double>(presented_at - (last_present_.time_since_epoch().count() ? last_present_ : start))
            .count();
    fps_ = interval > 0 ? 1 / interval : 0;
    last_present_ = presented_at;
  }
  ++frames_;
  dirty_ = false;
  // The game reports infinity, not a negative number, when idle.
  delay_ = game_->NextFrameDelay();
  if (!std::isfinite(delay_) || delay_ < 0)
    delay_ = -1;
  // A replaced swapchain needs another presentation even when the game is idle.
  if (!presented)
    delay_ = 1.0 / 60;
  const auto period = std::chrono::duration_cast<std::chrono::steady_clock::duration>(
      std::chrono::duration<double>(std::max(1.0 / 60, delay_)));
  // Keep scheduled frames on an absolute cadence: wait_until may wake late,
  // and restarting the clock at each wake accumulates that delay every frame.
  // Input-driven frames and long stalls start a fresh cadence, without bursts.
  deadline_ = (scheduled ? deadline_ : start) + period;
  if (deadline_ <= start)
    deadline_ = start + period;
}

void Host::Publish() {
  rapidjson::StringBuffer buffer;
  rapidjson::Writer<rapidjson::StringBuffer> w(buffer);
  w.StartObject();
  auto text = [&](const char *key, const std::string &value) {
    w.Key(key);
    w.String(value.c_str());
  };
  auto number = [&](const char *key, double value) {
    w.Key(key);
    w.Double(std::isfinite(value) ? value : 0);
  };
  w.Key("ready");
  w.Bool(ready_);
  text("error", error_);
  text("fileError", file_error_);
  text("resources", resources_.string());
  number("fps", fps_);
  number("frames", frames_);
  if (game_) {
    const auto bounds = game_->CanvasBounds();
    number("canvasX", bounds.x);
    number("canvasY", bounds.y);
    number("canvasWidth", bounds.z);
    number("canvasHeight", bounds.w);
    number("rulerInset", game_->CanvasRulerInset());
  }
  number("confirmationRequest", game_ ? game_->ConfirmationRequest() : 0);
  number("confirmationRevision", game_ ? game_->ConfirmationRevision() : 0);
  number("fileRequest", game_ ? game_->FileRequest() : 0);
  number("fileRevision", file_revision_);
  number("agentId", agent_id_);
  text("agentReply", agent_reply_);
  number("sizeAxis", size_axis_);
  number("sizeValue", size_value_);
  text("device", game_ ? game_->Device()->Name() : "");
  w.EndObject();
  std::lock_guard<std::mutex> lock(status_mutex_);
  status_ = buffer.GetString();
  if (game_) {
    const auto bounds = game_->CanvasBounds();
    canvas_layout_ = {bounds.x, bounds.y, bounds.z, bounds.w, game_->CanvasRulerInset()};
  }
}

std::array<float, 5> Host::CanvasLayout() {
  std::lock_guard<std::mutex> lock(status_mutex_);
  return canvas_layout_;
}

std::string Host::Status() {
  std::lock_guard<std::mutex> lock(status_mutex_);
  return status_;
}

void Host::Run() {
  std::unique_lock<std::mutex> lock(mutex_);
  while (!quit_) {
    bool renderable = active_ && window_ && width_ && height_ && game_ && error_.empty();
    if (commands_.empty() &&
        !(renderable && (dirty_ || (delay_ >= 0 && std::chrono::steady_clock::now() >= deadline_)))) {
      if (renderable && delay_ >= 0)
        changed_.wait_until(lock, deadline_);
      else
        changed_.wait(lock);
      continue;
    }
    std::function<void()> command;
    if (!commands_.empty()) {
      command = std::move(commands_.front());
      commands_.pop_front();
    }
    lock.unlock();
    try {
      if (command)
        command();
      else
        Frame();
    } catch (const std::exception &error) {
      error_ = error.what();
      dirty_ = false;
    }
    Publish();
    lock.lock();
  }
  lock.unlock();
  Stop();
  if (window_)
    OH_NativeWindow_NativeObjectUnreference(window_);
}
}  // namespace longmarch::harmony
