import XCTest
@testable import OpenWhispCore

/// The pure edit logic behind `vocabulary.update`: dedupe, validation, stamping,
/// and the no-op paths the CLI/MCP report as "nothing changed".
final class VocabularyBridgeEditTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let old = Date(timeIntervalSince1970: 1_000)

    private func apply(_ p: BridgeWire.VocabularyUpdateParams, _ v: Vocabulary) -> VocabularyBridgeEdit.Outcome? {
        try? VocabularyBridgeEdit.apply(p, to: v, now: now).get()
    }

    private func rejection(_ p: BridgeWire.VocabularyUpdateParams) -> VocabularyBridgeEdit.Rejection? {
        guard case .failure(let r) = VocabularyBridgeEdit.apply(p, to: .empty, now: now) else { return nil }
        return r
    }

    // MARK: Terms

    func testAddTermTrimsAndAppends() {
        let out = apply(.init(op: .addTerm, term: "  Kubernetes "), .empty)
        XCTAssertEqual(out?.vocabulary.terms, ["Kubernetes"])
        XCTAssertEqual(out?.changed, true)
    }

    func testAddTermDedupesCaseInsensitively() {
        let v = Vocabulary(terms: ["Kubernetes"], substitutions: [])
        let out = apply(.init(op: .addTerm, term: "kubernetes"), v)
        XCTAssertEqual(out, .init(vocabulary: v, changed: false))
    }

    func testRemoveTermIsCaseInsensitive() {
        let v = Vocabulary(terms: ["Kubernetes", "OpenWhisp"], substitutions: [])
        let out = apply(.init(op: .removeTerm, term: "KUBERNETES"), v)
        XCTAssertEqual(out?.vocabulary.terms, ["OpenWhisp"])
        XCTAssertEqual(out?.changed, true)
    }

    func testRemoveMissingTermIsANoOp() {
        let v = Vocabulary(terms: ["OpenWhisp"], substitutions: [])
        XCTAssertEqual(apply(.init(op: .removeTerm, term: "nope"), v), .init(vocabulary: v, changed: false))
    }

    // MARK: Substitutions

    func testReplaceAddsAStampedRule() {
        let out = apply(.init(op: .replace, from: "clod code", to: "Claude Code"), .empty)
        XCTAssertEqual(out?.changed, true)
        XCTAssertEqual(out?.vocabulary.substitutions.map(\.from), ["clod code"])
        XCTAssertEqual(out?.vocabulary.substitutions.map(\.to), ["Claude Code"])
        XCTAssertEqual(out?.vocabulary.substitutions.first?.updatedAt, now)
    }

    func testReplaceSameRuleIsIdempotent() {
        let v = Vocabulary(terms: [], substitutions: [.init(from: "Clod", to: "Claude", updatedAt: old)])
        XCTAssertEqual(apply(.init(op: .replace, from: "clod", to: "Claude"), v), .init(vocabulary: v, changed: false))
    }

    func testReplaceRetargetsTheExistingRuleAndStampsIt() {
        let rule = Vocabulary.Substitution(from: "clod", to: "cloud", usageCount: 3, updatedAt: old)
        let out = apply(.init(op: .replace, from: "CLOD", to: "Claude"), Vocabulary(terms: [], substitutions: [rule]))
        XCTAssertEqual(out?.changed, true)
        XCTAssertEqual(out?.vocabulary.substitutions.count, 1)
        let edited = out?.vocabulary.substitutions.first
        XCTAssertEqual(edited?.id, rule.id)
        XCTAssertEqual(edited?.to, "Claude")
        XCTAssertEqual(edited?.usageCount, 3)
        XCTAssertEqual(edited?.updatedAt, now)
    }

    func testUnreplaceRemovesEveryRuleForThatPhrase() {
        let v = Vocabulary(terms: [], substitutions: [
            .init(from: "clod", to: "Claude"), .init(from: "Clod ", to: "cloud"), .init(from: "kube", to: "Kubernetes"),
        ])
        let out = apply(.init(op: .unreplace, from: "clod"), v)
        XCTAssertEqual(out?.changed, true)
        XCTAssertEqual(out?.vocabulary.substitutions.map(\.from), ["kube"])
    }

    func testUnreplaceMissingIsANoOp() {
        let v = Vocabulary(terms: [], substitutions: [.init(from: "kube", to: "Kubernetes")])
        XCTAssertEqual(apply(.init(op: .unreplace, from: "clod"), v), .init(vocabulary: v, changed: false))
    }

    // MARK: Validation

    func testRejectsMissingOrBlankFields() {
        XCTAssertEqual(rejection(.init(op: .addTerm)), .missing("term"))
        XCTAssertEqual(rejection(.init(op: .addTerm, term: "   ")), .missing("term"))
        XCTAssertEqual(rejection(.init(op: .replace, from: "clod")), .missing("to"))
        XCTAssertEqual(rejection(.init(op: .unreplace)), .missing("from"))
    }

    func testRejectsOverlongText() {
        let long = String(repeating: "a", count: VocabularyBridgeEdit.maxLength + 1)
        XCTAssertEqual(rejection(.init(op: .addTerm, term: long)), .tooLong("term"))
    }

    func testRejectsSecretShapedAdds() {
        XCTAssertEqual(rejection(.init(op: .addTerm, term: "sk-abc123")), .secret("term"))
        XCTAssertEqual(rejection(.init(op: .replace, from: "my key", to: "ghp_abcdef")), .secret("to"))
    }

    func testRejectionIsAnInvalidParamsWireError() {
        let err = VocabularyBridgeEdit.Rejection.missing("term").errorObject
        XCTAssertEqual(err.code, BridgeWire.ErrorObject.invalidParams)
        XCTAssertEqual(err.data?.reason, .malformedRequest)
    }

    // MARK: Bridge entry point + rendering

    func testUpdateCommitsOnlyWhenChanged() {
        var commits: [Vocabulary] = []
        let v = Vocabulary(terms: ["OpenWhisp"], substitutions: [])
        let same = VocabularyBridgeEdit.update(.init(op: .addTerm, term: "openwhisp"), current: v) { commits.append($0) }
        XCTAssertEqual(try same.get(), .init(changed: false))
        XCTAssertTrue(commits.isEmpty)

        let added = VocabularyBridgeEdit.update(.init(op: .addTerm, term: "Kubernetes"), current: v) { commits.append($0) }
        XCTAssertEqual(try added.get(), .init(changed: true))
        XCTAssertEqual(commits.map(\.terms), [["OpenWhisp", "Kubernetes"]])
    }

    func testListAndLinesRenderTermsThenRules() {
        let v = Vocabulary(terms: ["Kubernetes"], substitutions: [.init(from: "clod", to: "Claude")])
        let list = VocabularyBridgeEdit.listResult(v)
        XCTAssertEqual(list, .init(terms: ["Kubernetes"], substitutions: [.init(from: "clod", to: "Claude")]))
        XCTAssertEqual(VocabularyBridgeEdit.lines(list), ["Kubernetes", "clod -> Claude"])
    }

    func testSummarySaysWhetherAnythingChanged() {
        XCTAssertEqual(VocabularyBridgeEdit.summary(.init(op: .addTerm, term: " Kube "), changed: true), "added term 'Kube'")
        XCTAssertEqual(VocabularyBridgeEdit.summary(.init(op: .addTerm, term: "Kube"), changed: false),
                       "'Kube' is already in the vocabulary")
        XCTAssertEqual(VocabularyBridgeEdit.summary(.init(op: .unreplace, from: "clod"), changed: false),
                       "no substitution for 'clod'")
    }
}
