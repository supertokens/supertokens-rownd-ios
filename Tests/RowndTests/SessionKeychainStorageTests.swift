import Foundation
import Security
import Testing

@testable import Rownd

@Suite(.serialized) struct SessionKeychainStorageTests {
    private static let key = "st-storage-item-st-refresh-token"

    private var plaintext: String? { UserDefaults.standard.string(forKey: Self.key) }

    private func withStorage(
        accessGroup: String? = nil,
        _ body: @escaping (SuperTokensKeychainSessionStorage, FakeKeychain) throws -> Void
    ) async throws {
        try await withGlobalTestLock {
            UserDefaults.standard.removeObject(forKey: Self.key)
            defer { UserDefaults.standard.removeObject(forKey: Self.key) }
            let keychain = FakeKeychain()
            try body(SuperTokensKeychainSessionStorage(
                apiDomain: "https://api.example.com", apiBasePath: "/auth", accessGroup: accessGroup, keychain: keychain.client
            ), keychain)
        }
    }

    @Test(arguments: [errSecInteractionNotAllowed, errSecDiskFull], [nil, "stored"] as [String?])
    func failedWriteReportsFailureAndNeverWritesUserDefaults(status: OSStatus, existing: String?) async throws {
        try await withStorage { storage, keychain in
            keychain.items[Self.key] = existing
            keychain.writeStatus = status

            #expect(!storage.set(Self.key, value: "new"))
            #expect(plaintext == nil)
            #expect(keychain.items[Self.key] == existing)
        }
    }

    // A fallback value is only written when the Keychain refused it, so it can be either newer or older.
    // Neither can be told apart, and supertokens-ios has always used the Keychain's.
    @Test(arguments: ["older", "newer"])
    func keychainValueWinsAndPlaintextCopyIsRemoved(fallback: String) async throws {
        try await withStorage { storage, keychain in
            keychain.items[Self.key] = "keychain"
            UserDefaults.standard.set(fallback, forKey: Self.key)

            #expect(storage.read(Self.key) == .value("keychain"))
            #expect(keychain.items[Self.key] == "keychain")
            #expect(plaintext == nil)
        }
    }

    @Test func onlyCopyInUserDefaultsMovesToTheKeychain() async throws {
        try await withStorage { storage, keychain in
            UserDefaults.standard.set("fallback", forKey: Self.key)

            #expect(storage.read(Self.key) == .value("fallback"))
            #expect(keychain.items[Self.key] == "fallback")
            #expect(plaintext == nil)
        }
    }

    @Test func onlyCopyInUserDefaultsSurvivesUntilItCanBeMoved() async throws {
        try await withStorage { storage, keychain in
            UserDefaults.standard.set("fallback", forKey: Self.key)
            keychain.writeStatus = errSecInteractionNotAllowed

            #expect(storage.read(Self.key) == .unreadable(errSecInteractionNotAllowed))
            #expect(plaintext == "fallback")

            keychain.writeStatus = nil
            #expect(storage.read(Self.key) == .value("fallback"))
            #expect(plaintext == nil)
        }
    }

    @Test func migrationNeverReplacesATokenSavedMeanwhile() async throws {
        try await withStorage(accessGroup: "group") { storage, keychain in
            UserDefaults.standard.set("stale", forKey: Self.key)
            keychain.onMissingRead = { keychain.items[Self.key] = "saved-by-extension" }

            #expect(storage.read(Self.key) == .value("saved-by-extension"))
            #expect(keychain.items[Self.key] == "saved-by-extension")
            #expect(plaintext == nil)
        }
    }

    @Test func lockedReadIsUnreadableAndIgnoresTheFallback() async throws {
        try await withStorage { storage, keychain in
            keychain.items[Self.key] = "keychain"
            keychain.readStatus = errSecInteractionNotAllowed
            UserDefaults.standard.set("stale", forKey: Self.key)

            #expect(storage.read(Self.key).isLocked)
            #expect(plaintext == "stale")
            #expect(keychain.items[Self.key] == "keychain")
        }
    }

    @Test func missingItemIsNotReportedAsUnreadable() async throws {
        try await withStorage { storage, _ in
            #expect(storage.read(Self.key) == .missing)
        }
    }

    @Test func newItemsStayReadableAfterFirstUnlock() async throws {
        try await withStorage { storage, keychain in
            #expect(storage.set(Self.key, value: "token"))
            #expect(keychain.addedAccessibility == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

            #expect(storage.set(Self.key, value: "rotated"))
            #expect(storage.read(Self.key) == .value("rotated"))
            #expect(storage.remove(Self.key))
            #expect(storage.read(Self.key) == .missing)
        }
    }
}

private final class FakeKeychain {
    var items: [String: String] = [:]
    var readStatus: OSStatus?
    var writeStatus: OSStatus?
    var onMissingRead: () -> Void = {}
    private(set) var addedAccessibility: String?

    var client: SessionKeychain {
        SessionKeychain(
            copy: { query in
                guard let value = self.items[self.account(query)] else {
                    self.onMissingRead()
                    return (errSecItemNotFound, nil)
                }
                if let status = self.readStatus { return (status, nil) }
                return (errSecSuccess, Data(value.utf8))
            },
            add: { item in
                if self.items[self.account(item)] != nil { return errSecDuplicateItem }
                if let status = self.writeStatus { return status }
                self.items[self.account(item)] = self.value(item)
                self.addedAccessibility = item[kSecAttrAccessible as String] as? String
                return errSecSuccess
            },
            update: { query, attributes in
                guard self.items[self.account(query)] != nil else { return errSecItemNotFound }
                if let status = self.writeStatus { return status }
                self.items[self.account(query)] = self.value(attributes)
                return errSecSuccess
            },
            delete: { query in
                self.items.removeValue(forKey: self.account(query)) == nil ? errSecItemNotFound : errSecSuccess
            }
        )
    }

    private func account(_ query: [String: Any]) -> String { query[kSecAttrAccount as String] as! String }
    private func value(_ attributes: [String: Any]) -> String {
        String(decoding: attributes[kSecValueData as String] as! Data, as: UTF8.self)
    }
}
