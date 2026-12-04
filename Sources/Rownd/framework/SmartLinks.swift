//
//  SignInLinks.swift
//  RowndSDK
//
//  Created by Matt Hamann on 8/16/22.
//

import Foundation
import Get
import UIKit

public protocol RowndDeepLinkHandlerDelegate {
    @discardableResult
    func handle(linkUrl url: URL) -> Bool
}

class SmartLinks {
    /// Advertised to the Hub (and through it the backend plugin) so it only sends magic-link
    /// formats this SDK can rebuild. `compact`: links without app config, see `injectingCompactLinkConfig`.
    static let linkCapabilities = ["compact"]

    static func canHandleSmartLink(url: URL?) -> Bool {
        guard let url else { return false }
        return hubUrl(for: url) != nil
    }

    static func handleSmartLinkLaunchBehavior(launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) {
        if !Bundle.main.bundlePath.hasSuffix(".appex") {
            var launchUrl: URL?
            if let _launchUrl = launchOptions?[.url] as? URL {
                launchUrl = _launchUrl
                handleSmartLink(url: launchUrl)
            } else if Rownd.config.enableSmartLinkPasteBehavior && UIPasteboard.general.hasStrings {
                if let clipboardString = UIPasteboard.general.string,
                   clipboardString.starts(with: "\(Rownd.config.deepLinkScheme)://") {
                    handleSmartLink(url: URL(string: clipboardString))
                    UIPasteboard.general.string = ""
                    return
                }

                UIPasteboard.general.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { result in
                    switch result {
                    case .success(let detectedPatterns):
                        if detectedPatterns.contains(UIPasteboard.DetectionPattern.probableWebURL) {
                            if var _launchUrl = UIPasteboard.general.string {
                                if !_launchUrl.starts(with: "http") {
                                    _launchUrl = "https://\(_launchUrl)"
                                }
                                launchUrl = URL(string: _launchUrl)
                                handleSmartLink(url: launchUrl)
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }
    }

    @discardableResult
    public static func handleSmartLink(url: URL?) -> Bool {
        guard let url = url else {
            logger.debug("Smart link ignored: URL is nil")
            return false
        }

        logger.debug("Handling smart link: \(Redact.urlForLogging(url))")

        if let hubUrl = hubUrl(for: url) {
            logger.debug("Smart link maps to Hub URL: \(Redact.urlForLogging(hubUrl))")
            Rownd.openHubDeepLink(hubUrl)
            return true
        }

        if let host = url.host, matchesSignInLinkPattern(host) {
            logger.trace("Handling legacy smart link: \(Redact.urlForLogging(url))")

            if url.path.starts(with: "/verified") {
                return false
            }

            var urlComponents = URLComponents(url: url, resolvingAgainstBaseURL: true)
            urlComponents?.scheme = "https"

            guard let url = urlComponents?.url else {
                return false
            }

            logger.warning("Legacy Rownd smart links are not supported by the SuperTokens-backed iOS SDK: \(Redact.urlForLogging(url))")
            return false
        }

        logger.debug("Smart link ignored: no matching Hub URL or sign-in link pattern")
        return false
    }

    private static func hubUrl(for url: URL) -> URL? {
        guard let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else {
            logger.debug("Smart link URL has no host: \(Redact.urlForLogging(url))")
            return nil
        }

        guard var components = URLComponents(string: Rownd.config.baseUrl) else {
            logger.debug("Invalid Rownd Hub base URL: \(Rownd.config.baseUrl)")
            return nil
        }

        let incomingPath: String
        if url.scheme == Rownd.config.deepLinkScheme {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            incomingPath = path.isEmpty ? "/\(host)" : "/\(host)/\(path)"
        } else if url.scheme == "https", host == components.host || matchesSignInLinkPattern(host) {
            incomingPath = url.path
        } else {
            logger.debug("Smart link host/scheme did not match: scheme=\(url.scheme ?? "nil") host=\(host) baseHost=\(components.host ?? "nil") pattern=\(Rownd.config.signInLinkPattern)")
            return nil
        }

        let hubPath = incomingPath == "/l" ? "/account/login" : incomingPath
        guard hubPath == "/account/login" || hubPath == "/account/verify-email" else {
            logger.debug("Smart link path is unsupported: \(hubPath)")
            return nil
        }

        components.path = hubPath
        let incomingComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // Decoding would turn escaped `&`, `=` and `+` inside values (e.g. a redirect path) into separators.
        components.percentEncodedQuery = incomingComponents?.percentEncodedQuery
        components.percentEncodedFragment = incomingComponents?.percentEncodedFragment
        return injectingCompactLinkConfig(into: components).url
    }

    /// Compact magic links omit the app's identity, which the Hub can only resolve from per-app hosts.
    /// Links rebuilt on `baseUrl` (usually the shared Hub host) must carry it explicitly.
    /// The `config` param is used because Hub alias expansion stops when `appKey`/`apiDomain` are present.
    private static func injectingCompactLinkConfig(into components: URLComponents) -> URLComponents {
        let names = Set((components.queryItems ?? []).map(\.name))
        guard components.path == "/account/login",
              names.contains("preAuthSessionId"),
              names.isDisjoint(with: ["appKey", "apiDomain", "config"]),
              let config = compactLinkConfig() else {
            return components
        }

        var injected = components
        injected.percentEncodedQuery = [components.percentEncodedQuery, "config=\(config)"]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "&")
        return injected
    }

    /// Percent-encoded standard base64, decoded by the Hub with `searchParams.get` then `atob`.
    /// The JSON shape and key order are shared with the other native SDKs.
    static func compactLinkConfig() -> String? {
        let appKey = Rownd.config.appKey
        guard let supertokens = try? Rownd.config.requireSuperTokensConfig(),
              supertokens.supportsCompactLinks else {
            return nil
        }

        let apiBasePath = supertokens.apiBasePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let apiDomainJson = jsonFragment(supertokens.hubApiDomain),
              let apiBasePathJson = jsonFragment(apiBasePath.isEmpty ? "/auth" : apiBasePath),
              let capabilitiesJson = jsonFragment(linkCapabilities) else {
            return nil
        }

        var json = "{"
        if !appKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let appKeyJson = jsonFragment(appKey) else { return nil }
            json += #""appKey":\#(appKeyJson),"#
        }
        json += #""supertokens":{"appInfo":{"apiDomain":\#(apiDomainJson),"#
            + #""apiBasePath":\#(apiBasePathJson)}},"displayContext":"mobile_app","linkCapabilities":\#(capabilitiesJson)}"#
        return percentEncodeBase64(Data(json.utf8).base64EncodedString())
    }

    static func percentEncodeBase64(_ base64: String) -> String {
        base64
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "/", with: "%2F")
            .replacingOccurrences(of: "=", with: "%3D")
    }

    private static func jsonFragment(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func matchesSignInLinkPattern(_ host: String) -> Bool {
        let matcher = NSPredicate(format: "SELF MATCHES %@", Rownd.config.signInLinkPattern)
        return matcher.evaluate(with: host)
    }
}
