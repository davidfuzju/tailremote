import Foundation
#if TAILREMOTE_TSEMBED
import CTSEmbed
#endif

/// Settings for the embedded tailnet node, persisted under `embeddedTailnet` in settings.json.
struct EmbeddedTailnetConfig: Equatable, Sendable {
    var enabled = false
    var hostname = ""
    var controlURL = ""

    init() {}

    init?(dictionary: [String: Any]) {
        guard let enabled = dictionary["enabled"] as? Bool else { return nil }
        self.enabled = enabled
        self.hostname = dictionary["hostname"] as? String ?? ""
        self.controlURL = dictionary["controlURL"] as? String ?? ""
    }

    var dictionary: [String: Any] {
        var dict: [String: Any] = ["enabled": enabled]
        if !hostname.isEmpty { dict["hostname"] = hostname }
        if !controlURL.isEmpty { dict["controlURL"] = controlURL }
        return dict
    }

    /// Device name used when none is configured: this Mac's name plus `-tailremote`, so it
    /// never collides with another Tailscale client already running on the same machine.
    static var defaultHostname: String {
        let base = (Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
            .lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let trimmed = String(base).split(separator: "-").joined(separator: "-")
        return (trimmed.isEmpty ? "mac" : trimmed) + "-tailremote"
    }

    var effectiveHostname: String { hostname.isEmpty ? Self.defaultHostname : hostname }
}

extension SettingsStore {
    static func loadEmbeddedTailnet(from url: URL = defaultURL) -> EmbeddedTailnetConfig {
        guard let sub = readDictionary(from: url)["embeddedTailnet"] as? [String: Any],
              let decoded = EmbeddedTailnetConfig(dictionary: sub) else {
            return EmbeddedTailnetConfig()
        }
        return decoded
    }

    static func saveEmbeddedTailnet(_ config: EmbeddedTailnetConfig, to url: URL = defaultURL) throws {
        try update(at: url) { root in
            root["embeddedTailnet"] = config.dictionary
        }
    }
}

/// A Tailscale node embedded in the host process (tsnet via libtsembed).
///
/// TailRemote normally drives the system Tailscale client through its CLI and relies on the
/// OS owning a tailnet address for the WebRTC media socket. Userspace clients (for example a
/// proxy app with a built-in Tailscale node, or `tailscaled --tun=userspace-networking`) expose
/// neither, so in embedded mode the host joins the tailnet as its own device instead:
/// status comes from the node's LocalAPI, HTTPS is served with the node's certificate, and
/// media UDP is relayed between the node's tailnet address and the loopback media socket.
enum EmbeddedTailnet {
    static let isAvailable: Bool = {
        #if TAILREMOTE_TSEMBED
        return true
        #else
        return false
        #endif
    }()

    /// Loaded once per process; changing the mode takes effect after the host restarts.
    static let config = SettingsStore.loadEmbeddedTailnet()

    static var isEnabled: Bool { isAvailable && config.enabled }

    static var stateDirectory: URL {
        SettingsStore.defaultURL.deletingLastPathComponent().appending(path: "tailnet", directoryHint: .isDirectory)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var hostProcess = false
    nonisolated(unsafe) private static var started = false

    /// Only the host process runs the node; CLI invocations must not start a second one
    /// on the same state directory.
    static func markHostProcess() {
        lock.withLock { hostProcess = true }
    }

    static func ensureStarted() throws {
        #if TAILREMOTE_TSEMBED
        try lock.withLock {
            if started { return }
            guard hostProcess else {
                throw TSAccess.AccessError("The embedded tailnet runs inside the TailRemote host. Use `tailremote status`.")
            }
            let authKey = ProcessInfo.processInfo.environment["TAILREMOTE_TS_AUTHKEY"] ?? ""
            let rc = stateDirectory.path.withCString { dir in
                config.effectiveHostname.withCString { host in
                    authKey.withCString { key in
                        config.controlURL.withCString { control in
                            tsembed_start(UnsafeMutablePointer(mutating: dir), UnsafeMutablePointer(mutating: host),
                                          UnsafeMutablePointer(mutating: key), UnsafeMutablePointer(mutating: control))
                        }
                    }
                }
            }
            guard rc == 0 else { throw TSAccess.AccessError(lastError()) }
            started = true
        }
        #else
        throw TSAccess.AccessError("This build of TailRemote has no embedded tailnet.")
        #endif
    }

    static func statusJSON() throws -> Data {
        try ensureStarted()
        #if TAILREMOTE_TSEMBED
        guard let ptr = tsembed_status_json() else {
            throw TSAccess.AccessError(lastError(), isTransient: true)
        }
        defer { tsembed_free(ptr) }
        return Data(String(cString: ptr).utf8)
        #else
        throw TSAccess.AccessError("This build of TailRemote has no embedded tailnet.")
        #endif
    }

    static func serveHTTPS(port: Int, target: URL) throws {
        try ensureStarted()
        #if TAILREMOTE_TSEMBED
        let rc = target.absoluteString.withCString { tsembed_serve_https(Int32(port), UnsafeMutablePointer(mutating: $0)) }
        guard rc == 0 else { throw TSAccess.AccessError(lastError(), isTransient: true) }
        #endif
    }

    static func startMediaRelay(localPort: UInt16) throws {
        try ensureStarted()
        #if TAILREMOTE_TSEMBED
        guard tsembed_udp_relay_start(Int32(localPort)) == 0 else {
            throw TSAccess.AccessError(lastError())
        }
        #endif
    }

    static func stopMediaRelay(localPort: UInt16) {
        #if TAILREMOTE_TSEMBED
        guard started else { return }
        _ = tsembed_udp_relay_stop(Int32(localPort))
        #endif
    }

    static func shutdown() {
        #if TAILREMOTE_TSEMBED
        lock.withLock {
            guard started else { return }
            _ = tsembed_close()
            started = false
        }
        #endif
    }

    /// In embedded mode TailRTC only ever talks to viewers through the relay on loopback, so the
    /// viewer's own ICE candidates (its tailnet address, which the host OS may not route) are
    /// dropped from the offer; the viewer's connectivity checks reach the host through the relay
    /// and TailRTC learns the peer from them.
    static func stripRemoteCandidates(_ sdp: String) -> String {
        let separator = sdp.contains("\r\n") ? "\r\n" : "\n"
        return sdp.components(separatedBy: separator)
            .filter { !$0.hasPrefix("a=candidate:") }
            .joined(separator: separator)
    }

    #if TAILREMOTE_TSEMBED
    private static func lastError() -> String {
        guard let ptr = tsembed_last_error() else { return "Embedded tailnet error." }
        defer { tsembed_free(ptr) }
        let message = String(cString: ptr)
        return message.isEmpty ? "Embedded tailnet error." : message
    }
    #endif
}
