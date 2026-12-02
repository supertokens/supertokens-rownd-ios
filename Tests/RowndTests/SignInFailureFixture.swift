import Foundation

@testable import Rownd

enum SignInFailureFixture: CaseIterable, Sendable {
    case disconnectedMethod
    case otherPolicyReason
    case otherStatus
    case network

    static let generic = allCases.filter { $0 != .disconnectedMethod }

    var error: Error {
        switch self {
        case .disconnectedMethod:
            SuperTokensSignInUpRefusedError(status: "SIGN_IN_UP_NOT_ALLOWED", reason: "SIGN_IN_METHOD_DISCONNECTED")
        case .otherPolicyReason:
            SuperTokensSignInUpRefusedError(status: "SIGN_IN_UP_NOT_ALLOWED", reason: "DISCONNECT_POLICY_INVALID")
        case .otherStatus:
            SuperTokensSignInUpRefusedError(status: "GENERAL_ERROR", reason: "SIGN_IN_METHOD_DISCONNECTED")
        case .network:
            URLError(.notConnectedToInternet)
        }
    }
}
