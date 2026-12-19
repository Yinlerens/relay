import Darwin
import Foundation

/// Deep-link or manual pairing request awaiting explicit user confirmation.
struct PairingRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    var serverURL: String
    var token: String
    var target: RelayNodeScope = .primary

    var isLocal: Bool { target == .local }

    /// Normalized host extracted for display and LAN safety inspection.
    var displayHost: String {
        RelayAPI.normalizedBaseURL(from: serverURL)?.host ?? serverURL
    }

    /// True when the URL points to a loopback, RFC 1918 LAN, Tailscale CGNAT (`100.64.0.0/10`),
    /// IPv6 ULA/link-local, or `.local` mDNS host.
    var isPrivateLANHost: Bool {
        guard let host = RelayAPI.normalizedBaseURL(from: serverURL)?.host?.lowercased() else {
            return false
        }
        return ConnectionCoordinator.isPrivateNetworkHost(host)
    }
}

enum DeepLinkParseResult: Equatable, Sendable {
    case pairing(PairingRequest)
    case missingURL(target: RelayNodeScope)
    case ignored
}

/// Pure connection/routing utilities shared by `AppStore`:
/// - Deep-link parsing (both `relay://connect` and `relay://local` require user confirmation).
/// - Private/LAN host classification for security warnings.
/// - Dual-node (primary vs LAN PC) agent & session namespace isolation so a local node can never hijack
///   or overwrite a primary server's same-ID agent or session.
enum ConnectionCoordinator: Sendable {
    static let localNamespacePrefix = "local::"

    // MARK: - Deep links

    /// Parses `relay://connect?url=...&token=...`, `relay://pair?...`, and `relay://local?url=...&token=...`.
    static func parseDeepLink(_ url: URL) -> DeepLinkParseResult {
        guard url.scheme?.lowercased() == "relay" else { return .ignored }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let target = (url.host ?? components?.path ?? "")
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let items = components?.queryItems ?? []
        let server = (items.first(where: { $0.name == "url" || $0.name == "server" })?.value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tok = (items.first(where: { $0.name == "token" })?.value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if target == "local" {
            guard !server.isEmpty else { return .missingURL(target: .local) }
            return .pairing(PairingRequest(serverURL: server, token: tok, target: .local))
        }
        guard target == "connect" || target == "pair" else { return .ignored }
        guard !server.isEmpty else { return .missingURL(target: .primary) }
        return .pairing(PairingRequest(serverURL: server, token: tok, target: .primary))
    }

    // MARK: - Private network host check

    static func isPrivateNetworkHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        guard !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".internal") {
            return true
        }
        // Strip IPv6 zone identifier (e.g. fe80::1%en0) before parsing numeric IPv6.
        let ipv6Candidate = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if ipv6Candidate.contains(":") {
            var addr6 = in6_addr()
            if inet_pton(AF_INET6, ipv6Candidate, &addr6) == 1 {
                let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
                guard bytes.count == 16 else { return false }
                // ::1 loopback
                let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
                // fc00::/7 Unique Local Addresses (fc00..fdff)
                let isULA = (bytes[0] & 0xFE) == 0xFC
                // fe80::/10 Link-local
                let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
                // ::ffff:0:0/96 IPv4-mapped IPv6
                let isIPv4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
                if isIPv4Mapped {
                    return isPrivateIPv4(a: Int(bytes[12]), b: Int(bytes[13]))
                }
                return isLoopback || isULA || isLinkLocal
            }
            return false
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            return isPrivateIPv4(a: octets[0], b: octets[1])
        }
        return false
    }

    private static func isPrivateIPv4(a: Int, b: Int) -> Bool {
        if a == 127 || a == 10 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 169 && b == 254 { return true }
        if a == 100 && (64...127).contains(b) { return true } // Tailscale / CGNAT
        return false
    }
}

/// Deterministic merge & namespace routing table for dual-node (primary + local LAN) agents and sessions.
/// Primary IDs always keep their raw IDs; local node agents and sessions ALWAYS carry the fixed `"local::"`
/// namespace prefix so route IDs stay stable across primary/local connect order and never collide or drift.
struct DualNodeRoutingTable: Sendable {
    var mergedAgents: [AgentInfo] = []
    var mergedSessions: [SessionSummary] = []

    var localAgentRouteIds: Set<String> = []
    var rawAgentIdByRoute: [String: String] = [:]
    var localAgentRouteByRawId: [String: String] = [:]

    var localSessionRouteIds: Set<String> = []
    var rawSessionIdByRoute: [String: String] = [:]
    var localSessionRouteByRawId: [String: String] = [:]

    static func localRouteId(forRaw rawId: String) -> String {
        if rawId.hasPrefix(ConnectionCoordinator.localNamespacePrefix) {
            return rawId
        }
        return "\(ConnectionCoordinator.localNamespacePrefix)\(rawId)"
    }

    static func build(
        primaryAgents: [AgentInfo],
        localAgents: [AgentInfo],
        primarySessions: [SessionSummary],
        localSessions: [SessionSummary]
    ) -> DualNodeRoutingTable {
        var table = DualNodeRoutingTable()

        // 1. Merge agents: primary keeps raw IDs; local agents always use fixed `local::` namespace.
        var primaryAgentIds = Set<String>()
        for agent in primaryAgents where primaryAgentIds.insert(agent.id).inserted {
            table.mergedAgents.append(agent)
            table.rawAgentIdByRoute[agent.id] = agent.id
        }

        var seenLocalAgentRawIds = Set<String>()
        for agent in localAgents where seenLocalAgentRawIds.insert(agent.id).inserted {
            let rawId = agent.id
            let routeId = Self.localRouteId(forRaw: rawId)
            var routed = agent
            routed.id = routeId
            table.mergedAgents.append(routed)
            table.localAgentRouteIds.insert(routeId)
            table.rawAgentIdByRoute[routeId] = rawId
            table.localAgentRouteByRawId[rawId] = routeId
        }

        // 2. Merge sessions: primary keeps raw IDs; local sessions always use fixed `local::` namespace.
        var primarySessionIds = Set<String>()
        var combinedSessions: [SessionSummary] = []
        combinedSessions.reserveCapacity(primarySessions.count + localSessions.count)

        for sess in primarySessions where primarySessionIds.insert(sess.id).inserted {
            combinedSessions.append(sess)
            table.rawSessionIdByRoute[sess.id] = sess.id
        }

        var seenLocalSessionRawIds = Set<String>()
        for sess in localSessions where seenLocalSessionRawIds.insert(sess.id).inserted {
            let rawId = sess.id
            let routeId = Self.localRouteId(forRaw: rawId)
            var routed = sess
            routed.id = routeId
            routed.agentId = table.localAgentRouteByRawId[sess.agentId] ?? Self.localRouteId(forRaw: sess.agentId)
            // Local PC nodes are Agent-only and must never attach to primary swarms.
            routed.swarmId = nil
            routed.swarmRole = nil
            routed.swarmMemberName = nil
            combinedSessions.append(routed)
            table.localSessionRouteIds.insert(routeId)
            table.rawSessionIdByRoute[routeId] = rawId
            table.localSessionRouteByRawId[rawId] = routeId
        }

        table.mergedSessions = combinedSessions.sorted {
            ($0.pinned ? 1 : 0, $0.updatedAt) > ($1.pinned ? 1 : 0, $1.updatedAt)
        }
        return table
    }

    func isLocalAgent(_ routeId: String) -> Bool {
        localAgentRouteIds.contains(routeId) || routeId.hasPrefix(ConnectionCoordinator.localNamespacePrefix)
    }

    func isLocalSession(_ routeId: String) -> Bool {
        localSessionRouteIds.contains(routeId) || routeId.hasPrefix(ConnectionCoordinator.localNamespacePrefix)
    }

    func rawAgentId(for routeId: String) -> String {
        if let mapped = rawAgentIdByRoute[routeId] { return mapped }
        if routeId.hasPrefix(ConnectionCoordinator.localNamespacePrefix) {
            return String(routeId.dropFirst(ConnectionCoordinator.localNamespacePrefix.count))
        }
        return routeId
    }

    func rawSessionId(for routeId: String) -> String {
        if let mapped = rawSessionIdByRoute[routeId] { return mapped }
        if routeId.hasPrefix(ConnectionCoordinator.localNamespacePrefix) {
            return String(routeId.dropFirst(ConnectionCoordinator.localNamespacePrefix.count))
        }
        return routeId
    }

    /// Maps an incoming raw WebSocket `sessionId` + node origin to the active client route ID.
    func routeSessionId(forRaw rawId: String, isLocal: Bool) -> String {
        if isLocal {
            return localSessionRouteByRawId[rawId] ?? Self.localRouteId(forRaw: rawId)
        }
        return rawId
    }
}
