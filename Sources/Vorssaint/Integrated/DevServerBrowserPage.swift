// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import ApplicationServices

struct DevServerBrowserPage {
    let url: URL
    let browser: URL

    func route(on base: URL?) -> String? {
        guard let base, url.scheme == base.scheme, url.port == base.port,
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil,
              let route = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let path = route.percentEncodedPath
        guard !path.hasPrefix("//") else { return nil }
        return (path.isEmpty ? "/" : path)
            + (route.percentEncodedQuery.map { "?" + $0 } ?? "")
            + (route.percentEncodedFragment.map { "#" + $0 } ?? "")
    }

    @MainActor static func current() throws -> Self {
        guard AXIsProcessTrusted() else {
            throw RadioError("Allow Accessibility for Notch Desk, or enter the route manually.")
        }
        guard let browser = visibleBrowser(), let browserURL = browser.bundleURL else {
            throw RadioError("Open the branch page in Safari, Chrome, Edge, Brave or Firefox first.")
        }
        let app = AXUIElementCreateApplication(browser.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.35)
        let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
        guard let window, let url = activeURL(window) else {
            throw RadioError("Could not read the active browser tab. Enter the route manually.")
        }
        return Self(url: url, browser: browserURL)
    }

    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac",
        "com.brave.Browser", "org.mozilla.firefox"
    ]

    @MainActor private static func visibleBrowser() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, let id = front.bundleIdentifier, browsers.contains(id) { return front }
        // The island can outlive a focus change while the project card opens.
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let app = NSRunningApplication(processIdentifier: pid),
                  let id = app.bundleIdentifier, browsers.contains(id) else { continue }
            return app
        }
        return nil
    }

    private static func activeURL(_ window: AXUIElement) -> URL? {
        if let document = urlAttribute(window, kAXDocumentAttribute) { return document }
        var queue = [window]
        var index = 0
        while index < min(queue.count, 180) {
            let node = queue[index]
            index += 1
            let role = attribute(node, kAXRoleAttribute) as? String
            if role == "AXWebArea" {
                if let url = urlAttribute(node, kAXURLAttribute) { return url }
                continue
            }
            if role == kAXTextFieldRole {
                let description = (attribute(node, kAXDescriptionAttribute) as? String)?.lowercased() ?? ""
                let identifier = (attribute(node, kAXIdentifierAttribute) as? String)?.lowercased() ?? ""
                if ["urlbar-input", "omnibox", "webbrowseraddressandsearchfield"].contains(identifier)
                    || description.contains("address and search") {
                    if let address = urlAttribute(node, kAXValueAttribute) { return address }
                }
            }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(180 - min(queue.count, 180)))
            }
        }
        return nil
    }

    private static func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
    }

    private static func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func urlAttribute(_ node: AXUIElement, _ key: String) -> URL? {
        let value = attribute(node, key)
        if let url = value as? URL, url.host != nil { return url }
        guard let text = value as? String else { return nil }
        let url = URL(string: text)
        if let url, url.host != nil { return url }
        guard key == kAXValueAttribute, text.hasPrefix("localhost:") || text.hasPrefix("127.0.0.1:") else { return nil }
        return URL(string: "http://" + text)
    }
}
