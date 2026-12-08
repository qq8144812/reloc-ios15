import Combine
import Foundation
import NetworkExtension

/// State of the built-in gs-loc blocker.
public enum SnapbackGuardStatus: Equatable, Sendable {
    /// User turned the feature off in Settings.
    case disabled
    /// Enabled, but no session is running yet.
    case idle
    /// Tunnel is being installed / connected.
    case starting
    /// Tunnel connected: gs-loc queries are being answered NXDOMAIN.
    case active
    /// This build/install cannot use a Network Extension (e.g. plain certificate sideload).
    case unsupported(String)
    case failed(String)

    public var isBlocking: Bool {
        if case .active = self { return true }
        return false
    }

    public var isBusy: Bool {
        if case .starting = self { return true }
        return false
    }
}

/// Owns the in-app packet tunnel that makes \`gs-loc.apple.com\` / \`gs-loc-cn.apple.com\` unresolvable
/// for the whole system, including \`locationd\`.
///
/// That lookup is what \`CLNmeaScreener\` uses to decide whether the NMEA coming out of the virtual MFi
/// accessory is plausible. Blocked, it cannot reject the fix, so a target 500 km away is adopted the
/// same way a target 500 m away is — one tap on Start Location, no Airplane Mode, no Location
/// Services toggle, no Surge/Shadowrocket rules.
@MainActor
public final class SnapbackGuard: ObservableObject {

    public static let shared = SnapbackGuard()

    /// Must match the app-extension target's bundle identifier in project.yml.
    public static let providerBundleIdentifier = "dev.reloc.ios.tunnel"
    public static let enabledDefaultsKey = "reloc.snapbackGuard.enabled"
    public static let extendedDefaultsKey = "reloc.snapbackGuard.extended"

    /// The two endpoints Apple's location verification actually uses.
    public static let coreHosts = ["gs-loc.apple.com", "gs-loc-cn.apple.com"]
    /// Optional wider net for builds where the core pair is not enough (Apple Wi-Fi positioning).
    public static let extendedHosts = [
        "gsp-ssl.ls.apple.com",
        "gsp10-ssl.ls.apple.com",
        "gsp4-ssl.ls.apple.com",
        "gsp-ssl.apple.com",
        "gsp10-ssl.apple.com",
    ]

    @Published public private(set) var status: SnapbackGuardStatus = .idle
    @Published public private(set) var blockedHosts: [String] = SnapbackGuard.coreHosts
    @Published public private(set) var lastActivatedAt: Date?

    @Published public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            guard isEnabled != oldValue else { return }
            if isEnabled {
                activate()
            } else {
                deactivate()
            }
        }
    }

    @Published public var isExtendedBlocking: Bool {
        didSet {
            UserDefaults.standard.set(isExtendedBlocking, forKey: Self.extendedDefaultsKey)
            guard isExtendedBlocking != oldValue else { return }
            if isEnabled, status.isBlocking || status.isBusy {
                restart()
            }
        }
    }

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var activationTask: Task<Void, Never>?
    private var isActivating = false

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) == nil
            ? true
            : defaults.bool(forKey: Self.enabledDefaultsKey)
        isExtendedBlocking = defaults.bool(forKey: Self.extendedDefaultsKey)
        blockedHosts = Self.hosts(extended: isExtendedBlocking)

        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            let connectionStatus = connection.status
            Task { @MainActor [weak self] in
                self?.apply(connectionStatus: connectionStatus)
            }
        }
    }

    // MARK: - Public surface

    /// Called on every session start. Cheap when the tunnel is already up.
    public func activate() {
        guard isEnabled else {
            status = .disabled
            return
        }
        guard !isActivating, !status.isBlocking else { return }

        isActivating = true
        blockedHosts = Self.hosts(extended: isExtendedBlocking)
        status = .starting

        activationTask?.cancel()
        activationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isActivating = false }
            do {
                let manager = try await self.loadOrCreateManager()
                self.manager = manager
                if manager.connection.status == .connected {
                    self.status = .active
                    return
                }
                try await self.save(manager)
                try await self.start(manager)
                if Task.isCancelled {
                    // Stop was pressed while the tunnel was still coming up.
                    manager.connection.stopVPNTunnel()
                    self.status = self.isEnabled ? .idle : .disabled
                    return
                }
                self.lastActivatedAt = Date()
            } catch is CancellationError {
                // Session was stopped while the tunnel was coming up.
            } catch {
                self.status = Self.map(error)
                NSLog("[SnapbackGuard] activate failed: %@", error.localizedDescription)
            }
        }
    }

    /// Called on stop / session teardown so the real GPS fix can come back immediately.
    public func deactivate() {
        activationTask?.cancel()
        activationTask = nil
        isActivating = false
        if let manager {
            switch manager.connection.status {
            case .connected, .connecting, .reasserting:
                manager.connection.stopVPNTunnel()
            default:
                break
            }
        }
        if case .disabled = status { return }
        status = isEnabled ? .idle : .disabled
    }

    public func restart() {
        deactivate()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.activate()
        }
    }

    public var statusText: String {
        switch status {
        case .disabled:
            return L10n.tr("guard.status.disabled")
        case .idle:
            return L10n.tr("guard.status.idle")
        case .starting:
            return L10n.tr("guard.status.starting")
        case .active:
            return L10n.tr("guard.status.active")
        case .unsupported(let detail):
            return L10n.format("guard.status.unsupported", detail)
        case .failed(let detail):
            return L10n.format("guard.status.failed", detail)
        }
    }

    // MARK: - Tunnel plumbing

    private static func hosts(extended: Bool) -> [String] {
        extended ? coreHosts + extendedHosts : coreHosts
    }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        let existing = try await Self.loadAllFromPreferences()
        let matchDomains = blockedHosts

        let manager: NETunnelProviderManager
        if let found = existing.first(where: {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleIdentifier
        }) {
            manager = found
        } else {
            manager = NETunnelProviderManager()
        }

        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = Self.providerBundleIdentifier
        configuration.serverAddress = "Reloc Snapback Guard"
        configuration.providerConfiguration = [
            "blockedHosts": blockedHosts,
            "matchDomains": matchDomains,
        ]
        configuration.disconnectOnSleep = false
        manager.protocolConfiguration = configuration
        manager.localizedDescription = L10n.tr("guard.section.title")
        manager.isEnabled = true
        return manager
    }

    private static func loadAllFromPreferences() async throws -> [NETunnelProviderManager] {
        try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: managers ?? [])
                }
            }
        }
    }

    private func save(_ manager: NETunnelProviderManager) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.saveToPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        // A manager is only valid for startVPNTunnel after it has been re-read from preferences.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.loadFromPreferences { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func start(_ manager: NETunnelProviderManager) async throws {
        guard let session = manager.connection as? NETunnelProviderSession else {
            throw NSError(
                domain: "RelocSnapbackGuard",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "tunnel session unavailable"]
            )
        }
        let options: [String: NSObject] = [
            "blockedHosts": blockedHosts as NSArray,
            "matchDomains": blockedHosts as NSArray,
        ]
        try session.startVPNTunnel(options: options)
        status = .starting
    }

    private func apply(connectionStatus: NEVPNStatus) {
        switch connectionStatus {
        case .connected:
            status = .active
        case .connecting, .reasserting, .disconnecting:
            status = .starting
        case .invalid, .disconnected:
            if status.isBlocking || status.isBusy {
                status = isEnabled ? .idle : .disabled
            }
        @unknown default:
            break
        }
    }

    private static func map(_ error: Error) -> SnapbackGuardStatus {
        let nsError = error as NSError
        guard nsError.domain == NEVPNErrorDomain,
              let code = NEVPNError.Code(rawValue: nsError.code) else {
            return .failed(nsError.localizedDescription)
        }
        switch code {
        case .configurationInvalid, .configurationStale, .configurationReadWriteFailed, .configurationUnknown:
            return .unsupported(nsError.localizedDescription)
        case .configurationDisabled, .connectionFailed:
            return .failed(nsError.localizedDescription)
        default:
            return .failed(nsError.localizedDescription)
        }
    }
}
