import Foundation
import Testing

@testable import Rownd

@Suite(.serialized) struct SuperTokensThirdPartySignInClientTests {
    private static func sessionToken(claims: [String: String]) throws -> String {
        let payload = try JSONSerialization.data(withJSONObject: [
            "sub": "user", "sessionHandle": "session", "tId": "public"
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

    @Test(arguments: NativeSignInReconnect.Provider.allCases)
    func reconnectUsesProviderTransportAndReturnsNoSession(_ provider: NativeSignInReconnect.Provider) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseHeaders = Self.appleSessionHeaders
            ThirdPartySignInURLProtocol.responseBody = Self.reconnectResponse(provider: provider.rawValue)
            let session = Self.reconnectSession("default")
            let appleSession = Self.reconnectSession("isolated")
            defer { session.invalidateAndCancel(); appleSession.invalidateAndCancel() }
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: session, appleSession: appleSession
            )
            try await Self.reconnect(provider, client: client)

            let request = try #require(ThirdPartySignInURLProtocol.lastRequest)
            #expect(request.url?.path == "/auth/signinup")
            #expect(request.value(forHTTPHeaderField: "rid") == "thirdparty")
            #expect(request.value(forHTTPHeaderField: "fdi-version") == "4.1")
            #expect(request.value(forHTTPHeaderField: "X-Test-Session") == "isolated")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer existing-access-token")
            #expect(request.value(forHTTPHeaderField: "st-auth-mode") == "header")
            let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["thirdPartyId"] as? String == provider.rawValue)
            #expect(json["shouldTryLinkingWithSessionUser"] as? Bool == true)
            #expect(json["reconnect"] as? [String: String] == ["method_id": "method", "expected_user_id": "user"])
            #expect(json["intent"] == nil)
            if provider == .apple {
                #expect(json["clientType"] as? String == "ios")
                let redirect = try #require(json["redirectURIInfo"] as? [String: Any])
                #expect(redirect["redirectURIQueryParams"] as? [String: String] == ["code": "proof"])
            } else {
                #expect(json["oAuthTokens"] as? [String: String] == ["id_token": "proof"])
            }
        }
    }

    @Test(arguments: [
        ("someone-else", "google", "public", "thirdparty", "SIGN_IN_METHOD_ACCOUNT_CHANGED"),
        ("user", "apple", "public", "thirdparty", "SIGN_IN_METHOD_OPERATION_INCOMPLETE"),
        ("user", "google", "other-tenant", "thirdparty", "SIGN_IN_METHOD_OPERATION_INCOMPLETE"),
        ("user", "google", "public", "passwordless", "SIGN_IN_METHOD_OPERATION_INCOMPLETE")
    ])
    func reconnectRejectsUnprovenResults(user: String, provider: String, tenant: String, recipe: String, reason: String) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = Self.reconnectResponse(
                provider: provider, user: user, tenant: tenant, recipe: recipe
            )
            let session = Self.reconnectSession("default")
            defer { session.invalidateAndCancel() }
            let client = SuperTokensThirdPartySignInClient(apiDomain: "https://auth.example.com", apiBasePath: "/auth", appleSession: session)
            do {
                try await Self.reconnect(.google, client: client)
                Issue.record("Unverified reconnect was accepted")
            } catch {
                #expect(ReconnectOutcome(error: error).reason == reason)
            }
        }
    }

    @Test(arguments: ["team blue/east", nil, "  "] as [String?])
    func reconnectRequiresTenantBeforeSendingAndEncodesPath(_ tenant: String?) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = Self.reconnectResponse(provider: "apple", tenant: tenant ?? "public")
            let session = Self.reconnectSession("isolated")
            defer { session.invalidateAndCancel() }
            let client = SuperTokensThirdPartySignInClient(
                apiDomain: "https://auth.example.com", apiBasePath: "/auth", appleSession: session
            )
            let marker = try #require(ReconnectMarker(methodId: "method", expectedUserId: "user"))
            let identity = SuperTokensSessionBridge.SessionIdentity(
                accessToken: "token", generation: 1, stable: .init(sessionHandle: "session", userId: "user", tenantId: tenant)
            )
            if tenant == "team blue/east" {
                _ = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: .reconnect(marker, identity))
                #expect(ThirdPartySignInURLProtocol.lastRequest?.url?.absoluteString == "https://auth.example.com/auth/team%20blue%2Feast/signinup")
            } else {
                do {
                    _ = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: .reconnect(marker, identity))
                    Issue.record("Missing or blank reconnect tenant was accepted")
                } catch {
                    #expect(ReconnectOutcome(error: error).reason == "SIGN_IN_METHOD_RECONNECT_INVALID_REQUEST")
                }
                #expect(ThirdPartySignInURLProtocol.lastRequest == nil)
            }
        }
    }

    @Test(arguments: [
        "SIGN_IN_METHOD_RECONNECT_UNAVAILABLE", "SIGN_IN_METHOD_RECONNECT_INVALID_REQUEST",
        "SIGN_IN_METHOD_ACCOUNT_CHANGED", "SIGN_IN_METHOD_RECONNECT_NOT_FOUND", "SIGN_IN_METHOD_DISCONNECT_PENDING",
        "SIGN_IN_METHOD_REAUTHENTICATION_REQUIRED", "SIGN_IN_METHOD_EMAIL_CHANGE_PENDING",
        "SIGN_IN_METHOD_RETAINED_EMAIL_REQUIRED", "SIGN_IN_METHOD_RECONNECT_IDENTITY_MISMATCH",
        "SIGN_IN_METHOD_RECONNECT_CONFLICT", "SIGN_IN_METHOD_OPERATION_INCOMPLETE",
        "DISCONNECT_OWNER_CHANGED", "DISCONNECT_POLICY_INVALID", "SIGN_IN_METHOD_DISCONNECTED"
    ])
    func reconnectRelaysEachServerDenial(_ reason: String) async throws {
        try await withGlobalTestLock {
            ThirdPartySignInURLProtocol.reset()
            ThirdPartySignInURLProtocol.responseBody = Data(#"{"status":"SIGN_IN_UP_NOT_ALLOWED","reason":"\#(reason)"}"#.utf8)
            let session = Self.reconnectSession("default")
            defer { session.invalidateAndCancel() }
            let client = SuperTokensThirdPartySignInClient(apiDomain: "https://auth.example.com", apiBasePath: "/auth", appleSession: session)
            do {
                try await Self.reconnect(.google, client: client)
                Issue.record("A reconnect denial was accepted")
            } catch {
                let notice = ReconnectNotice(provider: .google, outcome: ReconnectOutcome(error: error))
                let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(notice)) as? [String: String])
                #expect(json == ["sign_in_method_notice": "reconnect-failed", "reason": reason, "provider": "google"])
            }
        }
    }

    @Test(arguments: NativeSignInReconnect.Provider.allCases)
    func earlyUnauthorizedRecoversWithoutReplayingProviderProof(_ provider: NativeSignInReconnect.Provider) async throws {
        try await withGlobalTestLock {
            try await Self.checkUnauthorized(provider)
        }
    }

    @MainActor private static func checkUnauthorized(_ provider: NativeSignInReconnect.Provider) async throws {
        ThirdPartySignInURLProtocol.reset()
        ThirdPartySignInURLProtocol.responseStatusCode = 401
        let session = reconnectSession("test")
        defer { session.invalidateAndCancel() }
        let client = SuperTokensThirdPartySignInClient(
            apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: session, appleSession: session
        )
        let marker = try #require(ReconnectMarker(methodId: "method", expectedUserId: "user"))
        var notices: [ReconnectOutcome] = []
        let operation = NativeSignInReconnect(
            provider: provider, marker: marker, session: existingSession, isActive: { true }, finish: { notices.append($0) }
        )
        var exchanges = 0
        var recoveries: [SuperTokensSessionBridge.SessionIdentity] = []
        await operation.exchange({ _ in
            exchanges += 1
            try await reconnect(provider, client: client)
        }, currentToken: { $0 }, recoverSession: { recoveries.append($0) })
        #expect(exchanges == 1)
        #expect(recoveries == [existingSession])
        #expect(notices.map(\.reason) == ["UNAUTHORISED"])
    }

    private static func reconnect(_ provider: NativeSignInReconnect.Provider, client: SuperTokensThirdPartySignInClient) async throws {
        let marker = try #require(ReconnectMarker(methodId: "method", expectedUserId: "user"))
        let context = SuperTokensThirdPartySignInClient.ExchangeContext.reconnect(marker, existingSession)
        switch provider {
        case .google:
            let result = try await client.signInWithGoogle(idToken: "proof", context: context)
            #expect(result.sessionTokens == nil)
            #expect(result.expectedAccessToken == nil)
        case .apple:
            let result = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: context)
            #expect(result.sessionTokens == nil)
        }
    }

    private static func reconnectSession(_ label: String) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Session": label]
        return URLSession(configuration: configuration)
    }

    private static func reconnectResponse(
        provider: String, user: String = "user", tenant: String = "public", recipe: String = "thirdparty"
    ) -> Data {
        Data(#"{"status":"OK","createdNewRecipeUser":false,"user":{"id":"\#(user)","loginMethods":[{"recipeId":"\#(recipe)","tenantIds":["\#(tenant)"],"thirdParty":{"id":"\#(provider)"}}]}}"#.utf8)
    }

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
            let context = try await SuperTokensThirdPartySignInClient.ExchangeContext.resolve(
                continuingEmailChange: true, purpose: .connectAccount, currentSession: { Self.existingSession }
            )
            if provider == "google" { _ = try await client.signInWithGoogle(idToken: "proof", context: context) }
            else { _ = try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: context) }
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
            let context = try await SuperTokensThirdPartySignInClient.ExchangeContext.resolve(
                continuingEmailChange: false, purpose: .connectAccount, currentSession: { Self.existingSession }
            )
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

    @Test(arguments: ["google", "apple"], ["guest", "instant"])
    func returningNativeSSODoesNotLinkGuestOrInstantSession(provider: String, authLevel: String) async throws {
        try await withGlobalTestLock {
            try await Self.checkReturningNativeSSOFlag(provider: provider, authLevel: authLevel)
        }
    }

    @MainActor private static func checkReturningNativeSSOFlag(provider: String, authLevel: String) async throws {
        let claim = authLevel == "guest" ? "https://auth.rownd.io/auth_level" : "auth_level"
        let session = SuperTokensSessionBridge.SessionIdentity(
            accessToken: try sessionToken(claims: [claim: authLevel]), generation: 1, stable: existingSession.stable
        )
        let context = try await SuperTokensThirdPartySignInClient.ExchangeContext.resolve(
            continuingEmailChange: false, purpose: nil, currentSession: { session }
        )
        ThirdPartySignInURLProtocol.reset()
        ThirdPartySignInURLProtocol.responseBody = Data(#"{"status":"OK"}"#.utf8)
        ThirdPartySignInURLProtocol.responseHeaders = appleSessionHeaders
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThirdPartySignInURLProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel() }
        let client = SuperTokensThirdPartySignInClient(
            apiDomain: "https://auth.example.com", apiBasePath: "/auth", session: transport, appleSession: transport
        )
        if provider == "google" {
            #expect(try await client.signInWithGoogle(idToken: "proof", context: context).expectedAccessToken == "apple-access-token")
        } else {
            #expect(try await client.signInWithApple(authorizationCode: "proof", clientType: "ios", context: context)
                .sessionTokens?.accessToken == "apple-access-token")
        }
        let body = try #require(ThirdPartySignInURLProtocol.lastRequestBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["shouldTryLinkingWithSessionUser"] as? Bool == false)
    }

    @Test @MainActor func onlyExplicitConnectRequiresAnExistingSession() async throws {
        typealias ExchangeContext = SuperTokensThirdPartySignInClient.ExchangeContext
        let existingSession = Self.existingSession
        let linked = ExchangeContext.linkWithSessionUser(existingSession)
        let ordinary = try await ExchangeContext.resolve(continuingEmailChange: false, purpose: nil) {
            Issue.record("Ordinary sign-in looked up the existing session")
            return existingSession
        }
        #expect(ordinary == .ordinary)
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
