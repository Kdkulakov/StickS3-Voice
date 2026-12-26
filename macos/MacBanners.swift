import ApplicationServices
import Foundation

struct MacBanner: Codable, Hashable, Sendable {
    let source: String
    let title: String
}

// Tracks only visible banners so opening the app never forwards old notifications.
struct VisibleMacBanners {
    private var seen: Set<MacBanner>?

    mutating func reset() { seen = nil }

    mutating func update(_ current: [MacBanner]) -> [MacBanner] {
        let previous = seen
        seen = Set(current)
        guard var previous else { return [] }
        return current.filter { previous.insert($0).inserted }
    }
}

enum MacBannerReading {
    struct Snapshot: Sendable {
        let banners: [MacBanner]
        let unreadable: Bool
    }

    private static let worker = DispatchQueue(label: "com.sticks3.voice.mac-banners", qos: .utility)

    static func snapshot(pid: pid_t) async -> Snapshot? {
        await withCheckedContinuation { continuation in
            worker.async { continuation.resume(returning: read(pid: pid)) }
        }
    }

    private static let bannerRoles: Set<String> = [
        "AXNotificationCenterBanner", "AXNotificationCenterAlert", "AXNotificationCenterBannerWindow"
    ]

    private static func read(pid: pid_t) -> Snapshot? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &result) == .success,
              let windows = result as? [AXUIElement] else { return nil }
        var banners: [MacBanner] = []
        var unreadable = false
        var budget = 72
        for window in windows.prefix(8) {
            // The open Notification Center panel contains history.
            guard text(window, kAXTitleAttribute) != "Notification Center" else { continue }
            walk(window, depth: 0, budget: &budget) { element in
                let role = text(element, kAXSubroleAttribute) ?? ""
                if role == "AXNotificationCenterAlertStack" { unreadable = true }
                guard bannerRoles.contains(role) else { return true }
                if let banner = readBanner(element) { banners.append(banner) }
                else { unreadable = true }
                return false
            }
        }
        return Snapshot(banners: banners, unreadable: unreadable)
    }

    private static func readBanner(_ element: AXUIElement) -> MacBanner? {
        var title: String?
        var source: String?
        var firstLegacyLine: String?
        var legacyLines = 0
        var budget = 20
        walk(element, depth: 0, budget: &budget) { child in
            guard text(child, kAXRoleAttribute) == (kAXStaticTextRole as String) else { return true }
            let id = text(child, kAXIdentifierAttribute)?.lowercased()
            if id == "title" || id == nil || ["app", "appname", "application"].contains(id ?? "") {
                let value = text(child, kAXValueAttribute) ?? text(child, kAXTitleAttribute)
                if let value, !value.isEmpty {
                    if id == "title" { title = value }
                    else if id != nil { source = value }
                    else {
                        if firstLegacyLine == nil { firstLegacyLine = value }
                        legacyLines += 1
                    }
                }
            }
            return false
        }
        if let description = text(element, kAXDescriptionAttribute),
           let separator = description.range(of: ", ") {
            if source == nil { source = String(description[..<separator.lowerBound]) }
            if title == nil, let firstLegacyLine, legacyLines > 1,
               description[separator.upperBound...].hasPrefix(firstLegacyLine) {
                title = firstLegacyLine
            }
        }
        guard let title, !title.isEmpty else { return nil }
        return MacBanner(source: source ?? "", title: title)
    }

    private static func walk(_ node: AXUIElement, depth: Int, budget: inout Int, visit: (AXUIElement) -> Bool) {
        guard budget > 0, depth < 8 else { return }
        budget -= 1
        guard visit(node), budget > 0 else { return }
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &value) == .success,
           let children = value as? [AXUIElement] {
            for child in children.prefix(budget) { walk(child, depth: depth + 1, budget: &budget, visit: visit) }
        }
    }

    private static func text(_ node: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, attribute as CFString, &value) == .success else { return nil }
        if let string = value as? String { return string }
        return (value as? NSAttributedString)?.string
    }
}
