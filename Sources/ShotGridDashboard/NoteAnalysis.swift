import Foundation
import NaturalLanguage

/// What one ask in a note is. Requests and questions need something from you;
/// praise and info (headers, greetings, approvals, "pending anim") don't.
enum AskKind: String, Codable, CaseIterable {
    case request, question, praise, info

    var needsAction: Bool { self == .request || self == .question }
}

/// A note split into asks, and each ask's kind, worked out on this Mac only.
enum NoteAsks {
    /// An ask that only signs off or moves the shot along ("Director approved, please
    /// publish and qc the shot", "good to go, submit to QC"): no change to the work.
    static func isSignOff(_ ask: String) -> Bool {
        let text = ask.lowercased()
        let signOff = #"\b(approv\w*|publish\w*|qc|q\.c\.|final\w*|submit\w*|good to go|looks (good|great)|ship it|cbb|send (it )?(to|for) (qc|review|final))\b"#
        let change = #"\b(more|less|bigger|smaller|larger|faster|slower|slow|speed|push|pull|reduce|increase|decrease|add|remove|change|fix|adjust|tweak|move|shift|bright\w*|dark\w*|thin\w*|thick\w*|soft\w*|sharp\w*|longer|shorter|earlier|later|offset|timing|retime|but)\b"#
        return text.range(of: signOff, options: .regularExpression) != nil
            && text.range(of: change, options: .regularExpression) == nil
    }

    /// One ask per line or bullet; a single paragraph splits into sentences.
    static func split(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.replacingOccurrences(of: #"^([-•*]|\d+[.)])\s*"#, with: "", options: .regularExpression) }
            .filter { !$0.isEmpty }
        if lines.count > 1 { return lines }
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sentence, _, _, _ in
            if let sentence = sentence?.trimmingCharacters(in: .whitespacesAndNewlines), !sentence.isEmpty {
                sentences.append(sentence)
            }
        }
        return sentences.isEmpty ? [text] : sentences
    }

    // MARK: Rules

    /// Department tags, shot numbers and frame callouts in front of the ask
    /// ("0590 LAY", "FX/COMP:", "fr 1017,") say who and where, not what.
    private static let lead = try! NSRegularExpression(pattern:
        #"^(?:(?:\d{2,4}\s*-?\s*)|(?:(?:fx|f/x|comp|anim|anm|lay|layout|lrc|lgt|dmp|dsn|design|edit|qc|tech|prio\s*\d|fx tech|anim qc)[\s/:,-]*)|(?:fr\.?\s*\d+\s*[,:-]?\s*))+"#,
        options: [.caseInsensitive])

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Asking for a change, outright or by naming a problem.
    private static let change = #"\b(but|though|however|can we|could we|can you|could you|would you|please|pls|plz|need|needs|needed|should|let'?s|lets|make|add|remove|fix|adjust|try|more|less|too|missing|bigger|smaller|darker|brighter|lighter|tweak|change|reduce|increase|avoid|don'?t|swap|crash\w*|pop\w*|issue|wrong|instead|a bit|a touch|a little|kick\w* (it |this )?back|publish|qc|ensure|make sure|check|update|match|lift|push|pull|tone|dial|bring|have (him|her|them|it|the)|is it possible)\b"#

    private static let praise = #"\b(looks? (good|great|nice|amazing|awesome|cool|incredible|fantastic)|looking (good|great)|nice|good|great|love|lovely|amazing|awesome|brilliant|perfect|beautiful|cool|excellent|fantastic|incredible|well done|works( nicely| well)?|lgtm|sweet|stellar|killer|holy|wow|woo|spot on|nailed)\b|👍|🔥|🙌|❤️"#

    static func classify(_ raw: String) -> AskKind {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = text as NSString
        if let m = lead.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            text = ns.substring(from: m.range.upperBound).trimmingCharacters(in: .whitespaces)
        }
        let letters = text.filter(\.isLetter)
        // Headers, greetings and lone frame numbers: "ANIM:", "Hi Gabe,", "Fr 59", "Layout 1st Pass Notes:".
        if letters.count < 2 || text.hasSuffix(":") || matches(text, #"^(hi|hey|hello|dear)\b[^.!?]{0,30},?$"#)
            || matches(text, #"^(thanks|thank you|cheers|ty)\b[^.!?]{0,20}[!.]*$"#)
            || matches(text, #"\bnotes?\b.*\d{1,4}[/-]\d{1,2}[/-]\d{2,4}"#)
            || matches(text, #"^(shot|edit|layout)( kick ?off)? notes?:?$"#) { return .info }
        if text.contains("?") && !matches(text, #"^(can|could|would|will) (we|you|they|he|she|it)\b|\bis it possible\b"#) {
            return .question
        }
        // Status and context: "pending fx", "setting the shot to vwd", "EP Approved", "for the record".
        if matches(text, #"^(pending|waiting|setting (the shot )?(back )?to (vwd|viewed|fin|final)|on hold|fyi|for the record|this applies|you can reference|for reference)\b"#)
            || matches(text, #"\bmerged with\b|^\S+ (is|are) (approved|final)\b"#) { return .info }
        // "Approved with one tweak: …" still asks for something.
        if matches(text, #"\bapprov\w*\b"#) && !matches(text, #"\b(publish|qc|send|kick|but|though|need|tweak|change|fix|except|apart from|one thing)\b|:"#) { return .info }
        if matches(text, praise) && !matches(text, change) { return .praise }
        if matches(text, #"^(pending|waiting on)\b"#) { return .info }
        return .request
    }

    /// The rules decide; the model only settles praise. The rules are reliable on a
    /// note's structure (headers, greetings, questions, change wording) and the
    /// on-device model wasn't: on real notes it called "FX:" an ask, hid kickoff
    /// directions as info, and missed questions (2026-10-13). What it does better
    /// is recognising praise the rules don't know ("Chef's kiss", "Solid. No
    /// notes."). So:
    /// - a line the rules call a request with no change wording may become praise
    ///   if the model says praise (never info: that would hide an ask);
    /// - a line the rules call praise becomes a request if the model sees an ask
    ///   in it ("Love it, just fade it sooner");
    /// - everything else is the rules' call.
    static func combined(_ model: AskKind, _ text: String) -> AskKind {
        let rule = classify(text)
        switch (rule, model) {
        case (.request, .praise) where !matches(text, change): return .praise
        case (.praise, .request), (.praise, .question): return .request
        default: return rule
        }
    }

    // MARK: Departments

    /// Department names as notes write them, and the name to show.
    private static let departmentNames: [(name: String, pattern: String)] = [
        ("FX", "fx|f/x|sfx"), ("Anim", "anim|anm|animation"), ("Comp", "comp|cmp"),
        ("Lighting", "lrc|lgt|lighting"), ("Layout", "lay|layout"), ("DMP", "dmp"),
        ("Design", "dsn|design"), ("Edit", "edit"), ("Look Dev", "look ?dev|lookdev"),
        ("Model", "model|mdl"), ("Rig", "rig"),
    ]
    private static let departmentWord = departmentNames.map(\.pattern).joined(separator: "|")
    /// "0035 LRC / FX TECH -", "ANIM/FX:", "COMP:", "Fr 63 ANIM QC": the departments
    /// at the start of a line, with qualifiers ("QC", "TECH", "PRIO 2") after them.
    private static let departmentUnit = #"(?:"# + departmentWord
        + #")\b(?:\s+(?:qc|tech|prio\s*\d|pass|notes?|team|kick ?off|1st|revs))*"#
    private static let departmentLead = try! NSRegularExpression(pattern:
        #"^(?:(?:\d{2,4}|fr\.?\s*\d+)\s*[-:,]?\s*)?("# + departmentUnit
        + #"(?:\s*(?:/|&|,|and)\s*"# + departmentUnit + #")*)\s*(:|\s-\s|$)"#,
        options: [.caseInsensitive])

    private static let departmentRegexes: [(name: String, regex: NSRegularExpression)] = departmentNames.map {
        ($0.name, try! NSRegularExpression(pattern: #"\b(?:"# + $0.pattern + #")\b"#, options: [.caseInsensitive]))
    }
    private static let frameHeaderRegex = try! NSRegularExpression(pattern: #"^fr\.?\s*\d+$"#, options: [.caseInsensitive])
    private static let blockedWordRegex = try! NSRegularExpression(
        pattern: #"\b(pending|waiting (on|for)|hold until|on hold|blocked)\b"#, options: [.caseInsensitive])

    /// The departments a line starts with, and whether the line is only that
    /// (a header, so the lines under it are theirs).
    static func departments(of line: String) -> (names: Set<String>, header: Bool)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        let ns = text as NSString
        guard let m = departmentLead.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let words = ns.substring(with: m.range(at: 1))
        let wordRange = NSRange(location: 0, length: (words as NSString).length)
        var names = Set<String>()
        for dept in departmentRegexes where dept.regex.firstMatch(in: words, range: wordRange) != nil {
            names.insert(dept.name)
        }
        guard !names.isEmpty else { return nil }
        let rest = ns.substring(from: m.range.upperBound).trimmingCharacters(in: .whitespaces)
        return (names, rest.isEmpty)
    }

    /// Who each line is for, in a note with department sections ("ANIM:" then
    /// its bullets, or "- COMP: …" inline); nil where the note doesn't say.
    static func departments(_ lines: [String]) -> [Set<String>?] {
        var current: Set<String>?
        return lines.map { line in
            // "Fr 63" starts a new section.
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if frameHeaderRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil {
                current = nil; return nil
            }
            guard let found = departments(of: line) else { return current }
            if found.header { current = found.names }
            return found.names
        }
    }

    /// "pending anim", "waiting on DMP", "hold until we get the cam from anim":
    /// the department a note is waiting on.
    static func blockedOn(_ line: String) -> String? {
        let range = NSRange(location: 0, length: (line as NSString).length)
        guard blockedWordRegex.firstMatch(in: line, range: range) != nil else { return nil }
        return departmentRegexes.first { dept in
            dept.name != "FX" && dept.regex.firstMatch(in: line, range: range) != nil
        }?.name
    }

    // MARK: Similar asks

    /// Words that carry no subject in a note ("please", "can we", "the", "shot").
    private static let filler: Set<String> = [
        "a", "an", "the", "and", "or", "but", "to", "of", "in", "on", "at", "for", "with", "from", "by", "as",
        "is", "are", "be", "it", "its", "this", "that", "these", "those", "here", "there", "so", "we", "you",
        "he", "she", "they", "him", "her", "them", "his", "our", "your", "their", "i", "me", "my", "can",
        "could", "would", "should", "will", "please", "pls", "let", "lets", "let's", "us", "just", "bit",
        "little", "more", "less", "too", "very", "also", "still", "need", "needs", "make", "sure", "have",
        "has", "get", "see", "seeing", "shot", "frame", "fr", "fx", "anim", "comp", "lrc", "lay", "note",
        "notes", "think", "feel", "feels", "like", "some", "all", "one", "up", "down", "out", "now", "then",
        "when", "where", "what", "not", "no", "do", "dont", "don't", "try", "keep", "way", "much", "thanks"]

    nonisolated(unsafe) private static let keywordTagger = NLTagger(tagSchemes: [.lemma])
    private static let keywordLock = NSLock()

    /// The subject words of an ask, lemmatised ("sparks", "spark" → "spark").
    static func keywords(_ text: String) -> Set<String> {
        // One tagger, reused: making one per ask was half the cost (a sample of row picks).
        keywordLock.lock()
        defer { keywordLock.unlock() }
        var words = Set<String>()
        let tagger = keywordTagger
        tagger.string = text.lowercased()
        tagger.enumerateTags(in: tagger.string!.startIndex..<tagger.string!.endIndex, unit: .word, scheme: .lemma,
                             options: [.omitPunctuation, .omitWhitespace]) { tag, range in
            let word = tag?.rawValue ?? String(tagger.string![range])
            if word.count > 2, !filler.contains(word), !word.allSatisfy(\.isNumber) { words.insert(word) }
            return true
        }
        return words
    }

    /// How much two asks are about the same thing, 0...1: shared subject words
    /// over the shorter ask's (so "flicker" repeated in a longer note still counts).
    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(min(a.count, b.count))
    }
}
