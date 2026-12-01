import Foundation
import Testing

@testable import Rownd

@Suite(.serialized) struct SmartLinksTests {
    @Test func pendingEmailVerificationCustomLinkPreservesQueryWithoutEmbeddingNativeSession() async throws {
        try await withSmartLinksTestConfig {
            let sourceUrl = try #require(URL(string:
                "rownd-smart-links-tests://account/verify-email?token=email-token&rowndPendingVerificationId=pending-123&redirect=https%3A%2F%2Fexample.com%2Fdone"
            ))

            let handled = SmartLinks.handleSmartLink(url: sourceUrl)

            #expect(handled)
            let mappedUrl = try #require(Rownd.config.pendingHubDeepLinkUrl)
            let components = try #require(URLComponents(url: mappedUrl, resolvingAgainstBaseURL: false))
            #expect(components.scheme == "https")
            #expect(components.host == "hub.smart-links.test")
            #expect(components.path == "/account/verify-email")
            #expect(components.queryItems == [
                URLQueryItem(name: "token", value: "email-token"),
                URLQueryItem(name: "rowndPendingVerificationId", value: "pending-123"),
                URLQueryItem(name: "redirect", value: "https://example.com/done"),
            ])
            #expect(components.fragment == nil)
        }
    }

    @Test func unmarkedEmailVerificationUniversalLinkKeepsItsOriginalFragment() async throws {
        try await withSmartLinksTestConfig {
            let sourceUrl = try #require(URL(string:
                "https://links.rownd-hub.supertokens.com/account/verify-email?token=ordinary-token#verification-state"
            ))

            let handled = SmartLinks.handleSmartLink(url: sourceUrl)

            #expect(handled)
            let mappedUrl = try #require(Rownd.config.pendingHubDeepLinkUrl)
            #expect(mappedUrl.absoluteString ==
                "https://hub.smart-links.test/account/verify-email?token=ordinary-token#verification-state"
            )
        }
    }

    @Test func authenticatedPasswordlessLoginKeepsItsHashFragment() async throws {
        try await withSmartLinksTestConfig {
            let sourceUrl = try #require(URL(string:
                "rownd-smart-links-tests://account/login#preAuthSessionId=passwordless-session&linkCode=passwordless-code"
            ))

            let handled = SmartLinks.handleSmartLink(url: sourceUrl)

            #expect(handled)
            let mappedUrl = try #require(Rownd.config.pendingHubDeepLinkUrl)
            #expect(mappedUrl.absoluteString ==
                "https://hub.smart-links.test/account/login#preAuthSessionId=passwordless-session&linkCode=passwordless-code"
            )
        }
    }

    @Test func compactSignInLinkGetsAppConfigInjectedBeforeItsFragment() async throws {
        try await withSmartLinksTestConfig {
            let sourceUrl = try #require(URL(string:
                "rownd-smart-links-tests://account/login?preAuthSessionId=pre-auth&d=m&r=%2Fdone%3Fa%3D1%26b%3D2#link-code"
            ))

            #expect(SmartLinks.handleSmartLink(url: sourceUrl))

            let mappedUrl = try #require(Rownd.config.pendingHubDeepLinkUrl)
            let expectedJson = #"{"appKey":"app_smart_links","supertokens":{"appInfo":{"apiDomain":"https://api.smart-links.test","#
                + #""apiBasePath":"/auth"}},"displayContext":"mobile_app","linkCapabilities":["compact"]}"#
            let expectedConfig = try #require(Data(expectedJson.utf8).base64EncodedString()
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            #expect(mappedUrl.absoluteString ==
                "https://hub.smart-links.test/account/login?preAuthSessionId=pre-auth&d=m&r=%2Fdone%3Fa%3D1%26b%3D2&config=\(expectedConfig)#link-code"
            )
            #expect(try hubDecodedConfig(mappedUrl) == expectedJson)
        }
    }

    @Test func injectedConfigPercentEncodesBase64PlusSlashAndPadding() async throws {
        try await withSmartLinksTestConfig {
            Rownd.config.appKey = "app??~~"
            Rownd.config.supertokens = RowndSuperTokensConfig(
                appName: "Smart Links",
                apiDomain: "https://api.smart-links.test",
                apiBasePath: "/api/auth"
            )
            let sourceUrl = try #require(URL(string:
                "https://links.rownd-hub.supertokens.com/account/login?preAuthSessionId=pre-auth#link-code"
            ))

            #expect(SmartLinks.handleSmartLink(url: sourceUrl))

            let mappedUrl = try #require(Rownd.config.pendingHubDeepLinkUrl)
            let expectedJson = #"{"appKey":"app??~~","supertokens":{"appInfo":{"apiDomain":"https://api.smart-links.test","#
                + #""apiBasePath":"/api/auth"}},"displayContext":"mobile_app","linkCapabilities":["compact"]}"#
            let base64 = Data(expectedJson.utf8).base64EncodedString()
            try #require(base64.contains("+") && base64.contains("/") && base64.hasSuffix("="))
            let rawConfig = try #require(rawQueryValue("config", in: mappedUrl))
            #expect(rawConfig.range(of: "^[A-Za-z0-9%]+$", options: .regularExpression) != nil)
            #expect(rawConfig.contains("%2B") && rawConfig.contains("%2F") && rawConfig.hasSuffix("%3D"))
            #expect(try hubDecodedConfig(mappedUrl) == expectedJson)
            #expect(mappedUrl.host == "hub.smart-links.test")
            #expect(mappedUrl.fragment == "link-code")
        }
    }

    @Test(arguments: zip([
        "rownd-smart-links-tests://account/login?preAuthSessionId=pre-auth&appKey=app_link#link-code",
        "rownd-smart-links-tests://account/login?preAuthSessionId=pre-auth&apiDomain=https://api.link.test#link-code",
        "https://links.rownd-hub.supertokens.com/account/login?preAuthSessionId=pre-auth&config=eyJ9#link-code",
        "rownd-smart-links-tests://account/login?d=m#preAuthSessionId=pre-auth&linkCode=code",
        "rownd-smart-links-tests://account/verify-email?preAuthSessionId=pre-auth&token=email-token",
        "https://links.rownd-hub.supertokens.com/account/verify-email?token=email-token&d=m#state",
    ], [
        "https://hub.smart-links.test/account/login?preAuthSessionId=pre-auth&appKey=app_link#link-code",
        "https://hub.smart-links.test/account/login?preAuthSessionId=pre-auth&apiDomain=https://api.link.test#link-code",
        "https://hub.smart-links.test/account/login?preAuthSessionId=pre-auth&config=eyJ9#link-code",
        "https://hub.smart-links.test/account/login?d=m#preAuthSessionId=pre-auth&linkCode=code",
        "https://hub.smart-links.test/account/verify-email?preAuthSessionId=pre-auth&token=email-token",
        "https://hub.smart-links.test/account/verify-email?token=email-token&d=m#state",
    ]))
    func linksThatAreNotCompactSignInLinksAreOnlyRebased(link: String, expected: String) async throws {
        try await withSmartLinksTestConfig {
            #expect(SmartLinks.handleSmartLink(url: URL(string: link)))

            #expect(Rownd.config.pendingHubDeepLinkUrl?.absoluteString == expected)
        }
    }

    @Test func compactSignInLinkIsOnlyRebasedWithoutAnAppKey() async throws {
        try await withSmartLinksTestConfig {
            Rownd.config.appKey = ""

            #expect(SmartLinks.handleSmartLink(url: URL(string:
                "rownd-smart-links-tests://account/login?preAuthSessionId=pre-auth#link-code"
            )))

            #expect(Rownd.config.pendingHubDeepLinkUrl?.absoluteString ==
                "https://hub.smart-links.test/account/login?preAuthSessionId=pre-auth#link-code"
            )
        }
    }

    @Test func compactSignInLinksFromUntrustedHostsAreStillRejected() async throws {
        try await withSmartLinksTestConfig {
            for link in [
                "https://evil.example.com/account/login?preAuthSessionId=pre-auth#link-code",
                "https://rownd-hub.supertokens.com.evil.example/account/login?preAuthSessionId=pre-auth#link-code",
                "other-scheme://account/login?preAuthSessionId=pre-auth#link-code",
            ] {
                #expect(!SmartLinks.handleSmartLink(url: URL(string: link)))
            }
            #expect(Rownd.config.pendingHubDeepLinkUrl == nil)
        }
    }

    @Test func escapedQueryValuesAreCopiedVerbatim() async throws {
        try await withSmartLinksTestConfig {
            let query = "preAuthSessionId=pre-auth&appKey=app_link&redirectToPath=%2Fdone%3Fa%3D1%26b%3D2%2Bc"

            #expect(SmartLinks.handleSmartLink(url: URL(string: "rownd-smart-links-tests://account/login?\(query)#link-code")))

            #expect(Rownd.config.pendingHubDeepLinkUrl?.absoluteString ==
                "https://hub.smart-links.test/account/login?\(query)#link-code"
            )
        }
    }

    @Test func sameLinkCanBeRetried() async throws {
        try await withSmartLinksTestConfig {
            let sourceUrl = try #require(URL(string:
                "rownd-smart-links-tests://account/verify-email?token=email-token"
            ))
            var displayCount = 0
            Rownd.displayHubHandler = { _, _ in displayCount += 1 }

            #expect(SmartLinks.handleSmartLink(url: sourceUrl))
            #expect(SmartLinks.handleSmartLink(url: sourceUrl))
            #expect(displayCount == 2)
        }
    }
}

private func withSmartLinksTestConfig(_ operation: @escaping @Sendable () throws -> Void) async throws {
    try await withGlobalTestLock {
        let originalConfig = Rownd.config
        let originalDisplayHubHandler = Rownd.displayHubHandler

        defer {
            Rownd.config = originalConfig
            Rownd.displayHubHandler = originalDisplayHubHandler
        }

        Rownd.config.baseUrl = "https://hub.smart-links.test"
        Rownd.config.deepLinkScheme = "rownd-smart-links-tests"
        Rownd.config.appKey = "app_smart_links"
        Rownd.config.supertokens = RowndSuperTokensConfig(
            appName: "Smart Links",
            apiDomain: "https://api.smart-links.test"
        )
        Rownd.config.pendingHubDeepLinkUrl = nil
        Rownd.displayHubHandler = { _, _ in }

        try operation()
    }
}

private func rawQueryValue(_ name: String, in url: URL) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems?
        .first { $0.name == name }?.value
}

/// Mirrors the Hub: `URLSearchParams.get` (where `+` means space), then `atob`.
private func hubDecodedConfig(_ url: URL) throws -> String {
    let raw = try #require(rawQueryValue("config", in: url))
    let value = try #require(raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding)
    let data = try #require(Data(base64Encoded: value))
    return try #require(String(data: data, encoding: .utf8))
}
