module telar.runtime.resources.completion.suggest_command;

namespace telar::runtime::resources::completion {

  void SuggestCommand::run(suggestions::Generator& generator, const telar::SuggestCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    generator.suggest(request, context.prompt, reply);
  }

}
