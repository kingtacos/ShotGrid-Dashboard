import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple's on-device language model (Apple Intelligence) reading notes. Nothing
/// leaves the Mac. Built without macros (only Command Line Tools here), so the
/// answer's shape is a runtime schema rather than @Generable.
enum NoteModel {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    /// Why the model can't be used, for the settings footnote.
    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.appleIntelligenceNotEnabled): return "Apple Intelligence is off in System Settings"
            case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading its model"
            case .unavailable(.deviceNotEligible): return "This Mac can't run Apple Intelligence"
            case .unavailable: return "Apple Intelligence is unavailable"
            }
        }
        #endif
        return "Needs macOS 26 or later"
    }

    static let instructions = """
        You sort notes from VFX and animation reviews. Each note is split into numbered lines. \
        Give each line one kind:
        request: asks for any change or work, directly or by naming a problem \
        ("too dark", "missing the trail", "popping at 1037", "Looks great but tilt up a bit", \
        "Director approved, please publish and QC").
        question: asks the artist something that needs an answer, not a change ("What scale should we use?").
        praise: only compliments or approval of the work, with nothing to change ("Looks good!", "Love it").
        info: headers, greetings, thanks, shot or frame labels, status ("pending anim", "EP Approved", \
        "setting to viewed"), or context with nothing to do.
        A line that praises and also asks for something is a request. \
        Describing something wrong is a request even with no verb. \
        When unsure between request and anything else, choose request.

        Example note:
        1. LRC:
        2. Rim light feels flat on the left side
        3. Can we get the sparks to fade by 1050?
        4. Did you pick up the new lighting rig?
        5. Lovely work on the smoke!
        6. Pending comp
        Answer:
        1. info
        2. request
        3. request
        4. question
        5. praise
        6. info
        """

    /// Kinds for each ask, in order; nil if the model is unavailable or answered
    /// with the wrong number of lines.
    static func classify(_ asks: [String]) async -> [AskKind]? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), isAvailable, !asks.isEmpty else { return nil }
        do {
            let kind = DynamicGenerationSchema(name: "Kind", anyOf: AskKind.allCases.map(\.rawValue))
            let list = DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(referenceTo: "Kind"),
                                               minimumElements: asks.count, maximumElements: asks.count)
            let root = DynamicGenerationSchema(name: "Note", properties: [
                .init(name: "kinds", description: "One kind per numbered line, in order", schema: list)])
            let schema = try GenerationSchema(root: root, dependencies: [kind])
            let session = LanguageModelSession(instructions: instructions)
            let prompt = asks.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            let response = try await session.respond(to: prompt, schema: schema,
                                                     options: GenerationOptions(sampling: .greedy))
            let raw = try response.content.value([String].self, forProperty: "kinds")
            let kinds = raw.compactMap(AskKind.init(rawValue:))
            return kinds.count == asks.count ? kinds : nil
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}
