import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import RemoteFitCore

struct RustDeskReadResult: Equatable, Sendable {
    var peerIDs: [String]
    var cmPIDCount: Int
    var axTrusted: Bool
    var axWindowCount: Int
    var axErrors: [Int32]
    var cgWindowCount: Int
    var observedTitles: [String]
    /// Where peer IDs came from: "title", "ax_body", "cg_title", or "none".
    var source: String

    func diagnosticSummary(resolvedPeers: [String], status: String) -> String {
        let effectiveSource = source == "none" && !resolvedPeers.isEmpty ? "cache" : source
        let titlesText = observedTitles.map(Self.sanitized).joined(separator: "|")
        let peersText = resolvedPeers.joined(separator: ",")
        let errorsText = axErrors.map(String.init).joined(separator: ",")
        return "rustdesk-identify status=\(status) source=\(effectiveSource) cmPids=\(cmPIDCount) axTrusted=\(axTrusted) axWindows=\(axWindowCount) axErrors=[\(errorsText)] cgWindows=\(cgWindowCount) titles=\"\(titlesText)\" peers=\"\(peersText)\""
    }

    private static func sanitized(_ text: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(80))
    }
}

/// What the probe learned about RustDesk without inventing a device.
enum RustDeskConnection: Sendable {
    /// No RustDesk client is running.
    case absent
    /// The client is running, but not `RustDesk --cm`.
    case idle
    /// A RustDesk process is there, but its arguments could not be read.
    case unknown
    /// `--cm` is running. Peer ids are empty when the window is closed or the title is not yet populated.
    case connected(RustDeskReadResult)
}

/// Session presence is the Connection Manager process. Peer identity comes from its window title,
/// CM AX body `({peerId})`, or CGWindowList fallback across Spaces.
enum RustDeskSessionReader {
    static func read() async -> RustDeskConnection {
        let candidates = await MainActor.run { runningCandidates() }
        if candidates.isEmpty { return .absent }
        var managers: [pid_t] = []
        var unreadable = false
        for candidate in candidates {
            guard let arguments = ProcessArguments.arguments(pid: candidate.pid) else {
                unreadable = true
                continue
            }
            if RustDeskProcess.isConnectionManager(executable: candidate.executable, arguments: arguments) {
                managers.append(candidate.pid)
            }
        }
        if !managers.isEmpty {
            // Minimized CM windows stay in the AX window list, so their titles are read here.
            // A closed window yields no title; the probe keeps the session cache until `--cm` exits.
            return .connected(RustDeskWindowTitles.read(pids: managers))
        }
        return unreadable ? .unknown : .idle
    }

    @MainActor
    private static func runningCandidates() -> [ProcessCandidate] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated else { return nil }
            let executable = app.executableURL?.path ?? ""
            let bundlePath = app.bundleURL?.path ?? ""
            let bundleID = app.bundleIdentifier ?? ""
            let matches = bundleID.caseInsensitiveCompare(RustDeskProcess.bundleIdentifier) == .orderedSame
                || bundlePath.contains("/RustDesk.app")
                || RustDeskProcess.looksLikeRustDesk(executable)
            guard matches else { return nil }
            return ProcessCandidate(pid: app.processIdentifier, executable: executable.isEmpty ? bundlePath : executable)
        }
    }
}

struct ProcessCandidate: Sendable {
    var pid: pid_t
    var executable: String
}

enum ProcessArguments {
    static func arguments(pid: pid_t) -> [String]? {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        let listed = name.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sysctl(base, 3, nil, &size, nil, 0)
        }
        guard listed == 0, size > MemoryLayout<Int32>.size else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        let copied = name.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            return data.withUnsafeMutableBytes { raw in
                guard let destination = raw.baseAddress else { return false }
                var length = size
                let rc = sysctl(base, 3, destination, &length, nil, 0)
                return rc == 0 && length > MemoryLayout<Int32>.size
            }
        }
        guard copied else { return nil }
        return ProcessArgumentBlob.arguments(in: data)
    }
}

enum RustDeskWindowTitles {
    static func read(pids: [pid_t]) -> RustDeskReadResult {
        let trusted = AXIsProcessTrusted()
        var ids: [String] = []
        var axWindowCount = 0
        var axErrors: [Int32] = []
        var observedTitles: [String] = []
        var source = "none"

        func recordTitle(_ title: String) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !observedTitles.contains(trimmed) else { return }
            observedTitles.append(trimmed)
        }

        if trusted, !pids.isEmpty {
            for pid in pids {
                let application = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(application, 0.5)
                let (windows, error) = axWindows(for: application)
                if let error, !axErrors.contains(error) {
                    axErrors.append(error)
                }
                axWindowCount += windows.count
                for window in windows {
                    var titleRef: CFTypeRef?
                    let titleStatus = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
                    let title = titleStatus == .success ? (titleRef as? String) : nil
                    if let title { recordTitle(title) }
                    let parsed = title.flatMap(RustDeskWindowTitle.parse)

                    // Pure numeric IDs from the title never collide with aliases; skip AX subtree walk.
                    if let parsed, parsed.isNumericID {
                        ids.append(parsed.peerID)
                        if source == "none" { source = "title" }
                        continue
                    }

                    // For aliased/non-numeric/blank titles, prefer the canonical `({peerId})` in CM `_CmHeader`.
                    if let bodyID = peerIDFromAXBody(in: window) {
                        ids.append(bodyID)
                        if source == "none" { source = "ax_body" }
                        continue
                    }

                    if let parsed {
                        ids.append(parsed.peerID)
                        if source == "none" { source = "title" }
                    }
                }
            }
        }

        var cgWindowCount = 0
        if ids.isEmpty, !pids.isEmpty {
            let pidSet = Set(pids)
            if let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] {
                for info in list {
                    guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                          pidSet.contains(ownerPID) else { continue }
                    cgWindowCount += 1
                    guard let name = info[kCGWindowName as String] as? String else { continue }
                    recordTitle(name)
                    if let parsed = RustDeskWindowTitle.parse(name) {
                        ids.append(parsed.peerID)
                        if source == "none" { source = "cg_title" }
                    }
                }
            }
        }

        return RustDeskReadResult(
            peerIDs: ids,
            cmPIDCount: pids.count,
            axTrusted: trusted,
            axWindowCount: axWindowCount,
            axErrors: axErrors,
            cgWindowCount: cgWindowCount,
            observedTitles: observedTitles,
            source: source
        )
    }

    private static func axWindows(for application: AXUIElement) -> ([AXUIElement], Int32?) {
        var result: [AXUIElement] = []
        var firstError: Int32?

        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &raw)
        if status == .success, let list = raw as? [AXUIElement] {
            result = list
        } else if status != .success {
            firstError = status.rawValue
        }

        if result.isEmpty {
            for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                var winRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(application, attr as CFString, &winRef) == .success,
                   let winRef,
                   CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                    let window = unsafeDowncast(winRef, to: AXUIElement.self)
                    if !result.contains(where: { CFEqual($0, window) }) {
                        result.append(window)
                    }
                }
            }
        }
        return (result, firstError)
    }

    private static func peerIDFromAXBody(in window: AXUIElement) -> String? {
        let deadline = Date().addingTimeInterval(0.3)
        var visited = 0
        var seen: [AXUIElement] = []
        var texts: [String] = []

        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 12, visited < 300, Date() < deadline,
                  !seen.contains(where: { CFEqual($0, element) }) else { return }
            seen.append(element)
            visited += 1
            for key in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
                   let text = value as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { texts.append(trimmed) }
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    walk(child, depth: depth + 1)
                }
            }
        }

        walk(window, depth: 0)
        return RustDeskCMBody.peerID(in: texts)
    }
}
