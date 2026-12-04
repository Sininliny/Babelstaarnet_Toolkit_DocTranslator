#if MLXEngine
import CoreGraphics
import DocAgents
import DocCore
import DocIngest
import DocMLX
import DocOCR
import Foundation
import ImageIO
import LanguageChinese
import MLXLMCommon
import UniformTypeIdentifiers

/// Whether the document is actually being read before it is translated.
///
/// `DocumentReader` is the one stage whose failure is entirely invisible. It
/// returns `.unknown` when the model refuses, when the model answers in a
/// shape the parser does not recognize, and when there was not enough
/// document to have a view about — and all three look identical from the
/// outside, because the pipeline is written to carry on without a profile.
/// The only visible symptom is a missing line of progress text, which is
/// exactly the kind of absence nobody notices.
///
/// So the three are separated here. The sample is built the way the pipeline
/// builds it, from a fabricated page; the model is asked the real question
/// with the real instructions; and what comes back is printed verbatim before
/// it is parsed, next to a line-by-line account of which markers the parser
/// found. An empty profile then has a cause rather than a shrug.
///
/// `swift run --traits MLXEngine Checks --profile-probe [model-id]`.
enum ProfileProbe {
    static func run(modelID: String?) async {
        let languages = SimplifiedChinese.toEnglish
        let machine = MachineCapability.thisMac()
        let spec = modelID.flatMap(LocalModelCatalogue.model(id:))
            ?? LocalModelCatalogue.largestVisionModel(for: machine)
        let store = MLXModelStore(model: spec)
        print("Probing \(spec.displayName) (\(spec.id))")
        print("on disk: \(MLXModelStore.isOnDisk(spec, root: MLXModelStore.defaultRoot))")
        guard (try? await store.prepare()) != nil else {
            print("could not load the model")
            return
        }
        let agent = MLXTextAgent(store: store, name: spec.displayName)

        // The page the reported run was pointed at, read the way the pipeline
        // reads it: both readers, reconciled, then surveyed. This is the
        // string `DocumentReader` is actually handed, misrecognitions and all.
        if let sample = await surveyedSample(
            of: Sample.page,
            languages: languages,
            store: store,
            agent: agent
        ) {
            await probe(
                sample,
                label: "the notice page, read the way the pipeline reads it",
                languages: languages,
                spec: spec,
                store: store,
                agent: agent
            )
        }

        // The same question against a longer page, put in without going
        // through a recognizer. If the first sample profiles empty and this
        // one does not, the fault is upstream of the profile; if both come
        // back empty, it is the prompt or the parser.
        await probe(
            "[page 1]\n" + Fixtures.dense.joined(separator: "\n"),
            label: "a denser page, put in as text rather than recognized",
            languages: languages,
            spec: spec,
            store: store,
            agent: agent
        )
    }

    // MARK: - The sample the pipeline would build

    private static func surveyedSample(
        of lines: [String],
        languages: LanguagePair,
        store: MLXModelStore,
        agent: MLXTextAgent
    ) async -> String? {
        guard let image = Fixtures.page(
            lines: lines,
            footer: "第 1 页",
            fontSize: 40,
            startY: 190
        ) else { return nil }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profile-probe", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let file = directory.appendingPathComponent("page.png")
        guard let destination = CGImageDestinationCreateWithURL(
            file as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination),
              let provider = try? DocumentLoader.open(file) else { return nil }

        var readings: [PageReading] = []
        for reader in [
            VisionTranscriber() as any PageTranscriber,
            MLXVisionReader(store: store)
        ] {
            guard let page = try? provider.page(at: 0),
                  let reading = try? await reader.transcribe(
                      page,
                      language: languages.source
                  )
            else { continue }
            readings.append(reading)
            print(
                "  \(reading.reader.displayName): \(reading.blocks.count) "
                    + "blocks in "
                    + String(format: "%.1f", reading.seconds) + "s"
            )
        }
        let blocks = await Reconciler(
            language: languages.source,
            adjudicator: agent
        ).reconcile(
            readings: readings.sorted { $0.reader.rawValue < $1.reader.rawValue },
            pageIndex: 0
        )
        print("  reconciled: \(blocks.count) blocks, "
            + "\(blocks.filter(\.wasContested).count) contested")
        return await DocumentSurvey(
            provider: provider,
            language: languages.source,
            reader: VisionTranscriber()
        ).sample(openingWith: blocks)
    }

    // MARK: - The question, the answer, and the parse

    private static func probe(
        _ sample: String,
        label: String,
        languages: LanguagePair,
        spec: LocalModelSpec,
        store: MLXModelStore,
        agent: MLXTextAgent
    ) async {
        print("\n=== \(label) ===")
        let enough = sample.count >= DocumentReader.minimumSample
        print(
            "sample: \(sample.count) characters — "
                + (enough
                    ? "over the \(DocumentReader.minimumSample) minimum"
                    : "UNDER the \(DocumentReader.minimumSample) minimum, so "
                        + "the reader returns .unknown without asking")
        )
        print(indented(sample))
        guard enough else { return }

        let instructions = AgentPrompts.documentProfileInstructions(
            languages: languages
        )
        let prompt = AgentPrompts.documentProfilePrompt(
            sample: sample,
            languages: languages
        )
        let started = Date()
        var answer: String
        do {
            answer = try await agent.answer(
                instructions: instructions,
                prompt: prompt,
                expecting: .prose(approximately: 700)
            )
        } catch {
            print("\nthe agent threw: \(error)")
            print("— which DocumentReader turns into .unknown and swallows.")
            await raw(
                instructions: instructions,
                prompt: prompt,
                spec: spec,
                store: store
            )
            return
        }
        print(
            "\nanswer (" + String(format: "%.1f", Date().timeIntervalSince(started))
                + "s, \(answer.count) characters), as DocumentReader receives "
                + "it — after the agent has stripped reasoning and fences:"
        )
        print(indented(answer))

        print("\nwhat the parser makes of each line:")
        for line in AgentPrompts.stripWrapping(answer)
            .components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let marker = markers.first { trimmed.hasPrefix($0) }
            print(
                "  " + (marker.map { $0.padding(
                    toLength: 12,
                    withPad: " ",
                    startingAt: 0
                ) } ?? "— no marker ")
                    + "| " + String(trimmed.prefix(90))
            )
        }

        let profile = AgentPrompts.profile(from: answer)
        describe(profile)

        // The whole stage, end to end and more than once. Once is an
        // anecdote: prose is not decoded greedily, so a wording that answers
        // the form four times in five and rambles the fifth time is a
        // different thing from one that never answers it, and a single call
        // cannot tell them apart. This is what a change to the survey prompt
        // is judged on.
        var parsed = 0
        var termCounts: [Int] = []
        var offLanguage = 0
        var last = DocumentProfile.unknown
        for _ in 0..<rounds {
            let profile = await DocumentReader(
                languages: languages,
                agent: agent
            ).profile(from: sample)
            if !profile.isEmpty {
                parsed += 1
                last = profile
            }
            termCounts.append(profile.terms.count)
            // The answer is meant to be in the target language, and one in
            // the source language parses perfectly well — and then puts a
            // line of the source into the standing instructions that every
            // block is translated under.
            if languages.source.scriptShare(
                of: profile.kind + profile.subject + profile.register
            ) > 0.2 {
                offLanguage += 1
            }
        }
        print(
            "\nDocumentReader.profile(from:), \(rounds) times: "
                + "\(parsed) of \(rounds) parsed to a profile, "
                + "terms \(termCounts.map(String.init).joined(separator: "/"))"
                + (offLanguage == 0
                    ? ""
                    : ", \(offLanguage) answered in "
                        + languages.source.promptName)
        )
        if parsed < rounds {
            print("  an empty one emits no .readDocument event, and leaves "
                + "the translator with no guidance at all.")
        }
        if !last.isEmpty {
            print("what the translator would be told:")
            for line in last.guidanceLines() { print("  " + line) }
        }
        if profile.isEmpty {
            await raw(
                instructions: instructions,
                prompt: prompt,
                spec: spec,
                store: store
            )
        }

        // The other half of the same stage, asked the same way and reported
        // here because it fails the same way and is just as invisible: a name
        // that was not looked up is not an error, it is a transliteration
        // sitting in a finished translation.
        await names(sample, languages: languages, profile: last, agent: agent)
    }

    private static func names(
        _ sample: String,
        languages: LanguagePair,
        profile: DocumentProfile,
        agent: MLXTextAgent
    ) async {
        let answer = try? await agent.answer(
            instructions: AgentPrompts.nameInstructions(
                languages: languages,
                profile: profile
            ),
            prompt: AgentPrompts.namePrompt(
                sample: sample,
                languages: languages
            ),
            expecting: .prose(approximately: 900)
        )
        guard let answer else {
            print("\nNameResolver: the agent threw")
            return
        }
        let resolved = AgentPrompts.names(
            from: answer,
            language: languages.source
        )
        print("\nNameResolver: \(resolved.count) name"
            + (resolved.count == 1 ? "" : "s") + " from this answer:")
        print(indented(answer))
        for name in resolved { print("  \(name.source) → \(name.rendering)") }
    }

    /// Enough runs to tell a wording that works from one that got lucky, and
    /// few enough that the probe finishes while somebody is watching it.
    private static let rounds = 5

    /// The answer before anything is taken off it. Only asked for when the
    /// stripped one parsed to nothing, because the difference between the two
    /// is the difference between a model that would not answer and an answer
    /// that was thrown away on the way back.
    private static func raw(
        instructions: String,
        prompt: String,
        spec: LocalModelSpec,
        store: MLXModelStore
    ) async {
        guard let container = try? await store.prepare() else { return }
        let session = ChatSession(
            container,
            instructions: spec.thinkingSwitch.map { instructions + "\n" + $0 }
                ?? instructions,
            generateParameters: GenerateParameters(
                maxTokens: 700 + (spec.reasonsByDefault ? 512 : 0),
                temperature: 0.2
            ),
            processing: UserInput.Processing(
                resize: CGSize(width: 1_024, height: 1_024)
            )
        )
        guard let answer = try? await session.respond(to: prompt) else {
            print("\nthe same question asked directly also produced nothing.")
            return
        }
        print("\nthe same question asked directly, nothing stripped "
            + "(\(answer.count) characters):")
        print(indented(answer))
    }

    private static func describe(_ profile: DocumentProfile) {
        print("\nparsed:")
        print("  kind:       \(quoted(profile.kind))")
        print("  field:      \(profile.field.promptName)"
            + (profile.field.isKnown ? "" : " (unknown)"))
        print("  subject:    \(quoted(profile.subject))")
        print("  background: \(quoted(profile.background))")
        print("  register:   \(quoted(profile.register))")
        print("  terms:      \(profile.terms.count)")
        for (source, target) in profile.terms.sorted(by: { $0.key < $1.key }) {
            print("    \(source) → \(target)")
        }
        print("  notes:      \(profile.notes.count)")
        for note in profile.notes { print("    \(note)") }
        print("  isEmpty:    \(profile.isEmpty)")
    }

    private static let markers = [
        AgentPrompts.kindMarker,
        AgentPrompts.fieldMarker,
        AgentPrompts.subjectMarker,
        AgentPrompts.backgroundMarker,
        AgentPrompts.registerMarker,
        AgentPrompts.termMarker,
        AgentPrompts.noteMarker
    ]

    private static func quoted(_ text: String) -> String {
        text.isEmpty ? "(empty)" : "“\(text)”"
    }

    private static func indented(_ text: String) -> String {
        text.components(separatedBy: "\n")
            .map { "  | " + $0 }
            .joined(separator: "\n")
    }
}
#endif
