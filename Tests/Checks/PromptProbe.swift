#if MLXEngine
import DocCore
import DocMLX
import Foundation
import LanguageChinese

/// Whether the translating model actually translates.
///
/// A prompt is not code and cannot be checked like code. The failure it has is
/// silent and specific: a small model handed an instruction it half
/// understands returns the source text unchanged, which reads as a page the
/// app declined to translate rather than as a bug in a string. `TextIntegrity`
/// catches it after the fact — "the English is the same text as the Simplified
/// Chinese" — but nothing tells you *which wording* caused it.
///
/// So the wording is measured rather than argued about. Each variant builds
/// the whole prompt, every variant is put to the real model against the same
/// blocks, and what comes back is judged by the same mechanical check the run
/// uses — so "copied" here means exactly what it means on the page.
///
/// Two numbers, not one, because a copied draft is not yet a copied block:
/// the run shows every draft to a reviewing model that may rewrite it, and
/// `TranslatedBlock.text` is the revision where there is one. So the second
/// column is what actually reaches the page.
///
/// On the measurement this probe was rebuilt for, the two columns were the
/// same number every time — thirty copied drafts across six wordings, thirty
/// approved by the reviewer. That is worth having a column for rather than
/// assuming: the reviewer is the app's stated second pair of eyes, and
/// against this particular failure it is not one. It is another language
/// model with the same blind spot, handed a Chinese source and a Chinese
/// "translation" and asked whether they agree — which they do.
///
/// `swift run --traits MLXEngine Checks --prompt-probe [model id]`. The model
/// is nameable because the answer is not the same on every model, and a
/// measurement that does not say which one it was taken on is not one.
enum PromptProbe {

    /// One block of `Fixtures.dense`, with the line the page prints above it.
    ///
    /// Each block carries its own neighbour rather than sharing one context,
    /// because the two blocks this probe now exists for are consecutive: the
    /// line above the identity number *is* the case number. An identifier
    /// standing in front of an identifier is the exact arrangement under
    /// suspicion, and a probe that put a sentence of prose there instead
    /// would be measuring a page nobody has.
    private struct Block {
        let text: String
        let kind: BlockKind
        let previous: String
        let previousEnglish: String
        /// Whether this block is a control rather than one of the two under
        /// investigation. A wording that gets the two hard blocks translated
        /// by breaking a block that already worked has not fixed anything,
        /// and without the controls in the same table that trade is
        /// invisible.
        let control: Bool
    }

    /// The two blocks under investigation — a case number and an identity
    /// number, each a label with an identifier after it — and two controls.
    ///
    /// A control has to succeed or it is not a control, and that turns out to
    /// be a stricter requirement than it sounds. The obvious candidates from
    /// this page do not meet it: `一、支付货款人民币580000元及利息23400元；`
    /// — the line the first version of this probe was written around, and the
    /// one `ContextNeed.retriedAlone` was measured on — comes back copied
    /// five times in five under every wording here, and `限你于收到本通知…`
    /// comes back copied between one and four times in five. Both reach the
    /// page in English in a good run, but they do it on the retry's second
    /// throw rather than reliably, so neither can tell you whether a wording
    /// broke something.
    ///
    /// What is left is one line of plain prose and one numbered item with a
    /// single figure in it, both of which the translator gets right every
    /// time. The numeric one is the sensitive half: if a wording is going to
    /// break a line that is mostly digits, it breaks that one first.
    private static let blocks = [
        Block(
            text: "案号：（2024）京0105执12345号",
            kind: .paragraph,
            previous: "北京市朝阳区人民法院执行通知书",
            previousEnglish: "Enforcement Notice of the Chaoyang District "
                + "People's Court, Beijing",
            control: false
        ),
        Block(
            text: "被执行人：王小明，身份证号110105199003074567",
            kind: .paragraph,
            previous: "案号：（2024）京0105执12345号",
            previousEnglish: "Case No. (2024) Jing 0105 Zhi No. 12345",
            control: false
        ),
        Block(
            text: "如对本通知有异议，可在收到之日起10日内向本院提出书面异议。",
            kind: .paragraph,
            previous: "逾期未履行的，本院将依法强制执行，并加倍支付迟延履行期"
                + "间的债务利息。",
            previousEnglish: "If you fail to perform within the time allowed, "
                + "this court will enforce the order and you will pay double "
                + "interest for the period of delay.",
            control: true
        ),
        Block(
            text: "二、支付违约金人民币46000元；",
            kind: .listItem,
            previous: "一、支付货款人民币580000元及利息23400元；",
            previousEnglish: "1. Pay goods payment of RMB 580,000 and "
                + "interest of RMB 23,400;",
            control: true
        )
    ]

    /// The brief the full run is given, and part of what is being measured.
    ///
    /// It is not scenery. A non-empty brief changes the house style itself:
    /// `translationInstructions` states "never leave Simplified Chinese
    /// characters in the output" only when there is no brief, so the run that
    /// asks for a name to be kept in Chinese is also the run that never tells
    /// the model to leave no Chinese behind. Whether that trade is what
    /// copies these two blocks is a question the probe can answer.
    private static let brief = TranslationBrief(
        instructions: ["Keep personal names in Chinese."],
        glossary: [GlossaryTerm(term: "王小明", handling: .keepAsWritten)]
    )

    /// One wording, whole: the instructions the model is given and what of the
    /// page around the block is handed over with it.
    private struct Variant {
        let label: String
        let instructions: String
        let context: (Block) -> (TranslationContext, ContextNeed)
    }

    static func run(model named: String? = nil) async {
        let languages = SimplifiedChinese.toEnglish
        let chinese = languages.source

        var spec = LocalModelCatalogue.fallback
        if let named {
            guard let found = LocalModelCatalogue.model(id: named) else {
                print("No model in the catalogue is called \(named).")
                for candidate in LocalModelCatalogue.all {
                    print("  \(candidate.id)")
                }
                return
            }
            spec = found
        }

        let store = MLXModelStore(model: spec)
        let model = await store.model
        print("Probing \(model.displayName) — \(model.id)\n")
        guard (try? await store.prepare()) != nil else {
            print("could not load the model")
            return
        }
        let agent = MLXTextAgent(store: store, name: model.displayName)

        // What the page offers each block. `nextSource` and `sectionHeading`
        // are left out because on this fixture the run has neither to give:
        // every line is set at one size, so `BlockAssembly.classify` calls
        // none of them a heading, and nothing but a heading or a fragment
        // asks to see the line after it.
        func printed(_ block: Block) -> TranslationContext {
            TranslationContext(
                previousSource: block.previous,
                previousTarget: block.previousEnglish
            )
        }
        // What the run itself would spend, decided by the same code that
        // decides it on the page rather than copied out by hand.
        func asTheRunDoes(_ block: Block) -> (TranslationContext, ContextNeed) {
            let context = printed(block)
            return (
                context,
                AdaptiveContext.need(
                    for: block.text,
                    kind: block.kind,
                    available: context,
                    language: chinese
                )
            )
        }

        let houseStyle = AgentPrompts.translationInstructions(
            languages: languages,
            brief: brief
        )
        // The same instructions with no brief in them, which is also how the
        // "never leave Simplified Chinese behind" line gets said at all.
        let withoutBrief = AgentPrompts.translationInstructions(
            languages: languages
        )
        // And both: the house rule the brief currently silences, restored,
        // with the reader's own instructions still overriding it. Assembled
        // in the order `translationInstructions` uses, so a variant that wins
        // here is a two-line change there rather than a new prompt.
        let readerSection = """

            The reader has asked for the following. Where it conflicts \
            with anything above, follow the reader:
            \(brief.guidanceLines.map { "- " + $0 }.joined(separator: "\n"))
            """
        let bothRules = withoutBrief + readerSection
        // Naming the mistake, which is the one thing that has previously made
        // a difference to this model: an instruction that describes a failure
        // in the abstract is advice, and one that names the thing the model
        // is about to do is a rule.
        let namingTheMistake = bothRules + """

            - A line that is mostly a case number, a file number, or an \
            identity number is still translated. The label and the words \
            around the number become English; the number itself is copied \
            across unchanged.
            """

        let variants = [
            Variant(
                label: "as the run asks it",
                instructions: houseStyle,
                context: asTheRunDoes
            ),
            Variant(
                label: "alone, as the retry asks it",
                instructions: houseStyle,
                context: { _ in (.none, .none) }
            ),
            Variant(
                label: "only the English of the line before",
                instructions: houseStyle,
                context: { block in
                    (printed(block), ContextNeed(previousTarget: true))
                }
            ),
            Variant(
                label: "without the reader's brief",
                instructions: withoutBrief,
                context: asTheRunDoes
            ),
            Variant(
                label: "the brief, and the rule it silences",
                instructions: bothRules,
                context: asTheRunDoes
            ),
            Variant(
                label: "told what a case number is",
                instructions: namingTheMistake,
                context: asTheRunDoes
            )
        ]

        // What the model is actually being handed, printed once, because a
        // table of percentages against labels is not evidence of anything if
        // the labels turn out to describe the wrong prompt.
        if let first = variants.first, let block = blocks.first {
            let (context, need) = first.context(block)
            print("--- \(first.label), first block ---")
            print(first.instructions)
            print("---")
            print(prompt(for: block, following: context, need: need))
            print("---\n")
        }

        // The run's own verdict, not a threshold invented here, so a block
        // the probe counts as copied is a block the app would flag. The brief
        // is the full run's in every variant: it is the measuring stick, and
        // a stick that changed with the prompt would measure nothing.
        func copies(_ english: String, of block: Block) -> Bool {
            TextIntegrity.check(
                source: block.text,
                translation: english,
                language: chinese,
                target: languages.target,
                brief: brief
            ).contains {
                $0.kind == .echoedSource || $0.kind == .untranslatedScript
            }
        }

        // The reviewing model, on the same terms the run gives it.
        //
        // Here because the run does not print the draft. Every block goes
        // past a reviewer that reads the source and the draft together and
        // may rewrite, and `TranslatedBlock.text` is the revision where there
        // is one — so a probe that stopped at the draft would report five
        // failures out of five on a block the reader sees in good English.
        // It runs only on a draft that already copied, which is the same
        // point at which the run's own retry decides anything.
        func reviewed(_ draft: String, of block: Block) async -> String {
            let answer = try? await agent.answer(
                instructions: AgentPrompts.reviewInstructions(
                    languages: languages,
                    brief: brief
                ),
                prompt: AgentPrompts.reviewPrompt(
                    source: block.text,
                    draft: draft,
                    languages: languages
                ),
                expecting: .prose(approximately: draft.count + 200)
            )
            return answer.flatMap { AgentPrompts.verdict(from: $0).revision }
                ?? draft
        }

        // Repeated, because prose is not decoded greedily — a completely
        // greedy decode is where a small model's repetition loops come from —
        // so one block coming back untranslated once is noise and a wording
        // that does it three times in five is not.
        let rounds = 5
        for variant in variants {
            print(variant.label)
            for block in blocks {
                var copied = 0
                var survived = 0
                var example = ""
                for _ in 0..<rounds {
                    let (context, need) = variant.context(block)
                    let answer = (try? await agent.answer(
                        instructions: variant.instructions,
                        prompt: prompt(
                            for: block,
                            following: context,
                            need: need
                        ),
                        expecting: .prose(
                            approximately: block.text.count * 4 + 200
                        )
                    )) ?? ""
                    let english = AgentPrompts.stripPreamble(
                        AgentPrompts.stripWrapping(answer)
                    )
                    guard copies(english, of: block) else { continue }
                    copied += 1
                    if example.isEmpty {
                        example = english.replacingOccurrences(
                            of: "\n",
                            with: " "
                        )
                    }
                    if copies(await reviewed(english, of: block), of: block) {
                        survived += 1
                    }
                }
                // Said in words, because the number that matters is the
                // second one: a draft the reviewer rewrites into English is
                // a draft the reader never sees, and only a copy that
                // survives review is a block left untranslated on the page.
                var note = ""
                if block.control, survived > 0 {
                    note = "   ← a control, and this wording broke it"
                } else if !block.control, survived == 0 {
                    note = "   ← translated"
                }
                print(
                    "  \(copied)/\(rounds) drafts copied, \(survived) "
                        + "survived review  \(block.text)\(note)"
                )
                if !example.isEmpty { print("      · \(example)") }
            }
            print("")
        }
    }

    /// The block's prompt, built by the app's own builder. Every variant goes
    /// through here, so what differs between two lines of the report is the
    /// wording and never the assembly.
    private static func prompt(
        for block: Block,
        following context: TranslationContext,
        need: ContextNeed
    ) -> String {
        AgentPrompts.translationPrompt(
            text: block.text,
            kind: block.kind,
            // Nil, as it is on this fixture: the document context is the
            // page's first heading and this page has none.
            documentContext: nil,
            terms: brief.glossary(applyingTo: block.text),
            following: context,
            need: need
        )
    }
}
#endif
