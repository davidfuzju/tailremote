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

    // Process-only credential for requests from our Go proxy. Never reuse the local API key.
    static let proxyKey = LocalKeyStore.generateKey()

    static var stateDirectory: URL {
        SettingsStore.defaultURL.deletingLastPathComponent().appending(path: "tailnet", directoryHint: .isDirectory)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var started = false
    nonisolated(unsafe) private static var servedPorts: Set<Int> = []

    /// Stands in for the `tailscale` CLI path inside TSAccess, which hands every command for
    /// it to `run(_:)` instead of spawning a process.
    static let cliPath = "<embedded-tailnet>"

    /// Answers the few `tailscale` CLI commands TSAccess issues, from the embedded node.
    static func run(_ arguments: [String]) throws -> Data {
        switch arguments {
        case ["status", "--json"]:
            return try statusJSON()
        case ["serve", "status", "--json"]:
            return try serveStatusJSON()
        case let args where args.count == 4 && args[0] == "serve" && args[1] == "--bg" && args[2].hasPrefix("--https="):
            guard let port = Int(args[2].dropFirst("--https=".count)), let target = URL(string: args[3]) else {
                throw TSAccess.AccessError("Unsupported serve arguments for the embedded tailnet.")
            }
            try serveHTTPS(port: port, target: target)
            return Data()
        default:
            throw TSAccess.AccessError("Unsupported command for the embedded tailnet: \(arguments.joined(separator: " "))")
        }
    }

    /// Only the host process runs the node; CLI invocations and the input daemon must not start
    /// a second one on the same state directory.
    private static var isHostProcess: Bool {
        let args = CommandLine.arguments
        return !TailRemoteCLI.shouldHandle(args) && !args.contains("--daemon")
    }

    static func ensureStarted() throws {
        #if TAILREMOTE_TSEMBED
        try lock.withLock {
            if started { return }
            guard isHostProcess else {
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

    /// The node's status in the shape of `tailscale status --json`.
    ///
    /// `TUN` is dropped: upstream refuses userspace nodes because TailRTC would then see viewers
    /// on loopback. In embedded mode that loopback hop is our own media relay (see
    /// TailRTCBackend), so the refusal does not apply.
    static func statusJSON() throws -> Data {
        try ensureStarted()
        #if TAILREMOTE_TSEMBED
        guard let ptr = tsembed_status_json() else {
            throw TSAccess.AccessError(lastError(), isTransient: true)
        }
        defer { tsembed_free(ptr) }
        let data = Data(String(cString: ptr).utf8)
        guard var dict = try? JSONObject.decode(data) else { return data }
        try checkLogin(dict)
        dict.removeValue(forKey: "TUN")
        return try JSONSerialization.data(withJSONObject: dict)
        #else
        throw TSAccess.AccessError("This build of TailRemote has no embedded tailnet.")
        #endif
    }

    /// The embedded node needs a one-time login before it is part of the tailnet.
    private static func checkLogin(_ dict: [String: Any]) throws {
        guard let backend = dict["BackendState"] as? String,
              backend == "NeedsLogin" || backend == "NeedsMachineAuth" else { return }
        if backend == "NeedsMachineAuth" {
            throw TSAccess.AccessError("Approve this device in the Tailscale admin console.")
        }
        guard let authURL = dict["AuthURL"] as? String, !authURL.isEmpty else {
            throw TSAccess.AccessError.reconnecting
        }
        throw TSAccess.AccessError("Log in to Tailscale to add this Mac: \(authURL)")
    }

    /// The routes served so far, in the shape of `tailscale serve status --json`.
    private static func serveStatusJSON() throws -> Data {
        let ports = lock.withLock { servedPorts }
        guard !ports.isEmpty else { return Data("{}".utf8) }
        let status = try JSONObject.decode(statusJSON())
        let host = ((status["Self"] as? [String: Any])?["DNSName"] as? String ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        var tcp: [String: Any] = [:]
        var web: [String: Any] = [:]
        for port in ports {
            tcp[String(port)] = ["HTTPS": true]
            web["\(host):\(port)"] = ["Handlers": ["/": ["Proxy": TSAccess.localURL.absoluteString]]]
        }
        return try JSONSerialization.data(withJSONObject: ["TCP": tcp, "Web": web])
    }

    static func serveHTTPS(port: Int, target: URL) throws {
        try ensureStarted()
        #if TAILREMOTE_TSEMBED
        let rc = target.absoluteString.withCString { url in
            proxyKey.withCString { key in
                tsembed_serve_https(Int32(port), UnsafeMutablePointer(mutating: url), UnsafeMutablePointer(mutating: key))
            }
        }
        guard rc == 0 else { throw TSAccess.AccessError(lastError(), isTransient: true) }
        lock.withLock { _ = servedPorts.insert(port) }
        #endif
    }

    /// `tailremote tailnet embedded [--hostname H] [--control-url URL] | system`: chooses
    /// whether the host uses the system Tailscale client or its own embedded node.
    static func runCLIIfRequested(_ args: [String]) {
        guard args.count >= 2, args[1] == "tailnet" else { return }
        var cfg = SettingsStore.loadEmbeddedTailnet()
        let rest = Array(args.dropFirst(2))
        func describe() -> String { cfg.enabled ? "embedded (\(cfg.effectiveHostname))" : "system Tailscale" }
        switch rest.first {
        case "embedded":
            guard isAvailable else { fail("This build of TailRemote has no embedded tailnet.") }
            cfg.enabled = true
            if let i = rest.firstIndex(of: "--hostname"), i + 1 < rest.count { cfg.hostname = rest[i + 1] }
            if let i = rest.firstIndex(of: "--control-url"), i + 1 < rest.count { cfg.controlURL = rest[i + 1] }
        case "system":
            cfg.enabled = false
        case nil:
            print("Tailnet:  \(describe())")
            exit(0)
        default:
            fail("Usage: tailremote tailnet embedded [--hostname H] [--control-url URL] | system")
        }
        do { try SettingsStore.saveEmbeddedTailnet(cfg) } catch { fail(error.localizedDescription) }
        print("Tailnet:  \(describe())")
        print("Restart the host to apply: tailremote stop && tailremote start")
        exit(0)
    }

    private static func fail(_ message: String) -> Never {
        fputs("Error: \(message)\n", stderr)
        exit(1)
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
