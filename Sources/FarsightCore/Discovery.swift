// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
#if canImport(Network)
import Network

/// A computer advertising a VNC / Screen Sharing service on the local network.
public struct DiscoveredComputer: Identifiable, Hashable, Sendable {
    public var id: String { "\(name).\(type).\(domain)" }
    public var name: String
    public var type: String
    public var domain: String
    public var endpoint: NWEndpoint
    /// macOS Screen Sharing advertises `_rfb._tcp` with the computer name; we guess the platform from the type.
    public var platform: RemotePlatform

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// Browses Bonjour for `_rfb._tcp` (Screen Sharing / VNC servers) — the "Nearby" section.
@MainActor @Observable
public final class NearbyBrowser {
    public private(set) var computers: [DiscoveredComputer] = []
    public private(set) var isBrowsing = false
    public private(set) var lastError: String?
    /// When browsing began, so the UI can explain an empty result after a while.
    public private(set) var startedAt: Date?

    private var browsers: [NWBrowser] = []
    private var byType: [String: [DiscoveredComputer]] = [:]

    public static let serviceTypes = ["_rfb._tcp"]

    public init() {}

    public func start() {
        guard browsers.isEmpty else { return }
        isBrowsing = true
        startedAt = Date()
        lastError = nil
        for type in Self.serviceTypes {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.compactMap { r -> DiscoveredComputer? in
                    guard case let .service(name, t, domain, _) = r.endpoint else { return nil }
                    return DiscoveredComputer(name: name, type: t, domain: domain, endpoint: r.endpoint,
                                              platform: t == "_rfb._tcp" ? .mac : .other)
                }
                Task { @MainActor in self?.update(type: type, found) }
            }
            browser.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let e), .waiting(let e):
                    let message: String
                    if case .dns(let code) = e, code == -65570 /* kDNSServiceErr_PolicyDenied */ {
                        message = "Farsight isn't allowed to look for computers on your network. Turn on Local Network access for Farsight in Settings › Privacy & Security."
                    } else {
                        message = e.localizedDescription
                    }
                    Task { @MainActor in self?.lastError = message }
                default: break
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    public func stop() {
        browsers.forEach { $0.cancel() }
        browsers.removeAll()
        isBrowsing = false
    }

    private func update(type: String, _ found: [DiscoveredComputer]) {
        byType[type] = found
        computers = byType.values.flatMap { $0 }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
#endif
