module;
#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/ASTMatchers/ASTMatchFinder.h>
#include <clang/ASTMatchers/ASTMatchers.h>
#include <clang/Basic/CodeGenOptions.h>
#include <clang/Basic/LangOptions.h>
#include <clang/Basic/Sanitizers.h>
#include <clang/Frontend/CompilerInstance.h>
#include <llvm/ADT/DenseMap.h>
#include <llvm/ADT/STLExtras.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/StringMap.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/DerivedTypes.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/Function.h>
#include <llvm/IR/GlobalValue.h>
#include <llvm/IR/GlobalVariable.h>
#include <llvm/IR/InstrTypes.h>
#include <llvm/IR/Instruction.h>
#include <llvm/IR/Instructions.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/IR/PassManager.h>
#include <llvm/Passes/OptimizationLevel.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Support/Compiler.h>
#include <llvm/Support/Error.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/ModRef.h>
#include <llvm/Transforms/Utils/ModuleUtils.h>

// The pass plugin interface moved from llvm/Passes to llvm/Plugins.
#if __has_include(<llvm/Plugins/PassPlugin.h>)
#include <llvm/Plugins/PassPlugin.h>
#else
#include <llvm/Passes/PassPlugin.h>
#endif

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

module telar.tbc.linter;

import :frame_attributes;

// Why a stale list cannot attach the attribute to a changed function.
//
// The list keys each function by its mangled name and holds the tbc-core text tbc-verify certified.
// A definition gets the attribute only when the unit that compiles it lowers it again, in the same
// compilation, to that exact text: a function changed since it was certified lowers to another text,
// or to `unsupported`, and keeps its body unannotated. That unit also defines a marker symbol,
// `__tbc_frame.<hash of the text>.<mangled name>`, whether or not it emits the function.
//
// A unit that only declares the function, or holds a copy of an inline definition its main file does
// not define, cannot lower it. It gives the function the attribute and references the marker of the
// text it was given. The link resolves the reference only if the unit whose main file defines the
// function certified the same text, from the same list: a changed function, a list newer or older
// than an object, or a function no unit defines leaves it undefined, and the link fails instead of
// producing a program optimized on a promise its code does not keep. The marker is hidden, so only
// an object of the same image resolves it: a library's marker does not vouch for an executable's
// own definition. A build that uses the list depends on it (`-fdepfile-entry`), so a new list
// recompiles every unit.
//
// Every body that gets the attribute, the unit's own or a copy, is also checked as LLVM sees it
// (refusal): for what the lowering may read otherwise than the code does, for a definition another
// may replace, and for options under which LLVM adds code to it after this pass. A listed body that
// fails the check is an error of its unit, which names the function and the reason: the units that
// call it have relied on the list, and would otherwise fail to link with no word of why.
//
// The attribute is memory(argmem: readwrite, inaccessiblemem: write), with nofree. Func.frame
// (formal/TbcCore/Frame.lean) proves the argmem part and Func.frame_nofree the nofree one, in tbc-core.
// inaccessiblemem: write is what the build's traps cost: a division by zero and falling off a
// function's end run llvm.ubsantrap, which LLVM declares memory(inaccessiblemem: write), so a body
// that may trap has that effect; tbc-core's trap ends the run and leaves every allocation as it was
// (Res.Frames), and no code of the program reaches inaccessible memory, so a caller loses nothing.
// nosync is not given: tbc-core has no threads, so the model has nothing to prove it from.
namespace tbc_lint {
  namespace {
    enum class frame_state : std::uint8_t {
      // The unit does not define the function: its definition is certified elsewhere.
      elsewhere,
      // The unit defines it, and lowers it to the certified text.
      certified,
      // The unit defines it, and lowers it to another text, or defines two of that name.
      changed,
    };

    struct listed_function {
      std::string text;
      std::string display;
      std::uint64_t hash = 0;
      frame_state state = frame_state::elsewhere;
    };

    // One unit per compiler process: the frontend fills it before code generation, and the pass, in
    // the same loaded image, reads it.
    struct frame_unit {
      llvm::StringMap<listed_function> list;
      // The frontend's consumer ran over the unit, so the states of the list are the unit's. A unit it
      // skips, C or TBC_PLUGIN_DISABLE, gets nothing.
      bool lowered = false;
      // The option under which LLVM adds code to the unit's functions after the pass, if any.
      std::string_view instrumentation;
    };

    frame_unit& frameUnit() {
      static frame_unit unit;

      return unit;
    }

    // The options under which LLVM adds code to a function after the pass checks it, at the start of
    // the pipeline. -finstrument-functions does at -O2 (the calls of __cyg_profile_func_enter, which
    // the program may define, come after the pass; at -O0 before it); -pg and -mfentry share its
    // mechanism; XRay calls a handler the program sets, and coverage callbacks are the program's;
    // profile and gcov counters are globals the program may read. The sanitizers that instrument
    // accesses add calls of their runtime, which LLVM's own inference of memory attributes, run before
    // them, lets by; they are refused all the same, as nothing here argues for their runtime. UBSan's
    // checks, which the frontend writes, are in the code the pass checks.
    std::string_view instrumentation(const clang::CompilerInstance& compiler) {
      const auto& codegen = compiler.getCodeGenOpts();
      const auto instrumenting_sanitizers = clang::SanitizerKind::Address | clang::SanitizerKind::KernelAddress | clang::SanitizerKind::HWAddress | clang::SanitizerKind::KernelHWAddress | clang::SanitizerKind::MemTag | clang::SanitizerKind::Memory | clang::SanitizerKind::KernelMemory | clang::SanitizerKind::Thread | clang::SanitizerKind::DataFlow | clang::SanitizerKind::NumericalStability | clang::SanitizerKind::Type | clang::SanitizerKind::Realtime | clang::SanitizerKind::SafeStack;

      if (codegen.InstrumentFunctions || codegen.InstrumentFunctionsAfterInlining || codegen.InstrumentFunctionEntryBare || codegen.InstrumentForProfiling || codegen.CallFEntry) {
        return "-finstrument-functions, -pg or -mfentry";
      }

      if (codegen.XRayInstrumentFunctions) {
        return "-fxray-instrument";
      }

      if (codegen.hasSanitizeCoverage()) {
        return "-fsanitize-coverage";
      }

      if (codegen.hasProfileInstr() || !codegen.CoverageDataFile.empty() || !codegen.CoverageNotesFile.empty()) {
        return "profile or coverage instrumentation";
      }

      if (codegen.JMCInstrument) {
        return "-fjmc";
      }

      if (compiler.getLangOpts().Sanitize.hasOneOf(instrumenting_sanitizers)) {
        return "a sanitizer that instruments the code";
      }

      return {};
    }

    // FNV-1a: a marker only tells two lists' texts of one function apart, which a collision of a
    // 64-bit hash between two versions of one function would hide.
    std::uint64_t textHash(llvm::StringRef text) {
      std::uint64_t hash = 14695981039346656037ULL;

      for (const char character : text) {
        hash ^= static_cast<unsigned char>(character);
        hash *= 1099511628211ULL;
      }

      return hash;
    }

    std::string markerName(std::uint64_t hash, llvm::StringRef function) {
      return "__tbc_frame." + llvm::utohexstr(hash, /*LowerCase=*/true) + "." + function.str();
    }

    class frame_definitions final : public clang::ast_matchers::MatchFinder::MatchCallback {
    public:
      void run(const clang::ast_matchers::MatchFinder::MatchResult& result) override {
        const auto* function = result.Nodes.getNodeAs<clang::FunctionDecl>("frame");
        // As the emitter does (core_lowering.cpp): a template is not lowered.
        if (function == nullptr || function->isDependentContext() || function->isTemplateInstantiation()) {
          return;
        }

        auto& list = frameUnit().list;
        const auto found = list.find(coreIdentifier(*function, *result.Context));
        if (found == list.end()) {
          return;
        }

        // Two definitions of one name are one the emitter numbers, which the list leaves out.
        auto& entry = found->second;
        if (entry.state != frame_state::elsewhere) {
          entry.state = frame_state::changed;
          return;
        }

        entry.state = lowerToCore(*function, *result.Context) == entry.text ? frame_state::certified : frame_state::changed;
      }
    };

    class frame_consumer final : public clang::ASTConsumer {
    public:
      void HandleTranslationUnit(clang::ASTContext& context) override {
        using namespace clang::ast_matchers;

        clang::ast_matchers::MatchFinder finder;
        frame_definitions definitions;

        finder.addMatcher(functionDecl(isDefinition(), isExpansionInMainFile(), unless(isImplicit())).bind("frame"), &definitions);
        finder.matchAST(context);
        frameUnit().lowered = true;
      }
    };

    // The first global each function's code names, read from the uses of the module's globals, so no
    // instruction's operands are walked.
    using module_facts = llvm::DenseMap<const llvm::Function*, const llvm::GlobalValue*>;

    // The build's traps, which LLVM gives memory(inaccessiblemem: write), and the markers of a local's
    // lifetime, which touch only the local.
    bool allowedIntrinsic(llvm::Intrinsic::ID intrinsic) {
      switch (intrinsic) {
      case llvm::Intrinsic::ubsantrap:
      case llvm::Intrinsic::trap:
      case llvm::Intrinsic::lifetime_start:
      case llvm::Intrinsic::lifetime_end:
        return true;
      default:
        return false;
      }
    }

    // A global reaches code through the constant expressions and aggregates that hold it; another
    // global's initializer is not code.
    void markNamers(const llvm::GlobalValue& global, const llvm::Value& value, module_facts& facts) {
      for (const auto* user : value.users()) {
        if (const auto* instruction = llvm::dyn_cast<llvm::Instruction>(user)) {
          facts.try_emplace(instruction->getFunction(), &global);
        } else if (llvm::isa<llvm::Constant>(user) && !llvm::isa<llvm::GlobalValue>(user)) {
          markNamers(global, *user, facts);
        }
      }
    }

    module_facts factsOf(const llvm::Module& module) {
      module_facts facts;

      for (const auto& global : module.globals()) {
        markNamers(global, global, facts);
      }

      for (const auto& alias : module.aliases()) {
        markNamers(alias, alias, facts);
      }

      return facts;
    }

    // Why a listed definition cannot keep the frame attributes, or nothing when it can.
    //
    // A body certified in tbc-core must reach LLVM as tbc-core sees it: it calls nothing but the
    // intrinsics above, makes no volatile or atomic access, and names no global. A definition must be
    // the one that runs: an interposable one, weak or exported under -fsemantic-interposition, may
    // be replaced at link or load time by one that does anything. An ODR one, inline or linkonce_odr,
    // may be replaced only by another copy of the same source, which LLVM may have optimized
    // otherwise (mayBeDerefined) but not given other behavior; the attribute is the source's, and
    // every copy compiled with the list is checked here, so isInterposable, not mayBeDerefined, is
    // the predicate. And the unit must not be instrumented after the pass.
    std::optional<std::string> refusal(const llvm::Function& function, const module_facts& facts, const frame_unit& unit) {
      if (!unit.instrumentation.empty()) {
        return "the unit is compiled with " + std::string(unit.instrumentation) + ", which adds code to it after this check";
      }

      if (function.isInterposable(/*CheckNoIPA=*/false)) {
        return std::string("its definition is interposable: another may replace it at link or load time");
      }

      for (const auto& block : function) {
        for (const auto& instruction : block) {
          const auto* load = llvm::dyn_cast<llvm::LoadInst>(&instruction);
          const auto* store = llvm::dyn_cast<llvm::StoreInst>(&instruction);
          if (instruction.isAtomic() || llvm::isa<llvm::VAArgInst>(instruction) || (load != nullptr && load->isVolatile()) || (store != nullptr && store->isVolatile())) {
            return std::string("its code makes a volatile or atomic access");
          }

          const auto* call = llvm::dyn_cast<llvm::CallBase>(&instruction);
          const auto* callee = call == nullptr ? nullptr : call->getCalledFunction();
          if (call != nullptr && (callee == nullptr || !allowedIntrinsic(callee->getIntrinsicID()))) {
            return callee == nullptr ? std::string("its code calls through a pointer") : "its code calls " + callee->getName().str();
          }
        }
      }

      if (const auto* global = facts.lookup(&function)) {
        return global->hasName() ? "its code names the global " + global->getName().str() : std::string("its code names a global");
      }

      return std::nullopt;
    }

    void attach(llvm::Function& function) {
      const auto frame = llvm::MemoryEffects::argMemOnly(llvm::ModRefInfo::ModRef) | llvm::MemoryEffects::inaccessibleMemOnly(llvm::ModRefInfo::Mod);

      function.setMemoryEffects(function.getMemoryEffects() & frame);
      function.addFnAttr(llvm::Attribute::NoFree);
    }

    // Whether an annotation's text names one of tbc's attributes.
    bool tbcAnnotation(const llvm::Value& operand) {
      const auto* global = llvm::dyn_cast<llvm::GlobalVariable>(operand.stripPointerCasts());
      const auto* text = global != nullptr && global->hasInitializer() ? llvm::dyn_cast<llvm::ConstantDataSequential>(global->getInitializer()) : nullptr;

      return text != nullptr && text->isCString() && text->getAsCString().starts_with("tbc::");
    }

    // Removes what code generation emits for the AnnotateAttr tbc's attributes lower to, which the
    // checks have read in the AST by then: an llvm.var.annotation keeps its local on the stack, and an
    // entry of llvm.global.annotations keeps an out-of-line copy of an inline function.
    class annotation_strip_pass : public llvm::PassInfoMixin<annotation_strip_pass> {
    public:
      llvm::PreservedAnalyses run(llvm::Module& module, llvm::ModuleAnalysisManager& /*analyses*/) {
        bool changed = false;

        for (auto& function : module) {
          const auto intrinsic = function.getIntrinsicID();
          if (intrinsic != llvm::Intrinsic::var_annotation && intrinsic != llvm::Intrinsic::ptr_annotation) {
            continue;
          }

          for (auto* user : llvm::make_early_inc_range(function.users())) {
            auto* call = llvm::dyn_cast<llvm::CallBase>(user);
            if (call == nullptr || call->arg_size() < 2 || !tbcAnnotation(*call->getArgOperand(1))) {
              continue;
            }

            if (intrinsic == llvm::Intrinsic::ptr_annotation) {
              call->replaceAllUsesWith(call->getArgOperand(0));
            }

            call->eraseFromParent();
            changed = true;
          }
        }

        auto* annotations = module.getNamedGlobal("llvm.global.annotations");
        const auto* entries = annotations != nullptr && annotations->hasInitializer() ? llvm::dyn_cast<llvm::ConstantArray>(annotations->getInitializer()) : nullptr;
        if (entries != nullptr) {
          llvm::SmallVector<llvm::Constant*, 8> kept;

          // By element, as the analyzer takes a ConstantArray's own operands for another User's.
          for (unsigned index = 0; index < entries->getNumOperands(); ++index) {
            auto* entry = entries->getAggregateElement(index);
            const auto* text = entry == nullptr ? nullptr : entry->getAggregateElement(1U);
            if (entry != nullptr && (text == nullptr || !tbcAnnotation(*text))) {
              kept.push_back(entry);
            }
          }

          if (kept.size() != entries->getNumOperands()) {
            changed = true;
            if (!kept.empty()) {
              auto* type = llvm::ArrayType::get(entries->getType()->getElementType(), kept.size());
              auto* replacement = new llvm::GlobalVariable(module, type, false, annotations->getLinkage(), llvm::ConstantArray::get(type, kept));

              replacement->setSection(annotations->getSection());
              replacement->takeName(annotations);
            }

            annotations->eraseFromParent();
          }
        }

        return changed ? llvm::PreservedAnalyses::none() : llvm::PreservedAnalyses::all();
      }
    };

    class frame_attributes_pass : public llvm::PassInfoMixin<frame_attributes_pass> {
    public:
      llvm::PreservedAnalyses run(llvm::Module& module, llvm::ModuleAnalysisManager& /*analyses*/) {
        const auto& unit = frameUnit();
        const auto& list = unit.list;
        if (!unit.lowered || list.empty()) {
          return llvm::PreservedAnalyses::all();
        }

        auto& context = module.getContext();
        auto* byte = llvm::Type::getInt8Ty(context);
        llvm::SmallVector<llvm::GlobalValue*, 16> used;
        llvm::SmallVector<llvm::Constant*, 16> references;
        std::optional<module_facts> facts;
        bool refused = false;

        for (auto& function : module) {
          const auto found = list.find(function.getName());
          if (found == list.end() || found->second.state == frame_state::changed) {
            continue;
          }

          // Every copy of a body is checked where it is compiled: the unit's own definition, and the
          // inline one a unit takes from a module interface or a header, whose certification is the
          // interface's.
          const auto& entry = found->second;

          if (!function.isDeclaration()) {
            if (!facts) {
              facts = factsOf(module);
            }

            if (const auto reason = refusal(function, *facts, unit)) {
              context.diagnose(llvm::DiagnosticInfoGeneric("tbc: " + entry.display + " (" + function.getName() + ") is in the frame list, but " + *reason + ", so it cannot keep the frame attributes the units that call it rely on", llvm::DS_Error));
              refused = true;
              continue;
            }
          }

          attach(function);
          if (entry.state != frame_state::certified) {
            auto* reference = llvm::cast<llvm::GlobalVariable>(module.getOrInsertGlobal(markerName(entry.hash, function.getName()), byte));

            reference->setVisibility(llvm::GlobalValue::HiddenVisibility);
            references.push_back(reference);
          }
        }

        // The unit fails, so what it would define does not matter.
        if (refused) {
          return llvm::PreservedAnalyses::none();
        }

        // A unit defines the marker of each function its main file certifies, whether or not it emits
        // the function: an inline one may be emitted only by the units that use it.
        for (const auto& entry : list) {
          if (entry.second.state != frame_state::certified) {
            continue;
          }

          auto* marker = new llvm::GlobalVariable(module, byte, /*isConstant=*/true, llvm::GlobalValue::WeakODRLinkage, llvm::ConstantInt::get(byte, 0), markerName(entry.second.hash, entry.first()));

          marker->setVisibility(llvm::GlobalValue::HiddenVisibility);
          used.push_back(marker);
        }

        // The references sit in a table the linker keeps, so each must resolve.
        if (!references.empty()) {
          auto* type = llvm::ArrayType::get(llvm::PointerType::getUnqual(context), references.size());
          auto* table = new llvm::GlobalVariable(module, type, /*isConstant=*/true, llvm::GlobalValue::PrivateLinkage, llvm::ConstantArray::get(type, references), "__tbc_frame.references");

          used.push_back(table);
        }

        if (used.empty()) {
          return llvm::PreservedAnalyses::all();
        }

        llvm::appendToUsed(module, used);
        return llvm::PreservedAnalyses::none();
      }
    };
  }

  llvm::Error loadFrameList(llvm::StringRef path) {
    auto buffer = llvm::MemoryBuffer::getFile(path, /*IsText=*/true);
    if (!buffer) {
      return llvm::createStringError(buffer.getError(), "cannot read the frame list " + path);
    }

    // An item begins on a line that begins with `(func ` and goes on over the indented lines after
    // it, as tbc-verify prints it; the text between is what lowerToCore returns.
    auto& list = frameUnit().list;
    llvm::StringRef rest = (*buffer)->getBuffer();

    while (!rest.empty()) {
      auto end = rest.find("\n(");
      const auto item = rest.take_front(end).rtrim('\n');

      rest = end == llvm::StringRef::npos ? llvm::StringRef() : rest.drop_front(end + 1);
      if (item.empty()) {
        continue;
      }

      llvm::StringRef identifier = item;
      if (!identifier.consume_front("(func ")) {
        return llvm::createStringError("the frame list " + path + " holds an item that is not a function: " + item.take_front(80));
      }

      identifier = identifier.take_until([](char character) {
        return character == ' ';
      });

      // The name between quotes that follows, as tbc-core's reader ends it at the next quote.
      const auto display = item.drop_front(identifier.size() + 6).ltrim(' ').drop_front().take_until([](char character) {
        return character == '"';
      });

      list[identifier] = listed_function{.text = item.str(), .display = display.str(), .hash = textHash(item)};
    }

    return llvm::Error::success();
  }

  std::unique_ptr<clang::ASTConsumer> createFrameConsumer(const clang::CompilerInstance& compiler) {
    frameUnit().instrumentation = instrumentation(compiler);
    return std::make_unique<frame_consumer>();
  }
}

extern "C" LLVM_ATTRIBUTE_WEAK llvm::PassPluginLibraryInfo llvmGetPassPluginInfo() {
  return {
      .APIVersion = LLVM_PLUGIN_API_VERSION,
      .PluginName = "tbc-frame",
      .PluginVersion = "0.1",
      .RegisterPassBuilderCallbacks = [](llvm::PassBuilder& builder) {
        builder.registerPipelineStartEPCallback([](llvm::ModulePassManager& passes, llvm::OptimizationLevel /*level*/) {
          passes.addPass(tbc_lint::annotation_strip_pass());
          passes.addPass(tbc_lint::frame_attributes_pass());
        });
      },
  };
}
