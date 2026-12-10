import Foundation
import JWTDecode

struct SuperTokensThirdPartySignInRequest: Encodable {
    let thirdPartyId: String
    let clientType: String?
    let oAuthTokens: OAuthTokens?
    let redirectURIInfo: RedirectURIInfo?
    var intent: String? = nil
    let shouldTryLinkingWithSessionUser: Bool

    struct OAuthTokens: Encodable {
        let idToken: String

        enum CodingKeys: String, CodingKey {
            case idToken = "id_token"
        }
    }

    struct RedirectURIInfo: Encodable {
        let redirectURIOnProviderDashboard: String
        let redirectURIQueryParams: [String: String]
    }
}

struct SuperTokensThirdPartySignInResponse {
    let status: String?
    let createdNewRecipeUser: Bool?
    let sessionTokens: SuperTokensSessionTokens?
    let expectedAccessToken: String?

    init(
        status: String?,
        createdNewRecipeUser: Bool?,
        sessionTokens: SuperTokensSessionTokens? = nil,
        expectedAccessToken: String? = nil
    ) {
        self.status = status
        self.createdNewRecipeUser = createdNewRecipeUser
        self.sessionTokens = sessionTokens
        self.expectedAccessToken = expectedAccessToken
    }

    var userType: UserType {
        createdNewRecipeUser == true ? .NewUser : .ExistingUser
    }

    fileprivate struct Body: Decodable {
        let status: String?
        let reason: String?
        let createdNewRecipeUser: Bool?
    }
}

/// A signinup response that arrived with a 2xx code but a `status` other than `OK`.
struct SuperTokensSignInUpRefusedError: Error, CustomStringConvertible {
    let status: String?
    let reason: String?

    var description: String {
        "SuperTokens signinup returned status \(status ?? "<missing>")"
    }

    var hubErrorKind: RowndSignInErrorKind? {
        if reason == "SIGN_IN_METHOD_DISCONNECTED" { return .disconnectedMethod }
        if reason?.hasPrefix("DISCONNECT_") == true { return .accountReview }
        return nil
    }
}

struct SuperTokensAppleSignInResponse {
    let status: String?
    let createdNewRecipeUser: Bool?
    let sessionTokens: SuperTokensSessionTokens?

    var userType: UserType {
        createdNewRecipeUser == true ? .NewUser : .ExistingUser
    }
}

struct SuperTokensThirdPartySignInClient {
    enum ExchangeContext: Equatable, Sendable {
        case ordinary
        case emailChange
        case linkWithSessionUser(SuperTokensSessionBridge.SessionIdentity)

        var linkingSession: SuperTokensSessionBridge.SessionIdentity? {
            if case .linkWithSessionUser(let session) = self { return session }
            return nil
        }

        @MainActor static func resolve(
            continuingEmailChange: Bool,
            purpose: NativeSignInPurpose?,
            currentSession: () async -> SuperTokensSessionBridge.SessionIdentity? = {
                await SuperTokensSessionBridge.currentSessionIdentity()
            }
        ) async throws -> Self {
            if continuingEmailChange { return .emailChange }
            guard let session = await currentSession() else {
                if purpose == .connectAccount {
                    throw RowndError("Connecting a sign-in method requires an active session")
                }
                return .ordinary
            }
            if purpose == .connectAccount { return .linkWithSessionUser(session) }

            let authLevel = authLevel(for: session)
            return authLevel == .guest || authLevel == .instant ? .linkWithSessionUser(session) : .ordinary
        }

        @MainActor private static func authLevel(for session: SuperTokensSessionBridge.SessionIdentity) -> UserAuthLevel? {
            let claims = AccessTokenDecoder.decode(session.accessToken)
            let claim = claims?.claim(name: "https://auth.rownd.io/auth_level").string
                ?? claims?.claim(name: "auth_level").string
            if let claim, let level = UserAuthLevel(rawValue: claim), level != .unknown { return level }

            let state = Context.currentContext.store.state
            guard SuperTokensSessionBridge.tokensBelongToSameSession(state?.auth.accessToken, session.accessToken) else {
                return nil
            }
            return state?.user.authLevel
        }
    }
    private let apiDomainOverride: String?
    private let apiBasePathOverride: String?
    private let session: URLSession
    private let appleSession: URLSession

    init(
        apiDomain: String? = nil,
        apiBasePath: String? = nil,
        session: URLSession = .shared,
        appleSession: URLSession? = nil
    ) {
        self.apiDomainOverride = apiDomain
        self.apiBasePathOverride = apiBasePath
        self.session = session
        self.appleSession = appleSession ?? Self.makeIsolatedAppleSession()
    }

    static func makeIsolatedAppleSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        // Defer session adoption until the owning Apple auth operation is revalidated.
        configuration.protocolClasses = []
        return URLSession(configuration: configuration)
    }

    func signInWithGoogle(idToken: String, context: ExchangeContext = .ordinary) async throws -> SuperTokensThirdPartySignInResponse {
        let continuingEmailChange = context == .emailChange
        let result = try await signIn(
            SuperTokensThirdPartySignInRequest(
                thirdPartyId: "google",
                clientType: nil,
                oAuthTokens: .init(idToken: idToken),
                redirectURIInfo: nil,
                intent: continuingEmailChange ? "sign_in" : nil,
                shouldTryLinkingWithSessionUser: context.linkingSession != nil
            ),
            using: continuingEmailChange ? appleSession : session,
            usesHeaderAuthMode: continuingEmailChange
        )
        return SuperTokensThirdPartySignInResponse(
            status: result.body.status,
            createdNewRecipeUser: result.body.createdNewRecipeUser,
            sessionTokens: continuingEmailChange ? try Self.sessionTokens(from: result.response) : nil,
            expectedAccessToken: context == .ordinary ? try Self.requiredAccessToken(from: result.response) : context.linkingSession?.accessToken
        )
    }

    func signInWithApple(authorizationCode: String, clientType: String, context: ExchangeContext = .ordinary) async throws -> SuperTokensAppleSignInResponse {
        let clientType = clientType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientType.isEmpty else {
            throw RowndError("Apple sign-in requires a non-empty clientType")
        }

        let result = try await signIn(
            SuperTokensThirdPartySignInRequest(
                thirdPartyId: "apple",
                clientType: clientType,
                oAuthTokens: nil,
                redirectURIInfo: .init(
                    redirectURIOnProviderDashboard: "",
                    redirectURIQueryParams: ["code": authorizationCode]
                ),
                intent: context == .emailChange ? "sign_in" : nil,
                shouldTryLinkingWithSessionUser: context.linkingSession != nil
            ),
            using: appleSession,
            usesHeaderAuthMode: true,
            accessToken: context.linkingSession?.accessToken
        )
        let tokens: SuperTokensSessionTokens?
        if let linkingSession = context.linkingSession {
            tokens = try Self.linkedSessionTokens(from: result.response, keeping: linkingSession)
        } else {
            tokens = try Self.sessionTokens(from: result.response)
        }
        return SuperTokensAppleSignInResponse(
            status: result.body.status,
            createdNewRecipeUser: result.body.createdNewRecipeUser,
            sessionTokens: tokens
        )
    }

    private func signIn(
        _ body: SuperTokensThirdPartySignInRequest,
        using session: URLSession,
        usesHeaderAuthMode: Bool,
        accessToken: String? = nil
    ) async throws -> (body: SuperTokensThirdPartySignInResponse.Body, response: HTTPURLResponse) {
        let supertokens = apiDomainOverride == nil || apiBasePathOverride == nil ? try Rownd.requireSuperTokensConfig() : nil
        let apiDomain = apiDomainOverride ?? supertokens!.apiDomain
        let apiBasePath = apiBasePathOverride ?? supertokens!.apiBasePath

        guard var components = URLComponents(string: apiDomain) else {
            throw RowndError("Invalid SuperTokens apiDomain")
        }

        let normalizedBasePath = apiBasePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = normalizedBasePath.isEmpty ? "/signinup" : "/\(normalizedBasePath)/signinup"
        if let appVariantId = Rownd.config.appVariantId, !appVariantId.isEmpty {
            components.queryItems = [URLQueryItem(name: "app_variant_id", value: appVariantId)]
        }
        guard let url = components.url else {
            throw RowndError("Invalid SuperTokens signinup URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("thirdparty", forHTTPHeaderField: "rid")
        request.setValue("4.1", forHTTPHeaderField: "fdi-version")
        if usesHeaderAuthMode {
            request.setValue("header", forHTTPHeaderField: "st-auth-mode")
        }
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RowndError("SuperTokens signinup returned a non-HTTP response")
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw RowndError("SuperTokens signinup failed with status code \(httpResponse.statusCode)")
        }

        let decodedBody = try JSONDecoder().decode(SuperTokensThirdPartySignInResponse.Body.self, from: data)
        // FDI reports refusals such as SIGN_IN_UP_NOT_ALLOWED with HTTP 200, and a missing status is treated the same way.
        guard decodedBody.status == "OK" else {
            throw SuperTokensSignInUpRefusedError(status: decodedBody.status, reason: decodedBody.reason)
        }

        return (decodedBody, httpResponse)
    }

    private static func linkedSessionTokens(
        from response: HTTPURLResponse,
        keeping session: SuperTokensSessionBridge.SessionIdentity
    ) throws -> SuperTokensSessionTokens? {
        // Linking keeps the existing session; claim updates may return just access and front tokens.
        guard response.headerValue(named: "st-access-token") != nil
                || response.headerValue(named: "front-token") != nil
                || response.headerValue(named: "st-refresh-token") != nil else { return nil }
        let tokens = try sessionTokens(
            from: response,
            existingRefreshToken: SuperTokensSessionBridge.getRefreshToken(),
            existingAntiCSRF: SuperTokensSessionBridge.getAntiCSRF()
        )
        guard SuperTokensSessionBridge.stableSessionIdentity(from: tokens.accessToken) == session.stable else {
            throw RowndError("Apple sign-in returned a different session while linking")
        }
        return tokens
    }

    private static func sessionTokens(
        from response: HTTPURLResponse,
        existingRefreshToken: String? = nil,
        existingAntiCSRF: String? = nil
    ) throws -> SuperTokensSessionTokens {
        let accessToken = try requiredAccessToken(from: response)
        guard let refreshToken = response.headerValue(named: "st-refresh-token") ?? existingRefreshToken,
              !refreshToken.isEmpty else {
            throw RowndError("SuperTokens signinup response did not include st-refresh-token")
        }
        guard let frontToken = response.headerValue(named: "front-token"), !frontToken.isEmpty else {
            throw RowndError("SuperTokens signinup response did not include front-token")
        }

        return SuperTokensSessionTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            frontToken: frontToken,
            antiCSRF: response.headerValue(named: "anti-csrf") ?? existingAntiCSRF
        )
    }

    private static func requiredAccessToken(from response: HTTPURLResponse) throws -> String {
        guard let accessToken = response.headerValue(named: "st-access-token"), !accessToken.isEmpty else {
            throw RowndError("SuperTokens signinup response did not include st-access-token")
        }
        return accessToken
    }
}
