#pragma once
#include <rapidjson/document.h>
#include <rapidjson/stringbuffer.h>
#include <rapidjson/writer.h>

#include <cmath>

#include "AgentTemplates.h"
#include "MetacellGuide.h"
#include "game/game_of_life_gui.h"

namespace mobile_agent {
inline std::string Execute(life_demo::GameOfLife &game,
                           const std::string &input,
                           TemplateStore *templates = nullptr,
                           bool allow_preset_guides = true,
                           const std::filesystem::path &patterns_directory = {}) {
  rapidjson::Document d;
  if (input.size() > 20 * 1024 * 1024)
    return R"({"ok":false,"error":"request_too_large"})";
  d.Parse(input.c_str());
  if (d.HasParseError() || !d.IsObject() || !d.HasMember("action") || !d["action"].IsString())
    return R"({"ok":false,"error":"invalid_arguments"})";
  auto number = [&](const char *key, double &v) {
    if (!d.HasMember(key) || !d[key].IsNumber())
      return false;
    v = d[key].GetDouble();
    return std::isfinite(v);
  };
  std::string action = d["action"].GetString();
  auto layout_fingerprint = [&]() -> std::string {
    uint64_t population = 0, hash = 0;
    if (!game.AgentRegionSummary(-8192, -8192, 16384, 16384, population, hash))
      return {};
    return std::string("16384:") + (game.GetAgentState().periodic ? "periodic:" : "bounded:") +
           std::to_string(population) + ":" + std::to_string(hash);
  };
  // Host-only completion check, not a model tool. Saving and fingerprinting run
  // in one render-thread command, so evolution cannot advance between them.
  if (action == "canvas_fingerprint") {
    const auto fingerprint = layout_fingerprint();
    if (fingerprint.empty())
      return R"({"ok":false,"error":"canvas_unavailable"})";
    return "{\"ok\":true,\"layout_fingerprint\":\"" + fingerprint + "\"}";
  }
  if (action == "canvas_save") {
    if (!d.HasMember("name") || !d["name"].IsString() || patterns_directory.empty())
      return R"({"ok":false,"error":"invalid_name_or_storage_unavailable"})";
    const std::string name = d["name"].GetString();
    if (name.empty() || name.size() > 180 || name == "." || name == ".." || name.front() == ' ' || name.back() == ' ' ||
        std::any_of(name.begin(), name.end(), [](unsigned char c) {
          return c < 32 || c == 127 || std::string("/\\:*?\"<>|").find(char(c)) != std::string::npos;
        }))
      return R"({"ok":false,"error":"invalid_name","retry":"Choose another layout name without path or reserved characters"})";
    if (game.ConfirmationRequest() || game.HostedFileRequest())
      return R"({"ok":false,"error":"canvas_busy"})";
    std::error_code ec;
    std::filesystem::create_directories(patterns_directory, ec);
    if (ec)
      return R"({"ok":false,"error":"storage_unavailable"})";
    const auto path = patterns_directory / std::filesystem::u8path(name + ".cells");
    if (std::filesystem::exists(path, ec))
      return R"({"ok":false,"error":"name_exists","retry":"Choose a different name and call canvas_save again; never overwrite"})";
    if (ec || !game.SaveSession(path.string()).empty())
      return R"({"ok":false,"error":"save_failed"})";
    rapidjson::StringBuffer output;
    rapidjson::Writer<rapidjson::StringBuffer> writer(output);
    writer.StartObject();
    writer.Key("ok");
    writer.Bool(true);
    writer.Key("saved");
    writer.Bool(true);
    writer.Key("name");
    writer.String(name.c_str());
    writer.Key("location");
    writer.String("My Patterns");
    const auto fingerprint = layout_fingerprint();
    if (!fingerprint.empty()) {
      writer.Key("layout_fingerprint");
      writer.String(fingerprint.c_str());
    }
    writer.EndObject();
    return output.GetString();
  }
  // Presentation-only commands are issued by the app, never advertised as model tools.
  if (action == "preview_end") {
    game.EndAgentPreview();
    return R"({"ok":true})";
  }
  if (action == "preview" || action == "preview_template") {
    Template p;
    const bool loaded =
        action == "preview"
            ? d.HasMember("rle") && d["rle"].IsString() && DecodeRLE(d["rle"].GetString(), p)
            : templates && d.HasMember("name") && d["name"].IsString() && templates->Load(d["name"].GetString(), p);
    if (!loaded)
      return R"({"ok":false,"error":"invalid_preview"})";
    std::vector<glm::ivec2> cells;
    cells.reserve(p.cells.size());
    for (auto cell : p.cells)
      cells.push_back({cell.first, cell.second});
    return game.AgentPreview(cells, p.width, p.height) ? R"({"ok":true})"
                                                       : R"({"ok":false,"error":"preview_unavailable"})";
  }
  // Template payloads use the bounded RLE limit, not the smaller command limit.
  if (action != "template_save" && input.size() > 2 * 1024 * 1024)
    return R"({"ok":false,"error":"request_too_large"})";
  if ((action.rfind("template_", 0) != 0 && action != "view_stop") || action == "template_place")
    game.EndAgentPreview();
  if (action == "metacell_guide")
    return allow_preset_guides ? kMetacellGuide : R"({"ok":false,"error":"unsupported_action"})";
  if (action.rfind("template_", 0) == 0) {
    if (!templates)
      return R"({"ok":false,"error":"template_store_unavailable"})";
    auto error = [](const std::string &reason = "invalid_template_arguments") {
      return "{\"ok\":false,\"error\":\"" + reason + "\"}";
    };
    if (action == "template_list") {
      std::string out = "{\"ok\":true,\"templates\":[";
      bool first = true;
      for (const auto &name : templates->List()) {
        Template p;
        if (!templates->Load(name, p))
          continue;
        if (!first)
          out += ",";
        first = false;
        out += TemplateSummary(name, p);
      }
      return out + "]}";
    }
    if (!d.HasMember("name") || !d["name"].IsString() || !TemplateName(d["name"].GetString()))
      return error("invalid_template_name_use_1_to_64_ASCII_letters_digits_dash_underscore");
    const std::string name = d["name"].GetString();
    Template p;
    if (action == "template_save") {
      if (!d.HasMember("rle") || !d["rle"].IsString() || !DecodeRLE(d["rle"].GetString(), p))
        return error("invalid_RLE_requires_B3_S23_header_in_bounds_cells_and_terminator");
      std::string reason;
      if (!templates->Save(name, p, &reason))
        return error(reason);
    } else if (action == "template_compose") {
      if (!d.HasMember("width") || !d["width"].IsInt() || !d.HasMember("height") || !d["height"].IsInt() ||
          !d.HasMember("parts") || !templates->Compose(d["parts"], d["width"].GetInt(), d["height"].GetInt(), p))
        return error("invalid_composition_check_source_names_transforms_bounds_and_capacity");
      std::string reason;
      if (!templates->Save(name, p, &reason))
        return error(reason);
    } else {
      if (!templates->Load(name, p))
        return error("template_not_found_or_unreadable");
      if (action == "template_place") {
        if (!d.HasMember("x") || !d["x"].IsInt() || !d.HasMember("y") || !d["y"].IsInt())
          return error();
        int x = d["x"].GetInt(), y = d["y"].GetInt();
        if (x < -8192 || y < -8192 || x > 8192 - p.width || y > 8192 - p.height)
          return error("template_outside_canvas_bounds");
        std::string mode = "empty_only";
        if (d.HasMember("mode")) {
          if (!d["mode"].IsString())
            return error();
          mode = d["mode"].GetString();
        }
        std::vector<glm::ivec2> cells;
        cells.reserve(p.cells.size());
        for (auto c : p.cells)
          cells.push_back({x + c.first, y + c.second});
        if (!game.AgentStamp({{x, y, p.width, p.height}}, cells, mode))
          return R"({"ok":false,"error":"canvas_busy_or_nonempty_or_invalid_mode","applied":false})";
        game.AgentFit(x, y, p.width, p.height);
      } else if (action != "template_info")
        return error();
    }
    return TemplateSummary(name, p);
  }
  rapidjson::StringBuffer buffer;
  rapidjson::Writer<rapidjson::StringBuffer> w(buffer);
  w.StartObject();
  bool ok = false;
  if (action == "state") {
    const auto s = game.GetAgentState();
    w.Key("playing");
    w.Bool(s.playing);
    w.Key("speed_level");
    w.Int(s.speed);
    w.Key("periodic");
    w.Bool(s.periodic);
    w.Key("zoom");
    w.Double(s.zoom);
    w.Key("simulation_steps");
    w.Uint64(s.simulation_steps);
    w.Key("world_size");
    w.Int(16384);
    w.Key("coordinate_system");
    w.String("center origin; x right, y down; [-8192,8191]");
    ok = true;
  } else if (action == "edit" && d.HasMember("cells") && d["cells"].IsArray() && d["cells"].Size() <= 4096) {
    std::vector<glm::ivec3> cells;
    bool valid = true;
    for (const auto &c : d["cells"].GetArray()) {
      if (!c.IsArray() || c.Size() != 3 || !c[0].IsInt() || !c[1].IsInt() || !c[2].IsInt()) {
        valid = false;
        break;
      }
      cells.push_back({c[0].GetInt(), c[1].GetInt(), c[2].GetInt()});
    }
    ok = valid && game.AgentEdit(cells);
    if (ok && !cells.empty()) {
      glm::ivec2 lo{cells.front()}, hi{lo};
      for (auto c : cells) {
        lo = glm::min(lo, glm::ivec2{c});
        hi = glm::max(hi, glm::ivec2{c});
      }
      game.AgentFit(lo.x, lo.y, hi.x - lo.x + 1, hi.y - lo.y + 1);
    }
  } else if (action == "summary" || action == "fit") {
    if (d.HasMember("x") && d["x"].IsInt() && d.HasMember("y") && d["y"].IsInt() && d.HasMember("width") &&
        d["width"].IsInt() && d.HasMember("height") && d["height"].IsInt()) {
      uint64_t population = 0, hash = 0;
      if (action == "fit")
        ok = game.AgentFit(d["x"].GetInt(), d["y"].GetInt(), d["width"].GetInt(), d["height"].GetInt());
      else
        ok = game.AgentRegionSummary(d["x"].GetInt(), d["y"].GetInt(), d["width"].GetInt(), d["height"].GetInt(),
                                     population, hash);
      if (ok && action == "summary") {
        game.AgentFit(d["x"].GetInt(), d["y"].GetInt(), d["width"].GetInt(), d["height"].GetInt());
        w.Key("population");
        w.Uint64(population);
        w.Key("hash");
        w.String(std::to_string(hash).c_str());
      }
    }
  } else if (action == "read") {
    double x, y, width, height;
    if (number("x", x) && number("y", y) && number("width", width) && number("height", height) && x == std::floor(x) &&
        y == std::floor(y) && width == std::floor(width) && height == std::floor(height) && std::abs(x) <= 8192 &&
        std::abs(y) <= 8192 && width >= 1 && height >= 1 && width <= 64 && height <= 64) {
      std::vector<glm::ivec2> cells;
      ok = game.AgentRead(int(x), int(y), int(width), int(height), cells);
      if (ok) {
        game.AgentFit(int(x), int(y), int(width), int(height));
        w.Key("alive");
        w.StartArray();
        for (auto c : cells) {
          w.StartArray();
          w.Int(c.x);
          w.Int(c.y);
          w.EndArray();
        }
        w.EndArray();
      }
    }
  } else {
    double value = 0, x = 0, y = 0;
    bool valid = action == "reset" || action == "randomize" || number("value", value);
    if (action == "view")
      valid = valid && number("x", x) && number("y", y);
    if (valid)
      ok = game.AgentControl(action, value, x, y);
    if (ok && (action == "reset" || action == "randomize")) {
      w.Key("status");
      w.String("awaiting_user_confirmation; no change applied yet");
    }
  }
  w.Key("ok");
  w.Bool(ok);
  if (!ok) {
    w.Key("error");
    w.String("invalid_arguments_or_canvas_busy");
  }
  w.EndObject();
  return buffer.GetString();
}
}  // namespace mobile_agent
