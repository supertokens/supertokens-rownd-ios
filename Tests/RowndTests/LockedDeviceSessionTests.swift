import AnyCodable
import Foundation
import ReSwift
import Security
import Testing
import UIKit
@testable import SuperTokensIOS

@testable import Rownd

/// The simulator doesn't enforce device lock, so these tests model it in the session store.
@Suite(.serialized) struct LockedDeviceSessionTests {
    private static let accessKey = "st-storage-item-st-access-token"
    private static let refreshKey = "st-storage-item-st-refresh-token"
    private static let stateKey = "RowndState"

    // MARK: Startup

    @Test func lockedStartupKeepsStateAndReconcilesAfterUnlock() async throws {
        try await withSignedInDevice { device, store, token in
            await self.signInRownd(store, token: token)
            device.lock()

            #expect(await !Rownd.reconcileStartupSession(persistState: { _ in
                Issue.record("Persisted a state change while locked")
                return true
            }))
            #expect(await MainActor.run { store.state.auth.accessToken } == token)
            #expect(await self.email(in: store) == "kept@example.com")

            // The session really ended while this process was in the background.
            device.unlock()
            device.reset()
            await self.post(UIApplication.protectedDataDidBecomeAvailableNotification)
            #expect(await self.eventually { await MainActor.run { !store.state.auth.isAuthenticated } })
            #expect(await self.email(in: store) == nil)
        }
    }

    @Test(arguments: [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification])
    func processStartedBeforeFirstUnlockRestoresStateItCouldNotLoad(_ notification: Notification.Name) async throws {
        try await withSignedInDevice { device, store, token in
            // Before the first unlock the state file can't be read either, so the store starts empty.
            var saved = RowndState()
            saved.appConfig.id = "app"
            saved.auth = AuthState(accessToken: token, hasPreviouslySignedIn: true)
            saved.user = UserState(data: ["email": AnyCodable("kept@example.com")])
            let json = try #require(try saved.toJson())
            #expect(Storage.shared.set(json, forKey: Self.stateKey))
            device.lock()
            _ = await Rownd.reconcileStartupSession()
            #expect(await MainActor.run { !store.state.auth.isAuthenticated })

            await self.post(notification)
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(await MainActor.run { !store.state.auth.isAuthenticated }, "Still locked")

            device.unlock()
            await self.post(notification)
            #expect(await self.eventually { await MainActor.run { store.state.auth.accessToken == token } })
            #expect(await self.email(in: store) == "kept@example.com")
            #expect(await MainActor.run { store.state.appConfig.id } == "app")
        }
    }

    @Test func deviceLockingDuringSyncKeepsState() async throws {
        try await withSignedInDevice { device, store, token in
            await self.signInRownd(store, token: token)

            #expect(await !SuperTokensSessionBridge.syncRowndAuthStateFromSuperTokens(
                afterTokenRead: { device.lock() },
                persistState: { _ in true }
            ))
            #expect(await MainActor.run { store.state.auth.accessToken } == token)
            #expect(await self.email(in: store) == "kept@example.com")
        }
    }

    @Test func lockedLegacyStateIsNotMigratedOverAnUnreadableSession() async throws {
        try await withSignedInDevice { device, store, _ in
            let legacy = AuthState(
                accessToken: generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970, appUserId: "legacy")
            )
            await MainActor.run { store.dispatch(SetAuthState(payload: legacy)) }
            let before = device.values
            device.lock()

            var dependencies = LegacySessionMigrationDependencies()
            dependencies.client = LegacySessionMigrationClient(migrateHandler: { _ in
                Issue.record("Migrated while a session was stored")
                return .sessionAlreadyExists
            })
            await LegacySessionMigrator.migrateIfNeeded(authState: legacy, dependencies: dependencies)

            #expect(device.values == before)
            #expect(await MainActor.run { store.state.auth.accessToken } == legacy.accessToken)
        }
    }

    // MARK: Reading tokens

    @Test func authenticatorReportsLockedStorageAsTemporary() async throws {
        try await withSignedInDevice { device, _, token in
            let authenticator = Authenticator(persistState: { _ in true })
            device.lock()
            await self.expectTemporaryFailure { _ = try await authenticator.getValidToken() }
            await self.expectTemporaryFailure { _ = try await authenticator.refreshToken() }
            await self.expectTemporaryFailure { _ = try await SuperTokensSessionBridge.reconnectSessionIdentity() }

            device.unlock()
            let recovered = try await authenticator.getValidToken()
            #expect(recovered.accessToken == token)

            device.reset()
            FrontToken.clearInMemoryCache()
            await #expect(throws: AuthenticationError.noAccessTokenPresent) { try await authenticator.getValidToken() }
        }
    }

    // MARK: Email verification

    @Test func lockedStorageDoesNotRevokeVerificationSession() async throws {
        try await withSignedInDevice { device, store, token in
            await self.signInRownd(store, token: token)
            let start = try #require(await SuperTokensSessionBridge.captureEmailVerification(
                endpoint: .init(Rownd.config.supertokens)
            ))
            device.lock()

            #expect(await SuperTokensSessionBridge.validateSessionWithServer(start) == .indeterminate)
            #expect(await !SuperTokensSessionBridge.clearRowndSessionRevokedOnServer(start, persistState: { _ in true }))
            #expect(await MainActor.run { store.state.auth.accessToken } == token)
        }
    }

    @Test func deviceLockingDuringVerificationProbeIsIndeterminate() async throws {
        try await withSignedInDevice { device, store, token in
            await self.signInRownd(store, token: token)
            let start = try #require(await SuperTokensSessionBridge.captureEmailVerification(
                endpoint: .init(Rownd.config.supertokens)
            ))
            SuperTokensURLProtocol.networkRequestExecutor = { _, completion in
                device.lock()
                completion(nil, nil, URLError(.networkConnectionLost))
            }

            #expect(await SuperTokensSessionBridge.validateSessionWithServer(start) == .indeterminate)
            #expect(await MainActor.run { store.state.auth.accessToken } == token)
        }
    }

    // MARK: Writing tokens

    @Test func bootstrapWhileLockedChangesNothing() async throws {
        try await withSignedInDevice { device, _, token in
            let before = device.values
            device.lock()
            #expect(await !self.bootstrapReplacement())
            #expect(device.values == before)
            #expect(device.mutations == 0)

            device.unlock()
            #expect(await SuperTokensSessionBridge.getAccessToken() == token)
        }
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecAuthFailed])
    func bootstrapThatCannotReadTheRefreshTokenNeverReplacesOrDeletesIt(status: OSStatus) async throws {
        try await withSignedInDevice { device, _, token in
            // Only the read before the write fails, as when the device is unlocked in between.
            device.failNextRead(of: Self.refreshKey, with: status)
            let before = device.values

            #expect(await !self.bootstrapReplacement())
            #expect(device.values == before)
            #expect(device.mutations == 0)
            #expect(await SuperTokensSessionBridge.getAccessToken() == token)
        }
    }

    @Test func adoptionWhileLockedKeepsTheStoredSession() async throws {
        try await withSignedInDevice { device, _, token in
            let before = device.values
            device.lock()
            #expect(await SuperTokensSessionBridge.adoptResponseSession(
                Self.tokens("other"), permit: SuperTokensSessionBridge.captureAuthOperationPermit()
            ) == nil)
            #expect(device.values == before)

            device.unlock()
            #expect(await SuperTokensSessionBridge.getAccessToken() == token)
            #expect(await SuperTokensSessionBridge.adoptResponseSession(
                Self.tokens("other"), permit: SuperTokensSessionBridge.captureAuthOperationPermit()
            ) != nil)
        }
    }

    // MARK: Helpers

    private static func tokens(_ handle: String) -> SuperTokensSessionTokens {
        let access = generateJwt(expires: Date(timeIntervalSinceNow: 3600).timeIntervalSince1970, sessionHandle: handle)
        return .init(
            accessToken: access, refreshToken: "refresh-\(handle)",
            frontToken: SuperTokensSessionBridge.buildFrontToken(from: access), antiCSRF: nil
        )
    }

    private func bootstrapReplacement() async -> Bool {
        await Task.detached {
            let tokens = Self.tokens("replacement")
            return SuperTokensSessionBridge.bootstrapSession(
                accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, frontToken: tokens.frontToken,
                refreshSession: { false }
            )
        }.value
    }

    private func expectTemporaryFailure(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("Expected a temporary failure")
        } catch AuthenticationError.serverError {
        } catch {
            Issue.record("Expected a temporary failure, got \(error)")
        }
    }

    @MainActor private func signInRownd(_ store: Store<RowndState>, token: String) {
        store.dispatch(SetAuthState(payload: AuthState(accessToken: token)))
        store.dispatch(SetUserState(payload: UserState(data: ["email": AnyCodable("kept@example.com")])))
    }

    @MainActor private func email(in store: Store<RowndState>) -> String? {
        store.state.user.data["email"]?.value as? String
    }

    @MainActor private func post(_ notification: Notification.Name) {
        _ = Rownd.getInstance()
        NotificationCenter.default.post(name: notification, object: nil)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<100 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func withSignedInDevice(
        _ operation: @escaping (LockableDevice, Store<RowndState>, String) async throws -> Void
    ) async throws {
        try await withGlobalTestLock {
            let originalConfig = Rownd.config
            let originalContext = Context.currentContext
            let originalInitialized = Rownd.isSuperTokensInitialized
            let originalStorage = SuperTokensSessionBridge.storageOverride
            let originalExecutor = SuperTokensURLProtocol.networkRequestExecutor
            SuperTokens.resetForTests()
            Rownd.isSuperTokensInitialized = false
            Rownd.config.supertokens = RowndSuperTokensConfig(
                appName: "Locked device", apiDomain: "https://api.example.com", apiBasePath: "/auth"
            )
            _ = try Rownd.initializeSuperTokensIfNeeded()
            let device = LockableDevice()
            SDKStorage.setTokenStorageForTests(device)
            FrontToken.clearInMemoryCache()
            SuperTokensSessionBridge.storageOverride = device
            // Let saves debounced by earlier tests finish before using the shared state file.
            try? await Task.sleep(nanoseconds: 200_000_000)
            let originalState = Storage.shared.get(forKey: Self.stateKey)
            let store = createStore()
            _ = Context(store)
            // A replacement fetch keeps the listeners' foreground profile fetch off the network.
            let ticket = UserData.fetchCoordinator.begin(accessToken: "held", purpose: .replacement)
            let session = Self.tokens("signed-in")
            #expect(SuperTokens.installSession(
                accessToken: session.accessToken, refreshToken: session.refreshToken, frontToken: session.frontToken
            ))
            device.resetMutationCount()

            let result: Result<Void, Error>
            do {
                result = .success(try await operation(device, store, session.accessToken))
            } catch {
                result = .failure(error)
            }

            // Let the listeners' profile fetch give up before releasing the ticket. Its retries would reach later tests.
            try? await Task.sleep(nanoseconds: 200_000_000)
            if let ticket { UserData.fetchCoordinator.finish(ticket) }
            if let originalState {
                Storage.shared.set(originalState, forKey: Self.stateKey)
            } else {
                Storage.shared.remove(forKey: Self.stateKey)
            }
            SuperTokensURLProtocol.networkRequestExecutor = originalExecutor
            SuperTokensSessionBridge.storageOverride = originalStorage
            SuperTokens.resetForTests()
            FrontToken.clearInMemoryCache()
            Context.currentContext = originalContext
            Rownd.config = originalConfig
            Rownd.isSuperTokensInitialized = originalInitialized
            try result.get()
        }
    }
}

/// Backs both the core SDK and the bridge. While locked, stored values can't be read or written but can be deleted.
private final class LockableDevice: TokenStorage, SuperTokensSessionStorage, @unchecked Sendable {
    private let lockGuard = NSLock()
    private var stored: [String: String] = [:]
    private var isLocked = false
    private var nextReadFailure: (key: String, status: OSStatus)?
    private var mutationCount = 0
    private var lastOperationWasLocked = false

    // Unused by supertokens-ios 0.5.4. Later versions ask for it.
    var isTemporarilyUnavailable: Bool { synchronized { lastOperationWasLocked } }
    var values: [String: String] { synchronized { stored } }
    var mutations: Int { synchronized { mutationCount } }

    /// Also drops the front token the SDK caches in memory, as a new process would.
    func lock() {
        synchronized { isLocked = true }
        FrontToken.clearInMemoryCache()
    }
    func unlock() { synchronized { isLocked = false } }
    func reset() { synchronized { stored.removeAll() } }
    func resetMutationCount() { synchronized { mutationCount = 0 } }
    func failNextRead(of key: String, with status: OSStatus) { synchronized { nextReadFailure = (key, status) } }

    func read(_ key: String) -> StoredSessionValue {
        synchronized {
            lastOperationWasLocked = false
            guard let value = stored[key] else { return .missing }
            if let failure = nextReadFailure, failure.key == key {
                nextReadFailure = nil
                lastOperationWasLocked = failure.status == errSecInteractionNotAllowed
                return .unreadable(failure.status)
            }
            lastOperationWasLocked = isLocked
            return isLocked ? .unreadable(errSecInteractionNotAllowed) : .value(value)
        }
    }

    func get(_ key: String) -> String? {
        guard case .value(let value) = read(key) else { return nil }
        return value
    }

    func set(_ key: String, value: String) -> Bool {
        synchronized {
            lastOperationWasLocked = isLocked
            guard !isLocked else { return false }
            stored[key] = value
            mutationCount += 1
            return true
        }
    }

    func remove(_ key: String) -> Bool {
        synchronized {
            lastOperationWasLocked = false
            stored.removeValue(forKey: key)
            mutationCount += 1
            return true
        }
    }

    private func synchronized<T>(_ body: () -> T) -> T {
        lockGuard.lock()
        defer { lockGuard.unlock() }
        return body()
    }
}
