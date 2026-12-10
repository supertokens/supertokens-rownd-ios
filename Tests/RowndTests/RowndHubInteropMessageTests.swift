import Testing
import Foundation

@testable import Rownd

@Suite(.serialized) struct RowndHubInteropMessageTests {
    @Test func nativeReconnectLaunchOptionsAndProviderMessages() throws {
        var config = RowndConfig()
        config.supertokens = .init(appName: "Example", apiDomain: "https://auth.example.com")
        let launch = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        #expect(launch["native_capabilities"] as? [String] == ["google_reconnect", "apple_reconnect"])

        for provider in NativeSignInReconnect.Provider.allCases {
            let message = try RowndHubInteropMessage.fromJson(
                message: #"{"type":"trigger_sign_in_with_\#(provider.rawValue)","payload":{"purpose":"reconnect","method_id":"method","expected_user_id":"owner"}}"#
            )
            switch message.payload {
            case .triggerSignInWithGoogle(let payload):
                #expect(provider == .google)
                #expect(payload.purpose == "reconnect" && payload.methodId == "method" && payload.expectedUserId == "owner")
            case .triggerSignInWithApple(let payload):
                #expect(provider == .apple)
                #expect(payload.purpose == "reconnect" && payload.methodId == "method" && payload.expectedUserId == "owner")
            default:
                Issue.record("Expected a provider reconnect message")
            }
        }
        #expect(ReconnectMarker(methodId: " ", expectedUserId: "owner") == nil)
        #expect(ReconnectMarker(methodId: "method", expectedUserId: nil) == nil)
    }

    @Test func reconnectReportsManageAccountSuccessWithoutSignInEvent() throws {
        let notice = ReconnectNotice(provider: .apple, outcome: .reconnected)
        let options = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(notice)) as? [String: String])
        #expect(options == ["sign_in_method_notice": "reconnected", "provider": "apple"])
        let event = RowndEvent.signInMethodReconnect(provider: .apple, outcome: .reconnected)
        #expect(event.event == .signInMethodReconnected)
        #expect(event.data?["provider"]??.value as? String == "apple")
    }

    @Test func connectAccountPurposeSurvivesNativeProviderMessages() throws {
        let google = try RowndHubInteropMessage.fromJson(
            message: #"{"type":"trigger_sign_in_with_google","payload":{"purpose":"connect_account"}}"#
        )
        let apple = try RowndHubInteropMessage.fromJson(
            message: #"{"type":"trigger_sign_in_with_apple","payload":{"purpose":"connect_account"}}"#
        )
        guard case .triggerSignInWithGoogle(let googlePayload) = google.payload,
              case .triggerSignInWithApple(let applePayload) = apple.payload else {
            Issue.record("Expected native provider triggers")
            return
        }
        #expect(googlePayload.purpose == NativeSignInPurpose.connectAccount.rawValue)
        #expect(applePayload.purpose == NativeSignInPurpose.connectAccount.rawValue)
    }

    @Test func ordinaryLargeProfileMessageRetainsProtocolCompatibility() throws {
        let note = String(repeating: "a", count: 140000)
        let message = try RowndHubInteropMessage.fromJson(message: "{\"type\":\"user_data_update\",\"payload\":{\"data\":{\"note\":\"\(note)\"}}}")
        guard case .userDataUpdate(let payload) = message.payload else {
            Issue.record("Expected profile message")
            return
        }
        #expect(payload.data["note"]?.value as? String == note)
    }
    @Test func authenticationMessageDecodesAntiCSRF() throws {
        let message = try RowndHubInteropMessage.fromJson(message: #"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token","front_token":"front-token","anti_csrf":"anti-csrf-token"}}"#)

        guard case .authentication(let payload) = message.payload else {
            Issue.record("Expected authentication payload")
            return
        }

        #expect(payload.accessToken == "access-token")
        #expect(payload.refreshToken == "refresh-token")
        #expect(payload.frontToken == "front-token")
        #expect(payload.antiCSRF == "anti-csrf-token")
    }

    @Test func authenticationMessageDecodesFrontToken() throws {
        let message = try RowndHubInteropMessage.fromJson(message: #"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token","front_token":"front-token"}}"#)

        guard case .authentication(let payload) = message.payload else {
            Issue.record("Expected authentication payload")
            return
        }

        #expect(payload.accessToken == "access-token")
        #expect(payload.refreshToken == "refresh-token")
        #expect(payload.frontToken == "front-token")
    }

    @Test(arguments: ["email", "phone", "google", "future_auth_method", nil] as [String?])
    func authenticationMethodRoundTripsWhenPresent(method: String?) throws {
        var json = [
            "access_token": "access-token",
            "refresh_token": "refresh-token",
            "front_token": "front-token"
        ]
        json["method"] = method
        let payload = try JSONDecoder().decode(
            MessagePayload.AuthenticationMessage.self,
            from: JSONSerialization.data(withJSONObject: json)
        )

        #expect(payload.method == method)
        #expect(payload.signInCompletedEventData == (method.map { ["method": $0] } ?? [:]))
        let encoded = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: String]
        )
        #expect(encoded == json)
    }

    @Test func authenticationMessageAcceptsNullMethod() throws {
        let message = try RowndHubInteropMessage.fromJson(message: #"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token","front_token":"front-token","method":null}}"#)
        guard case .authentication(let payload) = message.payload else {
            Issue.record("Expected authentication payload")
            return
        }

        #expect(payload.method == nil)
        #expect(payload.signInCompletedEventData.isEmpty)
    }

    @Test func authenticationMessageRequiresRefreshToken() throws {
        assertAuthenticationMessageDecodeFails(#"{"type":"authentication","payload":{"access_token":"access-token","front_token":"front-token"}}"#)
        assertAuthenticationMessageDecodeFails(#"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":null,"front_token":"front-token"}}"#)
    }

    @Test func authenticationMessageRequiresFrontToken() throws {
        assertAuthenticationMessageDecodeFails(#"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token"}}"#)
        assertAuthenticationMessageDecodeFails(#"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token","front_token":null}}"#)
    }

    @Test func authenticationMessagesAreHandledForSignInAndDeepLinkPages() {
        #expect(HubWebViewController.canHandleAuthentication(on: .signIn))
        #expect(HubWebViewController.canHandleAuthentication(on: .deepLink))
        #expect(!HubWebViewController.canHandleAuthentication(on: .manageAccount))
        #expect(!HubWebViewController.canHandleAuthentication(on: nil))
    }

    @Test func staleAuthenticationAfterS1IsRejectedWhileNativeVerificationOwnsReplacement() {
        #expect(!HubWebViewController.canHandleAuthentication(
            on: .deepLink,
            nativeEmailVerificationOwnsSessionReplacement: true
        ))
    }

    @Test func duplicateAndArbitrarilyLateAuthenticationRemainRejectedDuringOwnedReplacement() {
        var bootstrapCount = 0

        for _ in 0..<100 {
            if HubWebViewController.canHandleAuthentication(
                on: .deepLink,
                nativeEmailVerificationOwnsSessionReplacement: true
            ) {
                bootstrapCount += 1
            }
        }

        #expect(bootstrapCount == 0)
    }

    @Test func authenticationRemainsRejectedAfterVerificationURLCleanup() {
        #expect(!HubWebViewController.canHandleAuthentication(
            on: .deepLink,
            nativeEmailVerificationOwnsSessionReplacement: true
        ))
    }

    @Test func authenticationIsAdmittedAfterNativeVerificationOwnershipEnds() {
        #expect(HubWebViewController.canHandleAuthentication(
            on: .deepLink,
            nativeEmailVerificationOwnsSessionReplacement: false
        ))
    }

    @Test func ordinaryEmailVerificationDeepLinkAuthenticationRemainsCompatible() {
        #expect(HubWebViewController.canHandleAuthentication(
            on: .deepLink,
            nativeEmailVerificationOwnsSessionReplacement: false
        ))
    }

    @Test func signInCompletionHubEventIsSuppressedOnAuthenticationPages() {
        let signInCompleted = RowndEvent(event: .signInCompleted)
        let userUpdated = RowndEvent(event: .userUpdated)

        #expect(!HubWebViewController.shouldForwardHubEvent(signInCompleted, on: .signIn))
        #expect(!HubWebViewController.shouldForwardHubEvent(signInCompleted, on: .deepLink))
        #expect(HubWebViewController.shouldForwardHubEvent(signInCompleted, on: .manageAccount))
        #expect(HubWebViewController.shouldForwardHubEvent(userUpdated, on: .signIn))
    }

    @Test func failedSessionAdoptionSkipsAuthenticationCompletion() async {
        var didSyncAuthState = false
        var didComplete = false

        await HubWebViewController.completeAuthenticationAfterAdoption(
            succeeded: false,
            syncAuthState: {
                didSyncAuthState = true
                return true
            },
            syncFailure: {},
            completion: { didComplete = true }
        )

        #expect(!didSyncAuthState)
        #expect(!didComplete)
    }

    @Test func failedAuthStateSyncSkipsAuthenticationCompletion() async {
        var steps: [String] = []

        await HubWebViewController.completeAuthenticationAfterAdoption(
            succeeded: true,
            syncAuthState: {
                steps.append("sync")
                return false
            },
            syncFailure: { steps.append("show-error") },
            completion: { steps.append("complete") }
        )

        #expect(steps == ["sync", "show-error"])
    }

    @Test func successfulSessionAdoptionSyncsBeforeAuthenticationCompletion() async {
        var steps: [String] = []

        await HubWebViewController.completeAuthenticationAfterAdoption(
            succeeded: true,
            syncAuthState: {
                steps.append("sync")
                return true
            },
            syncFailure: { steps.append("show-error") },
            completion: { steps.append("complete") }
        )

        #expect(steps == ["sync", "complete"])
    }

    @Test func authStateSyncFailureRequestsRetryableHubError() throws {
        let request = try #require(HubWebViewController.authenticationSyncFailureRequest())
        let arguments = try #require(
            try JSONSerialization.jsonObject(with: Data(request.arguments.utf8)) as? [String: String]
        )

        #expect(arguments == ["login_step": "error"])
        #expect(request.script == "rownd.requestSignIn(\(request.arguments))")
    }

    @Test(arguments: ["email", nil] as [String?])
    func existingAccountHubAuthenticationEmitsCompletionDataOnlyAfterDismissalCompletes(method: String?) async throws {
        try await withGlobalTestLock {
            let originalContext = Context.currentContext
            let isolatedStore = createStore()
            _ = Context(isolatedStore)
            defer {
                Context.currentContext = originalContext
            }

            await MainActor.run {
                RowndEventEmitter.resetForTests()
                Context.currentContext.eventListeners.removeAll()
                Context.currentContext.store.dispatch(SetClockSync(clockSyncState: .synced))
                Context.currentContext.store.dispatch(SetAuthState(payload: AuthState(
                    accessToken: generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970)
                )))
            }

            let methodField = method.map { #", "method":"\#($0)""# } ?? ""
            let message = try RowndHubInteropMessage.fromJson(message: #"{"type":"authentication","payload":{"access_token":"access-token","refresh_token":"refresh-token","front_token":"front-token","user_type":"existing_user","app_variant_user_type":"existing_user"\#(methodField)}}"#)
            guard case .authentication(let payload) = message.payload else {
                Issue.record("Expected authentication payload")
                return
            }

            let dismissal = await MainActor.run { HubDismissalProbe() }
            let eventHandler = RecordingRowndEventHandler()
            Rownd.addEventHandler(eventHandler)

            let completionTask = Task { @MainActor in
                await HubWebViewController.completeAuthentication(
                    store: Context.currentContext.store,
                    initialJsFunctionArgsAsJson: "{}",
                    currentJsFunctionArgsAsJson: { "{}" },
                    hideHub: dismissal.hide,
                    eventData: payload.signInCompletedEventData
                )
            }

            await dismissal.waitUntilStarted()
            #expect(eventHandler.events.isEmpty)
            await dismissal.complete()
            await completionTask.value

            let event = try #require(eventHandler.events.first)
            #expect(eventHandler.events.map(\.event) == [.signInCompleted])
            #expect(event.data?["user_type"]??.value as? String == "existing_user")
            #expect(event.data?["app_variant_user_type"]??.value as? String == "existing_user")
            #expect(event.data?["method"]??.value as? String == method)
        }
    }

    @Test func logoutDuringHubDismissalSuppressesSignInCompletion() async throws {
        try await withGlobalTestLock {
            let originalContext = Context.currentContext
            _ = Context(createStore())
            defer { Context.currentContext = originalContext }

            await MainActor.run {
                RowndEventEmitter.resetForTests()
                Context.currentContext.eventListeners.removeAll()
                Context.currentContext.store.dispatch(SetClockSync(clockSyncState: .synced))
                Context.currentContext.store.dispatch(SetAuthState(payload: AuthState(
                    accessToken: generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970)
                )))
            }
            let permit = SuperTokensSessionBridge.captureAuthOperationPermit()
            let dismissal = await MainActor.run { HubDismissalProbe() }
            let eventHandler = RecordingRowndEventHandler()
            Rownd.addEventHandler(eventHandler)

            let task = Task { @MainActor in
                await HubWebViewController.completeAuthentication(
                    store: Context.currentContext.store,
                    initialJsFunctionArgsAsJson: "{}",
                    currentJsFunctionArgsAsJson: { "{}" },
                    hideHub: dismissal.hide,
                    shouldComplete: { SuperTokensSessionBridge.isAuthOperationPermitValid(permit) }
                )
            }
            await dismissal.waitUntilStarted()
            SuperTokensSessionBridge.invalidateAuthOperationPermits()
            await dismissal.complete()
            await task.value

            #expect(eventHandler.events.isEmpty)
        }
    }

    @Test func authenticationCompletionKeepsHubOpenAfterNewerAPICall() async throws {
        try await withGlobalTestLock {
            var didHideHub = false
            let originalContext = Context.currentContext
            let isolatedStore = createStore()
            _ = Context(isolatedStore)
            defer {
                Context.currentContext = originalContext
            }

            await MainActor.run {
                RowndEventEmitter.resetForTests()
                Context.currentContext.eventListeners.removeAll()
                Context.currentContext.store.dispatch(SetClockSync(clockSyncState: .synced))
                Context.currentContext.store.dispatch(SetAuthState(payload: AuthState(
                    accessToken: generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970)
                )))
            }

            let eventHandler = RecordingRowndEventHandler()
            Rownd.addEventHandler(eventHandler)

            await HubWebViewController.completeAuthentication(
                store: Context.currentContext.store,
                initialJsFunctionArgsAsJson: #"{"login_step":"init"}"#,
                currentJsFunctionArgsAsJson: { #"{"login_step":"verification"}"# },
                hideHub: { completion in
                    didHideHub = true
                    completion()
                }
            )

            #expect(!didHideHub)
            #expect(eventHandler.events.map(\.event) == [.signInCompleted])
        }
    }

    @Test func signInCompletedEventOnlyFiresOnceForSameAccessToken() async throws {
        try await withGlobalTestLock {
            let originalContext = Context.currentContext
            let isolatedStore = createStore()
            _ = Context(isolatedStore)
            defer {
                Context.currentContext = originalContext
            }

            await MainActor.run {
                RowndEventEmitter.resetForTests()
                Context.currentContext.eventListeners.removeAll()
                Context.currentContext.store.dispatch(SetClockSync(clockSyncState: .synced))
                Context.currentContext.store.dispatch(SetAuthState(payload: AuthState(
                    accessToken: generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970)
                )))
            }

            let eventHandler = RecordingRowndEventHandler()
            Rownd.addEventHandler(eventHandler)

            await HubWebViewController.completeAuthentication(
                store: Context.currentContext.store,
                initialJsFunctionArgsAsJson: "{}",
                currentJsFunctionArgsAsJson: { "{}" },
                hideHub: { completion in completion() }
            )

            await MainActor.run {
                RowndEventEmitter.emit(RowndEvent(event: .signInCompleted))
            }

            #expect(eventHandler.events.map(\.event) == [.signInCompleted])
        }
    }

    private func assertAuthenticationMessageDecodeFails(_ json: String) {
        do {
            _ = try RowndHubInteropMessage.fromJson(message: json)
            Issue.record("Expected authentication payload decode to fail")
        } catch {}
    }
}

private final class RecordingRowndEventHandler: RowndEventHandlerDelegate {
    private(set) var events: [RowndEvent] = []

    func handleRowndEvent(_ event: RowndEvent) {
        events.append(event)
    }
}

@MainActor private final class HubDismissalProbe {
    private var completion: (() -> Void)?
    private var startedContinuation: CheckedContinuation<Void, Never>?

    func hide(completion: @escaping () -> Void) {
        self.completion = completion
        startedContinuation?.resume()
        startedContinuation = nil
    }

    func waitUntilStarted() async {
        guard completion == nil else { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func complete() {
        let completion = completion
        self.completion = nil
        completion?()
    }
}
