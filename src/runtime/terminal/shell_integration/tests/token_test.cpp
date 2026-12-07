import std;
import telar.testing;
import telar.runtime.terminal.shell_integration.token;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  void testTokenParse() {
    const auto valid = std::string(16, 'a') + "0123456789abcdef";
    const auto token = ShellToken::parse(valid);

    check(token && token->text() == valid && token->signs(valid));

    // A remote shell announces the token: anything but 32 lowercase hexadecimal digits is refused.
    check(!ShellToken::parse(valid.substr(1)), "a short token was accepted");
    check(!ShellToken::parse(valid + "0"), "a long token was accepted");
    check(!ShellToken::parse({}));
    check(!ShellToken::parse(std::string(16, 'A') + "0123456789abcdef"), "uppercase digits were accepted");
    check(!ShellToken::parse(std::string(31, 'a') + "g"), "a non-hexadecimal digit was accepted");
    check(!ShellToken::parse(std::string(31, 'a') + "\x1b"), "a control byte was accepted");
  }

  const telar::testing::Case case_token_parse{"shell_words.token_parse", testTokenParse};

}
