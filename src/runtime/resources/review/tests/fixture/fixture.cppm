// The scrollback fixture of the review's tests: the repository review-fixture.sh builds in a
// directory of its own, and the shell its cases run git in.
export module telar.runtime.resources.review.tests.fixture;

import std;
import telar.testing;
import telar.platform.fs;

export namespace telar::runtime::review_tests {

  // What a shell command printed; the case fails when it fails.
  std::string output(const std::string& command) {
    static int runs = 0;
    const auto file = std::format("/tmp/telar-review-output-{}-{}", std::chrono::steady_clock::now().time_since_epoch().count(), ++runs);

    telar::testing::check(std::system(std::format("{} > '{}'", command, file).c_str()) == 0, command);

    std::ifstream stream{file};
    std::string text{std::istreambuf_iterator<char>{stream}, {}};

    std::remove(file.c_str());
    return text;
  }

  // The fixture's main checkout and its worktree fix-scrollback, the fake agent's patch applied.
  struct Fixture {
    TemporaryDirectory directory{"/tmp/telar-review-XXXXXX"};

    Fixture() {
      output(std::format("'{}' '{}' --git-only", tool(), directory.path()));
    }

    static std::string tool() {
      const auto* named = std::getenv("TELAR_REVIEW_FIXTURE_TOOL");

      telar::testing::check(named != nullptr, "the fixture tool is named");
      return named;
    }

    // Settings that leave a marker when the review's git runs them.
    void hostile() const {
      output(std::format("'{}' '{}' --hostile", tool(), directory.path()));
    }

    [[nodiscard]] std::string markers() const {
      return output(std::format("ls '{}/markers'", directory.path()));
    }

    [[nodiscard]] std::string main() const {
      return std::format("{}/repo", directory.path());
    }

    [[nodiscard]] std::string worktree() const {
      return std::format("{}/fix-scrollback", directory.path());
    }

    // git in `where`, without the user's or the system's configuration.
    [[nodiscard]] std::string git(const std::string& where, std::string_view arguments) const {
      return output(std::format("cd '{}' && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.fsmonitor=false -c core.hooksPath=/dev/null {}", where, arguments));
    }

    [[nodiscard]] std::string diff(std::string_view base = "main") const {
      return git(worktree(), std::format("diff -z --raw --numstat -p -U0 --histogram --inter-hunk-context=3 --no-color --no-ext-diff --no-textconv -M {}", base));
    }
  };

  // A repository whose uncommitted changes are noise and flags: a hunk that changes only spaces,
  // a function moved from src/a.c to src/b.c, and a file for each of telar's flags.
  struct Noise {
    TemporaryDirectory directory{"/tmp/telar-review-XXXXXX"};

    Noise() {
      output(std::format("'{}' '{}' --noise", Fixture::tool(), directory.path()));
    }

    [[nodiscard]] std::string root() const {
      return std::format("{}/noise", directory.path());
    }
  };

}
