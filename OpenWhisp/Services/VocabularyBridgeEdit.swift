import Foundation

/// Pure logic behind the Agent Bridge `vocabulary.*` verbs: validate an agent's
/// edit and apply it to a ``Vocabulary`` value. The app hands the result to its
/// live `vocabulary`, so the editor and the debounced save see it at once.
///
/// Substitution edits go through the stamped helpers on ``Vocabulary`` so the
/// sync merge's last-writer-wins keeps working. Adds are idempotent: repeating
/// one reports `changed: false` instead of growing a duplicate.
public enum VocabularyBridgeEdit {

    /// Terms and phrases are names and short jargon; anything longer is almost
    /// certainly pasted text, not vocabulary.
    public static let maxLength = 100

    public enum Rejection: Equatable, Error {
        case missing(String)
        case tooLong(String)
        /// Credential-shaped text would be inserted into transcripts and synced
        /// to the phone, so it is refused like the self-learning path does.
        case secret(String)

        public var message: String {
            switch self {
            case .missing(let field): return "'\(field)' is required and can't be empty"
            case .tooLong(let field): return "'\(field)' is longer than \(VocabularyBridgeEdit.maxLength) characters"
            case .secret(let field): return "'\(field)' looks like a secret (API key, token, or hash), so it isn't added"
            }
        }

        public var errorObject: BridgeWire.ErrorObject {
            BridgeWire.ErrorObject(
                code: BridgeWire.ErrorObject.invalidParams,
                message: message,
                data: BridgeWire.ErrorData(reason: .malformedRequest))
        }
    }

    public struct Outcome: Equatable {
        public var vocabulary: Vocabulary
        public var changed: Bool
    }

    public static func listResult(_ vocabulary: Vocabulary) -> BridgeWire.VocabularyListResult {
        BridgeWire.VocabularyListResult(
            terms: vocabulary.terms,
            substitutions: vocabulary.substitutions.map {
                BridgeWire.VocabularySubstitutionDTO(from: $0.from, to: $0.to)
            })
    }

    public static func apply(
        _ params: BridgeWire.VocabularyUpdateParams, to vocabulary: Vocabulary, now: Date = Date()
    ) -> Result<Outcome, Rejection> {
        Result { () throws(Rejection) -> Outcome in try edit(params, vocabulary, now) }
    }

    /// The bridge entry point: `commit` runs only when the edit changed
    /// something, so a no-op never touches the live value (or schedules a save).
    public static func update(
        _ params: BridgeWire.VocabularyUpdateParams, current: Vocabulary, now: Date = Date(),
        commit: (Vocabulary) -> Void
    ) -> Result<BridgeWire.VocabularyUpdateResult, BridgeWire.ErrorObject> {
        switch apply(params, to: current, now: now) {
        case .success(let outcome):
            if outcome.changed { commit(outcome.vocabulary) }
            return .success(BridgeWire.VocabularyUpdateResult(changed: outcome.changed))
        case .failure(let rejection):
            return .failure(rejection.errorObject)
        }
    }

    /// Plain-text rendering shared by the CLI and the MCP tool: terms one per
    /// line, then `heard -> correct`.
    public static func lines(_ list: BridgeWire.VocabularyListResult) -> [String] {
        list.terms + list.substitutions.map { "\($0.from) -> \($0.to)" }
    }

    /// One human line saying what an update did, for the CLI and the MCP tool.
    public static func summary(_ params: BridgeWire.VocabularyUpdateParams, changed: Bool) -> String {
        func t(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        switch params.op {
        case .addTerm:
            return changed ? "added term '\(t(params.term))'" : "'\(t(params.term))' is already in the vocabulary"
        case .removeTerm:
            return changed ? "removed term '\(t(params.term))'" : "'\(t(params.term))' isn't in the vocabulary"
        case .replace:
            let rule = "'\(t(params.from))' -> '\(t(params.to))'"
            return changed ? "saved \(rule)" : "\(rule) is already there"
        case .unreplace:
            return changed ? "removed the substitution for '\(t(params.from))'"
                           : "no substitution for '\(t(params.from))'"
        }
    }

    private static func edit(
        _ params: BridgeWire.VocabularyUpdateParams, _ vocabulary: Vocabulary, _ now: Date
    ) throws(Rejection) -> Outcome {
        switch params.op {
        case .addTerm:
            let term = try field("term", params.term, rejectSecrets: true)
            guard !vocabulary.terms.contains(where: { matches($0, term) }) else {
                return Outcome(vocabulary: vocabulary, changed: false)
            }
            var copy = vocabulary
            copy.terms.append(term)
            return Outcome(vocabulary: copy, changed: true)

        case .removeTerm:
            let term = try field("term", params.term, rejectSecrets: false)
            var copy = vocabulary
            copy.terms.removeAll { matches($0, term) }
            return Outcome(vocabulary: copy, changed: copy.terms.count != vocabulary.terms.count)

        case .replace:
            let from = try field("from", params.from, rejectSecrets: true)
            let to = try field("to", params.to, rejectSecrets: true)
            let sameFrom = vocabulary.substitutions.filter { matches($0.from, from) }
            if sameFrom.contains(where: { $0.to.trimmingCharacters(in: .whitespacesAndNewlines) == to }) {
                return Outcome(vocabulary: vocabulary, changed: false)
            }
            // A second rule for the same phrase would never fire (the first one
            // rewrites it), so retarget the existing rule instead.
            if let existing = sameFrom.first {
                let edited = vocabulary.editingSubstitution(existing.id, now: now) { $0.to = to }
                return Outcome(vocabulary: edited, changed: true)
            }
            let added = vocabulary.addingSubstitutionIfAbsent(
                Vocabulary.Substitution(from: from, to: to), now: now)
            return Outcome(vocabulary: added, changed: added != vocabulary)

        case .unreplace:
            let from = try field("from", params.from, rejectSecrets: false)
            let removed = vocabulary.substitutions
                .filter { matches($0.from, from) }
                .reduce(vocabulary) { $0.removingSubstitution($1.id) }
            return Outcome(vocabulary: removed, changed: removed != vocabulary)
        }
    }

    private static func field(_ name: String, _ raw: String?, rejectSecrets: Bool) throws(Rejection) -> String {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw .missing(name) }
        guard value.count <= maxLength else { throw .tooLong(name) }
        if rejectSecrets && SecretTokenGuard.containsSecret(value) { throw .secret(name) }
        return value
    }

    private static func matches(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(b) == .orderedSame
    }
}
