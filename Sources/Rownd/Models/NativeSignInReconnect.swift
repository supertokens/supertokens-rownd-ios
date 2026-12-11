import AuthenticationServices
import Foundation
import GoogleSignIn
import SuperTokensIOS

struct ReconnectMarker: Encodable, Equatable, Sendable {
    let methodId: String
    let expectedUserId: String

    init?(methodId: String?, expectedUserId: String?) {
        guard let methodId, !methodId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let expectedUserId, !expectedUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        self.methodId = methodId
        self.expectedUserId = expectedUserId
    }

    enum CodingKeys: String, CodingKey {
        case methodId = "method_id"
        case expectedUserId = "expected_user_id"
    }
}

enum ReconnectError: Error {
    case invalidRequest
    case unauthorized
    case accountChanged
    case unverifiedResult
    case httpFailure(Int)
}

struct ReconnectOutcome: Equatable {
    let reason: String?

    var succeeded: Bool { reason == nil }

    static let reconnected = Self(reason: nil)
    static let invalidRequest = Self(reason: "SIGN_IN_METHOD_RECONNECT_INVALID_REQUEST")
    static let providerUnavailable = Self(reason: "SIGN_IN_METHOD_PROVIDER_UNAVAILABLE")
    static let accountChanged = Self(reason: "SIGN_IN_METHOD_ACCOUNT_CHANGED")
    static let sessionExpired = Self(reason: "UNAUTHORISED")
    static let incomplete = Self(reason: "SIGN_IN_METHOD_OPERATION_INCOMPLETE")
    static let generalError = Self(reason: "GENERAL_ERROR")

    init(reason: String?) {
        self.reason = reason
    }

    init(error: Error) {
        switch error {
        case let refusal as SuperTokensSignInUpRefusedError:
            self = Self(reason: refusal.reason ?? refusal.status ?? Self.generalError.reason)
        case ReconnectError.invalidRequest:
            self = .invalidRequest
        case ReconnectError.unauthorized, SuperTokensError.maxRetryAttemptsReachedForSessionRefresh(_):
            self = .sessionExpired
        case ReconnectError.accountChanged:
            self = .accountChanged
        case ReconnectError.unverifiedResult:
            self = .incomplete
        case ReconnectError.httpFailure(400):
            self = Self(reason: "BAD_INPUT_ERROR")
        case ReconnectError.httpFailure(403):
            self = Self(reason: "INVALID_CLAIMS")
        default:
            self = .generalError
        }
    }
}

struct ReconnectNotice: Encodable {
    let provider: NativeSignInReconnect.Provider
    let outcome: ReconnectOutcome

    enum CodingKeys: String, CodingKey {
        case notice = "sign_in_method_notice"
        case reason
        case provider
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(outcome.succeeded ? "reconnected" : "reconnect-failed", forKey: .notice)
        try container.encodeIfPresent(outcome.reason, forKey: .reason)
        try container.encode(provider.rawValue, forKey: .provider)
    }
}

@MainActor
struct NativeSignInReconnect {
    enum Provider: String, CaseIterable {
        case google, apple
    }

    let provider: Provider
    let marker: ReconnectMarker
    let session: SuperTokensSessionBridge.SessionIdentity
    let isActive: () -> Bool
    let finish: (ReconnectOutcome) -> Void
    var cancel: () -> Void = {}

    func handleCredentialError(_ error: Error) {
        let cancelled = switch provider {
        case .google: (error as? GIDSignInError)?.code == .canceled
        case .apple: (error as? ASAuthorizationError)?.code == .canceled
        }
        if cancelled || error is CancellationError {
            cancel()
        } else {
            finish(ReconnectOutcome(error: error))
        }
    }

    func submitCredential(
        _ credential: String?,
        exchangeCredential: (String, SuperTokensSessionBridge.SessionIdentity) async throws -> Void
    ) async {
        guard isActive() else { return }
        guard let credential, !credential.isEmpty else { finish(.incomplete); return }
        await exchange { try await exchangeCredential(credential, $0) }
    }

    func exchange(
        _ exchangeCredential: (SuperTokensSessionBridge.SessionIdentity) async throws -> Void,
        currentToken: (SuperTokensSessionBridge.SessionIdentity) async -> SuperTokensSessionBridge.SessionIdentity? = {
            await SuperTokensSessionBridge.currentTokenVersion(of: $0)
        },
        recoverSession: (SuperTokensSessionBridge.SessionIdentity) async -> Void = {
            await SuperTokensSessionBridge.refreshForReconnect(keeping: $0)
        }
    ) async {
        guard isActive() else { return }
        let current = await currentToken(session)
        guard isActive() else { return }
        guard let current else {
            finish(.accountChanged)
            return
        }

        let notice: ReconnectOutcome
        do {
            try await exchangeCredential(current)
            notice = await currentToken(current) != nil ? .reconnected : .accountChanged
        } catch {
            if case ReconnectError.unauthorized = error, isActive() {
                // Both transports bypass the interceptor; recovery must not replay provider proof.
                await recoverSession(current)
            }
            notice = ReconnectOutcome(error: error)
        }
        if isActive() { finish(notice) }
    }
}
