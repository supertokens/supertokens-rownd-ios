import Foundation
import Testing

@testable import Rownd

@Suite(.serialized) struct SuperTokensThirdPartySignInClientTests {
    private static func sessionToken(claims: [String: String] = [:], handle: String = "session") throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: [
            "sub": "user", "sessionHandle": handle, "tId": "public"
        ].merging(claims) { _, value in value })
        let header = Data(#"{"alg":"none"}"#.utf8).urlSafeBase64EncodedString()
        return "\(header).\(payload.urlSafeBase64EncodedString()).signature"
    }

    private static let existingSession = SuperTokensSessionBridge.SessionIdentity(
        accessToken: "existing-access-token",
        generation: 1,
        stable: .init(sessionHandle: "session", userId: "user", tenantId: "public")
    )
    private static let appleSessionHeaders = [
        "Content-Type": "application/json",
        "st-access-token": "apple-access-token",
        "st-refresh-token": "apple-refresh-token",
        "front-token": "apple-front-token",
        "anti-csrf": "apple-anti-csrf"
    ]

    @Test(arguments: ["google", "apple"])
    func continuationProviderExchangeRequestsExistingAccountWithoutLinking(_ provider: String) async throws {
        try await withGlobalTestLock {
            let originalConfig = Rownd.config
            let originalHandler = Rownd.displayHubHandler
            defer { Rownd.config = originalConfig; Rownd.displayHubHandler = originalHandler }
            Rownd.config.supertokens = RowndSuperTokensConfig(appName: "test", apiDomain: "https://auth.example.com")
            Rownd.displayHubHandler = { _, _ in }
            await MainActor.run {
                Rownd.emailChangeContinuation.clear()
                let owner = UUID()
                Rownd.requestSignInForNativeCompletion(jsFnOptions: nil, requestID: owner)
                let descriptor = EmailChangeDescriptor(version: 2, requestId: "request-123456789", localDraft: emailChangeTestDraft,
                    expiresAt: (Date().addingTimeInterval(600).timeIntervalSince1970 * 1000).rounded())
                #expect(Rownd.emailChangeContinuation.begin(descriptor, configuration: Rownd.emailChangeConfiguration, owner: owner))
                #expect(Rownd.emailChangeContinuation.cleaned(owner: owner))
            }
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":false}"#.data(using: .utf8)!
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: session, appleSession: session)
            if provider == "google" { _ = try await client.signInWithGoogle(idToken: "proof", context: .emailChange) }
            else { _ = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: .emailChange) }
            await MainActor.run { Rownd.emailChangeContinuation.clear() }
            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["intent"] as? String == "sign_in")
            #expect(json["shouldTryLinkingWithSessionUser"] as? Bool == false)
            #expect(ThirdPartySignInURLProtocol.lastRequest?.value(forHTTPHeaderField: "fdi-version") == "4.1")
            #expect(ThirdPartySignInURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }

    @Test(arguments: ["google", "apple"])
    func linkedExchangeSendsExistingSessionAndExplicitFlag(_ provider: String) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = Data(#"{"status":"OK","createdNewRecipeUser":false}"#.utf8)
            ThirdPartySignInURLProtocol.responseHeaders = ["Content-Type": "application/json"]
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: session, appleSession: session
            )
            let context = SuperTokensThirdPartySignInClient.ExchangeContext.linkWithSessionUser(Self.existingSession)
            if provider == "google" {
                _ = try await client.signInWithGoogle(idToken: "proof", context: context)
            } else {
                let response = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: context)
                #expect(response.sessionTokens == nil)
            }
            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.value(forHTTPHeaderField: "Authorization") == (provider == "apple" ? "Bearer existing-access-token" : nil))
            #expect(request.value(forHTTPHeaderField: "fdi-version") == "4.1")
            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["shouldTryLinkingWithSessionUser"] as? Bool == true)
            #expect(json["reconnect"] == nil)
        }
    }

    @Test(arguments: [UserAuthLevel.guest, .instant, .verified])
    func exchangeContextLinksOnlyForAnonymousSessionsOrExplicitConnect(_ authLevel: UserAuthLevel) async throws {
        try await withGlobalTestLock {
            try await Self.checkExchangeContext(authLevel)
        }
    }

    @Test(arguments: [
        ("guest without profile", ["https://auth.rownd.io/auth_level": "guest", "auth_level": "verified"], .unknown, nil as String?, true),
        ("instant without profile", ["auth_level": "instant"], .unknown, nil, true),
        ("stale anonymous profile", [:], .guest, "previous-session", false),
        ("token overrides matching profile", ["https://auth.rownd.io/auth_level": "verified"], .guest, "session", false)
    ] as [(String, [String: String], UserAuthLevel, String?, Bool)])
    func googleLinkingFlagUsesActiveSessionAuthLevel(
        scenario: String, claims: [String: String], cachedLevel: UserAuthLevel, cachedHandle: String?, shouldLink: Bool
    ) async throws {
        try await withGlobalTestLock {
            try await Self.checkGoogleLinkingFlag(claims: claims, cachedLevel: cachedLevel, cachedHandle: cachedHandle, shouldLink: shouldLink)
        }
    }

    @MainActor private static func checkGoogleLinkingFlag(
        claims: [String: String], cachedLevel: UserAuthLevel, cachedHandle: String?, shouldLink: Bool
    ) async throws {
        let store = Context.currentContext.store
        let (originalUser, originalAuth) = (store.state.user, store.state.auth)
        defer {
            store.dispatch(SetUserState(payload: originalUser))
            store.dispatch(SetAuthState(payload: originalAuth))
        }
        var user = originalUser
        user.authLevel = cachedLevel
        store.dispatch(SetUserState(payload: user))
        store.dispatch(SetAuthState(payload: AuthState(accessToken: try cachedHandle.map { try sessionToken(handle: $0) })))

        let session = SuperTokensSessionBridge.SessionIdentity(
            accessToken: try sessionToken(claims: claims), generation: 1, stable: existingSession.stable
        )
        let context = try await SuperTokensThirdPartySignInClient.ExchangeContext.resolve(
            continuingEmailChange: false, purpose: nil, currentSession: { session }
        )
        ThirdPartySignInURLProtocol.reset()
        ThirdPartySignInURLProtocol.responseBody = Data(#"{"status":"OK"}"#.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
        let client = SuperTokensThirdPartySignInClient(
            apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: URLSession(configuration: configuration)
        )
        _ = try await client.signInWithGoogle(idToken: "proof", context: context)
        let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["shouldTryLinkingWithSessionUser"] as? Bool == shouldLink)
    }

    @MainActor private static func checkExchangeContext(_ authLevel: UserAuthLevel) async throws {
        let store = Context.currentContext.store
        let (originalUser, originalAuth) = (store.state.user, store.state.auth)
        defer {
            store.dispatch(SetUserState(payload: originalUser))
            store.dispatch(SetAuthState(payload: originalAuth))
        }
        let existingSession = SuperTokensSessionBridge.SessionIdentity(
            accessToken: try sessionToken(), generation: 1, stable: Self.existingSession.stable
        )
        store.dispatch(SetAuthState(payload: AuthState(accessToken: existingSession.accessToken)))
        var user = originalUser
        user.authLevel = authLevel
        store.dispatch(SetUserState(payload: user))
        typealias ExchangeContext = SuperTokensThirdPartySignInClient.ExchangeContext
        let linked = ExchangeContext.linkWithSessionUser(existingSession)
        let ordinary = try await ExchangeContext.resolve(continuingEmailChange: false, purpose: nil) { existingSession }
        #expect(ordinary == (authLevel == .verified ? .ordinary : linked))
        let absentSession = try await ExchangeContext.resolve(continuingEmailChange: false, purpose: nil) { nil }
        #expect(absentSession == .ordinary)
        let connect = try await ExchangeContext.resolve(continuingEmailChange: false, purpose: .connectAccount) { existingSession }
        #expect(connect == linked)
        let emailChange = try await ExchangeContext.resolve(continuingEmailChange: true, purpose: .connectAccount) { existingSession }
        #expect(emailChange == .emailChange)
        await #expect(throws: RowndError.self) {
            _ = try await ExchangeContext.resolve(continuingEmailChange: false, purpose: .connectAccount) { nil }
        }
    }

    @Test(arguments: [
        ("SIGN_IN_METHOD_DISCONNECTED" as String?, "disconnected-method" as String?),
        ("DISCONNECT_OWNER_CHANGED", "account-review"),
        ("DISCONNECT_POLICY_INVALID", "account-review"),
        ("OTHER_REASON", nil),
        (nil, nil)
    ])
    func hubErrorOptionsEncodeOnlyTheFriendlyErrorContract(reason: String?, kind: String?) throws {
        let error = SuperTokensSignInUpRefusedError(status: "SIGN_IN_UP_NOT_ALLOWED", reason: reason)
        for method in [SignInType.google, .apple] {
            let options = RowndSignInJsOptions.nativeFailure(method: method, error: error)
            let data = try JSONEncoder().encode(options)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
            var expected = ["login_step": "error", "sign_in_type": method.rawValue]
            expected["error_kind"] = kind
            #expect(json == expected)
        }
    }

    @Test func googleExchangePostsSigninupPayload() async throws {
        try await withGlobalTestLock {
            let originalConfig = Rownd.config
            defer { Rownd.config = originalConfig }
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":true}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: session
            )

            let response = try await client.signInWithGoogle(idToken: "google-id-token")

            #expect(response.userType == .NewUser)
            #expect(response.expectedAccessToken == "google-access-token")
            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.url?.absoluteString == "https://auth.example.com/auth/signinup")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "rid") == "thirdparty")
            #expect(request.value(forHTTPHeaderField: "fdi-version") == "4.1")

            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(json?["thirdPartyId"] as? String == "google")
            #expect(json?["shouldTryLinkingWithSessionUser"] as? Bool == false)
            let tokens = json?["oAuthTokens"] as? [String: Any]
            #expect(tokens?["id_token"] as? String == "google-id-token")
            #expect(json?["redirectURIInfo"] == nil)
        }
    }

    @Test func googleExchangeIncludesAppVariantId() async throws {
        try await withGlobalTestLock {
            let originalConfig = Rownd.config
            defer { Rownd.config = originalConfig }
            Rownd.config.appVariantId = "variant_123"
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":true}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: URLSession(configuration: configuration)
            )

            _ = try await client.signInWithGoogle(idToken: "google-id-token")

            #expect(
                ThirdPartySignInURLProtocol.lastRequest?.url?.absoluteString
                    == "https://auth.example.com/auth/signinup?app_variant_id=variant_123"
            )
        }
    }

    @Test func appleExchangePostsAuthorizationCodeSigninupPayload() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":true}"#.data(using: .utf8)!
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: session,
                appleSession: session
            )
            let sessionBeforeExchange = await SuperTokensSessionBridge.currentSessionIdentity()

            let response = try await client.signInWithApple(
                authorizationCode: "apple-auth-code",
                clientType: "native-apple-client"
            )

            #expect(response.userType == .NewUser)
            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.url?.absoluteString == "https://auth.example.com/auth/signinup")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "rid") == "thirdparty")
            #expect(request.value(forHTTPHeaderField: "fdi-version") == "4.1")
            #expect(request.value(forHTTPHeaderField: "st-auth-mode") == "header")
            #expect(response.sessionTokens == SuperTokensSessionTokens(
                accessToken: "apple-access-token",
                refreshToken: "apple-refresh-token",
                frontToken: "apple-front-token",
                antiCSRF: "apple-anti-csrf"
            ))
            #expect(await SuperTokensSessionBridge.currentSessionIdentity() == sessionBeforeExchange)

            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(json?["thirdPartyId"] as? String == "apple")
            #expect(json?["shouldTryLinkingWithSessionUser"] as? Bool == false)
            #expect(json?["clientType"] as? String == "native-apple-client")
            #expect(json?["oAuthTokens"] == nil)

            let redirectURIInfo = json?["redirectURIInfo"] as? [String: Any]
            #expect(redirectURIInfo?["redirectURIOnProviderDashboard"] as? String == "")
            let queryParams = redirectURIInfo?["redirectURIQueryParams"] as? [String: Any]
            #expect(queryParams?["code"] as? String == "apple-auth-code")
        }
    }

    @Test func appleExchangeIncludesClientTypeWhenProvided() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":false}"#.data(using: .utf8)!
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: session,
                appleSession: session
            )

            _ = try await client.signInWithApple(authorizationCode: "apple-auth-code", clientType: "ios")

            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(json?["thirdPartyId"] as? String == "apple")
            #expect(json?["clientType"] as? String == "ios")
        }
    }

    @Test func appleExchangeRejectsEmptyClientTypeWithoutSendingRequest() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: URLSession(configuration: configuration),
                appleSession: URLSession(configuration: configuration)
            )

            do {
                _ = try await client.signInWithApple(
                    authorizationCode: "apple-auth-code",
                    clientType: "  "
                )
                Issue.record("Expected an empty Apple client type to fail")
            } catch let error as RowndError {
                #expect(error.description == "Apple sign-in requires a non-empty clientType")
            }

            #expect(ThirdPartySignInURLProtocol.lastRequest == nil)
        }
    }

    @Test(arguments: ["st-access-token", "st-refresh-token", "front-token"])
    func appleExchangeRejectsMissingRequiredSessionHeader(_ missingHeader: String) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":false}"#.data(using: .utf8)!
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders.filter {
                $0.key.caseInsensitiveCompare(missingHeader) != .orderedSame
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let appleSession = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                appleSession: appleSession
            )

            do {
                _ = try await client.signInWithApple(
                    authorizationCode: "apple-auth-code",
                    clientType: "ios"
                )
                Issue.record("Expected missing \(missingHeader) to fail")
            } catch let error as RowndError {
                #expect(error.description.contains(missingHeader))
            }
        }
    }

    @Test func productionAppleSessionExcludesRegisteredURLProtocols() {
        let session = SuperTokensThirdPartySignInClient.makeIsolatedAppleSession()

        #expect(session.configuration.identifier == nil)
        #expect(session.configuration.protocolClasses?.isEmpty == true)
    }

    @Test func googleExchangeMapsExistingUsers() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":false}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: session
            )

            let response = try await client.signInWithGoogle(idToken: "google-id-token")

            #expect(response.userType == .ExistingUser)
        }
    }

    @Test func googleExchangeThrowsRefusalForNonOKStatus() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"SIGN_IN_UP_NOT_ALLOWED","reason":"Cannot sign in / up due to security reasons."}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: URLSession(configuration: configuration)
            )

            do {
                _ = try await client.signInWithGoogle(idToken: "google-id-token")
                Issue.record("Expected SIGN_IN_UP_NOT_ALLOWED to fail")
            } catch let error as SuperTokensSignInUpRefusedError {
                #expect(error.status == "SIGN_IN_UP_NOT_ALLOWED")
                #expect(error.reason == "Cannot sign in / up due to security reasons.")
            }
        }
    }

    @Test func googleExchangeTreatsMissingStatusAsRefusal() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"createdNewRecipeUser":true}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: URLSession(configuration: configuration)
            )

            do {
                _ = try await client.signInWithGoogle(idToken: "google-id-token")
                Issue.record("Expected a missing status to fail")
            } catch let error as SuperTokensSignInUpRefusedError {
                #expect(error.status == nil)
                #expect(error.reason == nil)
            }
        }
    }

    @Test func appleExchangeThrowsRefusalBeforeReadingSessionHeaders() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"SIGN_IN_UP_NOT_ALLOWED","reason":"Cannot sign in / up due to security reasons."}"#.data(using: .utf8)!
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/auth",
                session: session,
                appleSession: session
            )

            do {
                _ = try await client.signInWithApple(authorizationCode: "apple-auth-code", clientType: "ios")
                Issue.record("Expected SIGN_IN_UP_NOT_ALLOWED to fail even with session headers")
            } catch let error as SuperTokensSignInUpRefusedError {
                #expect(error.status == "SIGN_IN_UP_NOT_ALLOWED")
                #expect(error.reason == "Cannot sign in / up due to security reasons.")
            }
        }
    }

    @Test func exchangeNormalizesBasePathSlashes() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":true}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/custom-auth/",
                session: session
            )

            _ = try await client.signInWithGoogle(idToken: "google-id-token")

            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.url?.absoluteString == "https://auth.example.com/custom-auth/signinup")
        }
    }

    @Test func exchangeHandlesRootBasePath() async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = #"{"status":"OK","createdNewRecipeUser":true}"#.data(using: .utf8)!

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com",
                apiBasePath: "/",
                session: session
            )

            _ = try await client.signInWithGoogle(idToken: "google-id-token")

            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.url?.absoluteString == "https://auth.example.com/signinup")
        }
    }
}

final class ThirdPartySignInURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _lastRequest: URLRequest?
    private static var _lastRequestBody: Data?

    static var responseBody = Data()
    static var responseStatusCode = 200
    private static let defaultResponseHeaders = [
        "Content-Type": "application/json",
        "st-access-token": "google-access-token"
    ]
    static var responseHeaders = defaultResponseHeaders

    static var lastRequest: URLRequest? {
        lock.withLock { _lastRequest }
    }

    static var lastRequestBody: Data? {
        lock.withLock { _lastRequestBody }
    }

    static func reset() {
        lock.withLock {
            _lastRequest = nil
            _lastRequestBody = nil
            responseBody = Data()
            responseStatusCode = 200
            responseHeaders = defaultResponseHeaders
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = request.httpBodyStream.flatMap { stream -> Data? in
            stream.open()
            defer { stream.close() }

            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 {
                    break
                }
                data.append(buffer, count: count)
            }
            return data
        } ?? request.httpBody

        Self.lock.withLock {
            Self._lastRequest = request
            Self._lastRequestBody = body
        }

        let statusCode = Self.lock.withLock { Self.responseStatusCode }
        let responseBody = Self.lock.withLock { Self.responseBody }
        let responseHeaders = Self.lock.withLock { Self.responseHeaders }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: responseHeaders
        )!

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
