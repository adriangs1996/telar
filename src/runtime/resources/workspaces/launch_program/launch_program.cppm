export module telar.runtime.resources.workspaces.launch_program;

import std;

export {
  namespace telar::runtime::resources::workspaces {

    std::string_view launchedProgram(std::span<const std::string_view> arguments) noexcept;

  }
}
