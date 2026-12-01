import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Stable device-id prefixes. UU and RustDesk stay distinct even for one phone.
public enum RemoteDeviceKey {
    public static func uuWindow(_ name: String) -> String { "uu:window:" + name }
    public static func rustDesk(peerID: String) -> String { "rustdesk:id:" + peerID }
}

public enum RemoteDeviceIdentity {
    public static func rustDesk(peerID: String) -> RemoteDevice {
        RemoteDevice(id: RemoteDeviceKey.rustDesk(peerID: peerID), name: peerID)
    }
}

/// Connection Manager window title `{label} - RustDesk`, where RustDesk builds `{label}` as:
/// `{peerId}`, `{peerId}@{hostname}`, `{alias}`, or `{alias}@{hostname}`.
public enum RustDeskWindowTitle {
    public struct ParsedTitle: Equatable, Sendable {
        public var peerID: String
        /// True when `peerID` is a pure numeric RustDesk ID (never an alias).
        public var isNumericID: Bool
        /// True when `peerID` matches a numeric ID, IP address, or custom ASCII ID.
        public var isCanonical: Bool

        public init(peerID: String, isNumericID: Bool, isCanonical: Bool) {
            self.peerID = peerID
            self.isNumericID = isNumericID
            self.isCanonical = isCanonical
        }
    }

    private static let reservedWindowLabels: Set<String> = [
        "rustdesk",
        "file transfer",
        "remote desktop",
        "port forward",
        "view camera",
        "terminal",
        "waiting",
    ]

    public static func peerID(in title: String) -> String? {
        parse(title)?.peerID
    }

    public static func parse(_ title: String) -> ParsedTitle? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.range(of: " - ", options: .backwards) else { return nil }
        let rawLabel = trimmed[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = trimmed[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard suffix == "RustDesk", !rawLabel.isEmpty, !isReservedWindowLabel(rawLabel) else { return nil }

        // RustDesk appends `@<hostname>` when a peer entry has a cached hostname.
        if let firstAt = rawLabel.firstIndex(of: "@") {
            let head = rawLabel[..<firstAt].trimmingCharacters(in: .whitespacesAndNewlines)
            if isCanonicalPeerID(head) {
                return ParsedTitle(peerID: head, isNumericID: isNumericPeerID(head), isCanonical: true)
            }
            if let lastAt = rawLabel.lastIndex(of: "@") {
                let aliasHead = rawLabel[..<lastAt].trimmingCharacters(in: .whitespacesAndNewlines)
                let hostTail = rawLabel[rawLabel.index(after: lastAt)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !aliasHead.isEmpty, !hostTail.isEmpty, isPeerID(aliasHead) {
                    return ParsedTitle(peerID: aliasHead, isNumericID: false, isCanonical: false)
                }
            }
        }

        if isCanonicalPeerID(rawLabel) {
            return ParsedTitle(peerID: rawLabel, isNumericID: isNumericPeerID(rawLabel), isCanonical: true)
        }
        if isPeerID(rawLabel) {
            return ParsedTitle(peerID: rawLabel, isNumericID: false, isCanonical: false)
        }
        return nil
    }

    public static func isNumericPeerID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 32 && id.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    public static func isIPAddress(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, id, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, id, &ipv6) == 1
    }

    /// Custom/self-hosted RustDesk peer IDs: ASCII letters, digits, `_`, `-` (3..64 chars).
    public static func isCustomPeerID(_ id: String) -> Bool {
        guard id.count >= 3, id.count <= 64, !isReservedWindowLabel(id) else { return false }
        var hasAlnum = false
        for byte in id.utf8 {
            let isDigit = byte >= 48 && byte <= 57
            let isUpper = byte >= 65 && byte <= 90
            let isLower = byte >= 97 && byte <= 122
            if isDigit || isUpper || isLower {
                hasAlnum = true
            } else if byte != 95 && byte != 45 { // `_` or `-`
                return false
            }
        }
        return hasAlnum
    }

    public static func isCanonicalPeerID(_ id: String) -> Bool {
        !isReservedWindowLabel(id) && (isNumericPeerID(id) || isIPAddress(id) || isCustomPeerID(id))
    }

    /// Accepts canonical IDs (numeric, IP, custom ASCII) as well as fallback alias labels from `--cm`.
    public static func isPeerID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == id, trimmed.count <= 128, !isReservedWindowLabel(trimmed) else { return false }
        return !trimmed.unicodeScalars.contains {
            CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
    }

    private static func isReservedWindowLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        if reservedWindowLabels.contains(lower) { return true }
        return reservedWindowLabels.contains { lower.hasSuffix(" - \($0)") }
    }
}

/// Extracts canonical peer IDs from RustDesk CM `_CmHeader` text nodes rendered as `({peerId})`.
public enum RustDeskCMBody {
    public static func peerID(in texts: [String]) -> String? {
        for raw in texts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("("), trimmed.hasSuffix(")"), trimmed.count >= 3 else { continue }
            let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if RustDeskWindowTitle.isCanonicalPeerID(inner) {
                return inner
            }
        }
        return nil
    }
}

public enum RustDeskProcess {
    /// Installed client. Path matching still accepts `RustDesk.app` if the id differs in case.
    public static let bundleIdentifier = "com.carriez.rustdesk"

    public static func looksLikeRustDesk(_ path: String) -> Bool {
        path.contains("/RustDesk.app/") || path.hasSuffix("/RustDesk.app")
            || path.hasSuffix("/RustDesk") || path.hasSuffix("/rustdesk")
    }

    /// The controlled-side session is the `RustDesk --cm` process, not the main window or `--server`.
    public static func isConnectionManager(executable: String, arguments: [String]) -> Bool {
        guard arguments.contains("--cm") else { return false }
        if looksLikeRustDesk(executable) { return true }
        return arguments.prefix(1).contains(where: looksLikeRustDesk)
    }
}

/// `KERN_PROCARGS2` layout: native argc, executable path, NUL padding, then argc C strings.
public enum ProcessArgumentBlob {
    public static func arguments(in buffer: [UInt8]) -> [String]? {
        let argcWidth = MemoryLayout<Int32>.size
        guard buffer.count >= argcWidth else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0, argc < 4096 else { return nil }
        var index = argcWidth
        guard skipCString(buffer, &index) else { return nil }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        arguments.reserveCapacity(argc)
        for _ in 0..<argc {
            let start = index
            guard skipCString(buffer, &index) else { return nil }
            let bytes = buffer[start..<(index - 1)]
            guard let string = String(bytes: bytes, encoding: .utf8) else { return nil }
            arguments.append(string)
        }
        return arguments
    }

    private static func skipCString(_ buffer: [UInt8], _ index: inout Int) -> Bool {
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        guard index < buffer.count else { return false }
        index += 1
        return true
    }
}

public struct RustDeskIdentitySample: Equatable, Sendable {
    /// Rows worth remembering. Empty when this session has no peer id yet.
    public var devices: [RemoteDevice]
    /// Set only when the session resolves to exactly one peer.
    public var sessionDevice: RemoteDevice?
    public init(devices: [RemoteDevice], sessionDevice: RemoteDevice?) {
        self.devices = devices
        self.sessionDevice = sessionDevice
    }
}

/// Last CM peer id for the current session. A closed window keeps it; disconnect clears it.
public struct RustDeskSessionIdentity: Equatable, Sendable {
    public private(set) var peerID: String?
    public init() {}

    public mutating func sample(sessionConnected: Bool, visiblePeerIDs: [String]) -> RustDeskIdentitySample {
        guard sessionConnected else {
            peerID = nil
            return RustDeskIdentitySample(devices: [], sessionDevice: nil)
        }
        var seen = Set<String>()
        var unique: [String] = []
        for id in visiblePeerIDs where RustDeskWindowTitle.isPeerID(id) && seen.insert(id).inserted {
            unique.append(id)
        }
        unique.sort()
        switch unique.count {
        case 0:
            guard let peerID else { return RustDeskIdentitySample(devices: [], sessionDevice: nil) }
            let device = RemoteDeviceIdentity.rustDesk(peerID: peerID)
            return RustDeskIdentitySample(devices: [device], sessionDevice: device)
        case 1:
            peerID = unique[0]
            let device = RemoteDeviceIdentity.rustDesk(peerID: unique[0])
            return RustDeskIdentitySample(devices: [device], sessionDevice: device)
        default:
            // More than one phone is on this session. Don't keep a single cached id.
            peerID = nil
            return RustDeskIdentitySample(
                devices: unique.map { RemoteDeviceIdentity.rustDesk(peerID: $0) },
                sessionDevice: nil
            )
        }
    }
}
