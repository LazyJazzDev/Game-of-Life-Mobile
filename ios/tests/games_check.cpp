#include <algorithm>
#include <chrono>
#include <cmath>
#include <glm/gtc/constants.hpp>
#include <iostream>
#include <thread>

#include "demos/DemoSession.h"
#include "game/application/listener.h"
#include "game/cells_pattern.h"
#include "game/game_of_life_gui.h"
#include "game/gpu/tiled_life_storage.h"
#include "game/simulation_clock.h"
#include "grassland/rhi/backend/backend_shader_cache.h"
#define GLFW_INCLUDE_NONE
#include <GLFW/glfw3.h>

static void Check(bool condition, const char *message) {
  if (!condition)
    throw std::runtime_error(message);
}

static void Settle(DemoSession &session) {
  for (int i = 0; i < 24; ++i) {
    session.Render();
    std::this_thread::sleep_for(std::chrono::milliseconds(16));
  }
}

static std::vector<uint8_t> Pixels(DemoSession &session) {
  auto extent = session.Image()->GetDesc();
  std::vector<uint8_t> pixels(extent.width * extent.height * 4);
  grassland::rhi::ObjPtr<grassland::rhi::ICommandContext> context = session.Game()->Queue()->CreateCommandContext();
  grassland::rhi::ObjPtr<grassland::rhi::IDownloadToken> download = context->CmdDownloadImage(session.Image());
  grassland::rhi::ObjPtr<grassland::rhi::ISubmissionToken> submission = context->Submit();
  Check(submission && submission->WaitHost() && download && download->CopyTo(pixels.data(), pixels.size()),
        "Readback failed");
  return pixels;
}

static void CheckListenerMutation() {
  life_demo::Application app("listener check", 32, 32, grassland::rhi::BACKEND_API_DEFAULT, true);

  Check(app.InitializeHosted(), "Listener host initialization failed");

  struct Probe : life_demo::Listener {
    explicit Probe(life_demo::Application *app) : Listener(app) {
    }

    std::function<void()> action;
    int calls{};

    void OnCursorPos(double, double) override {
      ++calls;
      if (action)
        action();
    }
  } a(&app), b(&app);

  auto first = std::less<life_demo::Listener *>{}(&a, &b) ? &a : &b;
  auto second = first == &a ? &b : &a;
  first->action = [&] { app.UnregisterListener(second); };
  app.HostedInput()->SendPointer(1, 1);
  Check(first->calls == 1 && second->calls == 0, "Removed listener received a stale snapshot event");
  first->action = {};
  app.RegisterListener(second);
  app.HostedInput()->SendPointer(2, 2);
  Check(first->calls == 2 && second->calls == 1, "Re-registered listener missed input");
  app.UnregisterListener(&a);
  app.UnregisterListener(&b);
}

int main(int argc, char **argv) {
  try {
    Check(argc == 2, "usage: gol_games_check <resources>");
    grassland::rhi::backend::ConfigureShaderCache({std::filesystem::path(argv[1]) / "shaders", true, true});
    CheckListenerMutation();
    GridView zoom_limits;
    zoom_limits.Zoom(1.0e-6f, glm::vec2{0}, 64.0f / 16384);
    Check(zoom_limits.zoom == 64.0f / 16384, "Zoom does not reach the whole fixed world");
    zoom_limits.Zoom(1.0e6f, glm::vec2{0}, 64.0f / 16384);
    Check(zoom_limits.zoom == 12.0f, "Maximum magnification changed");
    for (int level = 0; level < 3; ++level) {
      const float unit = 1000.0f / life_demo::GridDetail::kSpans[level];
      auto begin = life_demo::GridDetail::At(unit * 0.5f, 1000);
      auto middle = life_demo::GridDetail::At(unit * 0.75f, 1000);
      auto end = life_demo::GridDetail::At(unit, 1000);
      Check(begin.major == level && begin.transition == 0, "Checker transition began before half-screen span");
      Check(middle.major == level && std::abs(middle.transition - 0.5f) < 1e-6f,
            "Checker transition is not linear in projected span");
      Check(end.major == level + 1 && end.transition == 0, "Parent checker remains at one-screen span");
    }
    life_demo::GridRulerTiming ruler;
    ruler.Activate(10);
    Check(ruler.Opacity(10) == 0 && ruler.Opacity(10.15) > 0.999f, "Ruler did not fade in");
    ruler.Activate(11);
    Check(ruler.Opacity(13) > 0.999f && ruler.Opacity(13.175) > 0.49f && ruler.Opacity(13.175) < 0.51f &&
              ruler.Opacity(13.35) == 0,
          "Ruler did not hold two seconds after the last zoom and fade out");
    for (int speed = 0; speed < 3; ++speed) {
      for (int fps : {30, 60, 120}) {
        SimulationClock rate;
        int total = 0;
        for (int frame = 0; frame < fps * 5; ++frame)
          rate.Advance(1.0 / fps, true, speed, [&] { ++total; });
        Check(total == int(SimulationClock::Hertz(speed) * 5), "Iteration rate depends on display FPS");
      }
    }
    for (int base : {2, 4, 8, 16, 32, 64}) {
      Check(SimulationClock::JitteredSteps(base, 0) == (base == 2 ? 3 : base - 1) &&
                SimulationClock::JitteredSteps(base, 1) == base && SimulationClock::JitteredSteps(base, 2) == base &&
                SimulationClock::JitteredSteps(base, 3) == (base == 64 ? 63 : base + 1),
            "Lightning probability buckets or hard limits changed");
    }
    {
      SimulationClock randomClock(42);
      int histogram[3]{};
      randomClock.Advance(0, true, SimulationClock::kLightning, [] {}, .019);
      for (int i = 0; i < 100000; ++i) {
        int count = 0;
        randomClock.Advance(0, true, SimulationClock::kLightning, [&] { ++count; }, .025);
        Check(count >= 3 && count <= 5, "Jitter accumulated into the base batch");
        ++histogram[count - 3];
      }
      Check(std::abs(histogram[0] - 25000) < 1000 && std::abs(histogram[1] - 50000) < 1000 &&
                std::abs(histogram[2] - 25000) < 1000,
            "Lightning jitter distribution changed");
    }
    for (double limit : {128.0, 256.0}) {
      Check(SimulationClock::TemporalViewport(limit * 4, 4, limit) &&
                SimulationClock::TemporalViewport((limit - .001) * 4, 4, limit) &&
                !SimulationClock::TemporalViewport((limit + .001) * 4, 4, limit),
            "Temporal viewport threshold must be inclusive and measured in cells");
    }
    Check(!SimulationClock::TemporalViewport(800, 4, 128) && SimulationClock::TemporalViewport(800, 4, 256),
          "Tablet threshold is not 256 cells");
    {
      SimulationClock hybrid(42);
      for (int frame = 0; frame < 100; ++frame) {
        int count = 0;
        const bool interpolate = frame % 2 == 0;
        hybrid.Advance(0, true, SimulationClock::kLightning, [&] { ++count; }, .025, .001, !interpolate);
        Check(interpolate ? count == 2 : count >= 2 && count <= 3,
              "Switching to temporal display must disable jitter without changing the base");
      }
    }
    SimulationClock clock;
    int steps = 0;
    clock.Advance(.2, true, 0, [&] { ++steps; });
    Check(std::abs(clock.NextStepDelay(0) - .05) < 1e-6, "Slow Life wake deadline drifted");
    clock.Advance(.05, true, 0, [&] { ++steps; });
    Check(steps == 1 && clock.NextStepDelay(0) == .25, "Timed Life wake missed a generation");
    clock.Advance(10, true, SimulationClock::kLightning, [&] { ++steps; });
    const double lightning_delay = clock.NextStepDelay(SimulationClock::kLightning);
    Check((steps == 3 || steps == 4) && lightning_delay == 0, "Lightning mode must request immediate work");
    for (int i = 0; i < 60; ++i)
      clock.Advance(1.0 / 120.0, true, SimulationClock::kLightning, [&] { ++steps; });
    Check(steps > 60, "Lightning remains capped at one generation per display frame");
    {
      SimulationClock boundary;
      auto batch = [&](double elapsed) {
        int count = 0;
        boundary.Advance(elapsed, true, SimulationClock::kLightning, [&] { ++count; });
        Check(count >= 2 && count <= 64 && std::abs(count - boundary.LightningBaseBatch()) <= 1,
              "Jitter escaped batch bounds");
        return boundary.LightningBaseBatch();
      };
      Check(batch(.040) == 2 && batch(.019999) == 4 && batch(.020) == 4 && batch(1.0 / 30.0) == 4 &&
                batch(.033334) == 2 && batch(.100) == 2,
            "Lightning doubling/halving thresholds or minimum changed");
      Check(batch(.001) == 4 && batch(.001) == 8 && batch(.001) == 16 && batch(.001) == 32 && batch(.001) == 64 &&
                batch(.001) == 64,
            "Lightning must use powers of two capped at 64");
      Check(batch(.040) == 32 && batch(.040) == 16 && batch(.040) == 8, "Lightning overload must halve the batch");
      boundary.Advance(0, false, SimulationClock::kLightning, [] {});
      Check(batch(.025) == 2, "Pausing must reset lightning to two steps");
    }
    {
      SimulationClock paced;
      auto batch = [&](double elapsed, double work, double iteration) {
        int count = 0;
        paced.Advance(elapsed, true, SimulationClock::kLightning, [&] { ++count; }, work, iteration);
        return paced.LightningBaseBatch();
      };
      Check(batch(.1, .019, .001) == 4, "Presentation wait contaminated lightning feedback");
      Check(batch(.1, .025, .001) == 4, "Iteration-only cost incorrectly triggered acceleration");
      Check(batch(.016, .034, .001) == 2, "Rendering cost was excluded from overload feedback");
      Check(batch(.1, .019, .018) == 4, "Old projected iteration guard blocked acceleration");
    }
    {
      DemoSession game(argv[1]);
      game.Resize(640, 800);
      // C2 contrast intentionally keeps a paused view awake for two seconds.
      // Wait for real idle, with a bound that still detects perpetual redraw.
      for (int i = 0; i < 180; ++i) {
        game.Render();
        if (std::isinf(game.Game()->NextFrameDelay()))
          break;
        std::this_thread::sleep_for(std::chrono::milliseconds(16));
      }
      Check(std::isinf(game.Game()->NextFrameDelay()), "Settled game still requests continuous frames");
      auto before = Pixels(game);
      Check(*std::max_element(before.begin(), before.end()) > 200, "Shared UI produced no visible geometry");
      auto *window = game.Game()->Window();
      Check(window->GLFWWindow() == nullptr && window->GetFramebufferSize() == glm::ivec2(640, 800),
            "Hosted resize failed");
      window->CursorEnterEvent().InvokeCallbacks(true);
      game.Game()->SetIconOrientation(glm::half_pi<float>());
      Check(game.Game()->NextFrameDelay() == 0, "Orientation failed to wake paused Life");
      Settle(game);
      const auto rotated = Pixels(game);
      Check(rotated != before, "Orientation did not rotate button icons");
      for (int y = 128; y < 672; ++y)
        for (int x = 0; x < 640; ++x)
          for (int c = 0; c < 4; ++c)
            Check(rotated[(y * 640 + x) * 4 + c] == before[(y * 640 + x) * 4 + c],
                  "Icon rotation changed the grid or its background");
      Check(std::isinf(game.Game()->NextFrameDelay()), "Orientation animation did not return to idle");
      game.Game()->SetIconOrientation(0);
      Settle(game);
      window->SendPointer(324, 420);
      window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
      window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
      game.Game()->ResetClock();
      game.Render();
      // GPU edits are visible immediately; there is no CPU per-cell animation pass.
      Settle(game);
      Check(Pixels(game) != before, "Desktop cell interaction did not change the rendered grid");
      auto edited = Pixels(game);
      window->MagnifyEvent().InvokeCallbacks(
          grassland::rhi::MagnifyGesture{1.5, 320, 400, grassland::rhi::MagnifyPhase::kUpdate});
      Settle(game);
      Check(Pixels(game) != edited, "Desktop grid magnification did not update rendering");
      // One finger (the left button) pans the enlarged grid; returning the same
      // distance restores the view exactly, so neither end cell toggled.
      auto leave = [&] {
        window->CursorEnterEvent().InvokeCallbacks(false);
        Settle(game);
      };
      auto drag = [&](double x0, double y0, double x1, double y1) {
        window->CursorEnterEvent().InvokeCallbacks(true);
        window->SendPointer(x0, y0);
        window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
        for (int i = 1; i <= 6; ++i)
          window->SendPointer(x0 + (x1 - x0) * i / 6, y0 + (y1 - y0) * i / 6);
        window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
        leave();
      };
      leave();
      const auto zoomed = Pixels(game);
      drag(320, 400, 380, 440);
      Check(Pixels(game) != zoomed, "One-finger drag did not pan the enlarged grid");
      drag(380, 440, 320, 400);
      Check(Pixels(game) == zoomed, "One-finger pan toggled a cell or did not return exactly");
      window->CursorEnterEvent().InvokeCallbacks(true);
      window->SendPointer(320, 400);
      window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
      window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
      leave();
      Check(Pixels(game) != zoomed, "A tap on the enlarged grid no longer toggles its cell");
      window->CursorEnterEvent().InvokeCallbacks(true);
      window->SendKey(GLFW_KEY_O, GLFW_PRESS, GLFW_MOD_CONTROL);
      window->SendKey(GLFW_KEY_O, GLFW_RELEASE, GLFW_MOD_CONTROL);
      Settle(game);
      Check(game.Game()->FileRequest() == 1, "Original open action did not reach the native host");
      Check(game.Game()
                ->CompleteFile((std::filesystem::path(argv[1]) / "Patterns/gosper-glider-gun.cells").string())
                .empty(),
            "Desktop pattern import failed");
      window->SendKey(GLFW_KEY_S, GLFW_PRESS, GLFW_MOD_CONTROL);
      window->SendKey(GLFW_KEY_S, GLFW_RELEASE, GLFW_MOD_CONTROL);
      Settle(game);
      Check(game.Game()->FileRequest() == 2, "Original save action did not reach the native host");
      auto path =
          std::filesystem::temp_directory_path() /
          ("longmarch-ui-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + ".cells");
      Check(game.Game()->CompleteFile(path.string()).empty(), "Hosted grid export failed");
      std::ifstream saved_file(path, std::ios::binary);
      std::vector<uint32_t> saved;
      std::string saved_error;
      Check(life_demo::ReadTiledState(saved_file, saved, saved_error), "Sparse grid export is invalid");
      saved_file.close();
      window->SendKey(GLFW_KEY_O, GLFW_PRESS, GLFW_MOD_CONTROL);
      window->SendKey(GLFW_KEY_O, GLFW_RELEASE, GLFW_MOD_CONTROL);
      Settle(game);
      Check(game.Game()->CompleteFile(path.string()).empty(), "V2 binary save was not recognized by the file UI");
      Settle(game);
      window->SendKey(GLFW_KEY_S, GLFW_PRESS, GLFW_MOD_CONTROL);
      window->SendKey(GLFW_KEY_S, GLFW_RELEASE, GLFW_MOD_CONTROL);
      Settle(game);
      Check(game.Game()->CompleteFile(path.string()).empty(), "Could not resave loaded V2 grid");
      std::ifstream reloaded_file(path, std::ios::binary);
      std::vector<uint32_t> reloaded;
      Check(life_demo::ReadTiledState(reloaded_file, reloaded, saved_error) && reloaded == saved,
            "V2 UI save/load roundtrip changed the grid");
      reloaded_file.close();
      std::filesystem::remove(path);
      size_t live = 0;
      for (auto word : saved)
        while (word) {
          word &= word - 1;
          ++live;
        }
      Check(live == 36, "Import/export lost pattern cells");
      // Malformed imports must preserve the current grid and release the file UI.
      for (const auto &invalid : {std::string("not a saved pattern"), std::string("OO\nO\n"), std::string()}) {
        std::ofstream bad(path, std::ios::binary);
        bad << invalid;
        bad.close();
        window->SendKey(GLFW_KEY_O, GLFW_PRESS, GLFW_MOD_CONTROL);
        window->SendKey(GLFW_KEY_O, GLFW_RELEASE, GLFW_MOD_CONTROL);
        Settle(game);
        Check(game.Game()->FileRequest() == 1, "Open did not recover after a previous import");
        Check(!game.Game()->CompleteFile(path.string()).empty(), "Invalid file was accepted");
        Check(game.Game()->FileRequest() == 0, "Failed import left the file UI blocked");
        Settle(game);
        window->SendKey(GLFW_KEY_S, GLFW_PRESS, GLFW_MOD_CONTROL);
        window->SendKey(GLFW_KEY_S, GLFW_RELEASE, GLFW_MOD_CONTROL);
        Settle(game);
        Check(game.Game()->CompleteFile(path.string()).empty(), "Export failed after invalid import");
        std::ifstream preserved_file(path, std::ios::binary);
        std::vector<uint32_t> preserved;
        Check(life_demo::ReadTiledState(preserved_file, preserved, saved_error) && preserved == saved,
              "Invalid import modified the current simulation");
      }
      // The same live session must survive Duo's separate inner/outer surfaces.
      game.Game()->SetControlPixelSize(120);
      for (auto size :
           {glm::ivec2{1398, 2034}, glm::ivec2{2853, 2007}, glm::ivec2{2007, 2853}, glm::ivec2{1398, 2034}}) {
        window->SendMouseButton(GLFW_MOUSE_BUTTON_RIGHT, GLFW_PRESS);
        window->SendFocus(false);
        Check(!window->IsMouseButtonDown(GLFW_MOUSE_BUTTON_RIGHT), "Fold left two-finger pan pressed");
        window->SendFocus(true);
        game.Resize(size.x, size.y);
        game.Render();
        window->SendKey(GLFW_KEY_S, GLFW_PRESS, GLFW_MOD_CONTROL);
        window->SendKey(GLFW_KEY_S, GLFW_RELEASE, GLFW_MOD_CONTROL);
        Settle(game);
        Check(game.Game()->CompleteFile(path.string()).empty(), "Export failed after folding");
        std::ifstream folded_file(path, std::ios::binary);
        std::vector<uint32_t> folded;
        Check(life_demo::ReadTiledState(folded_file, folded, saved_error) && folded == saved,
              "Folding or rotation changed the simulation cells");
      }
      game.Game()->SetControlPixelSize(0);
      game.Resize(640, 800);
      // The same logical tap relative to the viewport centre must address the
      // same cell on outer, dual, triple and rotated screens, even if density
      // changes. Save/readback checks the actual input-to-render layout.
      std::vector<uint32_t> folded_tap;
      for (float density : {1.0f, 2.0f, 3.0f}) {
        game.Game()->SetControlPixelSize(40 * density);
        for (auto logical : {glm::ivec2{360, 780}, glm::ivec2{660, 780}, glm::ivec2{1000, 780}, glm::ivec2{780, 1000},
                             glm::ivec2{360, 780}}) {
          {  // Restore exactly the same world before each tap.
            std::ofstream original(path, std::ios::binary);
            Check(life_demo::WriteTiledState(original, saved, saved_error), "Cannot prepare fold test world");
          }
          window->SendKey(GLFW_KEY_O, GLFW_PRESS, GLFW_MOD_CONTROL);
          window->SendKey(GLFW_KEY_O, GLFW_RELEASE, GLFW_MOD_CONTROL);
          Settle(game);
          Check(game.Game()->CompleteFile(path.string()).empty(), "Cannot restore fold test world");
          const auto pixels = glm::ivec2(glm::vec2(logical) * density);
          game.Resize(pixels.x, pixels.y);
          game.Render();
          // The desktop fallback reserves an extra 20 logical pixels at
          // the top in portrait, shifting the canvas centre down by 10.
          const float centre_offset = logical.x < logical.y ? 10.0f : 0.0f;
          window->SendPointer(pixels.x * .5 + 37 * density, pixels.y * .5 + (23 + centre_offset) * density);
          window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
          window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
          game.Render();
          window->SendKey(GLFW_KEY_S, GLFW_PRESS, GLFW_MOD_CONTROL);
          window->SendKey(GLFW_KEY_S, GLFW_RELEASE, GLFW_MOD_CONTROL);
          Settle(game);
          Check(game.Game()->CompleteFile(path.string()).empty(), "Cannot save fold test tap");
          std::ifstream tapped_file(path, std::ios::binary);
          std::vector<uint32_t> tapped;
          Check(life_demo::ReadTiledState(tapped_file, tapped, saved_error), "Cannot read fold test tap");
          Check(tapped != saved, "Fold test tap did not edit a cell");
          if (folded_tap.empty())
            folded_tap = tapped;
          Check(tapped == folded_tap, "Folding or density change altered logical cell size");
        }
      }
      game.Game()->SetControlPixelSize(0);
      game.Resize(640, 800);
      std::cout << "PASS fold grid: stable cell scale across sizes, rotations and densities\n";
      std::filesystem::remove(path);
      game.Game()->EnableNativeSizeControls();
      Check(game.Game()->SizeControlBounds(1) == glm::vec4(0) && game.Game()->SizeControlBounds(2) == glm::vec4(0),
            "Removed size controls still have hit regions");
      Check(game.Game()->TakeSizeControlRequest().x == 0, "Removed size controls requested a popup");
      Settle(game);
      // Clear the world and fit all 16384 cells along each axis into the viewport.
      auto tap = [&](double x, double y) {
        window->CursorEnterEvent().InvokeCallbacks(true);
        window->SendPointer(x, y);
        window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
        window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
        leave();
      };
      const auto session_path = std::filesystem::temp_directory_path() / "gol-session-test.gol";
      auto snapshot = [&] {
        Check(game.Game()->SaveSession(session_path.string()).empty(), "Session checkpoint failed");
        std::ifstream input(session_path, std::ios::binary);
        std::vector<uint32_t> cells;
        std::string error;
        Check(life_demo::ReadTiledState(input, cells, error), "Session checkpoint is invalid");
        return cells;
      };
      const auto original = snapshot();
      tap(64, 96);
      Check(game.Game()->ConfirmationRequest() == 1, "Reset did not request confirmation");
      Check(snapshot() == original, "Reset changed cells before confirmation");
      game.Game()->CompleteConfirmation(false);
      Check(snapshot() == original, "Cancel reset changed cells");
      tap(576, 96);
      Check(game.Game()->ConfirmationRequest() == 3, "Random built-in did not request confirmation");
      game.Game()->CompleteConfirmation(false);
      Check(snapshot() == original, "Cancel randomize changed cells");
      {
        DemoSession restored(argv[1]);
        Check(restored.Game()->RestoreSession(session_path.string()).empty(), "Session restore failed");
        const auto copy = session_path.string() + ".copy";
        Check(restored.Game()->SaveSession(copy).empty(), "Restored session checkpoint failed");
        std::ifstream input(copy, std::ios::binary);
        std::vector<uint32_t> cells;
        std::string error;
        Check(life_demo::ReadTiledState(input, cells, error) && cells == original, "Restart changed canvas cells");
        Check(!restored.Game()->SaveSession(copy + "/missing/file").empty(), "Failed checkpoint reported success");
        std::filesystem::remove(copy);
      }
      tap(64, 96);
      game.Game()->CompleteConfirmation(true);
      const auto empty = snapshot();
      Check(std::all_of(empty.begin(), empty.end(), [](auto word) { return word == 0; }),
            "Confirmed reset did not clear canvas");
      std::filesystem::remove(session_path);
      std::cout << "PASS confirmation and session restart: exact cells, canceled actions, atomic checkpoint failure\n";
      const auto first_revision = game.Game()->ConfirmationRevision();
      Check(game.AgentCommand(R"({"action":"reset"})").find("\"ok\":true") != std::string::npos,
            "Consecutive reset not accepted");
      Check(game.Game()->ConfirmationRevision() > first_revision, "Confirmation revision was reused");
      game.Game()->CompleteConfirmation(false);
      Check(game.AgentCommand(R"({"action":"reset"})").find("\"ok\":true") != std::string::npos,
            "Second consecutive reset not accepted");
      Check(game.Game()->ConfirmationRevision() > first_revision + 1, "Second revision was reused");
      game.Game()->CompleteConfirmation(false);
      tap(576, 96);
      Check(game.Game()->ConfirmationRequest() == 3, "Random built-in button bypassed confirmation");
      game.Game()->CompleteConfirmation(true);
      Check(game.Game()->FileRequest() == 3, "Random built-in did not request a host import");
      Check(snapshot() == empty, "Random built-in cleared or randomized before import");
      const auto builtin_path = session_path.string() + ".cells";
      {
        std::ofstream file(builtin_path);
        file << "!Name: block\nOO\nOO\n";
      }
      Check(game.Game()->CompleteFile(builtin_path).empty(), "Random built-in import failed");
      const auto imported = snapshot();
      uint64_t population = 0;
      for (auto word : imported)
        while (word) {
          ++population;
          word &= word - 1;
        }
      Check(population == 4, "Random built-in did not replace canvas with imported pattern");
      std::filesystem::remove(builtin_path);
      Check(game.AgentCommand(R"({"action":"reset"})").find("\"ok\":true") != std::string::npos,
            "Cleanup reset not accepted");
      game.Game()->CompleteConfirmation(true);
      std::cout << "PASS consecutive confirmation revisions and atomic random built-in import\n";

      window->MagnifyEvent().InvokeCallbacks(
          grassland::rhi::MagnifyGesture{1.0e-6, 320, 400, grassland::rhi::MagnifyPhase::kUpdate});
      Settle(game);
      auto overview = Pixels(game);
      auto same_grid = [](const auto &a, const auto &b) {
        for (int y = 150; y < 650; ++y)
          for (int x = 8; x < 632; ++x)
            for (int c = 0; c < 4; ++c)
              if (a[(y * 640 + x) * 4 + c] != b[(y * 640 + x) * 4 + c])
                return false;
        return true;
      };
      auto centre = (400 * 640 + 320) * 4;
      Check(overview[centre] >= 44 && overview[centre] <= 52, "Empty overview is not population shaded");
      window->MagnifyEvent().InvokeCallbacks(
          grassland::rhi::MagnifyGesture{0.5, 320, 400, grassland::rhi::MagnifyPhase::kUpdate});
      Settle(game);
      Check(same_grid(Pixels(game), overview), "Overview zoom went below the full-world fit limit");
      Check(game.AgentCommand(R"({"action":"randomize"})").find("\"ok\":true") != std::string::npos,
            "Density setup failed");
      game.Game()->CompleteConfirmation(true);
      Settle(game);
      auto random_overview = Pixels(game);
      Check(random_overview[centre] > 200 && random_overview[centre] <= 255,
            "Random overview did not normalize and gamma-map filtered density");
      window->MagnifyEvent().InvokeCallbacks(
          grassland::rhi::MagnifyGesture{1.0e6, 320, 400, grassland::rhi::MagnifyPhase::kUpdate});
      Settle(game);
      auto maximum = Pixels(game);
      window->MagnifyEvent().InvokeCallbacks(
          grassland::rhi::MagnifyGesture{2, 320, 400, grassland::rhi::MagnifyPhase::kUpdate});
      Settle(game);
      Check(same_grid(Pixels(game), maximum), "Maximum zoom did not retain its clamp");
      // File feedback can last over a second; all animations must eventually sleep.
      for (int i = 0; i < 150 && std::isfinite(game.Game()->NextFrameDelay()); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(16));
        game.Render();
      }
      Check(std::isinf(game.Game()->NextFrameDelay()), "Game did not sleep after interaction");
      window->SendFocus(false);
      Check(!window->IsFocused() && !window->IsMouseButtonDown(0), "Hosted focus did not release inputs");
      window->SendFocus(true);
      game.Resize(800, 480);
      Settle(game);
      Check(game.Image()->GetDesc().width == 800 && game.Image()->GetDesc().height == 480,
            "Shared UI orientation resize failed");
      std::cout << "PASS gol shared desktop renderer, input, animation, focus and orientation\n";
    }
    {
      DemoSession game(argv[1]);
      game.Game()->SetControlPixelSize(40);
      game.Game()->SetCutoutInsets(0, .12f, 0);
      game.Game()->SetControlOcclusions({});
      game.Resize(640, 800);
      Settle(game);
      auto before = Pixels(game);
      game.Game()->SetControlOcclusions({{.85f, 0, .15f, .18f}});
      Settle(game);
      auto after = Pixels(game);
      auto same_pixel = [](const auto &a, const auto &b, int width, int x, int y) {
        const size_t offset = (size_t(y) * width + x) * 4;
        return std::equal(a.begin() + offset, a.begin() + offset + 4, b.begin() + offset);
      };
      Check(same_pixel(before, after, 640, 40, 40), "Corner cutout moved the opposite top action");
      Check(!same_pixel(before, after, 640, 600, 40) && !same_pixel(before, after, 640, 524, 40),
            "Portrait corner cutout did not move randomize horizontally");
      for (int y = 100; y < 700; ++y)
        for (int x = 80; x < 560; ++x)
          Check(same_pixel(before, after, 640, x, y), "Corner cutout shifted the entire board");
      game.Game()->SetControlOcclusions({});
      game.Resize(800, 640);
      Settle(game);
      before = Pixels(game);
      game.Game()->SetControlOcclusions({{.85f, 0, .15f, .18f}});
      Settle(game);
      after = Pixels(game);
      Check(!same_pixel(before, after, 800, 760, 40) && !same_pixel(before, after, 800, 760, 135),
            "Landscape corner cutout did not move its action vertically");
      Check(same_pixel(before, after, 800, 40, 40), "Landscape cutout shifted the opposite rail");
      std::cout << "PASS local camera avoidance preserves the board and opposite controls\n";
    }
    {
      DemoSession game(argv[1]);
      game.Resize(640, 800);
      game.Game()->SetControlPixelSize(40);
      auto command = [&](const char *json) {
        Check(game.AgentCommand(json).find("\"ok\":true") != std::string::npos, "Lightning setup command failed");
      };
      command(R"({"action":"reset"})");
      game.Game()->CompleteConfirmation(true);
      game.Render();
      command(R"({"action":"edit","cells":[[-1,0,1],[0,0,1],[1,0,1],[5,5,1],[6,5,1],[5,6,1],[6,6,1]]})");
      command(R"({"action":"view","value":2,"x":0,"y":0})");
      Settle(game);
      const auto horizontal = Pixels(game);
      command(R"({"action":"step","value":1})");
      Settle(game);
      const auto vertical = Pixels(game);
      command(R"({"action":"speed","value":3})");
      command(R"({"action":"play","value":1})");
      game.Game()->ResetClock();
      game.Render();  // Zoomed-in mode uses an even, unperturbed batch.
      auto pixels = Pixels(game);
      auto bounds = game.Game()->CanvasBounds();
      const float pitch = 40.0f * 9.0f * 0.95f / 64.0f * 2.0f;
      // Compare every pixel in the oscillator neighborhood, including rounded
      // corners, bevel gradients and gaps, with the two original themed phases.
      for (int y = -20; y <= 20; ++y) {
        for (int x = -20; x <= 20; ++x) {
          int px = int((bounds.x + bounds.z * .5f) * 640 + pitch * .5f) + x;
          int py = int((bounds.y + bounds.w * .5f) * 800 + pitch * .5f) + y;
          size_t offset = (py * 640 + px) * 4;
          for (int channel = 0; channel < 3; ++channel) {
            const float expected = (horizontal[offset + channel] + vertical[offset + channel]) * .5f;
            Check(std::abs(pixels[offset + channel] - expected) <= 2,
                  "Temporal display must blend the original two themed phases");
          }
        }
      }
      command(R"({"action":"play","value":0})");
      game.Render();

      std::cout << "PASS zoomed-in temporal display retains original theme and phase interpolation\n";
    }
    {
      // Foldable surfaces change size without changing their pixel density.
      life_demo::GameOfLife life("fold layout", 360, 780, 64, 64, grassland::rhi::BACKEND_API_METAL, true);
      life.InitializeHosted();
      life.EnableNativeSizeControls();
      for (float density : {1.0f, 2.0f, 3.0f}) {
        life.SetControlPixelSize(40.0f * density);
        for (auto size : {glm::ivec2{360, 780}, glm::ivec2{660, 780}, glm::ivec2{1000, 780}, glm::ivec2{780, 1000},
                          glm::ivec2{466, 678}, glm::ivec2{678, 466}, glm::ivec2{669, 951}, glm::ivec2{951, 669},
                          glm::ivec2{466, 678}}) {
          auto pixels = glm::ivec2(glm::vec2(size) * density);
          life.HostedInput()->UpdateHostedSize(pixels, pixels);
          life.RenderHostedFrame();
          const auto bounds = life.SizeControlBounds(1);
          const auto extent = glm::vec2(bounds.z - bounds.x, bounds.w - bounds.y) * glm::vec2(pixels);
          Check(std::abs(std::min(extent.x, extent.y) / density - 17.0f) < 0.01f,
                "Folding changed density-independent control thickness");
          Check(bounds.x >= 0 && bounds.y >= 0 && bounds.z <= 1 && bounds.w <= 1,
                "Fold layout placed controls outside the surface");
          const auto centre = glm::vec2(bounds.x + bounds.z, bounds.y + bounds.w) * 0.5f * glm::vec2(pixels);
          auto *window = life.HostedInput();
          window->SendPointer(centre.x, centre.y);
          window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_PRESS);
          window->SendMouseButton(GLFW_MOUSE_BUTTON_LEFT, GLFW_RELEASE);
          Check(life.TakeSizeControlRequest() == glm::ivec2(1, 64),
                "Fold/rotation broke control hit testing or grid state");
        }
      }
      life.CloseHosted();
      std::cout << "PASS fold layout: stable vp sizing and hit testing across extents and densities\n";
    }
  } catch (const std::exception &e) {
    std::cerr << e.what() << '\n';
    return 1;
  }
}
