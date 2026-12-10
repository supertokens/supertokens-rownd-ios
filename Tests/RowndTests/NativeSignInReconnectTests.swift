import AuthenticationServices
import GoogleSignIn
import Testing

@testable import Rownd

@Suite(.serialized) struct NativeSignInReconnectTests {
    private static let session = SuperTokensSessionBridge.SessionIdentity(
        accessToken: "test-access", generation: 1,
        stable: .init(sessionHandle: "session", userId: "owner", tenantId: "public")
    )

    @Test(arguments: NativeSignInReconnect.Provider.allCases)
    @MainActor func accountPickerCancellationReleasesAttemptWithoutNotice(_ provider: NativeSignInReconnect.Provider) throws {
        var cancelled = 0
        var notices: [ReconnectOutcome] = []
        let operation = try makeOperation(provider, finish: { notices.append($0) }, cancel: { cancelled += 1 })
        let error: Error = switch provider {
        case .google: GIDSignInError(.canceled)
        case .apple: ASAuthorizationError(.canceled)
        }

        operation.handleCredentialError(error)

        #expect(cancelled == 1)
        #expect(notices.isEmpty)
    }

    @Test @MainActor func emptyProviderCredentialDoesNotStartExchange() async throws {
        var notices: [ReconnectOutcome] = []
        let operation = try makeOperation(.google, finish: { notices.append($0) })
        await operation.submitCredential("") { _, _ in Issue.record("Empty provider credential was submitted") }
        #expect(notices == [.incomplete])
    }

    @Test(arguments: NativeSignInReconnect.Provider.allCases)
    func missingNativeProviderConfigurationReportsProviderUnavailable(_ provider: NativeSignInReconnect.Provider) async throws {
        try await withGlobalTestLock {
            try await checkProviderPreflight(provider)
        }
    }

    @MainActor private func checkProviderPreflight(_ provider: NativeSignInReconnect.Provider) async throws {
        let store = Context.currentContext.store
        let previous = store.state.appConfig
        defer { store.dispatch(SetAppConfig(payload: previous)) }
        store.dispatch(SetAppConfig(payload: AppConfigState()))
        var notices: [ReconnectOutcome] = []
        let operation = try makeOperation(provider, finish: { notices.append($0) })
        switch provider {
        case .apple:
            let coordinator = AppleSignUpCoordinator(Rownd.getInstance())
            coordinator.fetchAppConfig = { nil }
            coordinator.performAuthorizationRequests = { _ in
                Issue.record("Presented Apple authorization without a client type")
            }
            #expect(!(await coordinator.reconnect(operation)))
        case .google:
            await GoogleSignInCoordinator(Rownd.getInstance()).reconnect(operation)
        }
        #expect(notices.map(\.reason) == ["SIGN_IN_METHOD_PROVIDER_UNAVAILABLE"])
    }

    @Test(arguments: [true, false])
    func appleReconnectReleasesAttemptOnPickerOrCoordinatorCancellation(fromPicker: Bool) async throws {
        try await withGlobalTestLock {
            try await checkAppleReconnectCancellation(fromPicker: fromPicker)
        }
    }

    @MainActor private func checkAppleReconnectCancellation(fromPicker: Bool) async throws {
        let store = Context.currentContext.store
        let previous = store.state.appConfig
        defer { store.dispatch(SetAppConfig(payload: previous)) }
        let config = AppConfigState(config: AppConfigConfig(hub: AppHubConfigState(
            auth: AppHubAuthConfigState(signInMethods: SignInMethods(apple: AppleSignInMethodConfig(iosClientType: "ios")))
        )))
        store.dispatch(SetAppConfig(payload: config))
        let coordinator = AppleSignUpCoordinator(Rownd.getInstance())
        coordinator.fetchAppConfig = { nil }
        var picker: ASAuthorizationController?
        coordinator.performAuthorizationRequests = { picker = $0 }
        var releases = 0
        var notices: [ReconnectOutcome] = []
        let operation = try makeOperation(.apple, finish: { notices.append($0) }, cancel: { releases += 1 })
        #expect(await coordinator.reconnect(operation))
        let controller = try #require(picker)
        if fromPicker {
            coordinator.completeAuthorization(controllerID: ObjectIdentifier(controller), error: ASAuthorizationError(.canceled))
        } else {
            coordinator.cancelCurrentOperation()
        }
        #expect(releases == 1)
        #expect(notices.isEmpty)
    }

    @MainActor private func makeOperation(
        _ provider: NativeSignInReconnect.Provider,
        finish: @escaping (ReconnectOutcome) -> Void,
        cancel: @escaping () -> Void = {}
    ) throws -> NativeSignInReconnect {
        let marker = try #require(ReconnectMarker(methodId: "method", expectedUserId: "owner"))
        return NativeSignInReconnect(
            provider: provider, marker: marker, session: Self.session, isActive: { true }, finish: finish, cancel: cancel
        )
    }
}
