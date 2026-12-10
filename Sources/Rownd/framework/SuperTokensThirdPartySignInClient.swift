import Foundation
import JWTDecode

struct SuperTokensThirdPartySignInRequest: Encodable {
    let thirdPartyId: String
    let clientType: String?
    let oAuthTokens: OAuthTokens?
    let redirectURIInfo: RedirectURIInfo?
    var intent: String? = nil
    let shouldTryLinkingWithSessionUser: Bool
    var reconnect: ReconnectMarker? = nil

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

private struct ReconnectResult: Decodable {
    let user: User?

    struct User: Decodable {
        let id: String
        let loginMethods: [LoginMethod]
    }

    struct LoginMethod: Decodable {
        let recipeId: String?
        let thirdParty: ThirdParty?
        let tenantIds: [String]?
    }

    struct ThirdParty: Decodable {
        let id: String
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
        case reconnect(ReconnectMarker, SuperTokensSessionBridge.SessionIdentity)

        var linkingSession: SuperTokensSessionBridge.SessionIdentity? {
            if case .linkWithSessionUser(let session) = self { return session }
            return nil
        }

        var reconnectMarker: ReconnectMarker? {
            if case .reconnect(let marker, _) = self { return marker }
            return nil
        }

        var reconnectSession: SuperTokensSessionBridge.SessionIdentity? {
            if case .reconnect(_, let session) = self { return session }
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
            guard purpose == .connectAccount else { return .ordinary }
            guard let session = await currentSession() else {
                throw RowndError("Connecting a sign-in method requires an active session")
            }
            return .linkWithSessionUser(session)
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
        let reconnectSession = context.reconnectSession
        let usesIsolatedSession = continuingEmailChange || reconnectSession != nil
        let reconnectPermit = reconnectSession.map { _ in SuperTokensSessionBridge.captureAuthOperationPermit() }
        let result = try await signIn(
            SuperTokensThirdPartySignInRequest(
                thirdPartyId: "google",
                clientType: nil,
                oAuthTokens: .init(idToken: idToken),
                redirectURIInfo: nil,
                intent: continuingEmailChange ? "sign_in" : nil,
                shouldTryLinkingWithSessionUser: context.linkingSession != nil || context.reconnectMarker != nil,
                reconnect: context.reconnectMarker
            ),
            using: usesIsolatedSession ? appleSession : session,
            usesHeaderAuthMode: usesIsolatedSession,
            accessToken: reconnectSession?.accessToken,
            reconnectSession: reconnectSession
        )
        if let reconnectSession, let reconnectPermit,
           let access = result.response.headerValue(named: "st-access-token"),
           let front = result.response.headerValue(named: "front-token") {
            await SuperTokensSessionBridge.applyReconnectClaimUpdate(
                accessToken: access, frontToken: front, antiCSRF: result.response.headerValue(named: "anti-csrf"),
                keeping: reconnectSession, permit: reconnectPermit
            )
        }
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
                shouldTryLinkingWithSessionUser: context.linkingSession != nil || context.reconnectMarker != nil,
                reconnect: context.reconnectMarker
            ),
            using: appleSession,
            usesHeaderAuthMode: true,
            accessToken: (context.reconnectSession ?? context.linkingSession)?.accessToken,
            reconnectSession: context.reconnectSession
        )
        let tokens: SuperTokensSessionTokens?
        if context.reconnectMarker != nil {
            tokens = nil
        } else if let linkingSession = context.linkingSession {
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
        accessToken: String? = nil,
        reconnectSession: SuperTokensSessionBridge.SessionIdentity? = nil
    ) async throws -> (body: SuperTokensThirdPartySignInResponse.Body, response: HTTPURLResponse) {
        let tenant: String?
        if let marker = body.reconnect {
            guard marker.expectedUserId == reconnectSession?.stable.userId else {
                throw ReconnectError.accountChanged
            }
            guard let sessionTenant = reconnectSession?.stable.tenantId,
                  !sessionTenant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sessionTenant != ".", sessionTenant != ".." else { throw ReconnectError.invalidRequest }
            tenant = sessionTenant
        } else {
            tenant = nil
        }
        let supertokens = apiDomainOverride == nil || apiBasePathOverride == nil ? try Rownd.requireSuperTokensConfig() : nil
        let apiDomain = apiDomainOverride ?? supertokens!.apiDomain
        let apiBasePath = apiBasePathOverride ?? supertokens!.apiBasePath

        guard var components = URLComponents(string: apiDomain) else {
            throw RowndError("Invalid SuperTokens apiDomain")
        }

        let normalizedBasePath = apiBasePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = normalizedBasePath.isEmpty ? "/signinup" : "/\(normalizedBasePath)/signinup"
        if let tenant, tenant != "public" {
            let pathSegmentCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            guard let encodedTenant = tenant.addingPercentEncoding(withAllowedCharacters: pathSegmentCharacters) else {
                throw ReconnectError.invalidRequest
            }
            components.percentEncodedPath = String(components.percentEncodedPath.dropLast("/signinup".count))
                + "/\(encodedTenant)/signinup"
        }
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

        if body.reconnect != nil, httpResponse.statusCode == 401 {
            throw ReconnectError.unauthorized
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            if body.reconnect != nil { throw ReconnectError.httpFailure(httpResponse.statusCode) }
            throw RowndError("SuperTokens signinup failed with status code \(httpResponse.statusCode)")
        }

        let decodedBody = try JSONDecoder().decode(SuperTokensThirdPartySignInResponse.Body.self, from: data)
        // FDI reports refusals such as SIGN_IN_UP_NOT_ALLOWED with HTTP 200, and a missing status is treated the same way.
        guard decodedBody.status == "OK" else {
            throw SuperTokensSignInUpRefusedError(status: decodedBody.status, reason: decodedBody.reason)
        }

        if let marker = body.reconnect {
            guard let user = (try? JSONDecoder().decode(ReconnectResult.self, from: data))?.user else {
                throw ReconnectError.unverifiedResult
            }
            guard user.id == marker.expectedUserId else { throw ReconnectError.accountChanged }
            guard let tenant,
                  user.loginMethods.contains(where: {
                      $0.recipeId == "thirdparty" && $0.thirdParty?.id == body.thirdPartyId
                          && $0.tenantIds?.contains(tenant) == true
                  }) else {
                throw ReconnectError.unverifiedResult
            }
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
