// CHECKS: lifetime,bounds,safety
#include "support.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <future>
#include <new>
#include <stop_token>
#include <string>
#include <string_view>
#include <thread>

// The guarantees of docs/rust-parity.md, one pair per obligation: what safe Rust rejects, and the
// closest code it accepts. The containers have the shape of telar::ds, whose reads are const and
// whose mutations each have a name, so a call is known by its declaration as every project call is.
// telar::ds's shape: the checks know its containers trap an index out of range.
namespace telar::ds {
  template <typename Value>
  class Vec {
  public:
    [[nodiscard]] const Value& operator[](std::size_t index) const noexcept;
    [[nodiscard]] Value& atMut(std::size_t index) noexcept;
    [[nodiscard]] const Value& front() const noexcept;
    [[nodiscard]] const Value& back() const noexcept;
    [[nodiscard]] std::size_t size() const noexcept;
    [[nodiscard]] const Value* data() const noexcept;
    [[tbc::unchecked("the caller keeps every write within size() and no borrow of an element live")]] [[nodiscard]] Value* dataMut() noexcept;
    void push(Value value);
    void pop() noexcept;
    void erase(std::size_t index) noexcept;
    void clear() noexcept;

  private:
    Value* items_ = nullptr;
    std::size_t size_ = 0;
  };
}

// Qt's calls that run a callable on another thread, with their shape.
namespace QtConcurrent {
  template <typename Task>
  void run(Task task) {
    spec::read(&task);
  }

  template <typename Pool, typename Task>
  void run(Pool* pool, Task task) {
    spec::read(pool);
    spec::read(&task);
  }
}

class QThreadPool {
public:
  template <typename Task>
  void start(Task task) {
    spec::read(&task);
  }

  template <typename Task>
  bool tryStart(Task task) {
    spec::read(&task);
    return true;
  }
};

// Qt's value classes: QString owns its data through an atomic count, QVariant may hold anything.
class QString {
public:
  QString();
  ~QString();
  QString(const QString& other);

private:
  void* data_;
};

class QVariant {
public:
  QVariant();
  ~QVariant();
  QVariant(const QVariant& other);

private:
  void* data_;
};

class QThread {
public:
  template <typename Task>
  static QThread* create(Task task) {
    spec::read(&task);
    return nullptr;
  }
};

// A Memory that any number of threads may call at once, as telar's ConcurrentMemory.
class [[tbc::shared]] [[tbc::send]] [[tbc::sync]] SharedArena {
public:
  void* allocate(std::size_t size);
};

namespace parity {
  template <typename Value>
  using Vec = telar::ds::Vec<Value>;

  class Text {
  public:
    [[nodiscard]] std::string_view view() const noexcept;
    void append(std::string_view text);
    void remove(std::size_t index, std::size_t count) noexcept;

  private:
    char* bytes_ = nullptr;
  };

  template <typename Signature>
  class Function;

  template <typename Result, typename... Arguments>
  class [[tbc::not_send]] [[tbc::not_sync]] Function<Result(Arguments...)> {
  public:
    // A lambda's type has no linkage, so a template that takes one is defined here. Callers know
    // it by its declaration all the same.
    template <typename Callable>
    Function(Callable callable) { // NOLINT(google-explicit-constructor): converts as std::function does
      spec::read(&callable);
    }

    ~Function();
    Result operator()(Arguments... arguments);
  };

  // Runs the task on another thread, as std::thread::spawn does: the task must be Send and own or
  // borrow only static storage.
  template <typename Task>
  void spawn([[tbc::spawns]] Task task) {
    spec::read(&task);
  }

  // Rc's shape: a count it does not synchronize.
  struct [[tbc::not_send]] [[tbc::not_sync]] Counted {
    int* count = nullptr;
  };

  struct Plain {
    int value;
  };

  struct Holder {
    const std::string& text;
  };

  enum Kind {
    first_kind,
    second_kind,
  };

  void mutate(Vec<int>& values);
  void consume(std::string text);
  // A function with C language linkage, which safe code calls only through a contract.
  extern "C" int c_function(int value);
  void inspect(const Vec<int>& values);

  [[tbc::unchecked("value is a valid index")]] int unchecked(int value);

  inline int counter = 0;
  inline std::atomic<int> shared_counter{0};
}

// ---------------------------------------------------------------------------------------------
// G1: no access to storage that is dead, freed or moved from.

// CASE: parity.g1.return_local_address
// PAIR: parity.g1.return_address
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: A function never returns the address of its own local.
// SCENARIO: The local dies at the return, as in Rust's E0515; reported at the return.
int* parityReturnLocalAddress() {
  int value = 1;

  return &value; // expected-error [tbc-dangling-borrow]
}

// END CASE

// CASE: parity.g1.return_parameter_address
// PAIR: parity.g1.return_address
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: The address of a referent the caller owns may be returned.
// SCENARIO: Elision ties the result to the parameter; accept.
int* parityReturnParameterAddress(int& value) {
  return &value;
}

// END CASE

// CASE: parity.g1.block_escape
// PAIR: parity.g1.block_scope
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: A pointer to a block's local is not used after the block ends.
// SCENARIO: The read after the block uses storage that is gone, as in Rust's E0597.
int parityBlockEscape() {
  int* pointer = nullptr;
  {
    int value = 1;

    pointer = &value;
  } // expected-error [tbc-invalidated-borrow]
  return *pointer;
}

// END CASE

// CASE: parity.g1.block_scope_read_inside
// PAIR: parity.g1.block_scope
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: A pointer to a block's local may be used inside the block.
// SCENARIO: The last use precedes the end of the local; accept.
int parityBlockScopeReadInside() {
  int result = 0;
  {
    int value = 1;
    const int* pointer = &value;

    result = *pointer;
  }
  return result;
}

// END CASE

// CASE: parity.g1.new_delete
// PAIR: parity.g1.manual_ownership
// SOURCE: lib/tbc/docs/rust-parity.md :: U1
// STATUS: implemented
// CONTRACT: new and delete are unsafe operations: the checker does not follow the ownership they create.
// SCENARIO: The use after delete is undefined; safe code owns through ds::Box, so both operations are rejected.
int parityNewDelete() {
  auto* plain = new parity::Plain{1}; // expected-error [tbc-unsafe-operation]
  delete plain;                       // expected-error [tbc-unsafe-operation]
  return plain->value;
}

// END CASE

// CASE: parity.g1.new_delete_in_unsafe
// PAIR: parity.g1.manual_ownership
// SOURCE: lib/tbc/docs/rust-parity.md :: U1
// STATUS: implemented
// CONTRACT: Inside an unsafe region, new and delete are allowed; the region upholds the ownership.
// SCENARIO: The value is read before the delete; accept.
int parityNewDeleteInUnsafe() {
  [[tbc::unsafe("the object is read before it is deleted and nothing else holds it")]] {
    auto* plain = new parity::Plain{1};
    const int value = plain->value;

    delete plain;
    return value;
  }
}

// END CASE

// CASE: parity.g1.malloc_free
// PAIR: parity.g1.raw_memory
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: The C functions over raw memory are unsafe operations.
// SCENARIO: The checker does not follow what malloc returns nor what free ends, so both calls are rejected outside unsafe.
int parityMallocFree() {
  void* block = std::malloc(sizeof(int)); // expected-error [tbc-unsafe-operation]
  std::free(block);                       // expected-error [tbc-unsafe-operation]
  return 0;
}

// END CASE

// CASE: parity.g1.malloc_free_in_unsafe
// PAIR: parity.g1.raw_memory
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: Inside an unsafe region, the C memory functions are allowed.
// SCENARIO: The block frees what it allocated; accept.
int parityMallocFreeInUnsafe() {
  [[tbc::unsafe("the block frees the allocation it made and keeps no pointer to it")]] {
    void* block = std::malloc(sizeof(int));

    std::free(block);
  }
  return 0;
}

// END CASE

// CASE: parity.g1.element_then_pop
// PAIR: parity.g1.pop
// SOURCE: lib/base/ds/ds.cppm :: Vec::pop
// STATUS: implemented
// CONTRACT: A mutating method lends the container exclusively and ends the borrows of its elements.
// SCENARIO: The borrowed element is read after pop, as in Rust's E0502.
int parityElementThenPop(parity::Vec<int>& values) {
  const int& last = values.back();

  values.pop(); // expected-error [tbc-invalidated-borrow]
  return last;
}

// END CASE

// CASE: parity.g1.copy_then_pop
// PAIR: parity.g1.pop
// SOURCE: lib/base/ds/ds.cppm :: Vec::pop
// STATUS: implemented
// CONTRACT: A copy of an element does not borrow the container.
// SCENARIO: The value is copied before pop; accept.
int parityCopyThenPop(parity::Vec<int>& values) {
  const int last = values.back();

  values.pop();
  return last;
}

// END CASE

// CASE: parity.g1.element_then_erase
// PAIR: parity.g1.erase
// SOURCE: lib/base/ds/ds.cppm :: Vec::erase
// STATUS: implemented
// CONTRACT: Erasing at a position ends the borrows of every element.
// SCENARIO: The element borrowed before erase is read after it.
int parityElementThenErase(parity::Vec<int>& values) {
  const int& last = values.back();

  values.erase(0); // expected-error [tbc-invalidated-borrow]
  return last;
}

// END CASE

// CASE: parity.g1.read_then_erase
// PAIR: parity.g1.erase
// SOURCE: lib/base/ds/ds.cppm :: Vec::erase
// STATUS: implemented
// CONTRACT: A borrow that ends before erase does not conflict with it.
// SCENARIO: The element is read through the container after erase; accept.
int parityReadThenErase(parity::Vec<int>& values) {
  values.erase(0);
  return values.back();
}

// END CASE

// CASE: parity.g1.view_then_append
// PAIR: parity.g1.append
// SOURCE: lib/base/ds/ds.cppm :: String::append
// STATUS: implemented
// CONTRACT: Appending to a text ends the views of its bytes.
// SCENARIO: The view taken before append is read after it.
char parityViewThenAppend(parity::Text& text) {
  const std::string_view view = text.view();

  text.append("x"); // expected-error [tbc-invalidated-borrow]
  return view.front();
}

// END CASE

// CASE: parity.g1.read_then_append
// PAIR: parity.g1.append
// SOURCE: lib/base/ds/ds.cppm :: String::append
// STATUS: implemented
// CONTRACT: A byte copied out of a view outlives the view.
// SCENARIO: The byte is copied before append; accept.
char parityReadThenAppend(parity::Text& text) {
  const char first = text.view().front();

  text.append("x");
  return first;
}

// END CASE

// CASE: parity.g1.view_then_remove
// PAIR: parity.g1.remove
// SOURCE: lib/base/ds/ds.cppm :: String::remove
// STATUS: implemented
// CONTRACT: Removing bytes ends the views of the text.
// SCENARIO: The view is read after remove.
char parityViewThenRemove(parity::Text& text) {
  const std::string_view view = text.view();

  text.remove(0, 1); // expected-error [tbc-invalidated-borrow]
  return view.front();
}

// END CASE

// CASE: parity.g1.view_after_remove
// PAIR: parity.g1.remove
// SOURCE: lib/base/ds/ds.cppm :: String::remove
// STATUS: implemented
// CONTRACT: A view taken after remove sees the new text.
// SCENARIO: The view is taken after the mutation; accept.
char parityViewAfterRemove(parity::Text& text) {
  text.remove(0, 1);
  return text.view().front();
}

// END CASE

// CASE: parity.g1.closure_holds_loan
// PAIR: parity.g1.closure_loan
// SOURCE: lib/base/ds/ds.cppm :: Function
// STATUS: implemented
// CONTRACT: A closure that captures a place by reference and mutates it holds an exclusive loan of the place while it is live, as a Rust closure does.
// SCENARIO: The container is accessed while the closure that clears it is live, as in Rust's E0502; reported at the access.
int parityClosureHoldsLoan(parity::Vec<int>& values) {
  parity::Function<void()> clear = [&values] {
    values.clear();
  };
  const int& first = values.front(); // expected-error [tbc-conflicting-access]

  clear();
  return first;
}

// END CASE

// CASE: parity.g1.closure_ended
// PAIR: parity.g1.closure_loan
// SOURCE: lib/base/ds/ds.cppm :: Function
// STATUS: implemented
// CONTRACT: A closure's loan ends when the closure is destroyed.
// SCENARIO: The closure is called and destroyed before the element is borrowed; accept.
int parityClosureEnded(parity::Vec<int>& values) {
  {
    parity::Function<void()> clear = [&values] {
      values.clear();
    };

    clear();
  }
  return values.size() == 0 ? 0 : values.front();
}

// END CASE

// CASE: parity.g1.function_pointer_mutates
// PAIR: parity.g1.function_pointer
// SOURCE: lib/tbc/linter/lifetime_analysis.cpp :: applyCall
// STATUS: implemented
// CONTRACT: A call through a function reference or pointer has the effects its pointee type declares.
// SCENARIO: The pointee takes the container mutably, so the call ends the borrow of its element.
int parityFunctionPointerMutates(void (&callback)(parity::Vec<int>&), parity::Vec<int>& values) {
  const int& first = values.front();

  callback(values); // expected-error [tbc-invalidated-borrow]
  return first;
}

// END CASE

// CASE: parity.g1.function_pointer_reads
// PAIR: parity.g1.function_pointer
// SOURCE: lib/tbc/linter/lifetime_analysis.cpp :: applyCall
// STATUS: implemented
// CONTRACT: A call through a pointer to a function that only reads leaves the borrows valid.
// SCENARIO: The pointee takes the container as const; accept.
int parityFunctionPointerReads(void (&callback)(const parity::Vec<int>&), const parity::Vec<int>& values) {
  const int& first = values.front();

  callback(values);
  return first;
}

// END CASE

// CASE: parity.g1.spawn_borrows_local
// PAIR: parity.g1.spawn_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A task run on another thread borrows only static storage, as thread::spawn requires 'static.
// SCENARIO: The task captures a local by reference, as in Rust's E0373.
void paritySpawnBorrowsLocal() {
  int count = 0;

  parity::spawn([&count] { // expected-error [tbc-escaping-capture]
    ++count;
  });
}

// END CASE

// CASE: parity.g1.spawn_owns_copy
// PAIR: parity.g1.spawn_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A task that owns copies of what it uses may run on another thread.
// SCENARIO: The local is captured by value; accept.
void paritySpawnOwnsCopy() {
  int count = 0;

  parity::spawn([count]() mutable {
    ++count;
  });
}

// END CASE

// CASE: parity.g1.async_borrows_local
// PAIR: parity.g1.async_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: std::async runs its task on another thread, which borrows only static storage, as std::thread's does.
// SCENARIO: The task captures a local by reference.
void parityAsyncBorrowsLocal() {
  int count = 0;
  auto pending = std::async(std::launch::async, [&count] { // expected-error [tbc-escaping-capture]
    return ++count;
  });

  spec::read(&pending);
}

// END CASE

// CASE: parity.g1.async_owns_copy
// PAIR: parity.g1.async_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A std::async task that owns copies of what it uses may run on another thread; the launch policy is not the task.
// SCENARIO: The local is captured by value; accept.
void parityAsyncOwnsCopy() {
  const int count = 0;
  auto pending = std::async(std::launch::async, [count] {
    return count + 1;
  });

  spec::read(&pending);
}

// END CASE

// CASE: parity.g1.qt_run_borrows_local
// PAIR: parity.g1.qt_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: QtConcurrent::run and QThreadPool::start run their task on another thread, which borrows only static storage.
// SCENARIO: The task captures a local by reference.
void parityQtRunBorrowsLocal() {
  int count = 0;

  QtConcurrent::run([&count] { // expected-error [tbc-escaping-capture]
    ++count;
  });
}

// END CASE

// CASE: parity.g1.qt_run_owns_copy
// PAIR: parity.g1.qt_lifetime
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A task that owns copies of what it uses may run on a Qt pool; the pool it is given is not the task.
// SCENARIO: The local is captured by value, on a pool and on QThreadPool::start; accept.
void parityQtRunOwnsCopy(QThreadPool& pool) {
  int count = 0;

  QtConcurrent::run(&pool, [count]() mutable {
    ++count;
  });
  pool.start([count]() mutable {
    ++count;
  });
}

// END CASE

// CASE: parity.g1.spawn_unchecked_borrows
// PAIR: parity.g1.spawn_unchecked
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: Inside an unsafe region a task may borrow, as Rust's unsafe Builder::spawn_unchecked lifts 'static; the reason says why the borrow outlives it.
// SCENARIO: The thread is joined before the local ends; accept.
void paritySpawnUncheckedBorrows() {
  int count = 0;

  [[tbc::unsafe("the thread is joined before count goes out of scope")]] {
    std::thread worker([&count] {
      ++count;
    });
    worker.join();
  }
}

// END CASE

// CASE: parity.g1.spawn_unchecked_not_send
// PAIR: parity.g1.spawn_unchecked
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: An unsafe region does not lift Send, as spawn_unchecked still requires F: Send.
// SCENARIO: The task owns a Counted, which is not Send.
void paritySpawnUncheckedNotSend(parity::Counted counted) {
  [[tbc::unsafe("the task owns what it uses")]] {
    parity::spawn([counted] { // expected-error [tbc-not-send]
      spec::read(counted.count);
    });
  }
}

// END CASE

// CASE: parity.g5.qt_owner_send
// PAIR: parity.g5.qt_values
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: Qt's implicitly shared value classes own their data and may move to another thread.
// SCENARIO: A QString captured by value runs on QThread::create; accept.
void parityQtOwnerSend(const QString& text) {
  QThread::create([text] {
    spec::read(&text);
  });
}

// END CASE

// CASE: parity.g5.qt_variant_not_send
// PAIR: parity.g5.qt_values
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A QVariant may hold a type bound to its thread, so it is not among the owners that may cross.
// SCENARIO: A QVariant captured by value goes to QThreadPool::tryStart.
void parityQtVariantNotSend(QThreadPool& pool, const QVariant& value) {
  pool.tryStart([value] { // expected-error [tbc-escaping-capture]
    spec::read(&value);
  });
}

// END CASE

// CASE: parity.g5.shared_send_by_reference
// PAIR: parity.g5.shared_reference
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A reference to a Sync type is Send, as Rust's &T; the unsafe region says why it outlives the task.
// SCENARIO: A task takes a declared Send and Sync arena by reference, joined before it goes; accept.
void paritySharedSendByReference(SharedArena& arena) {
  [[tbc::unsafe("the thread is joined before arena goes")]] {
    std::thread worker([&shared = arena] {
      spec::read(shared.allocate(1));
    });
    worker.join();
  }
}

// END CASE

// CASE: parity.g5.shared_pointer_not_send
// PAIR: parity.g5.shared_reference
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A raw pointer is not Send, as Rust's *mut T, whatever it points to.
// SCENARIO: The same task takes the arena through a pointer.
void paritySharedPointerNotSend(SharedArena& arena) {
  [[tbc::unsafe("the thread is joined before arena goes")]] {
    std::thread worker([pointer = &arena] { // expected-error [tbc-not-send]
      spec::read(pointer->allocate(1));
    });
    worker.join();
  }
}

// END CASE

// CASE: parity.g5.stop_token_send
// PAIR: parity.g5.stop_token
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A stop_token shares its state through an atomic count and is Send.
// SCENARIO: A task owns a copy of a stop_token; accept.
void parityStopTokenSend(std::stop_source& source) {
  parity::spawn([token = source.get_token()] {
    spec::read(&token);
  });
}

// END CASE

// CASE: parity.g5.duration_send
// PAIR: parity.g5.nested_standard
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A duration holds one count of its Rep, and a time point one duration, so each has its Rep's traits.
// SCENARIO: A task owns a std::chrono::milliseconds and a steady_clock time point; accept.
void parityDurationSend() {
  parity::spawn([timeout = std::chrono::milliseconds{5}, start = std::chrono::steady_clock::time_point{}] {
    spec::read(&timeout);
    spec::read(&start);
  });
}

// END CASE

// CASE: parity.g5.nested_standard_not_send
// PAIR: parity.g5.nested_standard
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A standard type in a namespace nested in std is standard too, so it is not Send until migrated, though its fields would be.
// SCENARIO: A task owns a std::filesystem::file_status, which holds two enumerations; reject.
void parityNestedStandardNotSend(const std::filesystem::file_status& status) {
  parity::spawn([copy = status] { // expected-error [tbc-not-send]
    spec::read(&copy);
  });
}

// END CASE

// CASE: parity.g5.duration_of_counted_not_send
// PAIR: parity.g5.nested_standard
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A duration is Send only when its Rep is.
// SCENARIO: A task owns a duration whose Rep is Counted, which is not Send; reject.
void parityDurationOfCountedNotSend() {
  parity::spawn([span = std::chrono::duration<parity::Counted>{}] { // expected-error [tbc-not-send]
    spec::read(&span);
  });
}

// END CASE

// CASE: parity.g5.stop_source_mutable
// PAIR: parity.g5.stop_token
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A stop_source's assignment is not free of data races, so a const path may not reassign a mutable one, as it may not a mutex.
// SCENARIO: A mutable stop_source field, which a const method could reassign.
struct ParityStopCache {
  mutable std::stop_source source; // expected-error [tbc-mutable-member]
};

// END CASE

// CASE: parity.g5.async_result_not_send
// PAIR: parity.g5.async_result
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: What a task returns comes back from another thread, so it is Send, as spawn requires T: Send.
// SCENARIO: std::async returns a Counted, which is not Send.
void parityAsyncResultNotSend() {
  auto pending = std::async(std::launch::async, [] { // expected-error [tbc-not-send]
    return parity::Counted{};
  });

  spec::read(&pending);
}

// END CASE

// CASE: parity.g5.async_result_send
// PAIR: parity.g5.async_result
// SOURCE: lib/tbc/docs/rust-parity.md :: spawns
// STATUS: implemented
// CONTRACT: A task may return a Send value.
// SCENARIO: std::async returns an int; accept.
void parityAsyncResultSend() {
  auto pending = std::async(std::launch::async, [] {
    return 1;
  });

  spec::read(&pending);
}

// END CASE

// CASE: parity.g1.explicit_destructor
// PAIR: parity.g1.destructor
// SOURCE: lib/tbc/docs/rust-parity.md :: U7
// STATUS: implemented
// CONTRACT: An explicit destructor call is an unsafe operation: the object stays live to the checker.
// SCENARIO: The destroyed object would be destroyed again at its scope's end.
void parityExplicitDestructor() {
  std::string text = "a";

  text.~basic_string(); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g1.scope_destroys
// PAIR: parity.g1.destructor
// SOURCE: lib/tbc/docs/rust-parity.md :: U7
// STATUS: implemented
// CONTRACT: The scope's end destroys an object once.
// SCENARIO: No explicit call; accept.
void parityScopeDestroys() {
  const std::string text = "a";

  spec::observe(text);
}

// END CASE

// CASE: parity.g1.aggregate_keeps_temporary
// PAIR: parity.g1.aggregate_reference
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: A reference member bound to a temporary by parenthesized initialization dies with the temporary at the end of the full expression; braces would extend it.
// SCENARIO: The aggregate's reference is read after its temporary is gone, as in Rust's E0716.
std::size_t parityAggregateKeepsTemporary() {
  const parity::Holder holder(std::string("a")); // expected-error [tbc-dangling-borrow]

  return holder.text.size();
}

// END CASE

// CASE: parity.g1.aggregate_keeps_local
// PAIR: parity.g1.aggregate_reference
// SOURCE: lib/tbc/docs/rust-parity.md :: G1
// STATUS: implemented
// CONTRACT: A reference member bound to a named local stays valid while the local lives.
// SCENARIO: The local outlives the aggregate; accept.
std::size_t parityAggregateKeepsLocal() {
  const std::string text = "a";
  const parity::Holder holder{text};

  return holder.text.size();
}

// END CASE

// CASE: parity.g1.use_after_move
// PAIR: parity.g1.move
// SOURCE: lib/tbc/docs/rust-parity.md :: D2
// STATUS: implemented
// CONTRACT: A moved-from place is not read before it is assigned again.
// SCENARIO: The source is read after the move, as in Rust's E0382.
std::size_t parityUseAfterMove(std::string text) {
  const std::string moved = std::move(text);

  return text.size() + moved.size(); // expected-error [tbc-use-after-move]
}

// END CASE

// CASE: parity.g1.assign_after_move
// PAIR: parity.g1.move
// SOURCE: lib/tbc/docs/rust-parity.md :: D2
// STATUS: implemented
// CONTRACT: Assigning a moved-from place makes it readable again.
// SCENARIO: The source is assigned before it is read; accept.
std::size_t parityAssignAfterMove(std::string text) {
  const std::string moved = std::move(text);

  text = "b";
  return text.size() + moved.size();
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G2: every access is in bounds or traps.

// CASE: parity.g2.pointer_subscript
// PAIR: parity.g2.pointer_arithmetic
// SOURCE: lib/tbc/docs/rust-parity.md :: U5
// STATUS: implemented
// CONTRACT: Indexing a raw pointer is pointer arithmetic, an unsafe operation; a slice is indexed instead.
// SCENARIO: The index has no bound the pointer carries.
int parityPointerSubscript(const int* values, int index) {
  return values[index]; // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g2.pointer_subscript_in_unsafe
// PAIR: parity.g2.pointer_arithmetic
// SOURCE: lib/tbc/docs/rust-parity.md :: U5
// STATUS: implemented
// CONTRACT: Inside an unsafe region, pointer arithmetic is allowed.
// SCENARIO: The caller's contract bounds the index; accept.
int parityPointerSubscriptInUnsafe(const int* values, int index) {
  [[tbc::unsafe("the caller passes an index below the length of values")]] {
    return values[index];
  }
}

// END CASE

// CASE: parity.g2.pointer_offset
// PAIR: parity.g2.pointer_offset
// SOURCE: lib/tbc/docs/rust-parity.md :: U5
// STATUS: implemented
// CONTRACT: Adding to a pointer is an unsafe operation.
// SCENARIO: The offset pointer may be past the object.
const int* parityPointerOffset(const int* values) {
  return values + 1; // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g2.container_index
// PAIR: parity.g2.pointer_offset
// SOURCE: lib/base/ds/ds.cppm :: Vec::operator[]
// STATUS: implemented
// CONTRACT: A ds index is checked in every build, as Rust's is, so bounds asks no static proof of it; a proof only removes the check.
// SCENARIO: The container's accessor traps out of bounds; accept.
int parityContainerIndex(const parity::Vec<int>& values, std::size_t index) {
  return values[index];
}

// END CASE

// CASE: parity.g2.memcpy
// PAIR: parity.g2.memcpy
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: memcpy is an unsafe operation: its length is not tied to either buffer.
// SCENARIO: The copy may overrun the destination.
void parityMemcpy(char* destination, const char* source) {
  std::memcpy(destination, source, 16); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g2.memcpy_in_unsafe
// PAIR: parity.g2.memcpy
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: Inside an unsafe region, memcpy is allowed.
// SCENARIO: The caller's contract sizes both buffers; accept.
void parityMemcpyInUnsafe(char* destination, const char* source) {
  [[tbc::unsafe("both buffers hold at least sixteen bytes and do not overlap")]] {
    std::memcpy(destination, source, 16);
  }
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G3: an exclusive loan is not aliased, and shared storage is immutable outside shared types.

// CASE: parity.g3.overlapping_arguments
// PAIR: parity.g3.overlap
// SOURCE: lib/tbc/linter/lifetime_analysis.cpp :: checkOverlap
// STATUS: implemented
// CONTRACT: A call's mutable argument does not overlap another of its arguments, so the callee may assume noalias.
// SCENARIO: The same container is passed mutably and shared.
void parityCopyInto(parity::Vec<int>& target, const parity::Vec<int>& source);

void parityOverlappingArguments(parity::Vec<int>& values) {
  parityCopyInto(values, values); // expected-error [tbc-invalidated-borrow]
}

// END CASE

// CASE: parity.g3.disjoint_arguments
// PAIR: parity.g3.overlap
// SOURCE: lib/tbc/linter/lifetime_analysis.cpp :: checkOverlap
// STATUS: implemented
// CONTRACT: Distinct objects may be passed mutably and shared to one call.
// SCENARIO: Two containers; accept.
void parityDisjointArguments(parity::Vec<int>& target, const parity::Vec<int>& source) {
  parityCopyInto(target, source);
}

// END CASE

// CASE: parity.g3.two_mutable_references
// PAIR: parity.g3.exclusive
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: checkExclusiveBorrowsAndMoves
// STATUS: implemented
// CONTRACT: Two mutable references to one place are not live together.
// SCENARIO: The first reference is used after the second is taken, as in Rust's E0499.
int parityTwoMutableReferences() {
  int value = 0;
  int& first = value;
  int& second = value; // expected-error [tbc-conflicting-borrow]

  first = 1;
  second = 2;
  return first;
}

// END CASE

// CASE: parity.g3.sequential_mutable_references
// PAIR: parity.g3.exclusive
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: checkExclusiveBorrowsAndMoves
// STATUS: implemented
// CONTRACT: A mutable reference may be taken once the previous one is dead.
// SCENARIO: The first reference's last use precedes the second; accept.
int paritySequentialMutableReferences() {
  int value = 0;
  int& first = value;

  first = 1;

  int& second = value;

  second = 2;
  return value;
}

// END CASE

// CASE: parity.g3.const_cast
// PAIR: parity.g3.const_cast
// SOURCE: lib/tbc/linter/soundness_checks.cpp :: const_cast
// STATUS: implemented
// CONTRACT: const_cast does not turn shared access into mutation.
// SCENARIO: A write through the cast mutates frozen storage.
void parityConstCast(const int& value) {
  const_cast<int&>(value) = 1; // expected-error [tbc-const-cast]
}

// END CASE

// CASE: parity.g3.c_style_const_cast
// PAIR: parity.g3.const_cast
// SOURCE: lib/tbc/linter/soundness_checks.cpp :: const_cast
// STATUS: implemented
// CONTRACT: A C-style cast that removes const is a const_cast.
// SCENARIO: The cast hides the const_cast it performs.
void parityCStyleConstCast(const int& value) {
  ((int&)value) = 1; // expected-error [tbc-const-cast]
}

// END CASE

// CASE: parity.g3.write_through_owned_reference
// PAIR: parity.g3.const_cast
// SOURCE: lib/tbc/linter/soundness_checks.cpp :: const_cast
// STATUS: implemented
// CONTRACT: A mutable reference writes without any cast.
// SCENARIO: accept.
void parityWriteThroughOwnedReference(int& value) {
  value = 1;
}

// END CASE

// CASE: parity.g3.reinterpret_cast
// PAIR: parity.g3.reinterpret_cast
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: reinterpret_cast is an unsafe operation, as transmute is.
// SCENARIO: The cast reads a float's bytes as an int.
int parityReinterpretCast(float value) {
  return *reinterpret_cast<int*>(&value); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g3.bit_cast
// PAIR: parity.g3.reinterpret_cast
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: std::bit_cast into an integer is defined: every bit pattern is a value of an integer type.
// SCENARIO: accept.
int parityBitCast(float value) {
  return std::bit_cast<int>(value);
}

// END CASE

// CASE: parity.g3.unchecked_data
// PAIR: parity.g3.unchecked_data
// SOURCE: lib/base/ds/ds.cppm :: Vec::dataMut
// STATUS: implemented
// CONTRACT: A call to an unchecked function is an unsafe operation, as a call to an unsafe fn is.
// SCENARIO: dataMut hands out a mutable pointer the checker does not follow.
void parityUncheckedData(parity::Vec<int>& values) {
  int* items = values.dataMut(); // expected-error [tbc-unsafe-operation]

  spec::read(items);
}

// END CASE

// CASE: parity.g3.checked_element
// PAIR: parity.g3.unchecked_data
// SOURCE: lib/base/ds/ds.cppm :: Vec::atMut
// STATUS: implemented
// CONTRACT: Mutable access to one element is safe.
// SCENARIO: accept.
void parityCheckedElement(parity::Vec<int>& values) {
  values.atMut(0) = 1;
}

// END CASE

// CASE: parity.g3.mutable_global
// PAIR: parity.g3.global
// SOURCE: lib/tbc/linter/linter-soundness_checks.cppm :: mutable globals
// STATUS: implemented
// CONTRACT: A mutable global that is not Sync is not accessed, as Rust's static mut needs unsafe.
// SCENARIO: The plain int is incremented.
void parityMutableGlobal() {
  ++parity::counter; // expected-error [tbc-mutable-global]
}

// END CASE

// CASE: parity.g3.atomic_global
// PAIR: parity.g3.global
// SOURCE: lib/tbc/linter/linter-soundness_checks.cppm :: mutable globals
// STATUS: implemented
// CONTRACT: A Sync global may be shared.
// SCENARIO: The atomic is incremented; accept.
void parityAtomicGlobal() {
  parity::shared_counter.fetch_add(1);
}

// END CASE

// CASE: parity.g3.union_member
// PAIR: parity.g3.union
// SOURCE: lib/tbc/docs/rust-parity.md :: U4
// STATUS: implemented
// CONTRACT: A union member's access is an unsafe operation: the active member is not tracked.
// SCENARIO: The inactive member is read.
union ParityBits {
  int whole;
  float real;
};

int parityUnionMember() {
  ParityBits bits{.whole = 0};

  return bits.whole; // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g3.union_in_unsafe
// PAIR: parity.g3.union
// SOURCE: lib/tbc/docs/rust-parity.md :: U4
// STATUS: implemented
// CONTRACT: Inside an unsafe region, a union member may be read.
// SCENARIO: The member read is the one written; accept.
int parityUnionInUnsafe() {
  ParityBits bits{.whole = 0};

  [[tbc::unsafe("whole is the member the initializer wrote")]] {
    return bits.whole;
  }
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G4: every value read is valid for its type.

// CASE: parity.g4.uninitialized_scalar
// PAIR: parity.g4.uninitialized_scalar
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: A local is initialized before it is read.
// SCENARIO: The local is read without a value, as in Rust's E0381.
int parityUninitializedScalar() {
  int value;

  return value; // expected-error [tbc-uninitialized-read]
}

// END CASE

// CASE: parity.g4.initialized_scalar
// PAIR: parity.g4.uninitialized_scalar
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: A local assigned on every path may be read.
// SCENARIO: accept.
int parityInitializedScalar(bool flag) {
  int value;

  if (flag) {
    value = 1;
  } else {
    value = 2;
  }
  return value;
}

// END CASE

// CASE: parity.g4.uninitialized_field
// PAIR: parity.g4.uninitialized_field
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: A field without an initializer is initialized before it is read.
// SCENARIO: The aggregate is default-initialized, so its scalar field holds no value.
int parityUninitializedField() {
  parity::Plain plain;

  return plain.value; // expected-error [tbc-uninitialized-read]
}

// END CASE

// CASE: parity.g4.value_initialized_field
// PAIR: parity.g4.uninitialized_field
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: Value-initialization sets every field.
// SCENARIO: accept.
int parityValueInitializedField() {
  const parity::Plain plain{};

  return plain.value;
}

// END CASE

// CASE: parity.g4.null_parameter
// PAIR: parity.g4.null_parameter
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullability
// STATUS: implemented
// CONTRACT: A pointer parameter is Option<&T>: dereferencing it needs a proof that it is not null.
// SCENARIO: The parameter is dereferenced unguarded.
int parityNullParameter(const int* value) {
  return *value; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.guarded_parameter
// PAIR: parity.g4.null_parameter
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullability
// STATUS: implemented
// CONTRACT: A guard against null proves the dereference.
// SCENARIO: accept.
int parityGuardedParameter(const int* value) {
  if (value == nullptr) {
    return 0;
  }
  return *value;
}

// END CASE

// CASE: parity.g4.null_copy_of_parameter
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A local pointer copied from a source not proven non-null is as nullable as its source, as a copied Option<&T> is.
// SCENARIO: A copy of an unguarded parameter is dereferenced.
int parityNullCopyOfParameter(const int* value) {
  const int* const copy = value;

  return *copy; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.null_copy_of_field
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A local pointer copied from a pointer field is as nullable as the field.
// SCENARIO: A copy of a field is dereferenced unguarded.
namespace parity {
  struct PointerHolder {
    const int* value = nullptr;
  };
}

int parityNullCopyOfField(const parity::PointerHolder& holder) {
  const int* const copy = holder.value;

  return *copy; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.null_copy_of_conditional
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A conditional with a null alternative is nullable.
// SCENARIO: The pointer a conditional chooses is dereferenced unguarded.
int parityNullCopyOfConditional(const int& value, bool use) {
  const int* const chosen = use ? &value : nullptr;

  return *chosen; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.null_copy_of_call
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A local pointer a call initializes is nullable, as the call's result is.
// SCENARIO: The pointer a declared function returns is dereferenced unguarded.
const int* parityLookup(int key) noexcept;

int parityNullCopyOfCall(int key) {
  const int* const found = parityLookup(key);

  return *found; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.guarded_copy
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A copy of a guarded pointer, or a guarded copy, is proven non-null.
// SCENARIO: accept.
int parityGuardedCopy(const int* value, const parity::PointerHolder& holder) {
  if (value == nullptr) {
    return 0;
  }
  const int* const copy = value;
  const int* const field = holder.value;
  if (field == nullptr) {
    return *copy;
  }

  return *copy + *field;
}

// END CASE

// CASE: parity.g4.null_search_unchecked
// PAIR: parity.g4.null_search
// SOURCE: lib/tbc/linter/access_validity.cpp :: checkedPosition
// STATUS: implemented
// CONTRACT: A standard search's position is its range's end when it finds nothing, null for an empty range of null pointers.
// SCENARIO: The position std::find returns is dereferenced with no comparison against the end.
int paritySearchUnchecked(const int* first, const int* last, int key) {
  const int* const found = std::find(first, last, key);

  return *found; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.null_search_checked
// PAIR: parity.g4.null_search
// SOURCE: lib/tbc/linter/access_validity.cpp :: checkedPosition
// STATUS: implemented
// CONTRACT: A standard search's position compared unequal to the end of the range it searched designates an element.
// SCENARIO: accept.
int paritySearchChecked(const int* first, const int* last, int key) {
  const int* const found = std::find(first, last, key);
  if (found != last) {
    return *found;
  }

  return 0;
}

// END CASE

// CASE: parity.g4.null_traits_find
// PAIR: parity.g4.null_search
// SOURCE: lib/tbc/linter/access_validity.cpp :: checkedPosition
// STATUS: implemented
// CONTRACT: std::char_traits::find returns null when it finds nothing, so its result is nullable.
// SCENARIO: The character's position is dereferenced unguarded.
char parityTraitsFind(const char* text, std::size_t size) {
  const char* const found = std::char_traits<char>::find(text, size, 'x');

  return *found; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.null_binding
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: isUnprovenNullablePointer
// STATUS: implemented
// CONTRACT: A structured binding of a pointer names a part of another object, nullable as a field is.
// SCENARIO: The bound pointer is dereferenced unguarded.
struct ParityPointerCount {
  const int* first;
  int count;
};

int parityNullBinding(const ParityPointerCount& pair) {
  const auto [first, count] = pair;

  return *first + count; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.guarded_conditional
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullableSource
// STATUS: implemented
// CONTRACT: A conditional's alternative is read as its branch sees it: `p != nullptr ? p : &q` is never null.
// SCENARIO: accept.
int parityGuardedConditional(const int* value, const int& fallback) {
  const int* const chosen = value != nullptr ? value : &fallback;

  return *chosen;
}

// END CASE

// CASE: parity.g4.search_position
// PAIR: parity.g4.null_copy
// SOURCE: lib/tbc/linter/access_validity.cpp :: historical: standardPosition
// STATUS: implemented
// CONTRACT: A standard search returns a position in its range, an element or the end, which is null only as an empty range's end is: past the end check it designates an element.
// SCENARIO: accept.
int paritySearchPosition(int key) {
  static constexpr int table[]{1, 2, 3};
  const int* const found = std::find(std::begin(table), std::end(table), key);
  if (found == std::end(table)) {
    return 0;
  }

  return *found;
}

// END CASE

// CASE: parity.g4.null_literal
// PAIR: parity.g4.null_literal
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullability
// STATUS: implemented
// CONTRACT: A pointer known to be null is not dereferenced.
// SCENARIO: The null literal is dereferenced.
int parityNullLiteral() {
  const int* value = nullptr;

  return *value; // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.reference_parameter
// PAIR: parity.g4.null_literal
// SOURCE: lib/tbc/linter/access_validity.cpp :: nullability
// STATUS: implemented
// CONTRACT: A reference is never null.
// SCENARIO: accept.
int parityReferenceParameter(const int& value) {
  return value;
}

// END CASE

// CASE: parity.g4.integer_to_enum
// PAIR: parity.g4.enum
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: Converting an integer to an enumeration without a fixed underlying type is an unsafe operation: a value outside its range is undefined.
// SCENARIO: The integer may lie outside the enumeration's range.
parity::Kind parityIntegerToEnum(int raw) {
  return static_cast<parity::Kind>(raw); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g4.integer_to_scoped_enum
// PAIR: parity.g4.enum
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: Every value of a fixed underlying type is a valid value of its enumeration.
// SCENARIO: enum class has the fixed underlying type int; accept.
enum class ParityScoped {
  first,
  second,
};

ParityScoped parityIntegerToScopedEnum(int raw) {
  return static_cast<ParityScoped>(raw);
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G5: no data races.

// CASE: parity.g5.spawn_not_send
// PAIR: parity.g5.send
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A task run on another thread is Send: everything it owns may move between threads.
// SCENARIO: The task owns a Counted, which is not Send, as in Rust's E0277 for Rc.
void paritySpawnNotSend(parity::Counted counted) {
  parity::spawn([counted] { // expected-error [tbc-not-send]
    spec::read(counted.count);
  });
}

// END CASE

// CASE: parity.g5.spawn_send
// PAIR: parity.g5.send
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A task that owns only Send values may run on another thread.
// SCENARIO: The task owns a Plain; accept.
void paritySpawnSend(parity::Plain plain) {
  parity::spawn([plain] {
    spec::read(&plain);
  });
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G6: arithmetic wraps or traps.

// CASE: parity.g6.signed_division
// PAIR: parity.g6.division
// SOURCE: lib/tbc/docs/rust-parity.md :: Arithmetic
// STATUS: implemented
// CONTRACT: A signed division whose divisor may be -1 is proven not to divide the minimum, which no compiler flag traps.
// SCENARIO: The divisor is unknown.
int paritySignedDivision(int dividend, int divisor) {
  return dividend / divisor; // expected-error [tbc-division-overflow]
}

// END CASE

// CASE: parity.g6.constant_divisor
// PAIR: parity.g6.division
// SOURCE: lib/tbc/docs/rust-parity.md :: Arithmetic
// STATUS: implemented
// CONTRACT: A constant divisor other than -1 cannot overflow; division by zero traps.
// SCENARIO: accept.
int parityConstantDivisor(int dividend) {
  return dividend / 4;
}

// END CASE

// CASE: parity.g6.guarded_divisor
// PAIR: parity.g6.division
// SOURCE: lib/tbc/docs/rust-parity.md :: Arithmetic
// STATUS: implemented
// CONTRACT: A guard against -1 proves the division.
// SCENARIO: accept.
int parityGuardedDivisor(int dividend, int divisor) {
  if (divisor == -1) {
    return -dividend;
  }
  return dividend / divisor;
}

// END CASE

// CASE: parity.g6.wrapping_sum
// PAIR: parity.g6.division
// SOURCE: lib/tbc/docs/rust-parity.md :: D3
// STATUS: implemented
// CONTRACT: Signed overflow wraps under -fwrapv, as Rust's release arithmetic does.
// SCENARIO: accept.
int parityWrappingSum(int value) {
  return value + 1;
}

// END CASE

// ---------------------------------------------------------------------------------------------
// G7: no other undefined behavior.

// CASE: parity.g7.unchecked_call
// PAIR: parity.g7.unchecked_call
// SOURCE: lib/tbc/docs/rust-parity.md :: U9
// STATUS: implemented
// CONTRACT: Calling an unchecked function is an unsafe operation.
// SCENARIO: The precondition is not discharged.
int parityUncheckedCall(int value) {
  return parity::unchecked(value); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g7.unchecked_call_in_unsafe
// PAIR: parity.g7.unchecked_call
// SOURCE: lib/tbc/docs/rust-parity.md :: U9
// STATUS: implemented
// CONTRACT: Inside an unsafe region, an unchecked function may be called.
// SCENARIO: The region states how the precondition holds; accept.
int parityUncheckedCallInUnsafe() {
  [[tbc::unsafe("zero is a valid index")]] {
    return parity::unchecked(0);
  }
}

// END CASE

// CASE: parity.g7.unsafe_region_ends
// PAIR: parity.g7.unsafe_region
// SOURCE: lib/tbc/docs/rust-parity.md :: Markers
// STATUS: implemented
// CONTRACT: An unsafe region covers its own statements only.
// SCENARIO: The second call follows the region.
int parityUnsafeRegionEnds() {
  int sum = 0;

  [[tbc::unsafe("zero is a valid index")]] {
    sum += parity::unchecked(0);
  }
  return sum + parity::unchecked(1); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g7.unsafe_function_body
// PAIR: parity.g7.unsafe_region
// SOURCE: lib/tbc/docs/rust-parity.md :: Markers
// STATUS: implemented
// CONTRACT: An unsafe function definition is an unsafe region for its whole body and stays safe to call.
// SCENARIO: accept.
[[tbc::unsafe("zero and one are valid indices")]] int parityUnsafeFunctionBody() {
  return parity::unchecked(0) + parity::unchecked(1);
}

int parityCallsUnsafeFunctionBody() {
  return parityUnsafeFunctionBody();
}

// END CASE

// ---------------------------------------------------------------------------------------------
// Cases the phase 0 review added.

// CASE: parity.g4.self_initialization
// PAIR: parity.g4.self_initialization
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: A local is not read by its own initializer.
// SCENARIO: The initializer reads the local it initializes.
int paritySelfInitialization() {
  int value = value + 1; // expected-error [tbc-uninitialized-read]

  return value;
}

// END CASE

// CASE: parity.g4.initialized_before_update
// PAIR: parity.g4.self_initialization
// SOURCE: lib/tbc/linter/linter-access_validity.cppm :: definite initialization
// STATUS: implemented
// CONTRACT: A local initialized first may be read to update it.
// SCENARIO: accept.
int parityInitializedBeforeUpdate() {
  int value = 1;

  value = value + 1;
  return value;
}

// END CASE

// CASE: parity.g6.signed_remainder
// PAIR: parity.g6.remainder
// SOURCE: lib/tbc/docs/rust-parity.md :: Arithmetic
// STATUS: implemented
// CONTRACT: A signed remainder whose divisor may be -1 is proven not to divide the minimum.
// SCENARIO: The divisor is unknown.
int paritySignedRemainder(int dividend, int divisor) {
  return dividend % divisor; // expected-error [tbc-division-overflow]
}

// END CASE

// CASE: parity.g6.unsigned_remainder
// PAIR: parity.g6.remainder
// SOURCE: lib/tbc/docs/rust-parity.md :: Arithmetic
// STATUS: implemented
// CONTRACT: An unsigned remainder cannot overflow; a zero divisor traps.
// SCENARIO: accept.
unsigned parityUnsignedRemainder(unsigned dividend, unsigned divisor) {
  return dividend % divisor;
}

// END CASE

// CASE: parity.g3.void_pointer_cast
// PAIR: parity.g3.void_pointer
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: A static_cast from void* is the punning reinterpret_cast is.
// SCENARIO: The pointer may designate anything.
int parityVoidPointerCast(const void* raw) {
  return *static_cast<const int*>(raw); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g3.void_pointer_in_unsafe
// PAIR: parity.g3.void_pointer
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: Inside an unsafe region, a pointer may be cast from void*.
// SCENARIO: The caller's contract says raw designates an int; accept.
int parityVoidPointerInUnsafe(const void* raw) {
  [[tbc::unsafe("raw designates an int")]] {
    return *static_cast<const int*>(raw);
  }
}

// END CASE

// CASE: parity.g4.bit_cast_to_bool
// PAIR: parity.g4.bit_cast
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: std::bit_cast to a type with invalid values is an unsafe operation, as transmute is.
// SCENARIO: A byte other than 0 or 1 is not a bool.
bool parityBitCastToBool(unsigned char byte) {
  return std::bit_cast<bool>(byte); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g4.compare_to_bool
// PAIR: parity.g4.bit_cast
// SOURCE: lib/tbc/docs/rust-parity.md :: U3
// STATUS: implemented
// CONTRACT: A comparison makes a valid bool.
// SCENARIO: accept.
bool parityCompareToBool(unsigned char byte) {
  return byte != 0;
}

// END CASE

// CASE: parity.g4.null_function_pointer
// PAIR: parity.g4.function_pointer
// SOURCE: lib/tbc/docs/rust-parity.md :: The safe subset
// STATUS: implemented
// CONTRACT: A function pointer is Option: calling it needs a proof that it is not null.
// SCENARIO: The pointer parameter is called unguarded.
void parityNullFunctionPointer(void (*callback)()) {
  callback(); // expected-error [tbc-nullable-dereference]
}

// END CASE

// CASE: parity.g4.guarded_function_pointer
// PAIR: parity.g4.function_pointer
// SOURCE: lib/tbc/docs/rust-parity.md :: The safe subset
// STATUS: implemented
// CONTRACT: A guard against null proves the call.
// SCENARIO: accept.
void parityGuardedFunctionPointer(void (*callback)()) {
  if (callback != nullptr) {
    callback();
  }
}

// END CASE

// CASE: parity.g1.moved_then_caught
// PAIR: parity.g1.unwind
// SOURCE: lib/tbc/docs/rust-parity.md :: D1
// STATUS: implemented
// CONTRACT: The unwind edge of a call is a path like any other: what the call moved stays moved in the handler.
// SCENARIO: The handler reads a value the throwing call took.
std::size_t parityMovedThenCaught(std::string text) {
  try {
    parity::consume(std::move(text));
  } catch (...) {
    return text.size(); // expected-error [tbc-use-after-move]
  }
  return 0;
}

// END CASE

// CASE: parity.g1.caught_without_use
// PAIR: parity.g1.unwind
// SOURCE: lib/tbc/docs/rust-parity.md :: D1
// STATUS: implemented
// CONTRACT: A handler that does not read the moved value is accepted.
// SCENARIO: accept.
std::size_t parityCaughtWithoutUse(std::string text) {
  try {
    parity::consume(std::move(text));
  } catch (...) {
    return 1;
  }
  return 0;
}

// END CASE

// CASE: parity.g7.c_call
// PAIR: parity.g7.c_call
// SOURCE: lib/tbc/docs/rust-parity.md :: U10
// STATUS: implemented
// CONTRACT: A call to a function with C language linkage is an unsafe operation, as a Rust foreign call is.
// SCENARIO: The C function is called from safe code.
int parityCCall(int value) {
  return parity::c_function(value); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g7.c_call_in_unsafe
// PAIR: parity.g7.c_call
// SOURCE: lib/tbc/docs/rust-parity.md :: U10
// STATUS: implemented
// CONTRACT: Inside an unsafe region, a C function may be called.
// SCENARIO: accept.
int parityCCallInUnsafe(int value) {
  [[tbc::unsafe("c_function accepts any int and keeps nothing")]] {
    return parity::c_function(value);
  }
}

// END CASE

// CASE: parity.g5.erased_not_send
// PAIR: parity.g5.erased
// SOURCE: lib/base/ds/ds.cppm :: Function
// STATUS: implemented
// CONTRACT: A type-erased callable is not Send unless it requires a Send callable, as Box<dyn Fn> is not.
// SCENARIO: The Function hides a Counted, which is not Send, and is spawned.
void parityErasedNotSend(parity::Counted counted) {
  parity::Function<void()> task = [counted] {
    spec::read(counted.count);
  };

  parity::spawn(std::move(task)); // expected-error [tbc-not-send]
}

// END CASE

// CASE: parity.g5.erased_kept_local
// PAIR: parity.g5.erased
// SOURCE: lib/base/ds/ds.cppm :: Function
// STATUS: implemented
// CONTRACT: A Function that stays on its thread needs no Send.
// SCENARIO: accept.
void parityErasedKeptLocal(parity::Counted counted) {
  parity::Function<void()> task = [counted] {
    spec::read(counted.count);
  };

  task();
}

// END CASE

// ---------------------------------------------------------------------------------------------
// Cases the review of the safe subset added.

// CASE: parity.g6.guard_below_minus_one
// PAIR: parity.g6.guard_bounds
// SOURCE: lib/tbc/linter/safety_checks.cpp :: refutesMinusOne
// STATUS: implemented
// CONTRACT: An early exit for divisors below -5 leaves -1 possible.
// SCENARIO: The guard does not rule out -1.
int parityGuardBelowMinusOne(int dividend, int divisor) {
  if (divisor < -5) {
    return 0;
  }
  return dividend / divisor; // expected-error [tbc-division-overflow]
}

// END CASE

// CASE: parity.g6.guard_not_positive
// PAIR: parity.g6.guard_bounds
// SOURCE: lib/tbc/linter/safety_checks.cpp :: refutesMinusOne
// STATUS: implemented
// CONTRACT: An early exit for divisors not above zero proves the division.
// SCENARIO: accept.
int parityGuardNotPositive(int dividend, int divisor) {
  if (divisor <= 0) {
    return 0;
  }
  return dividend / divisor;
}

// END CASE

// CASE: parity.g6.guard_in_unsigned
// PAIR: parity.g6.guard_kinds
// SOURCE: lib/tbc/linter/safety_checks.cpp :: comparison
// STATUS: implemented
// CONTRACT: A comparison in unsigned arithmetic says nothing of the signed divisor.
// SCENARIO: 4294967295u equals the divisor exactly when the divisor is -1.
int parityGuardInUnsigned(int dividend, int divisor) {
  if (static_cast<unsigned>(divisor) == 4294967295U) {
    return dividend / divisor; // expected-error [tbc-division-overflow]
  }
  return 0;
}

// END CASE

// CASE: parity.g6.guard_jumped
// PAIR: parity.g6.guard_kinds
// SOURCE: lib/tbc/linter/safety_checks.cpp :: guarded
// STATUS: implemented
// CONTRACT: A jump past a guard leaves the divisor unproven.
// SCENARIO: goto lands after the guard.
int parityGuardJumped(int dividend, int divisor, bool skip) {
  if (skip) {
    goto divide;
  }
  if (divisor == -1) {
    return 0;
  }
divide:
  return dividend / divisor; // expected-error [tbc-division-overflow]
}

// END CASE

// CASE: parity.g6.guard_and
// PAIR: parity.g6.guard_kinds
// SOURCE: lib/tbc/linter/safety_checks.cpp :: provesNotMinusOne
// STATUS: implemented
// CONTRACT: A condition that proves the divisor positive proves the division under it.
// SCENARIO: accept.
int parityGuardAnd(int dividend, int divisor) {
  return divisor > 0 && dividend > 0 ? dividend / divisor : 0;
}

// END CASE

// CASE: parity.g7.global_initializer
// PAIR: parity.g7.global_initializer
// SOURCE: lib/tbc/docs/rust-parity.md :: D5
// STATUS: implemented
// CONTRACT: A global's initializer is safe code: new in it is an unsafe operation.
// SCENARIO: The global allocates with new.
int* parity_owned = new int(5); // expected-error [tbc-unsafe-operation]

// END CASE

// CASE: parity.g7.global_initializer_in_unsafe
// PAIR: parity.g7.global_initializer
// SOURCE: lib/tbc/docs/rust-parity.md :: D5
// STATUS: implemented
// CONTRACT: A global marked unsafe states why its initializer holds.
// SCENARIO: accept.
[[tbc::unsafe("the allocation lives as long as the program and is never freed")]] int* parity_leaked = new int(6);

// END CASE

// CASE: parity.g7.pointer_to_free
// PAIR: parity.g7.pointer_to_c
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: A pointer to a function unsafe to call carries the obligation, as an unsafe fn pointer does.
// SCENARIO: free is taken as a pointer to call later.
void parityPointerToFree() {
  void (*release)(void*) = std::free; // expected-error [tbc-unsafe-operation]

  spec::read(reinterpret_cast<const void*>(release)); // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g7.pointer_to_safe_function
// PAIR: parity.g7.pointer_to_c
// SOURCE: lib/tbc/docs/rust-parity.md :: U2
// STATUS: implemented
// CONTRACT: A pointer to a safe function is safe.
// SCENARIO: accept.
void parityPointerToSafeFunction() {
  int (*negate)(int) = [](int value) {
    return -value;
  };

  spec::read(&negate);
}

// END CASE

// CASE: parity.g1.operator_new
// PAIR: parity.g1.operator_new
// SOURCE: lib/tbc/docs/rust-parity.md :: U1
// STATUS: implemented
// CONTRACT: A direct call of operator new or delete is the allocation new and delete are.
// SCENARIO: Both calls are rejected outside unsafe.
void parityOperatorNew() {
  void* block = ::operator new(8); // expected-error [tbc-unsafe-operation]
  ::operator delete(block);        // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g1.operator_new_in_unsafe
// PAIR: parity.g1.operator_new
// SOURCE: lib/tbc/docs/rust-parity.md :: U1
// STATUS: implemented
// CONTRACT: Inside an unsafe region, operator new and delete are allowed, and so is a lambda the region writes.
// SCENARIO: accept.
void parityOperatorNewInUnsafe() {
  [[tbc::unsafe("the block is released where it is allocated")]] {
    const auto allocate = [] {
      return ::operator new(8);
    };

    ::operator delete(allocate());
  }
}

// END CASE

// CASE: parity.g5.shared_of_not_send
// PAIR: parity.g5.conditional
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A class template's declared traits hold as its type arguments do.
// SCENARIO: The Shared of a Counted is not Send, as an Arc of an Rc is not.
template <typename Value>
struct [[tbc::send]] [[tbc::sync]] ParityShared {
  Value* value = nullptr;
};

void paritySharedOfNotSend(ParityShared<parity::Counted> shared) {
  parity::spawn([shared] { // expected-error [tbc-not-send]
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.shared_of_send
// PAIR: parity.g5.conditional
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A Shared of a Send and Sync value is Send.
// SCENARIO: accept.
void paritySharedOfSend(ParityShared<int> shared) {
  parity::spawn([shared] {
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.arc_of_not_sync
// PAIR: parity.g5.arc_sync
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A class marked shares is Send only when every type argument is Send and Sync, as Arc<T> is.
// SCENARIO: An Arc of a Cell, which is Send but not Sync, moves to another thread, which would share the Cell.
template <typename Value>
class [[tbc::shares]] ParityArc {
public:
  [[nodiscard]] const Value& get() const noexcept;

private:
  Value* value_ = nullptr;
};

struct [[tbc::send]] [[tbc::not_sync]] ParityCell {
  int* value = nullptr;
};

void parityArcOfNotSync(ParityArc<ParityCell> shared) {
  parity::spawn([shared] { // expected-error [tbc-not-send]
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.arc_of_atomic
// PAIR: parity.g5.arc_sync
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: An Arc of a Send and Sync value is Send, and owns as its value does.
// SCENARIO: accept, as Rust accepts an Arc<AtomicI32> moved to another thread.
struct ParityAtomicCell {
  std::atomic<int> value;
};

void parityArcOfAtomic(ParityArc<ParityAtomicCell> shared) {
  parity::spawn([shared] {
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.arc_of_not_send
// PAIR: parity.g5.arc_send
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: An Arc of a value that is Sync but not Send is not Send: the last owner may drop the value on another thread.
// SCENARIO: An Arc of a lock's guard, which is Sync but not Send, moves to another thread.
struct [[tbc::not_send]] [[tbc::sync]] ParityGuard {
  int* value = nullptr;
};

void parityArcOfNotSend(ParityArc<ParityGuard> shared) {
  parity::spawn([shared] { // expected-error [tbc-not-send]
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.arc_of_lock
// PAIR: parity.g5.arc_send
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: An Arc of a value declared Send and Sync is Send.
// SCENARIO: accept, as Rust accepts an Arc<Mutex<i32>> moved to another thread.
struct [[tbc::send]] [[tbc::sync]] ParityLock {
  int* value = nullptr;
};

void parityArcOfLock(ParityArc<ParityLock> shared) {
  parity::spawn([shared] {
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g5.arc_shared_of_not_send
// PAIR: parity.g5.arc_shared
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: An Arc is Sync only when its argument is Send and Sync too: another thread that holds a reference may clone it and drop the value there.
// SCENARIO: A task borrows an Arc of a lock's guard, Sync but not Send; the region lifts 'static, not Sync.
void parityArcSharedOfNotSend(const ParityArc<ParityGuard>& shared) {
  [[tbc::unsafe("the caller joins the task before shared goes")]] {
    parity::spawn([&shared] { // expected-error [tbc-not-send]
      spec::read(&shared);
    });
  }
}

// END CASE

// CASE: parity.g5.arc_shared_of_lock
// PAIR: parity.g5.arc_shared
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A reference to an Arc of a Send and Sync value may cross threads.
// SCENARIO: accept, as Rust accepts a &Arc<Mutex<i32>> in a scoped thread.
void parityArcSharedOfLock(const ParityArc<ParityLock>& shared) {
  [[tbc::unsafe("the caller joins the task before shared goes")]] {
    parity::spawn([&shared] {
      spec::read(&shared);
    });
  }
}

// END CASE

// CASE: parity.g5.arc_declared_not_send
// PAIR: parity.g5.arc_send
// SOURCE: lib/tbc/docs/rust-parity.md :: Send and Sync
// STATUS: implemented
// CONTRACT: A negative trait declared beside shares wins, as an impl !Send does.
// SCENARIO: A sharer declared not_send, of a Send and Sync value, moves to another thread.
template <typename Value>
class [[tbc::shares]] [[tbc::not_send]] ParityPinnedArc {
public:
  [[nodiscard]] const Value& get() const noexcept;

private:
  Value* value_ = nullptr;
};

void parityArcDeclaredNotSend(ParityPinnedArc<ParityLock> shared) {
  parity::spawn([shared] { // expected-error [tbc-not-send]
    spec::read(&shared);
  });
}

// END CASE

// CASE: parity.g1.closures_that_read
// PAIR: parity.g1.closure_reads
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: mutatesCapture
// STATUS: implemented
// CONTRACT: Closures that only read a capture through const methods hold shared loans, which coexist.
// SCENARIO: accept, as Rust accepts two closures reading one vector.
std::size_t parityClosuresThatRead(parity::Vec<int>& values) {
  const auto first = [&values] {
    return values.size();
  };
  const auto second = [&values] {
    return values.size();
  };

  return first() + second();
}

// END CASE

// CASE: parity.g1.closures_that_write
// PAIR: parity.g1.closure_reads
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: mutatesCapture
// STATUS: implemented
// CONTRACT: A closure that mutates a capture excludes another that reads it while both live.
// SCENARIO: The second closure borrows what the first holds mutably.
std::size_t parityClosuresThatWrite(parity::Vec<int>& values) {
  const auto clear = [&values] {
    values.clear();
  };
  const auto count = [&values] { // expected-error [tbc-conflicting-borrow]
    return values.size();
  };

  clear();
  return count();
}

// END CASE

// CASE: parity.g4.whole_use_of_partial
// PAIR: parity.g4.whole_use
// SOURCE: lib/tbc/linter/access_validity.cpp :: uninitialized_fields
// STATUS: implemented
// CONTRACT: An object whose fields hold no value is not used whole, as Rust's E0381.
// SCENARIO: The default-initialized aggregate is copied.
int parityWholeUseOfPartial() {
  parity::Plain plain;
  const parity::Plain copy = plain; // expected-error [tbc-uninitialized-read]

  return copy.value;
}

// END CASE

// CASE: parity.g4.whole_use_after_fields
// PAIR: parity.g4.whole_use
// SOURCE: lib/tbc/linter/access_validity.cpp :: uninitialized_fields
// STATUS: implemented
// CONTRACT: An object whose every field has a value may be used whole.
// SCENARIO: accept.
int parityWholeUseAfterFields() {
  parity::Plain plain;

  plain.value = 1;

  const parity::Plain copy = plain;

  return copy.value;
}

// END CASE

// CASE: parity.g4.constructor_leaves_field
// PAIR: parity.g4.constructor
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkFunction
// STATUS: implemented
// CONTRACT: A constructor gives every scalar field a value.
// SCENARIO: The constructor forgets the field.
struct ParityLazy {
  int value;

  ParityLazy() {} // expected-error [tbc-uninitialized-read]
};

// END CASE

// CASE: parity.g4.constructor_initializes
// PAIR: parity.g4.constructor
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkFunction
// STATUS: implemented
// CONTRACT: A constructor that initializes its fields is accepted.
// SCENARIO: accept.
struct ParityEager {
  int value;

  ParityEager()
      : value(0) {}
};

// END CASE

// CASE: parity.g5.forwarded_not_send
// PAIR: parity.g5.forwarded
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkSpawned
// STATUS: implemented
// CONTRACT: Each instantiation of a template that spawns its argument is checked, whichever comes first.
// SCENARIO: The Plain instantiation passes; the Counted one, checked after it, is not Send.
template <typename Task>
void parityForward(Task task) {
  parity::spawn(static_cast<Task&&>(task)); // expected-error [tbc-not-send]
}

void parityForwardBoth(parity::Plain plain, parity::Counted counted) {
  parityForward(plain);
  parityForward(counted);
}

// END CASE

// CASE: parity.g5.forwarded_send
// PAIR: parity.g5.forwarded
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkSpawned
// STATUS: implemented
// CONTRACT: A template that spawns only Send arguments is accepted.
// SCENARIO: accept.
template <typename Task>
void parityForwardSend(Task task) {
  parity::spawn(static_cast<Task&&>(task));
}

void parityForwardPlain(parity::Plain plain, int count) {
  parityForwardSend(plain);
  parityForwardSend(count);
}

// END CASE

// CASE: parity.g5.container_borrows_allocator
// PAIR: parity.g5.allocator
// SOURCE: lib/base/ds/ds.cppm :: Vec
// STATUS: implemented
// CONTRACT: A container declared Send that borrows its allocator through a labeled field borrows it, as Vec<T, &'a A> does.
// SCENARIO: The task moves a vector of a local arena to another thread.
struct ParityArena {
  char bytes[64];
};

template <typename Value, typename Memory>
class [[tbc::send]] [[tbc::sync]] ParityAllocatedVec {
public:
  explicit ParityAllocatedVec(tbc::mut_a<Memory> memory) noexcept
      : memory_(&memory) {}

  void push(Value value);

private:
  tbc::val_a<Memory*> memory_;
};

void parityContainerBorrowsAllocator() {
  ParityArena arena;
  ParityAllocatedVec<int, ParityArena> values(arena);

  parity::spawn(static_cast<ParityAllocatedVec<int, ParityArena>&&>(values)); // expected-error [tbc-escaping-capture]
}

// END CASE

// CASE: parity.g5.container_owns
// PAIR: parity.g5.allocator
// SOURCE: lib/base/ds/ds.cppm :: Vec
// STATUS: implemented
// CONTRACT: A container that owns its elements and borrows nothing may move to another thread.
// SCENARIO: accept.
template <typename Value>
class [[tbc::send]] [[tbc::sync]] ParityOwnedVec {
public:
  void push(Value value);

private:
  Value* items_ = nullptr;
};

void parityContainerOwns(ParityOwnedVec<int> values) {
  parity::spawn(static_cast<ParityOwnedVec<int>&&>(values));
}

// END CASE

// CASE: parity.g1.closure_passes_field
// PAIR: parity.g1.closure_passes_field
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: mutatesCapture
// STATUS: implemented
// CONTRACT: A closure that passes a capture's field to another object's method may mutate it, const method or not.
// SCENARIO: fill takes the vector by mutable reference while a borrow of an element lives.
struct ParityOwnerOfItems {
  parity::Vec<int> items;
};

struct ParitySink {
  void fill(parity::Vec<int>& items) const;
};

int parityClosurePassesField(ParityOwnerOfItems& one, const ParitySink& sink) {
  parity::Function<void()> fill = [&one, &sink] {
    sink.fill(one.items);
  };
  const int& first = one.items.front(); // expected-error [tbc-conflicting-access]

  fill();
  return first;
}

// END CASE

// CASE: parity.g1.closure_reads_field
// PAIR: parity.g1.closure_passes_field
// SOURCE: lib/tbc/linter/exclusive_borrows.cpp :: mutatesCapture
// STATUS: implemented
// CONTRACT: A closure that calls a const method on a capture reads it.
// SCENARIO: accept.
std::size_t parityClosureReadsField(ParityOwnerOfItems& one) {
  parity::Function<std::size_t()> count = [&one] {
    return one.items.size();
  };
  const int& first = one.items.front();

  return count() + static_cast<std::size_t>(first);
}

// END CASE

// CASE: parity.g5.std_thread_borrows
// PAIR: parity.g5.std_thread
// SOURCE: lib/tbc/linter/safety_checks.cpp :: VisitCXXConstructExpr
// STATUS: implemented
// CONTRACT: std::thread runs its function on another thread that may outlive the caller, as thread::spawn does.
// SCENARIO: The thread borrows a local.
void parityStdThreadBorrows() {
  int count = 0;
  std::thread worker([&count] { // expected-error [tbc-escaping-capture]
    ++count;
  });

  worker.join();
}

// END CASE

// CASE: parity.g5.std_thread_owns
// PAIR: parity.g5.std_thread
// SOURCE: lib/tbc/linter/safety_checks.cpp :: VisitCXXConstructExpr
// STATUS: implemented
// CONTRACT: A thread whose function owns what it uses is accepted.
// SCENARIO: accept.
void parityStdThreadOwns() {
  std::thread worker([count = 0]() mutable {
    ++count;
  });

  worker.join();
}

// END CASE

// CASE: parity.g5.declared_holds_view
// PAIR: parity.g5.declared_fields
// SOURCE: lib/tbc/linter/safety_checks.cpp :: holds
// STATUS: implemented
// CONTRACT: A class that declares its traits borrows what its fields and bases borrow, as a Rust type with a &'a str field is not 'static.
// SCENARIO: The task carries a view of a local string to another thread.
struct [[tbc::send]] [[tbc::sync]] ParityLabel {
  std::string_view text;
};

void parityDeclaredHoldsView() {
  const std::string name = "worker";
  ParityLabel label{name};

  parity::spawn(static_cast<ParityLabel&&>(label)); // expected-error [tbc-escaping-capture]
}

// END CASE

// CASE: parity.g5.declared_holds_values
// PAIR: parity.g5.declared_fields
// SOURCE: lib/tbc/linter/safety_checks.cpp :: holds
// STATUS: implemented
// CONTRACT: A declared class whose fields own their values moves to another thread.
// SCENARIO: accept.
struct [[tbc::send]] [[tbc::sync]] ParityCount {
  int value = 0;
  int* storage = nullptr;
};

void parityDeclaredHoldsValues(ParityCount count) {
  parity::spawn(static_cast<ParityCount&&>(count));
}

// END CASE

// CASE: parity.g7.default_argument_declared
// PAIR: parity.g7.default_argument
// SOURCE: lib/tbc/docs/rust-parity.md :: D5
// STATUS: implemented
// CONTRACT: A default argument is safe code where it is declared, whether or not the unit defines the function.
// SCENARIO: The declaration allocates with new.
void parityTakesBuffer(int* buffer = new int(3)); // expected-error [tbc-unsafe-operation]

// END CASE

// CASE: parity.g7.default_argument_safe
// PAIR: parity.g7.default_argument
// SOURCE: lib/tbc/docs/rust-parity.md :: D5
// STATUS: implemented
// CONTRACT: A default argument of safe code is accepted.
// SCENARIO: accept.
void parityTakesCount(int count = 3);

// END CASE

// CASE: parity.g4.anonymous_union_member_pointer
// PAIR: parity.g4.anonymous_union_member_pointer
// SOURCE: lib/tbc/linter/safety_checks.cpp :: VisitUnaryOperator
// STATUS: implemented
// CONTRACT: A pointer to a member of an anonymous union reads whichever member it names, as a union field read is unsafe in Rust.
// SCENARIO: The pointer names the float member.
struct ParityVariant {
  union {
    int whole;
    float part;
  };
};

float ParityVariant::* parityPartPointer() {
  return &ParityVariant::part; // expected-error [tbc-unsafe-operation]
}

// END CASE

// CASE: parity.g4.struct_member_pointer
// PAIR: parity.g4.anonymous_union_member_pointer
// SOURCE: lib/tbc/linter/safety_checks.cpp :: VisitUnaryOperator
// STATUS: implemented
// CONTRACT: A pointer to a member of a struct is safe.
// SCENARIO: accept.
int parity::Plain::* parityValuePointer() {
  return &parity::Plain::value;
}

// END CASE

// CASE: parity.g5.std_thread_function
// PAIR: parity.g5.std_thread_function
// SOURCE: lib/tbc/linter/safety_checks.cpp :: holds
// STATUS: implemented
// CONTRACT: A function runs on another thread as it is: it holds nothing, as Rust's thread::spawn(work) is accepted.
// SCENARIO: accept.
void parityWork();

void parityStdThreadFunction() {
  std::thread worker(parityWork);

  worker.join();
}

// END CASE

// CASE: parity.g5.std_thread_function_borrows
// PAIR: parity.g5.std_thread_function
// SOURCE: lib/tbc/linter/safety_checks.cpp :: VisitCXXConstructExpr
// STATUS: implemented
// CONTRACT: An argument a thread's function takes moves to the thread with it, and may not borrow.
// SCENARIO: The thread is given a pointer to a local.
void parityWorkOn(int* value);

void parityStdThreadFunctionBorrows() {
  int count = 0;
  std::thread worker(parityWorkOn, &count); // expected-error [tbc-escaping-capture]

  worker.join();
}

// END CASE

// CASE: parity.g5.unwind_boundary_noexcept
// PAIR: parity.g5.unwind_boundary
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkFunction
// STATUS: implemented
// CONTRACT: A function C code calls cannot unwind into it, as Rust's extern "C" fn aborts on a panic.
// SCENARIO: accept: the C function is noexcept.
extern "C" int parityCallbackNoexcept(int value) noexcept {
  return value + 1;
}

// END CASE

// CASE: parity.g5.unwind_boundary_throwing
// PAIR: parity.g5.unwind_boundary
// SOURCE: lib/tbc/linter/safety_checks.cpp :: checkFunction
// STATUS: implemented
// CONTRACT: A function C code calls cannot unwind into it, as Rust's extern "C" fn aborts on a panic.
// SCENARIO: The C function may throw, and nothing stops the exception at the C frame.
extern "C" int parityCallbackThrowing(int value) { // expected-error [tbc-unwind-boundary]
  return value + 1;
}

// END CASE
