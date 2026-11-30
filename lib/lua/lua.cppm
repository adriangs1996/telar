module;

#include <lauxlib.h>
#include <lua.h>

export module telar.lua;

import std;
import telar.tbc;

import telar.base.text.json;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.base.text;
import telar.sys.posix;
import telar.base.ds;

// Interface: telar_lua/vm.cppm
export {
  namespace telar::runtime::lua {

    class Error : public std::exception {
      static constexpr std::size_t message_bytes = 1023;

    public:
      template <typename... Parts>
        requires std::is_constructible_v<ErrorText<message_bytes>, const Parts&...>
      [[tbc::generic]] explicit Error(const Parts&... parts) noexcept
          : message_(parts...) {}

      [[nodiscard]] const char* what() const noexcept override;

    private:
      ErrorText<message_bytes> message_;
    };

    struct Limits {
      static constexpr std::size_t default_memory_bytes = std::size_t{256} * 1024 * 1024;
      static constexpr std::uint64_t default_instructions = 50'000'000;

      std::size_t memory = default_memory_bytes;
      std::uint64_t instructions = default_instructions;
      std::chrono::nanoseconds deadline = std::chrono::seconds{2};
    };

    // The state is the C library's, reached by a pointer that never changes while the machine lives:
    // every call mutates it through that pointer, as Rust's Lua handle does through `&self`, so what a
    // value reads of it stays valid. The machine can be neither copied nor moved.
    //
    // Send, as Rust's `unsafe impl Send` would say: a state may run on any thread, one at a time,
    // so the thread that built a machine may hand it to another and not touch it again.
    // - state_ is owned: made in the constructor and closed in the destructor. What it points back
    //   to is the machine itself, its allocator's context and its hook's, which stays where it is
    //   while its owner moves; Lua keeps nothing of the thread that made it. state() lets a
    //   caller store more pointers in it: each must stay valid and move with the machine, as the
    //   configuration's modules and its decoder's concurrent allocator do; no check sees them.
    // - memory_ is a reference to the allocator the state allocates from, so the machine is Send
    //   when Memory is Sync; the marker asks Memory for Send, which every allocator that declares
    //   Send meets, as each declares Sync too (MemoryAdapter says the same).
    // - limits_, deadline_, instructions_ and used_bytes_ are values.
    // Not Sync: every call mutates the state.
    template <Allocator Memory>
    class [[tbc::shared]] [[tbc::send]] Vm {
    public:
      explicit Vm(Memory& memory, Limits limits = {});
      ~Vm();

      Vm(const Vm&) = delete;
      Vm& operator=(const Vm&) = delete;
      Vm(Vm&&) = delete;
      Vm& operator=(Vm&&) = delete;

      void resetBudget() noexcept;
      void resetBudget(std::uint64_t instructions, std::chrono::nanoseconds deadline) noexcept;
      void execute(std::string_view source, const char* name, int results = 1);
      void invoke(lua_CFunction function, void* context, int results);
      [[nodiscard]] lua_State* state() const noexcept;
      [[nodiscard]] std::size_t usedBytes() const noexcept;

    private:
      using Clock = std::chrono::steady_clock;
      static constexpr int instruction_interval = 1000;

      struct alignas(std::max_align_t) Allocation {
        std::size_t capacity;
      };

      static Vm& owner(lua_State* state) noexcept;
      static void* allocate(void* context, void* pointer, std::size_t old_size, std::size_t new_size) noexcept;
      void release(void* pointer) noexcept;
      static void instructionHook(lua_State* state, lua_Debug*);
      void check(int status);

      Memory& memory_;
      Limits limits_;
      Clock::time_point deadline_;
      std::uint64_t instructions_ = 0;
      std::size_t used_bytes_ = 0;
      lua_State* state_ = nullptr;
    };

    template <Allocator Memory>
    Vm(Memory& memory, Limits limits = {}) -> Vm<Memory>;

    extern template class Vm<Memory>;
    extern template class Vm<ConcurrentMemory>;
    extern template class Vm<ErasingMemory>;

  }
}

// Interface: telar_lua/json.cppm
export {
  namespace telar::runtime::lua {

    template <Allocator Memory>
    class JsonDecoder {
    public:
      static void install(lua_State* state, Memory& memory);

    private:
      explicit JsonDecoder(Memory& memory);

      static int decode(lua_State* state);
      void push(lua_State* state, const JsonValue& value, unsigned depth);
      void object(lua_State* state, const JsonValue& value, unsigned depth);

      static constexpr std::size_t maximum_input_bytes = std::size_t{1024} * 1024;
      static constexpr unsigned maximum_depth = 64;
      ds::String<Memory> text_;
    };

    extern template class JsonDecoder<Memory>;
    extern template class JsonDecoder<ConcurrentMemory>;
    extern template class JsonDecoder<ErasingMemory>;

  }
}

// Interface: telar_lua/local_modules.cppm
export {
  namespace telar::runtime::lua {

    enum class ModuleDomain : std::uint8_t {
      configuration,
      package,
    };

    template <ModuleDomain domain>
    class LocalModules {
    public:
      explicit LocalModules(lua_State* state, std::string_view directory);
      ~LocalModules() = default;

      LocalModules(const LocalModules&) = delete;
      LocalModules& operator=(const LocalModules&) = delete;
      LocalModules(LocalModules&&) = delete;
      LocalModules& operator=(LocalModules&&) = delete;

      [[nodiscard]] std::size_t configurationModuleCount() const noexcept
        requires(domain == ModuleDomain::configuration);

      // Generic over the caller's visitor, so it stays here and hands the walk to visitNames.
      template <typename Visitor>
      [[tbc::generic]] void visitLoadedNames(lua_State* state, Visitor&& visit) const {
        using Target = std::remove_reference_t<Visitor>;
        auto&& visitor = std::forward<Visitor>(visit);

        visitNames(state, std::addressof(visitor), [](void* target, std::string_view name) {
          [[tbc::unsafe("target is the visitor's address, which visitNames hands back unchanged while it runs")]] {
            (*static_cast<Target*>(target))(name);
          }
        });
      }

    private:
      void visitNames(lua_State* state, void* target, void (*visit)(void*, std::string_view)) const;
      static int raise(lua_State* state, const char* configuration, const char* package);
      static int require(lua_State* state);

      static constexpr int module_limit = 1024;
      FixedText<PATH_MAX> directory_;
      int cache_ = LUA_NOREF;
      int loaded_ = 0;
    };

    extern template class LocalModules<ModuleDomain::configuration>;
    extern template class LocalModules<ModuleDomain::package>;

  }
}

// Interface: telar_lua/writer.cppm
export {
  namespace telar::runtime::lua {

    // Sets field `name` of the table on top of the stack. The overloads take exactly a text, a bool or
    // a Lua integer, so another integer type is ambiguous and must say how it converts.
    void setField(lua_State* state, const char* name, std::string_view value);
    void setField(lua_State* state, const char* name, bool value);
    void setField(lua_State* state, const char* name, lua_Integer value);

    // A 64-bit identity as decimal text: past 2^63 a Lua integer would turn it negative.
    void setDecimal(lua_State* state, const char* name, std::uint64_t value);

    // Replaces the table on top of the stack with a read-only view of it: reads reach the table,
    // writes raise `message`, and the view's metatable stays hidden.
    void pushReadOnly(lua_State* state, const char* message);

  }
}

// Interface: telar_lua/value.cppm
export {
  namespace telar::runtime::lua {

    // The inclusive range a setting's number must lie in.
    template <typename Number>
    struct Bounds {
      Number minimum;
      Number maximum;
    };

    class Value {
    public:
      // A value views a slot of the state; its label is its own copy.
      explicit Value(tbc::val_a<lua_State*> state, int index, std::string_view label);
      ~Value();

      Value(const Value&) = delete;
      Value& operator=(const Value&) = delete;
      Value(Value&&) = delete;
      Value& operator=(Value&&) = delete;

      // The same value under another name: a profile's tables are reported as
      // the configuration's, as diagnostics name them.
      // Another value of the same state, in region `a`; it does not view this one.
      [[nodiscard]] tbc::val_a<Value> as(std::string_view label) const;
      tbc::val_a<Value> field(const char* name) const;
      [[nodiscard]] tbc::val_a<Value> element(lua_Integer position) const;
      [[nodiscard]] tbc::val_a<Value> entry(std::string_view key) const;
      [[nodiscard]] bool present() const noexcept;
      [[nodiscard]] bool is(int type) const noexcept;
      void pushCopy() const;

      // The state's string, which outlives this slot while the table that holds it does.
      [[nodiscard]] tbc::val_a<std::string_view> string() const;

      [[nodiscard]] bool boolean(bool fallback) const;
      [[nodiscard]] lua_Integer integer() const;
      [[nodiscard]] ds::Option<lua_Integer> asInteger() const noexcept;
      [[nodiscard]] std::uint64_t boundedInteger(std::uint64_t fallback, Bounds<std::uint64_t> bounds) const;
      [[nodiscard]] double boundedNumber(double fallback, Bounds<double> bounds) const;
      void onlyFields(std::initializer_list<std::string_view> allowed, bool allow_children = false) const;
      void onlyFields(std::span<const std::string_view> allowed, bool allow_children = false) const;
      [[nodiscard]] std::size_t arraySize() const;
      [[nodiscard]] std::size_t listLength() const;

      // Generic over the caller's consumer, so it stays here and hands the walk to visitFields.
      template <typename Consumer>
      [[tbc::generic]] void eachField(Consumer&& consume) const {
        using Target = std::remove_reference_t<Consumer>;
        auto&& consumer = std::forward<Consumer>(consume);

        visitFields(std::addressof(consumer), [](void* target, std::string_view name, const Value& value) {
          [[tbc::unsafe("target is the consumer's address, which visitFields hands back unchanged while it runs")]] {
            (*static_cast<Target*>(target))(name, value);
          }
        });
      }

      // Throws an error naming this value's path, then the parts of the message.
      template <typename... Parts>
      [[noreturn]] [[tbc::generic]] void fail(const Parts&... parts) const {
        throw Error{label_.view(), " ", parts...};
      }

    private:
      Value(const Value& parent, std::string_view key);

      // A field names its whole path in diagnostics: config.client.sidebar.visible.
      Value(const Value& parent, const char* name);

      Value(const Value& parent, lua_Integer position);

      void visitFields(void* target, void (*consume)(void*, std::string_view, const Value&)) const;
      void require(int type, const char* message) const;

      tbc::val_a<lua_State*> state_;
      int index_;
      int restored_top_;
      // The value's path, for errors only: a deep path is cut rather than allocated.
      static constexpr std::size_t label_bytes = 255;
      ErrorText<label_bytes> label_;
    };

  }
}

// The C headers stay in this global module fragment only; importers reach the Lua API through
// these declarations instead of including them.
export {
  using ::lua_CFunction;
  using ::lua_Integer;
  using ::lua_State;

  using ::lua_absindex;
  using ::lua_checkstack;
  using ::lua_createtable;
  using ::lua_error;
  using ::lua_getfield;
  using ::lua_getglobal;
  using ::lua_geti;
  using ::lua_gettop;
  using ::lua_pushboolean;
  using ::lua_pushcclosure;
  using ::lua_pushinteger;
  using ::lua_pushlightuserdata;
  using ::lua_pushlstring;
  using ::lua_pushnil;
  using ::lua_pushvalue;
  using ::lua_rawgeti;
  using ::lua_rawlen;
  using ::lua_rawseti;
  using ::lua_setfield;
  using ::lua_setglobal;
  using ::lua_seti;
  using ::lua_settop;
  using ::lua_tointegerx;
  using ::lua_tolstring;
  using ::lua_touserdata;
  using ::lua_type;
  using ::luaL_error;
  using ::luaL_loadbufferx;
  using ::luaL_ref;
  using ::luaL_unref;
}

// Macros do not cross an import. Each constant the tree reads is captured while the headers still
// define it, undefined, and exported under its own name, so `LUA_NOREF` reads the same to an
// importer that includes the header and to one that only imports this module. The function-like
// macros are functions defined in lua.cpp, where the macros are.
// NOLINTNEXTLINE(cppcoreguidelines-macro-usage): only a macro can read a macro's value before the header's #undef.
#define TELAR_LUA_CONSTANTS(X) \
  X(LUA_NOREF)                 \
  X(LUA_OK)                    \
  X(LUA_REGISTRYINDEX)         \
  X(LUA_TBOOLEAN)              \
  X(LUA_TFUNCTION)             \
  X(LUA_TSTRING)               \
  X(LUA_TTABLE)

namespace telar::runtime::lua::captured {

#define TELAR_LUA_CAPTURE(name) inline constexpr auto name##_ = name;
  TELAR_LUA_CONSTANTS(TELAR_LUA_CAPTURE)

}

#undef LUA_NOREF
#undef LUA_OK
#undef LUA_REGISTRYINDEX
#undef LUA_TBOOLEAN
#undef LUA_TFUNCTION
#undef LUA_TSTRING
#undef LUA_TTABLE
#undef lua_call
#undef lua_isfunction
#undef lua_isnil
#undef lua_istable
#undef lua_newtable
#undef lua_pcall
#undef lua_pop
#undef lua_pushcfunction
#undef lua_pushliteral
#undef lua_remove
#undef lua_replace
#undef lua_tointeger
#undef lua_tostring
#undef lua_upvalueindex

#define TELAR_LUA_CONSTANT(name) inline constexpr auto name = telar::runtime::lua::captured::name##_;

// NOLINTBEGIN(readability-identifier-naming): each constant and function keeps the name of the header's macro it replaces.
export {
  TELAR_LUA_CONSTANTS(TELAR_LUA_CONSTANT)

  void lua_call(lua_State* state, int arguments, int results);
  bool lua_isfunction(lua_State* state, int index);
  bool lua_isnil(lua_State* state, int index);
  bool lua_istable(lua_State* state, int index);
  void lua_newtable(lua_State* state);
  int lua_pcall(lua_State* state, int arguments, int results, int handler);
  void lua_pop(lua_State* state, int count);
  void lua_pushcfunction(lua_State* state, lua_CFunction function);
  const char* lua_pushliteral(lua_State* state, const char* text);
  void lua_remove(lua_State* state, int index);
  void lua_replace(lua_State* state, int index);
  lua_Integer lua_tointeger(lua_State* state, int index);
  const char* lua_tostring(lua_State* state, int index);

  constexpr int lua_upvalueindex(int index) noexcept {
    return LUA_REGISTRYINDEX - index;
  }
}
// NOLINTEND(readability-identifier-naming)
