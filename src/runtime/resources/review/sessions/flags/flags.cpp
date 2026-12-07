module telar.runtime.resources.review.sessions.flags;

import std;
import telar.base.ds;
import telar.base.history.secrets;
import telar.base.memory.allocators;
import telar.lua;
import telar.runtime.resources.review.sessions.change_set;
import telar.wire.review;

namespace telar::runtime::resources::review::sessions {

  namespace {

    constexpr std::string_view config_bootstrap{
#include "config_bootstrap.inc"
    };

    constexpr std::string_view review_flags{
#include "review_flags.inc"
    };

    // What flags.lua keeps at most, what one predicate may spend on one file, and what every
    // predicate may spend on the whole change set.
    constexpr std::size_t most_flags = 16;
    constexpr std::uint64_t call_instructions = 5'000'000;
    constexpr auto call_budget = std::chrono::milliseconds{100};
    constexpr auto whole_budget = std::chrono::seconds{2};

    void setMode(lua_State* state, const char* name, std::uint32_t mode) {
      // Room for the eleven octal digits of any 32-bit mode.
      constexpr std::size_t mode_room = 12;
      ds::Array<char, mode_room> digits{};
      const auto written = std::format_to_n(digits.dataMut(), digits.size(), "{:06o}", mode);

      lua::setField(state, name, mode == 0 ? std::string_view{} : std::string_view{digits.data(), std::min<std::size_t>(static_cast<std::size_t>(written.size), digits.size())});
    }

    // Pushes the list of `file`'s lines of `kind`, and gives how many of the added ones hold a
    // secret.
    lua_Integer pushLines(lua_State* state, const ChangeSet& set, const ReviewFile& file, ReviewLineKind kind) {
      lua_Integer count = 0;
      lua_Integer secrets = 0;

      lua_createtable(state, 0, 0);
      for (const auto& hunk : set.hunks(file)) {
        for (const auto& line : set.lines(hunk)) {
          const auto text = set.text(line.text);

          if (line.kind != kind) {
            continue;
          }

          lua_pushlstring(state, text.data(), text.size());
          lua_rawseti(state, -2, ++count);
          // Secrets count in the added lines only: a removed one leaves.
          if (kind == ReviewLineKind::added) {
            const auto found = findSecret(text);

            secrets += (found && found->kind == SecretKind::token) || text.contains("PRIVATE KEY-----") ? 1 : 0;
          }
        }
      }

      return secrets;
    }

    // Pushes the table a predicate gets for `file`.
    void pushFile(lua_State* state, const ChangeSet& set, const ReviewFile& file) {
      // The fields below, for the table's room.
      constexpr int fields = 10;

      lua_createtable(state, 0, fields);
      lua::setField(state, "path", set.text(file.path));
      if (!set.text(file.old_path).empty()) {
        lua::setField(state, "old_path", set.text(file.old_path));
      }

      lua::setField(state, "status", statusName(file.status));
      lua::setField(state, "group", groupName(file.group));
      lua::setField(state, "binary", file.binary);
      setMode(state, "old_mode", file.old_mode);
      setMode(state, "new_mode", file.new_mode);

      const auto secrets = pushLines(state, set, file, ReviewLineKind::added);

      lua_setfield(state, -2, "added");
      static_cast<void>(pushLines(state, set, file, ReviewLineKind::removed));
      lua_setfield(state, -2, "removed");
      lua::setField(state, "secrets", secrets);
    }

  }

  void flagFiles(ConcurrentMemory& memory, const ChangeSet& set, const Flags& configuration, ds::String<ConcurrentMemory>& out) {
    const auto source = configuration.source;
    const auto profile = configuration.profile;

    out.clear();

    lua::Vm machine{memory};
    auto* state = machine.state();

    machine.resetBudget();
    machine.execute(config_bootstrap, "@telar/bootstrap.lua", 0);

    const lua::LocalModules<lua::ModuleDomain::configuration> modules{state, configuration.directory};

    // The merge flags.lua returns, then the configuration, or nil when it does not load.
    machine.execute(review_flags, "@telar/review_flags.lua", 1);

    const auto merge = lua_gettop(state);

    try {
      if (source.empty()) {
        lua_pushnil(state);
      } else {
        lua_getglobal(state, "telar");
        lua::JsonDecoder<ConcurrentMemory>::install(state, memory);
        lua_pop(state, 1);
        machine.execute(source, "@config.lua", 1);
      }
    } catch (const lua::Error&) {
      lua_settop(state, merge);
      lua_pushnil(state);
    }

    lua_pushlstring(state, profile.data(), profile.size());
    if (lua_pcall(state, 2, 2, 0) != LUA_OK) {
      return;
    }

    const auto names = merge;
    const auto raise = merge + 1;

    const auto count = std::min<std::size_t>(lua_rawlen(state, names), most_flags);
    // A flag that fails or runs past its budget on one file is dropped for the others.
    ds::Array<bool, most_flags> dropped{};
    const auto started = std::chrono::steady_clock::now();

    for (const auto& file : set.files()) {
      bool first = true;

      pushFile(state, set, file);

      const auto table = lua_gettop(state);

      for (std::size_t index = 0; index < count && std::chrono::steady_clock::now() - started < whole_budget; ++index) {
        lua_rawgeti(state, names, static_cast<lua_Integer>(index) + 1);

        std::size_t size = 0;
        const char* bytes = lua_tolstring(state, -1, &size);
        const std::string_view name{bytes == nullptr ? "" : bytes, bytes == nullptr ? 0 : size};

        lua_pushvalue(state, raise);
        lua_pushvalue(state, -2);
        lua_pushvalue(state, table);
        machine.resetBudget(call_instructions, call_budget);

        const bool ran = !dropped[index] && lua_pcall(state, 2, 1, 0) == LUA_OK;

        dropped.atMut(index) = dropped[index] || !ran;
        if (ran && !lua_isnil(state, -1) && !name.empty()) {
          out.append(first ? std::string_view{} : std::string_view{" "});
          out.append(name);
          first = false;
        }

        lua_settop(state, table);
      }

      lua_settop(state, raise);
      out.push('\n');
    }
  }

}
