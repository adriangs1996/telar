#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cerrno>
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

import std;
import telar.base.memory.allocators;
import telar.testing;
import telar.testing.test_memory;
import telar.runtime.agent_observation.snapshot;
import telar.wire.vocabulary;
import telar.runtime.sqlite;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  void writeSessionFile(const std::string& path, std::string_view contents, bool append = false) {
    std::ofstream file{path, std::ios::binary | (append ? std::ios::app : std::ios::trunc)};

    file << contents;
    check(file.good());
  }

  void testTranscript(SessionFileReader<ConcurrentMemory>& reader, const std::string& root) {
    const auto path = root + "/claude.jsonl";

    writeSessionFile(path, "{\"type\":\"custom-title\",\"sessionId\":\"session\",\"customTitle\":\"old title\"}\n");
    SessionFileRequest request;

    request.watch.configure("session", path, AgentSessionFileKind::claude_transcript);
    auto result = reader.observe(request);

    check(result.offset == std::filesystem::file_size(path) && !result.title);
    request.watch.offset = result.offset;
    writeSessionFile(path, "{\"type\":\"custom-title\",\"sessionId\":\"session\",\"customTitle\":\"new café title\"}\n{\"type\":\"custom-title\",\"sessionId\":\"other\",\"customTitle\":\"foreign\"}\n", true);
    result = reader.observe(request);
    check(result.title && result.title->view() == "new café title");
    request.watch.offset = result.offset;
    writeSessionFile(path, "{\"type\":\"custom-title\",\"sessionId\":\"session\",\"customTitle\":\"partial", true);
    result = reader.observe(request);
    check(!result.title && result.offset == request.watch.offset);
    writeSessionFile(path, " title\"}\n", true);
    result = reader.observe(request);
    check(result.title && result.title->view() == "partial title");
    request.watch.offset = result.offset;
    writeSessionFile(path, "{\"type\":\"custom-title\",\"sessionId\":\"session\"}\n");
    result = reader.observe(request);
    check(result.title && result.title->view().empty());

    std::filesystem::remove(path);
    request.watch.offset.reset();
    result = reader.observe(request);
    check(result.offset == 0 && !result.title);
    request.watch.offset = result.offset;
    writeSessionFile(path, std::string(64 * 1024, 'x'));
    result = reader.observe(request);
    check(result.offset == 64 * 1024 && !result.title);
    request.watch.offset = result.offset;
    writeSessionFile(path, "\n{\"type\":\"custom-title\",\"sessionId\":\"session\",\"customTitle\":\"after long line\"}\n", true);
    result = reader.observe(request);
    check(result.title && result.title->view() == "after long line");
  }

  void testCursorMetadata(SessionFileReader<ConcurrentMemory>& reader, const std::string& root) {
    const auto directory = root + "/0192-abcd";

    std::filesystem::create_directory(directory);
    const auto path = directory + "/meta.json";
    SessionFileRequest request;

    request.watch.configure("0192-abcd", path, AgentSessionFileKind::cursor_meta);
    writeSessionFile(path, "{\"title\":\"Cursor title\"}");
    auto result = reader.observe(request);

    check(result.title && result.title->view() == "Cursor title");
    request.watch.session.assign("other");
    check(!reader.observe(request).title);
    request.watch.session.assign("0192-abcd");
    for (const auto input : {"{", "[]", "{\"title\":null}", "{\"title\":\"a\",\"title\":\"b\"}"}) {
      writeSessionFile(path, input);
      check(!reader.observe(request).title);
    }

    writeSessionFile(path, "{\"title\":\"" + std::string(95, 'a') + "好\"}");
    result = reader.observe(request);
    check(result.title && result.title->view() == std::string(95, 'a'));
    writeSessionFile(path, "{}");
    result = reader.observe(request);
    check(result.title && result.title->view().empty());
    writeSessionFile(path, std::string(16 * 1024, ' '));
    check(!reader.observe(request).title);
    std::filesystem::remove(path);
    check(::mkfifo(path.c_str(), 0600) == 0);
    check(!reader.observe(request).title);
  }

  // Antigravity's annotation of a conversation, which /rename rewrites: `title:"…"` in protobuf's text format.
  void testAntigravityAnnotation(SessionFileReader<ConcurrentMemory>& reader, const std::string& root) {
    constexpr std::string_view session = "eb7c1aee-80c3-47a9-a589-acaa80399047";
    const auto directory = root + "/annotations";

    std::filesystem::create_directory(directory);
    const auto path = directory + "/" + std::string{session} + ".pbtxt";
    SessionFileRequest request;

    request.watch.configure(session, path, AgentSessionFileKind::antigravity_annotations);
    writeSessionFile(path, "title:\"Improving Borrow Checker\"");
    auto result = reader.observe(request);

    check(result.title && result.title->view() == "Improving Borrow Checker");
    writeSessionFile(path, "# comment title:\"x\"\nother { title: \"nested\" }\ntitle : 'Café \\'quoted\\' \\\\ path'\n");
    result = reader.observe(request);
    check(result.title && result.title->view() == "Café 'quoted' \\ path");
    writeSessionFile(path, "");
    result = reader.observe(request);
    check(result.title && result.title->view().empty());
    for (const auto input : {"title:\"a\" title:\"b\"", "title:\"open", "title:7", "title:\"line\\nbreak\"", "other { title:\"x\""}) {
      writeSessionFile(path, input);
      check(!reader.observe(request).title, input);
    }

    // Only the annotation of the agent's own conversation is read.
    writeSessionFile(path, "title:\"Mine\"");
    request.watch.session.assign("0e1a57cd-721b-46a7-af1d-24b73e09eeac");
    check(!reader.observe(request).title);
    request.watch.configure(session, root + "/" + std::string{session} + ".pbtxt", AgentSessionFileKind::antigravity_annotations);
    check(!reader.observe(request).title);
  }

  void testCodexDatabase(SessionFileReader<ConcurrentMemory>& reader, const std::string& root) {
    const auto path = root + "/codex.sqlite";
    SessionFileRequest request;

    request.watch.configure("thread", path, AgentSessionFileKind::codex_state);
    check(!reader.observe(request).title && !std::filesystem::exists(path));
    SqliteConnection database{path.c_str()};

    database.execute("CREATE TABLE threads(id TEXT PRIMARY KEY, name TEXT)");
    database.execute("INSERT INTO threads VALUES('thread','Codex title')");
    auto result = reader.observe(request);

    check(result.title && result.title->view() == "Codex title");
    database.execute("UPDATE threads SET name=NULL");
    result = reader.observe(request);
    check(result.title && result.title->view().empty());
    database.execute("DELETE FROM threads");
    check(!reader.observe(request).title);
    SqliteConnection read_only{path.c_str(), DatabaseAccess::read_only};

    check(!read_only.tryExecute("INSERT INTO threads VALUES('thread','forbidden')"));
  }

  void testWatchAndTitle() {
    SessionFileWatch watch;

    watch.configure("session", "/tmp/a", AgentSessionFileKind::claude_transcript);
    const auto revision = watch.revision;

    watch.offset = 19;
    check(watch.remember("title") && !watch.remember("title"));
    watch.configure("session", "/tmp/a", AgentSessionFileKind::claude_transcript);
    check(watch.offset == 19 && watch.revision == revision);
    watch.configure("changed", "/tmp/a", AgentSessionFileKind::claude_transcript);
    check(!watch.offset && !watch.last_title && watch.revision != revision);

    Agent agent{{.id = 1, .generation = 1}};

    agent.title.assign("Generated");
    agent.title_source = AgentTitleSource::generated;
    agent.title_state = AgentTitleState::ready;
    check(!agent.reportTitle({}) && agent.title.view() == "Generated");
    check(agent.reportTitle("Agent title") && agent.title_source == AgentTitleSource::agent);
    check(!agent.reportTitle("Agent title"));
    check(agent.reportTitle({}) && agent.title_source == AgentTitleSource::telar && agent.title.view().empty());
  }

  void testSessionFiles() {
    telar::testing::TestMemory memory;
    SessionFileReader<ConcurrentMemory> reader{memory};
    ds::Array<char, 64> temporary{};

    std::strcpy(temporary.dataMut(), "/tmp/telar-session-file-XXXXXX");
    check(::mkdtemp(temporary.dataMut()) != nullptr);
    const std::string root{temporary.data()};

    testTranscript(reader, root);
    testCursorMetadata(reader, root);
    testAntigravityAnnotation(reader, root);
    testCodexDatabase(reader, root);
    std::filesystem::remove_all(root);
  }

  const telar::testing::Case case_session_files{"session_file.session_files", testSessionFiles};
  const telar::testing::Case case_watch_and_title{"session_file.watch_and_title", testWatchAndTitle};

}
