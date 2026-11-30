import Foundation
import SwiftUI

func escapeHTML(_ value: String) -> String {
    value
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

@MainActor func NoInternetHTML(
    appConfig: AppConfigState?,
    host: String,
    errorCode: Int,
    kind: HubWebViewController.HubLoadFailure.Kind = .connection
) -> String {
    let hasAppConfig = appConfig != nil
    let fontSize = Rownd.config.customizations.defaultFontSize
    let escapedHost = escapeHTML(host)

    var isDarkMode = UIViewController().traitCollection.userInterfaceStyle == .dark || Rownd.config.forceDarkMode
    if hasAppConfig {
        let darkModeCfg = appConfig?.config?.hub?.customizations?.darkMode
        isDarkMode = darkModeCfg == "enabled" || isDarkMode && darkModeCfg == "auto"
    }

    let primaryColor = (isDarkMode ? appConfig?.config?.hub?.customizations?.primaryColorDarkMode : appConfig?.config?.hub?.customizations?.primaryColor) ?? "#5b13df"

    let title: String
    let message: String
    let hint: String
    let icon: String
    switch kind {
    case .connection:
        title = "Connection failed"
        message = "Please check your connection and try again"
        hint = "On a VPN? Try turning it off"
        icon = "<div class=\"wifi \(isDarkMode ? "wifi-dark" : "")\"></div>"
    case .blockedByDevicePolicy:
        title = "Sign-in blocked"
        message = "Sign-in was blocked by a content filter or Screen Time setting on this device."
        hint = "Check Screen Time, device management profiles, or filtering apps, then try again"
        icon = ""
    }

    return """
        <html>
            <head>
                <meta name="viewport" content="width=device-width, initial-scale=1, user-scalable=no">
                <style>
                    \(CSS(fontSize: fontSize, isDarkMode: isDarkMode, primaryColor: primaryColor))
                </style>
                <script>
                    function tryAgain() {
                        if (window?.webkit?.messageHandlers?.rowndIosSDK) {
                            const buttonElem = document.querySelector('button');
                            buttonElem.classList.add('loading');
                            setTimeout(()=> {
                                window.webkit.messageHandlers.rowndIosSDK.postMessage('{"type":"\(MessageType.tryAgain.rawValue)"}');
                            }, 1000);
                        }
                    }
                </script>
            </head>
            <body>
                <h1>\(title)</h1>
                <p>\(message)</p>
                <p class="hint">\(hint)</p>
                <div class="diagnostics">
                    <div class="diagnostic-row">
                        <span class="diagnostic-label">Host</span>
                        <span class="diagnostic-value">\(escapedHost)</span>
                    </div>
                    <div class="diagnostic-row">
                        <span class="diagnostic-label">Error code</span>
                        <span class="diagnostic-value">\(errorCode)</span>
                    </div>
                </div>
                \(icon)
                <button onclick="tryAgain()">Try again<span></span></button>
            </body>
        </html>
    """
}

func CSS(fontSize: CGFloat, isDarkMode: Bool, primaryColor: String) -> String {
    return """
        body {
            font-size: \(fontSize)px;
            color: \(isDarkMode ? "white" : "black");
            display: flex;
            flex-direction: column;
            align-items: center;
            text-align: center;
            width: 100%;
            margin: 0px;
            padding: 0px;
            font-family: Arial, sans-serif;
        }
        h1 {
            margin-top: 40px;
            font-size: 1.5em;
            font-weight: 400;
        }
        p {
            font-size: 1.166em;
            margin-top: 0px;
            margin-bottom: 20px;
        }
        .hint {
            font-size: 1em;
            margin-top: -12px;
            color: \(isDarkMode ? "#a3a3a3" : "#737373");
        }
        .diagnostics {
            width: calc(100% - 48px);
            margin-bottom: 20px;
            padding: 16px 20px;
            background-color: \(isDarkMode ? "#171717" : "white");
            border: 1px solid \(isDarkMode ? "#333333" : "#e5e5e5");
            border-radius: 14px;
            box-sizing: border-box;
            box-shadow: 0 1px 3px rgba(0, 0, 0, 0.1), 0 1px 2px -1px rgba(0, 0, 0, 0.1);
        }
        .diagnostic-row {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 16px;
            font-size: 14px;
        }
        .diagnostic-row + .diagnostic-row {
            margin-top: 8px;
        }
        .diagnostic-label {
            flex-shrink: 0;
            color: \(isDarkMode ? "#a3a3a3" : "#737373");
        }
        .diagnostic-value {
            min-width: 0;
            color: \(isDarkMode ? "white" : "black");
            font-weight: 500;
            overflow-wrap: anywhere;
            text-align: right;
        }
        img {
            height: 80px;
            width: 80px;
        }
        .wifi {
            height: 80px;
            width: 80px;
            background-position: center;
            background-repeat: no-repeat;
            background-image: url("data:image/svg+xml,%3C%3Fxml version='1.0' encoding='UTF-8'%3F%3E%3Csvg width='72px' height='72px' viewBox='0 0 72 72' version='1.1' xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink'%3E%3Ctitle%3EGroup%3C/title%3E%3Cg id='Stardust-PTA' stroke='none' stroke-width='1' fill='none' fill-rule='evenodd'%3E%3Cg id='sm-320px-4-column-copy-45' transform='translate(-124.000000, -469.000000)'%3E%3Cg id='Group' transform='translate(124.000000, 469.000000)'%3E%3Ccircle id='Oval' fill='%235B13DF' opacity='0.1' cx='36' cy='36' r='36'%3E%3C/circle%3E%3Cg id='Enterprise-/-Commerce-/-account-/-24' transform='translate(18.500000, 18.500000)' fill='%23151515'%3E%3Cpath d='M17.5,31.25 C18.8807119,31.25 20,30.1307119 20,28.75 C20,27.3692881 18.8807119,26.25 17.5,26.25 C16.1192881,26.25 15,27.3692881 15,28.75 C15,30.1307119 16.1192881,31.25 17.5,31.25 Z M35,1.767625 L33.232375,0 L0,33.232375 L1.767625,35 L15.12025,21.647375 C17.7361152,20.7549793 20.6311822,21.390497 22.63275,23.2965 L24.4,21.5295 C22.6664335,19.8690364 20.3914316,18.8906302 17.99375,18.774375 L22.228125,14.53975 C24.3655373,15.2484624 26.315792,16.4296724 27.934,17.995625 L29.7,16.228625 C28.1038198,14.6776982 26.2259778,13.4460698 24.1675,12.6 L27.9135,8.85375 C29.8651406,9.86712934 31.6570764,11.1621195 33.23175,12.697125 L35,10.929 L35,10.9265 C33.4335399,9.39557885 31.6728707,8.07693652 29.763125,7.004375 L35,1.767625 Z M15.85,13.847 L18.401875,11.295125 C18.10125,11.27925 17.804625,11.2499996 17.5,11.2499996 C12.932068,11.2489927 8.54627415,13.041149 5.28625,16.240875 L7.05325,18.007875 C9.43997344,15.6794995 12.5360421,14.2150547 15.85,13.847 L15.85,13.847 Z M17.5,6.25 C19.2833941,6.25693715 21.0595403,6.47742369 22.7905,6.90675 L24.84375,4.8535 C16.0758236,2.15498655 6.53425729,4.48740142 0,10.9265 L0,10.954625 L1.755375,12.71 C5.94931349,8.56914478 11.6062916,6.2480937 17.5,6.25 L17.5,6.25 Z' id='Fill'%3E%3C/path%3E%3C/g%3E%3C/g%3E%3C/g%3E%3C/g%3E%3C/svg%3E");
          }
          .wifi-dark {
            background-image: url("data:image/svg+xml,%3C%3Fxml version='1.0' encoding='UTF-8'%3F%3E%3Csvg width='72px' height='72px' viewBox='0 0 72 72' version='1.1' xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink'%3E%3Ctitle%3EGroup 2%3C/title%3E%3Cg id='Stardust-PTA' stroke='none' stroke-width='1' fill='none' fill-rule='evenodd'%3E%3Cg id='Stardust--Copy-87' transform='translate(-124.000000, -481.000000)'%3E%3Cg id='Group' transform='translate(24.000000, 411.000000)'%3E%3Cg id='Group-2' transform='translate(100.000000, 70.000000)'%3E%3Ccircle id='Oval' fill-opacity='0.2' fill='%23000000' cx='36' cy='36' r='36'%3E%3C/circle%3E%3Cg id='Enterprise-/-Commerce-/-account-/-24' transform='translate(18.500000, 18.500000)' fill='%23E0E0E0'%3E%3Cpath d='M17.5,31.25 C18.8807119,31.25 20,30.1307119 20,28.75 C20,27.3692881 18.8807119,26.25 17.5,26.25 C16.1192881,26.25 15,27.3692881 15,28.75 C15,30.1307119 16.1192881,31.25 17.5,31.25 Z M35,1.767625 L33.232375,0 L0,33.232375 L1.767625,35 L15.12025,21.647375 C17.7361152,20.7549793 20.6311822,21.390497 22.63275,23.2965 L24.4,21.5295 C22.6664335,19.8690364 20.3914316,18.8906302 17.99375,18.774375 L22.228125,14.53975 C24.3655373,15.2484624 26.315792,16.4296724 27.934,17.995625 L29.7,16.228625 C28.1038198,14.6776982 26.2259778,13.4460698 24.1675,12.6 L27.9135,8.85375 C29.8651406,9.86712934 31.6570764,11.1621195 33.23175,12.697125 L35,10.929 L35,10.9265 C33.4335399,9.39557885 31.6728707,8.07693652 29.763125,7.004375 L35,1.767625 Z M15.85,13.847 L18.401875,11.295125 C18.10125,11.27925 17.804625,11.2499996 17.5,11.2499996 C12.932068,11.2489927 8.54627415,13.041149 5.28625,16.240875 L7.05325,18.007875 C9.43997344,15.6794995 12.5360421,14.2150547 15.85,13.847 L15.85,13.847 Z M17.5,6.25 C19.2833941,6.25693715 21.0595403,6.47742369 22.7905,6.90675 L24.84375,4.8535 C16.0758236,2.15498655 6.53425729,4.48740142 0,10.9265 L0,10.954625 L1.755375,12.71 C5.94931349,8.56914478 11.6062916,6.2480937 17.5,6.25 L17.5,6.25 Z' id='Fill'%3E%3C/path%3E%3C/g%3E%3C/g%3E%3C/g%3E%3C/g%3E%3C/g%3E%3C/svg%3E");
        }
        button {
            color: white;
            background-color: \(primaryColor);
            margin-top: 20px;
            font-size: 1.166em;
            width: calc(100% - 48px);
            padding: 10px 0px;
            border-radius: 12px;
            outline: none;
            border: none;
            position: relative;
        }
        /* Screens without the icon: the diagnostics margin alone separates them. */
        .diagnostics + button {
            margin-top: 0;
        }
        @keyframes button-loading-spinner {
            from {
              transform: rotate(0turn);
            }
            to {
              transform: rotate(1turn);
            }
        }
        .loading {
            color: transparent;
        }
        .loading::after {
            content: '';
            position: absolute;
            width: 16px;
            height: 16px;
            top: 0;
            left: 0;
            right: 0;
            bottom: 0;
            margin: auto;
            border: 4px solid transparent;
            border-top-color: white;
            border-radius: 50%;
            animation: button-loading-spinner 1s ease infinite;
        }
    """
}
