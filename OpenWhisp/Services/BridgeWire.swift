import Foundation

/// The OpenWhisp **Agent Bridge** wire contract: the JSON-RPC 2.0 message shapes,
/// method/capability names, and error codes shared by the app (which runs the
/// control-plane socket server) and its adapters — the `openwhisp` CLI and the
/// `openwhisp mcp` stdio server (clients).
///
/// Foundation-only and `Codable`, so it lives in `OpenWhispCore` and the
/// serialization + version-negotiation logic is unit-tested with `swift test`.
/// The app compiles this file into the same module as `AppState` (flat `swiftc`
/// build), while the CLI target imports `OpenWhispCore` as a library — hence
/// every declaration here is `public`.
///
/// **Tolerant by design** (mirrors `ConfigBundle`): additive-only fields within a
/// `protocolVersion`, unknown request fields ignored on decode, and a handshake
/// that rejects a client claiming a *newer* protocol than this build understands.
public enum BridgeWire {

    /// Current wire protocol MAJOR version. Bump only on a BREAKING change to the
    /// shapes below. The server advertises this in `bridge.hello`; the negotiated
    /// version for a connection is `min(client, server)`, and a client claiming a
    /// higher major than this build is rejected (reject-from-the-future).
    ///
    /// ADDITIVE changes — new methods, new result fields, new capabilities — do
    /// NOT bump this: they are gated by the capabilities handshake so an older
    /// peer simply never sees them (the `transcribeFile` precedent, and the
    /// `sync` verbs added in MAK-51 WP0b). We track those additive milestones as a
    /// human-readable label (``wireVersionLabel``) rather than a wire field.
    ///
    /// v1.3 (MAK-83): `transcribe.file` is now a LIVE additive verb — an agent
    /// hands OpenWhisp a local audio file and gets the transcript back, all
    /// on-device. Still additive (gated by the `transcribeFile` capability), so a
    /// client that never learns it exists is untouched.
    ///
    /// v1.4: `vocabulary.list` / `vocabulary.update` let an agent read and edit
    /// the user's vocabulary in the running app. Additive, gated by the
    /// `vocabulary` capability + consent scope.
    public static let protocolVersion = 1

    /// Human-readable additive-milestone label for logs / docs / the settings
    /// pane. NOT sent on the wire and NEVER used for authorization or negotiation
    /// (that is ``protocolVersion`` + ``Capability``). Bumped on each additive
    /// milestone: v1.0 base verbs, v1.1 reserved `transcribe.file`, v1.2 the
    /// `sync.*` verbs (MAK-51 WP0b), v1.3 `transcribe.file` LIVE (MAK-83), v1.4
    /// the `vocabulary.*` verbs.
    public static let wireVersionLabel = "1.4"

    /// The one JSON-RPC frame cap the transport enforces (1 MiB). A line longer
    /// than this closes the connection — a broken/hostile client can't force the
    /// server to buffer unbounded input.
    public static let maxFrameBytes = 1 << 20

    // MARK: - Version negotiation

    public enum NegotiationError: Error, Equatable {
        /// The client's `protocolVersion` is newer than this build supports; we
        /// can't know what a higher version means, so we refuse (ConfigBundle
        /// reject-from-the-future precedent).
        case unsupportedVersion(client: Int, supported: Int)
    }

    /// Reject a client from the future; otherwise agree on the lower of the two
    /// versions so an older app and a newer CLI still speak a common subset.
    public static func negotiatedProtocolVersion(clientProtocolVersion: Int) throws -> Int {
        guard clientProtocolVersion <= protocolVersion else {
            throw NegotiationError.unsupportedVersion(
                client: clientProtocolVersion, supported: protocolVersion
            )
        }
        return Swift.min(clientProtocolVersion, protocolVersion)
    }

    // MARK: - Method + capability names

    /// Request methods a client may invoke. Notification method names live in
    /// ``Notify``. Raw values are the on-the-wire `method` strings.
    public enum Method: String, Codable, Sendable, CaseIterable {
        case hello = "bridge.hello"
        case status = "status"
        case dictate = "dictate"
        case dictateStop = "dictate.stop"
        case dictateCancel = "dictate.cancel"
        case refine = "refine"
        case historyList = "history.list"
        /// (MAK-83, wire v1.3) Transcribe a local audio file the agent points at,
        /// on-device. Gated by the `transcribeFile` capability + the same-named
        /// consent scope. The name was reserved from v1.0 and is now wired.
        case transcribeFile = "transcribe.file"
        /// P2P sync (MAK-51 WP0b, wire v1.2). Gated by the `sync` capability so a
        /// v1 client that never learns the verb exists is untouched.
        /// `sync.manifest` returns section hashes + a history head so a peer can
        /// decide what to pull/push without shipping the whole bundle.
        case syncManifest = "sync.manifest"
        /// Fetch a (full or delta) ConfigBundle + history entries since a cursor.
        case syncPull = "sync.pull"
        /// Mirror shape, phone→Mac: offer a bundle + history delta to merge.
        case syncPush = "sync.push"
        /// (wire v1.4) Read the user's vocabulary terms + substitutions.
        case vocabularyList = "vocabulary.list"
        /// (wire v1.4) One idempotent edit of the vocabulary, applied to the
        /// running app's live copy (see ``VocabularyUpdateParams``).
        case vocabularyUpdate = "vocabulary.update"

        /// The consent scope a call of this method MUST be granted before the
        /// server will run it, or nil for an unguarded method. This is the single
        /// source of truth for the per-scope enforcement in
        /// `AgentBridgeServer.execute` (and the LAN server) — each guarded verb
        /// resolves consent against exactly the scope named here, so a mic grant
        /// never rides history and vice-versa (MAK-81).
        ///
        /// Unguarded (nil):
        /// - `hello` establishes the connection and only advertises the client's
        ///   CURRENT posture (it never acts on a scope);
        /// - `status` is a read-only health snapshot with no private content;
        /// - `dictate.stop` / `dictate.cancel` only END a session the SAME client
        ///   already started under a `dictate` grant — they can't start listening,
        ///   read history, or refine, so gating them would just let a caller get
        ///   stuck unable to stop its own session.
        ///
        /// Kept exhaustive (no `default`) so adding a Method forces a scope
        /// decision here; `transcribe.file` reads a local audio file the agent
        /// hands over and so is guarded by its OWN `transcribeFile` scope (MAK-83).
        public var requiredScope: AgentScope? {
            switch self {
            case .hello, .status, .dictateStop, .dictateCancel:
                return nil
            case .dictate:        return .dictate
            case .historyList:    return .history
            case .refine:         return .refine
            case .transcribeFile: return .transcribeFile
            case .syncManifest, .syncPull, .syncPush:
                return .sync
            case .vocabularyList, .vocabularyUpdate:
                return .vocabulary
            }
        }
    }

    /// Server→client notification method names (no `id`, no response).
    public enum Notify {
        public static let dictateState = "dictate.state"
        public static let dictatePartial = "dictate.partial" // v1.1
        public static let consent = "bridge.consent"
    }

    /// Capability tokens advertised in `HelloResult.capabilities`. Adapters use
    /// these to hide tools the running app doesn't offer (e.g. `transcribeFile`
    /// before v1.1).
    public enum Capability {
        public static let dictate = "dictate"
        public static let refine = "refine"
        public static let history = "history"
        public static let transcribeFile = "transcribeFile" // reserved for v1.1
        /// P2P config/history sync (MAK-51 WP0b, wire v1.2). A build that offers
        /// `sync.manifest`/`sync.pull`/`sync.push` advertises this; a v1 client
        /// that never sees it is untouched.
        public static let sync = "sync"
        /// `vocabulary.list` / `vocabulary.update` (wire v1.4).
        public static let vocabulary = "vocabulary"
    }

    // MARK: - Error codes

    /// Domain error codes, carried in ``ErrorData/reason``. The JSON-RPC numeric
    /// `code` on ``ErrorObject`` conveys transport-level classification; this enum
    /// conveys what actually happened so the CLI can map it to an exit code and an
    /// agent can decide whether to retry.
    public enum ErrorCode: String, Codable, Sendable, Equatable, CaseIterable {
        /// A session (user- or agent-initiated) is already active; the human
        /// always wins the mic. No queueing — the caller may retry after waiting.
        case busy
        /// This client has hit its dictation rate limit (a per-client cooldown
        /// between sessions and/or a sessions-per-hour cap). Distinct from
        /// ``busy``: nothing else is using the mic — this client is deliberately
        /// throttled so an always-allowed agent can't hold the mic continuously.
        /// ``ErrorData/retryAfterSeconds`` carries when it may try again.
        case rateLimited
        /// The user pressed Esc / the client called `dictate.cancel`. Per the
        /// cancel invariant, a cancelled dictate returns NO transcript text.
        case cancelled
        /// `timeoutSeconds` elapsed with nothing transcribed.
        case timeout
        /// The user (or a stored policy) denied this client's request.
        case consentDenied
        /// A secure text field was focused; agent dictation refuses.
        case secureField
        /// No usable LLM is configured, the bundled model is missing, or a local
        /// generation failed. On `refine`, ``ErrorData/originalText`` carries the
        /// caller's text back so the agent can proceed unrefined.
        case llmUnavailable
        /// Agent-initiated cloud LLM use is disabled. The user's provider is
        /// OpenAI and they have not enabled "Allow agents to use cloud AI".
        case cloudRefineDisabled
        /// The microphone permission is not yet granted; the bridge will not
        /// surface the TCC prompt on an agent's behalf.
        case micPermissionNeeded
        /// (v1.1) `transcribe.file` was given an unsupported audio format.
        case unsupportedFormat
        /// The client's `protocolVersion` is newer than this build supports.
        case unsupportedVersion
        /// A microphone/audio device error aborted the session.
        case audioUnavailable
        /// History is off in Settings; `history.list` returns an empty list, but
        /// this code exists for callers that want the explicit signal.
        case historyDisabled
        /// The first frame wasn't `bridge.hello`, or a frame was malformed /
        /// oversized.
        case malformedRequest
        /// Unknown method name.
        case unknownMethod
        /// An unexpected server-side failure.
        case internalError
    }

    // MARK: - JSON-RPC envelope

    /// A JSON-RPC 2.0 id: a string, an integer, or null. Modeled precisely so the
    /// server can echo the client's id back unchanged.
    public enum RPCID: Codable, Sendable, Equatable {
        case string(String)
        case number(Int)
        case null

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() {
                self = .null
            } else if let i = try? c.decode(Int.self) {
                self = .number(i)
            } else if let s = try? c.decode(String.self) {
                self = .string(s)
            } else {
                throw DecodingError.dataCorruptedError(
                    in: c, debugDescription: "JSON-RPC id must be string, number, or null"
                )
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .string(let s): try c.encode(s)
            case .number(let n): try c.encode(n)
            case .null: try c.encodeNil()
            }
        }
    }

    /// The minimal envelope the server decodes first, to learn `id` + `method`
    /// before re-decoding the same line as a typed ``Request``. `params` is
    /// intentionally omitted here (its type isn't known until `method` is read).
    public struct RequestEnvelope: Codable, Sendable, Equatable {
        public var jsonrpc: String
        public var id: RPCID?
        public var method: String

        public init(jsonrpc: String = "2.0", id: RPCID?, method: String) {
            self.jsonrpc = jsonrpc
            self.id = id
            self.method = method
        }

        // Tolerant decode: `method` is required, but a client (or a `nc` tester)
        // that omits `jsonrpc`/`id` is accepted rather than silently closed.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.method = try c.decode(String.self, forKey: .method)
            self.jsonrpc = try c.decodeIfPresent(String.self, forKey: .jsonrpc) ?? "2.0"
            self.id = try c.decodeIfPresent(RPCID.self, forKey: .id)
        }
    }

    /// A typed request. Decode a line with `Params == Never`-shaped stubs by using
    /// ``NoParams`` for parameterless methods.
    public struct Request<Params: Codable & Sendable>: Codable, Sendable {
        public var jsonrpc: String
        public var id: RPCID?
        public var method: String
        public var params: Params?

        public init(id: RPCID?, method: String, params: Params?) {
            self.jsonrpc = "2.0"
            self.id = id
            self.method = method
            self.params = params
        }
    }

    /// A typed response. Exactly one of `result` / `error` is set.
    public struct Response<Result: Codable & Sendable>: Codable, Sendable {
        public var jsonrpc: String
        public var id: RPCID?
        public var result: Result?
        public var error: ErrorObject?

        public init(id: RPCID?, result: Result) {
            self.jsonrpc = "2.0"
            self.id = id
            self.result = result
            self.error = nil
        }

        public init(id: RPCID?, error: ErrorObject) {
            self.jsonrpc = "2.0"
            self.id = id
            self.result = nil
            self.error = error
        }
    }

    /// A server→client notification: no `id`, never answered.
    public struct Notification<Params: Codable & Sendable>: Codable, Sendable {
        public var jsonrpc: String
        public var method: String
        public var params: Params

        public init(method: String, params: Params) {
            self.jsonrpc = "2.0"
            self.method = method
            self.params = params
        }
    }

    /// Placeholder params for methods that take no arguments.
    public struct NoParams: Codable, Sendable, Equatable {
        public init() {}
    }
}

// Conditional `Equatable` for the generic envelopes — synthesized when the
// payload is Equatable. Handy for tests and diffing, harmless in production
// (`RPCID` and `ErrorObject` are already Equatable).
extension BridgeWire.Request: Equatable where Params: Equatable {}
extension BridgeWire.Response: Equatable where Result: Equatable {}
extension BridgeWire.Notification: Equatable where Params: Equatable {}

extension BridgeWire {

    public struct ErrorObject: Codable, Sendable, Equatable, Error {
        /// JSON-RPC numeric code. `-32601` method not found, `-32602` invalid
        /// params, `-32700` parse error, `-32600` invalid request; all domain
        /// failures use `-32000` (server error) with the specifics in ``data``.
        public var code: Int
        public var message: String
        public var data: ErrorData?

        public init(code: Int, message: String, data: ErrorData? = nil) {
            self.code = code
            self.message = message
            self.data = data
        }

        // JSON-RPC reserved codes.
        public static let parseError = -32700
        public static let invalidRequest = -32600
        public static let methodNotFound = -32601
        public static let invalidParams = -32602
        public static let serverError = -32000

        /// Build a domain error (`serverError` code + a `reason`).
        public static func domain(
            _ reason: ErrorCode, message: String,
            originalText: String? = nil, retryAfterSeconds: Int? = nil
        ) -> ErrorObject {
            ErrorObject(
                code: serverError,
                message: message,
                data: ErrorData(reason: reason, originalText: originalText, retryAfterSeconds: retryAfterSeconds)
            )
        }
    }

    /// Surface the wire error's human-readable `message` wherever Foundation
    /// formats the error (`localizedDescription`, string interpolation of
    /// NSError). Without this, the NSError bridge renders the useless
    /// "OpenWhisp.BridgeWire.ErrorObject error 1." and the real reason —
    /// "built-in model unavailable", "busy dictating", the HTTP failure — is
    /// swallowed at every display site (meeting summary status, agent errors).
    ///
    /// Kept in BridgeWire so the CLI/MCP side benefits identically.

    public struct ErrorData: Codable, Sendable, Equatable {
        public var reason: ErrorCode?
        /// On `refine` failure, the caller's original text — so an agent can
        /// proceed unrefined (mirrors the overlay's insert-unrefined fallback).
        /// NEVER used to smuggle a cancelled dictation's transcript.
        public var originalText: String?
        /// On a ``ErrorCode/rateLimited`` refusal, whole seconds the client should
        /// wait before retrying `dictate` (ceil of the true wait, so a retry after
        /// this many seconds is guaranteed past the limit). Absent otherwise.
        public var retryAfterSeconds: Int?

        public init(reason: ErrorCode? = nil, originalText: String? = nil, retryAfterSeconds: Int? = nil) {
            self.reason = reason
            self.originalText = originalText
            self.retryAfterSeconds = retryAfterSeconds
        }

        /// Lenient decoding: a `reason` string this build doesn't know (a newer
        /// app introducing a new ``ErrorCode``) decodes as nil instead of failing
        /// the whole response — an old CLI must still surface the app's `message`
        /// (falling back to a generic exit code) rather than dying with
        /// "undecodable response".
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            reason = (try c.decodeIfPresent(String.self, forKey: .reason)).flatMap(ErrorCode.init(rawValue:))
            originalText = try c.decodeIfPresent(String.self, forKey: .originalText)
            retryAfterSeconds = try c.decodeIfPresent(Int.self, forKey: .retryAfterSeconds)
        }

        private enum CodingKeys: String, CodingKey {
            case reason, originalText, retryAfterSeconds
        }
    }

    // MARK: - bridge.hello

    public struct HelloParams: Codable, Sendable, Equatable {
        public var protocolVersion: Int
        public var clientName: String
        public var clientVersion: String
        /// A best-effort hint (e.g. the bare CLI's parent process name); never
        /// trusted for authorization.
        public var parentProcess: String?
        /// LAN transport only (cross-repo BINDING contract): the paired peer's
        /// UUID this client claims to be. MUST be accompanied by `peerProof`; the
        /// LAN server closes the connection when either is missing or the proof
        /// doesn't verify. Absent (and ignored) on the UNIX socket, where the
        /// code-signing identity authenticates instead. Additive + optional, so
        /// v1 clients are untouched.
        public var peerID: String?
        /// base64(HMAC-SHA256(key: pairing PSK, msg: "openwhisp-peer-binding:" +
        /// peerID)) — see `LANPeerProof`. Proves possession of the CLAIMED peer's
        /// PSK, because TLS alone only proves possession of SOME registered PSK
        /// (the metadata API can't say which one was negotiated).
        public var peerProof: String?

        public init(
            protocolVersion: Int, clientName: String, clientVersion: String,
            parentProcess: String? = nil, peerID: String? = nil, peerProof: String? = nil
        ) {
            self.protocolVersion = protocolVersion
            self.clientName = clientName
            self.clientVersion = clientVersion
            self.parentProcess = parentProcess
            self.peerID = peerID
            self.peerProof = peerProof
        }
    }

    public enum ConsentState: String, Codable, Sendable, Equatable {
        case granted, pending, denied
    }

    public struct HelloResult: Codable, Sendable, Equatable {
        public var protocolVersion: Int
        public var appVersion: String
        public var capabilities: [String]
        public var clientId: String
        /// Summary posture across every scope: `.granted` only when ALL scopes
        /// are already allowed, `.denied` only when all are denied, else
        /// `.pending`. Too lossy on its own once consent is per-scope — read
        /// ``consentScopes`` for the actionable state.
        public var consent: ConsentState
        /// Per-scope posture, keyed by scope name ("dictate"/"history"/"refine").
        /// Additive (older servers omit it; tolerant decode makes that nil).
        public var consentScopes: [String: ConsentState]?

        public init(
            protocolVersion: Int, appVersion: String, capabilities: [String],
            clientId: String, consent: ConsentState,
            consentScopes: [String: ConsentState]? = nil
        ) {
            self.protocolVersion = protocolVersion
            self.appVersion = appVersion
            self.capabilities = capabilities
            self.clientId = clientId
            self.consent = consent
            self.consentScopes = consentScopes
        }
    }

    // MARK: - status

    public struct StatusResult: Codable, Sendable, Equatable {
        public var appVersion: String
        public var engine: String
        public var model: String
        public var sessionActive: Bool
        public var llmConfigured: Bool
        public var llmProvider: String
        /// True when the configured LLM path leaves the device (provider ==
        /// openai). Lets an adapter disclose posture before calling `refine`.
        public var sendsTextToCloud: Bool
        public var historyEnabled: Bool

        public init(
            appVersion: String, engine: String, model: String, sessionActive: Bool,
            llmConfigured: Bool, llmProvider: String, sendsTextToCloud: Bool,
            historyEnabled: Bool
        ) {
            self.appVersion = appVersion
            self.engine = engine
            self.model = model
            self.sessionActive = sessionActive
            self.llmConfigured = llmConfigured
            self.llmProvider = llmProvider
            self.sendsTextToCloud = sendsTextToCloud
            self.historyEnabled = historyEnabled
        }
    }

    // MARK: - dictate

    /// Workspace context ABOUT the client's own working environment, injected into
    /// the on-device engine's bias path and the local cleanup prompt so spoken dev
    /// terms — a branch name, a file name, the project name — transcribe correctly
    /// in an agent dictation (MAK-75). Purely local: it primes recognition and (for
    /// a local LLM) cleanup, never leaves the machine, and is never persisted.
    ///
    /// Additive + fully optional (every field nil-able), so an old client that
    /// omits `context` decodes unchanged. The MCP adapter can also SELF-DERIVE
    /// `cwd`/`gitBranch` from the working dir it inherits, so the MCP path needs
    /// zero client changes.
    public struct DictateContext: Codable, Sendable, Equatable {
        /// The client's working directory (full path or basename). Only its path
        /// components are mined for terms.
        public var cwd: String?
        /// The checked-out git branch (e.g. `feat/mak-75-agent-context`).
        public var gitBranch: String?
        /// Extra client-supplied identifiers: recent file names, symbols, jargon.
        public var terms: [String]?

        public init(cwd: String? = nil, gitBranch: String? = nil, terms: [String]? = nil) {
            self.cwd = cwd
            self.gitBranch = gitBranch
            self.terms = terms
        }

        /// True when there's nothing to derive terms from (so the server can skip
        /// the whole context path).
        public var isEmpty: Bool {
            (cwd?.isEmpty ?? true) && (gitBranch?.isEmpty ?? true) && (terms?.isEmpty ?? true)
        }
    }

    public struct DictateParams: Codable, Sendable, Equatable {
        /// The agent's question, shown in the overlay (sanitized + client-name
        /// prefixed by the server before display).
        public var prompt: String?
        /// Defaulted server-side to 60, hard-capped at 300.
        public var timeoutSeconds: Int?
        public var language: String?
        /// Optional workspace context for bias/cleanup (MAK-75). Additive; older
        /// clients omit it. See ``DictateContext``.
        public var context: DictateContext?
        /// MAK-76: whether an auto-stop (silence / EOU) returns the transcript
        /// immediately. `nil` (the wire default for older clients) is treated as
        /// `true` — the legacy behavior. When the client passes `false`, an
        /// auto-stop instead opens a brief confirm/append window in the overlay
        /// before the transcript is returned; a deliberate hotkey tap always
        /// submits now regardless. Additive + backward-compatible: an old server
        /// that ignores the field just keeps auto-submitting.
        public var autoSubmit: Bool?

        public init(prompt: String? = nil, timeoutSeconds: Int? = nil, language: String? = nil,
                    context: DictateContext? = nil, autoSubmit: Bool? = nil) {
            self.prompt = prompt
            self.timeoutSeconds = timeoutSeconds
            self.language = language
            self.context = context
            self.autoSubmit = autoSubmit
        }

        public static let defaultTimeoutSeconds = 60
        public static let maxTimeoutSeconds = 300
        /// The effective autoSubmit when the field is absent: legacy immediate
        /// return.
        public static let defaultAutoSubmit = true
    }

    /// How an agent-initiated dictation ended. `cancel` is absent by design: a
    /// cancel produces an error, never a result.
    public enum DictateEnd: String, Codable, Sendable, Equatable {
        case user   // user finished (hotkey tap / silence)
        case timeout
        case stop   // client called dictate.stop
    }

    public struct DictateResult: Codable, Sendable, Equatable {
        public var text: String
        public var durationSeconds: Double
        public var timedOut: Bool
        public var endedBy: DictateEnd

        public init(text: String, durationSeconds: Double, timedOut: Bool, endedBy: DictateEnd) {
            self.text = text
            self.durationSeconds = durationSeconds
            self.timedOut = timedOut
            self.endedBy = endedBy
        }
    }

    public struct DictateStopResult: Codable, Sendable, Equatable {
        public var stopped: Bool
        public init(stopped: Bool) { self.stopped = stopped }
    }

    public struct DictateCancelResult: Codable, Sendable, Equatable {
        public var cancelled: Bool
        public init(cancelled: Bool) { self.cancelled = cancelled }
    }

    /// The lifecycle phases pushed as `dictate.state` notifications while a
    /// blocking `dictate` call runs.
    public enum DictateState: String, Codable, Sendable, Equatable {
        case consentPending, starting, listening, transcribing, refining
    }

    public struct DictateStateParams: Codable, Sendable, Equatable {
        public var state: DictateState
        public init(state: DictateState) { self.state = state }
    }

    public struct DictatePartialParams: Codable, Sendable, Equatable { // v1.1
        public var text: String
        public init(text: String) { self.text = text }
    }

    public struct ConsentParams: Codable, Sendable, Equatable {
        public var consent: ConsentState
        public init(consent: ConsentState) { self.consent = consent }
    }

    // MARK: - refine

    public struct RefineParams: Codable, Sendable, Equatable {
        public var text: String
        public var instruction: String
        public init(text: String, instruction: String) {
            self.text = text
            self.instruction = instruction
        }
    }

    public struct RefineResult: Codable, Sendable, Equatable {
        public var text: String
        public init(text: String) { self.text = text }
    }

    // MARK: - transcribe.file (MAK-83, wire v1.3)

    /// Params for `transcribe.file`: a local audio/video file the agent points at,
    /// transcribed on-device. `path` is validated server-side (absolute, exists,
    /// readable, a supported audio extension, under the size cap, canonicalized to
    /// defeat traversal). OpenWhisp only reads the file it's pointed at — this is
    /// not an expansion of the agent's own filesystem reach.
    public struct TranscribeFileParams: Codable, Sendable, Equatable {
        public var path: String
        /// Optional BCP-47 language hint passed to the engine.
        public var language: String?

        public init(path: String, language: String? = nil) {
            self.path = path
            self.language = language
        }
    }

    public struct TranscribeFileResult: Codable, Sendable, Equatable {
        public var text: String
        /// Decoded media duration in seconds, when the decoder determined it.
        /// Additive/optional so an older peer that never sets it decodes cleanly.
        public var durationSeconds: Double?

        public init(text: String, durationSeconds: Double? = nil) {
            self.text = text
            self.durationSeconds = durationSeconds
        }
    }

    // MARK: - vocabulary.* (wire v1.4)

    public struct VocabularySubstitutionDTO: Codable, Sendable, Equatable {
        public var from: String
        public var to: String
        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    public struct VocabularyListResult: Codable, Sendable, Equatable {
        public var terms: [String]
        public var substitutions: [VocabularySubstitutionDTO]
        public init(terms: [String], substitutions: [VocabularySubstitutionDTO]) {
            self.terms = terms
            self.substitutions = substitutions
        }
    }

    public enum VocabularyOp: String, Codable, Sendable, CaseIterable {
        /// Add `term` (case-insensitive dedupe).
        case addTerm
        /// Remove `term` (case-insensitive).
        case removeTerm
        /// Map heard `from` to `to`; an existing rule for the same `from` is retargeted.
        case replace
        /// Remove every rule whose `from` matches (case-insensitive).
        case unreplace
    }

    /// Params for `vocabulary.update`. `term` is used by addTerm/removeTerm,
    /// `from` (+ `to` for replace) by replace/unreplace.
    public struct VocabularyUpdateParams: Codable, Sendable, Equatable {
        public var op: VocabularyOp
        public var term: String?
        public var from: String?
        public var to: String?
        public init(op: VocabularyOp, term: String? = nil, from: String? = nil, to: String? = nil) {
            self.op = op
            self.term = term
            self.from = from
            self.to = to
        }
    }

    public struct VocabularyUpdateResult: Codable, Sendable, Equatable {
        /// False when the edit was a no-op (already present / nothing to remove).
        public var changed: Bool
        public init(changed: Bool) { self.changed = changed }
    }

    // MARK: - history.list

    public struct HistoryListParams: Codable, Sendable, Equatable {
        /// Defaulted server-side to 20, hard-capped at 200.
        public var limit: Int?
        public init(limit: Int? = nil) { self.limit = limit }

        public static let defaultLimit = 20
        public static let maxLimit = 200
    }

    /// A history entry as seen on the wire. The date is an ISO-8601 string so the
    /// app's on-disk Apple-epoch encoding is never exposed across the boundary.
    public struct HistoryEntryDTO: Codable, Sendable, Equatable {
        public var id: UUID
        public var text: String
        public var date: String
        public var appBundleID: String?
        public var appName: String?
        /// "user" or "agent" — who initiated the dictation (nil for entries
        /// predating the field).
        public var initiator: String?

        public init(
            id: UUID, text: String, date: String, appBundleID: String?,
            appName: String?, initiator: String?
        ) {
            self.id = id
            self.text = text
            self.date = date
            self.appBundleID = appBundleID
            self.appName = appName
            self.initiator = initiator
        }
    }

    public struct HistoryListResult: Codable, Sendable, Equatable {
        public var entries: [HistoryEntryDTO]
        public init(entries: [HistoryEntryDTO]) { self.entries = entries }
    }

    // MARK: - sync (MAK-51 WP0b, wire v1.2)

    /// The syncable sections a `sync.pull`/`sync.push` may carry. String raw
    /// values are the on-the-wire tokens in `want`. Tolerant: an unknown token
    /// from a newer peer is dropped on decode rather than failing the request.
    public enum SyncSection: String, Codable, Sendable, Equatable, CaseIterable {
        case vocabulary
        case profiles
        case modes
        case history
        case packs
    }

    /// A cheap summary of one peer's history log, so the other side can decide
    /// whether (and from where) to pull without shipping the whole list. The merge
    /// is append-only union by entry `id`; `newestDate` is the pull cursor.
    public struct SyncHistoryHead: Codable, Sendable, Equatable {
        public var count: Int
        /// The id of the newest entry, or nil when history is empty.
        public var newestID: UUID?
        /// ISO-8601 timestamp of the newest entry (the delta cursor), or nil when
        /// empty. A puller passes this back as `sinceHistoryCursor` to fetch only
        /// entries strictly newer.
        public var newestDate: String?

        public init(count: Int, newestID: UUID?, newestDate: String?) {
            self.count = count
            self.newestID = newestID
            self.newestDate = newestDate
        }
    }

    /// Result of `sync.manifest`: section content-hashes + a history head + a
    /// per-section `updatedAt` map, enough for the peer's pure `SyncEngine.plan`
    /// to decide what to pull/push. Hashes are opaque content digests (identity
    /// only — never reversed); a section absent locally is reported as an empty
    /// string so "no section" and "empty section" stay distinguishable in the map.
    public struct SyncManifestResult: Codable, Sendable, Equatable {
        /// The ConfigBundle schema version this peer speaks (``ConfigBundle/currentSchemaVersion``).
        public var schemaVersion: Int
        public var vocabHash: String
        public var profilesHash: String
        public var modesHash: String
        public var packsHash: String
        public var historyHead: SyncHistoryHead
        /// Per-section newest-`updatedAt` (ISO-8601), keyed by ``SyncSection``
        /// raw value — the coarse LWW signal for whole-section short-circuits.
        /// Additive/tolerant: unknown keys are ignored by a reader.
        public var updatedAt: [String: String]

        public init(
            schemaVersion: Int, vocabHash: String, profilesHash: String,
            modesHash: String, packsHash: String, historyHead: SyncHistoryHead,
            updatedAt: [String: String]
        ) {
            self.schemaVersion = schemaVersion
            self.vocabHash = vocabHash
            self.profilesHash = profilesHash
            self.modesHash = modesHash
            self.packsHash = packsHash
            self.historyHead = historyHead
            self.updatedAt = updatedAt
        }
    }

    /// Params for `sync.pull`: which sections to fetch, and (for history) an
    /// optional cursor so only entries strictly newer than it come back.
    public struct SyncPullParams: Codable, Sendable, Equatable {
        /// ISO-8601 cursor; nil/empty = full history. Entries with `date` > cursor
        /// return. This is the "everything since I last synced" delta filter, and
        /// is orthogonal to paging (`pageCursor`): the server first filters by this
        /// date, then PAGES the filtered set under the frame cap.
        public var sinceHistoryCursor: String?
        /// Sections to fetch. ABSENT → the server returns every section it has (a
        /// convenience for a first full sync). Present-but-EMPTY → no sections:
        /// the tolerant decode maps unknown future section tokens to [], and a
        /// newer peer asking only for a section this build doesn't know must get
        /// nothing, not everything.
        public var want: [SyncSection]?
        /// Opaque continuation token for the NEXT history page (the previous
        /// result's `nextHistoryCursor`). nil = first page. A whole install's
        /// history can exceed the 1 MiB NDJSON frame cap, which would silently
        /// close the connection; the client re-pulls with this until the result's
        /// `hasMoreHistory` is false. Distinct from `sinceHistoryCursor`: that is a
        /// date delta-filter, this is a within-page position over the filtered set.
        public var pageCursor: String?
        /// Max history entries per page. nil → `defaultHistoryPageSize`.
        public var historyLimit: Int?

        /// Server-side default when a puller sends no `historyLimit`. Sized so a
        /// page of full ``TranscriptionEntry`` values (rawText + metadata) stays
        /// comfortably under ``maxFrameBytes``.
        public static let defaultHistoryPageSize = 200

        public init(sinceHistoryCursor: String? = nil, want: [SyncSection]? = nil,
                    pageCursor: String? = nil, historyLimit: Int? = nil) {
            self.sinceHistoryCursor = sinceHistoryCursor
            self.want = want
            self.pageCursor = pageCursor
            self.historyLimit = historyLimit
        }

        // Tolerant: drop unknown section tokens rather than fail the whole request.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.sinceHistoryCursor = try c.decodeIfPresent(String.self, forKey: .sinceHistoryCursor)
            self.pageCursor = try c.decodeIfPresent(String.self, forKey: .pageCursor)
            self.historyLimit = try c.decodeIfPresent(Int.self, forKey: .historyLimit)
            if let raw = try c.decodeIfPresent([String].self, forKey: .want) {
                self.want = raw.compactMap(SyncSection.init(rawValue:))
            } else {
                self.want = nil
            }
        }

        private enum CodingKeys: String, CodingKey {
            case sinceHistoryCursor, want, pageCursor, historyLimit
        }
    }

    /// Result of `sync.pull` (and the payload of `sync.push`): a ConfigBundle
    /// (schema v3, carrying only the requested sections) plus the history delta.
    /// History rides as full ``TranscriptionEntry`` values — this is a fidelity
    /// replication between the user's OWN devices (both link OpenWhispCore), not
    /// the redacted human-facing `history.list` DTO, so rawText/audio metadata
    /// survive. The append-only union keys on `TranscriptionEntry.id`.
    public struct SyncBundleResult: Codable, Sendable, Equatable {
        public var bundle: ConfigBundle
        public var historyEntries: [TranscriptionEntry]
        /// True when the server has more history beyond this page. The client
        /// re-pulls with `nextHistoryCursor` as **`pageCursor`** (NOT as
        /// `sinceHistoryCursor` — that is the date delta-filter; a page cursor
        /// fed there fails to parse and restarts pagination from page one,
        /// forever) until false, keeping every frame under ``maxFrameBytes``. Absent (nil) on a
        /// `sync.push` payload (push is always the full local set in one shot,
        /// which the pusher is responsible for keeping within the frame cap by
        /// pushing history in pages itself).
        public var hasMoreHistory: Bool?
        /// The cursor to pass as `pageCursor` for the next page; nil when
        /// `hasMoreHistory` is false/absent.
        public var nextHistoryCursor: String?

        public init(bundle: ConfigBundle, historyEntries: [TranscriptionEntry] = [],
                    hasMoreHistory: Bool? = nil, nextHistoryCursor: String? = nil) {
            self.bundle = bundle
            self.historyEntries = historyEntries
            self.hasMoreHistory = hasMoreHistory
            self.nextHistoryCursor = nextHistoryCursor
        }

        // Tolerant decode: older peers omit the paging fields (single-page result).
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.bundle = try c.decode(ConfigBundle.self, forKey: .bundle)
            self.historyEntries = try c.decodeIfPresent([TranscriptionEntry].self, forKey: .historyEntries) ?? []
            self.hasMoreHistory = try c.decodeIfPresent(Bool.self, forKey: .hasMoreHistory)
            self.nextHistoryCursor = try c.decodeIfPresent(String.self, forKey: .nextHistoryCursor)
        }

        private enum CodingKeys: String, CodingKey {
            case bundle, historyEntries, hasMoreHistory, nextHistoryCursor
        }
    }

    /// Per-section counts of what a `sync.push` actually merged into the receiver,
    /// so the pusher can report "3 vocab, 12 history" and tests can assert exactly.
    public struct SyncMergedCounts: Codable, Sendable, Equatable {
        public var vocabulary: Int
        public var profiles: Int
        public var modes: Int
        public var history: Int
        public var packs: Int

        public init(vocabulary: Int = 0, profiles: Int = 0, modes: Int = 0,
                    history: Int = 0, packs: Int = 0) {
            self.vocabulary = vocabulary
            self.profiles = profiles
            self.modes = modes
            self.history = history
            self.packs = packs
        }
    }

    /// Result of `sync.push`: whether the offer was accepted and, if so, what
    /// merged. `accepted == false` (with an untouched receiver) is how a server
    /// refuses a schema it can't take without erroring the whole call.
    public struct SyncPushResult: Codable, Sendable, Equatable {
        public var accepted: Bool
        public var mergedCounts: SyncMergedCounts

        public init(accepted: Bool, mergedCounts: SyncMergedCounts = SyncMergedCounts()) {
            self.accepted = accepted
            self.mergedCounts = mergedCounts
        }
    }

    // MARK: - Date coding

    /// Fixed ISO-8601 formatter used at the history boundary. Internet date-time
    /// with fractional seconds, always UTC, so timestamps are stable and locale-
    /// independent on the wire.
    public static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func iso8601String(from date: Date) -> String {
        iso8601.string(from: date)
    }

    public static func date(fromISO8601 string: String) -> Date? {
        iso8601.date(from: string)
    }

    // MARK: - Display sanitation

    /// Sanitize an agent-supplied string (client name, dictate prompt) for display
    /// in OpenWhisp's own UI: collapse ALL line breaks (including U+2028/U+2029/
    /// NEL, which CoreText honors as mandatory breaks — a raw "\n" check would let
    /// a prompt inject lines that read as OpenWhisp's own voice), strip control
    /// and bidi-override characters, trim, and cap the length. Display only —
    /// never authorization.
    public static func sanitizedForDisplay(_ raw: String, maxLength: Int) -> String {
        let cleaned = raw
            .components(separatedBy: .newlines).joined(separator: " ")
            .filter { !$0.unicodeScalars.contains(where: {
                $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0)
            }) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(maxLength)) + "…"
    }

    // MARK: - Socket location

    /// The server↔client socket-discovery contract, defined once for both sides:
    /// where the control socket nominally lives, and the pointer file the server
    /// writes so clients can find the `$TMPDIR` fallback used when the home path
    /// is too long for `sun_path`.
    public enum SocketLocation {
        public static let directoryName = "OpenWhisp"
        public static let socketFileName = "agent.sock"
        public static let pointerFileName = "agent.sock.path"

        /// `~/Library/Application Support/OpenWhisp`.
        public static func appSupportDirectory() -> URL {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            return base.appendingPathComponent(directoryName, isDirectory: true)
        }

        /// The nominal socket path (ignoring the server's long-path fallback).
        public static func defaultSocketPath() -> String {
            appSupportDirectory().appendingPathComponent(socketFileName).path
        }

        /// Client-side discovery: the pointer file's contents if present (covers
        /// the `$TMPDIR` fallback), else the default path.
        public static func discoverSocketPath() -> String {
            let pointer = appSupportDirectory().appendingPathComponent(pointerFileName)
            if let data = try? Data(contentsOf: pointer),
               let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty {
                return path
            }
            return defaultSocketPath()
        }
    }
}

extension BridgeWire.ErrorObject: LocalizedError {
    public var errorDescription: String? { message }
}
