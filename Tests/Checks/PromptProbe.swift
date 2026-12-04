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
/// So the wording is measured rather than argued about. Each variant is put to
/// the real model against the same lines, and what is reported is the share of
/// the answer that is still in the source script. `swift run --traits
/// MLXEngine Checks --prompt-probe`.
///
/// The first thing this measured was how much of the *line before* a block is
/// shown, which is what `AdaptiveContext` and `ContextNeed.retriedAlone` came
/// out of. What it measures now is the one piece of the prompt that was never
/// part of that: the document's title, which is put in front of every block
/// in the language being translated *out of*, and which no `ContextNeed` can
/// withhold.
private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}

enum PromptProbe {
    static func run() async {
        let languages = SimplifiedChinese.toEnglish
        let chinese = languages.source
        let store = MLXModelStore()
        let model = await store.model
        print("Probing \(model.displayName)…\n")
        guard (try? await store.prepare()) != nil else {
            print("could not load the model")
            return
        }
        let agent = MLXTextAgent(store: store, name: model.displayName)

        // The blocks a full run of the sample page hands back untranslated,
        // and two it manages, so a variant that fixes one and breaks the
        // other is visible. The short ones are the ones that fail: a heading,
        // a salutation, a signature line.
        let blocks: [(String, BlockKind)] = [
            ("关于门禁系统升级的通知", .heading),
            ("各部门同事：", .paragraph),
            ("行政办公室 010-12345678", .paragraph),
            (
                "为加强办公区域安全管理，本院定于2024年3月15日起对门禁系统进行升级。",
                .paragraph
            ),
            ("升级期间请携带工作证，逾期未领取新卡的罚款为500元。", .paragraph)
        ]

        // The page around them, as the pipeline actually has it by the time
        // these blocks are reached.
        let context = TranslationContext(
            previousSource: "北京市朝阳区人民法院",
            previousTarget: "Chaoyang District People's Court, Beijing",
            nextSource: "各部门同事：",
            sectionHeading: "Chaoyang District People's Court, Beijing"
        )
        let widened = ContextNeed(
            previousSource: true,
            previousTarget: true,
            following: true,
            heading: true
        )

        // The document's title, as the pipeline takes it: the first heading
        // on the first page, in Simplified Chinese, because that is what was
        // printed. And the same title in English, which is what the pipeline
        // has for it the moment that heading has itself been translated.
        let titleAsPrinted = "北京市朝阳区人民法院"
        let titleInEnglish = "Chaoyang District People's Court, Beijing"

        // The body of every variant is built by the real prompt builder, so
        // what is compared is the string the app would actually send. The
        // title line is prepended here rather than asked of the builder,
        // because the builder no longer writes one — this is the measurement
        // that took it out, kept so that putting it back has to argue with a
        // number.
        let variants: [(String, String?, ContextNeed)] = [
            ("as it shipped: Chinese title, full context",
             titleAsPrinted, widened),
            ("Chinese title, no other context", titleAsPrinted, .none),
            ("English title, full context", titleInEnglish, widened),
            ("English title, no other context", titleInEnglish, .none),
            ("no title, full context", nil, widened),
            ("no title, no other context — truly alone", nil, .none)
        ]

        let instructions = AgentPrompts.translationInstructions(
            languages: languages
        )

        // Repeated, because prose is not decoded greedily — a completely
        // greedy decode is where a small model's repetition loops come from —
        // so one block coming back untranslated once is noise and a wording
        // that does it three times in fifteen is not.
        let rounds = 3
        for (label, title, need) in variants {
            var left = 0
            var examples: [String] = []
            for _ in 0..<rounds {
                for (text, kind) in blocks {
                    let answer = (try? await agent.answer(
                        instructions: instructions,
                        prompt: title.map {
                            "This is from a document titled: \($0)\n\n"
                        }.orEmpty + AgentPrompts.translationPrompt(
                            text: text,
                            kind: kind,
                            following: context,
                            need: need
                        ),
                        expecting: .prose(approximately: text.count * 4 + 200)
                    )) ?? ""
                    let english = AgentPrompts.stripPreamble(answer)
                    let share = chinese.scriptShare(of: english)
                    guard share > 0.05 else { continue }
                    left += 1
                    examples.append(
                        String(format: "    %.0f%% source  ", share * 100)
                            + english.replacingOccurrences(of: "\n", with: " ")
                    )
                }
            }
            print(
                "\(label): \(left) of \(blocks.count * rounds) came back "
                    + "untranslated"
            )
            for line in examples.prefix(4) { print(line) }
        }
    }
}
#endif
