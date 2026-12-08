// AAIdentityFile.swift — bounded read of the Android Auto head-unit identity file (PKCS#12).
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// The file's default location is inside the repository (`AppDelegate.aaP12Path`). When that is under
// a TCC-protected folder (Documents, Desktop, Downloads) and the running binary has no recorded
// consent — an ad-hoc signed build is identified by its cdhash, so a rebuilt app is a new identity —
// the read blocks until the consent prompt is answered. Observed 2026-12-07: tccd logged
// `Handling access request to kTCCServiceSystemPolicyDocumentsFolder … Auth Right: Unknown` and
// `Delaying prompt` at the instant of the read; the session thread never reached VERSION_REQUEST
// and the box closed the stream after 10 s.
//
// This loader runs ONE read per path on its own thread, waits a bounded time, and keeps the bytes
// once a read completes, so a session start either has the identity or fails with a logged reason.

import Foundation

final class AAIdentityFile: @unchecked Sendable {
    static let shared = AAIdentityFile()

    /// How long a session start waits for the read.
    static let defaultTimeout: TimeInterval = 2

    /// `~/Library/Application Support/Carlink/headunit.p12`: not under a TCC-protected folder.
    static func applicationSupportPath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/Carlink/headunit.p12")
    }

    /// Where the identity file is read from, in order:
    ///   1. `AA_P12` (non-empty) — used as given;
    ///   2. the Application Support copy, when it exists;
    ///   3. `<checkoutRoot>/host/aa-headunit/certs/headunit.p12` (`OCBM_ROOT`, else the source tree).
    static func resolvePath(env: [String: String], home: String = NSHomeDirectory(), checkoutRoot: String,
                            exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        if let p = env["AA_P12"], !p.isEmpty { return (p as NSString).expandingTildeInPath }
        let support = applicationSupportPath(home: home)
        if exists(support) { return support }
        return (checkoutRoot as NSString).appendingPathComponent("host/aa-headunit/certs/headunit.p12")
    }

    /// Whether macOS privacy consent (TCC) gates reads of `path`.
    static func isUnderProtectedFolder(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        ["Documents", "Desktop", "Downloads"].contains { path.hasPrefix((home as NSString).appendingPathComponent($0) + "/") }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The read has not returned within the timeout; it is still running.
        case timedOut(path: String, waited: TimeInterval)
        case unreadable(path: String, reason: String)

        var description: String {
            switch self {
            case let .timedOut(path, waited):
                return "read of \(path) has not returned after \(String(format: "%.1f", waited)) s — "
                    + "macOS privacy consent (TCC) for the Documents/Desktop/Downloads folder is pending for this build "
                    + "(System Settings > Privacy & Security > Files and Folders > carlink_macOS); "
                    + "copy the file to \(AAIdentityFile.applicationSupportPath()) or set AA_P12"
            case let .unreadable(path, reason):
                return "cannot read \(path): \(reason)"
            }
        }
    }

    typealias Reader = @Sendable (String) throws -> Data

    private let cond = NSCondition()
    private var cache: [String: Data] = [:]
    private var errors: [String: String] = [:]
    private var inFlight: Set<String> = []
    private let reader: Reader

    init(reader: @escaping Reader = { try Data(contentsOf: URL(fileURLWithPath: $0)) }) {
        self.reader = reader
    }

    /// True while a read of `path` is outstanding.
    func isReading(_ path: String) -> Bool { cond.lock(); defer { cond.unlock() }; return inFlight.contains(path) }

    /// Start reading `path` without waiting (app launch).
    func preload(_ path: String) {
        cond.lock(); startLocked(path); cond.unlock()
    }

    /// The file's bytes: at once when a read already completed, else after at most `timeout`.
    /// A failed read is retried by the next call; a blocked read is not started twice.
    func load(_ path: String, timeout: TimeInterval = AAIdentityFile.defaultTimeout) -> Result<Data, Failure> {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        if let d = cache[path] { return .success(d) }
        errors[path] = nil
        startLocked(path)
        while cache[path] == nil, errors[path] == nil {
            if !cond.wait(until: deadline) { break }
        }
        if let d = cache[path] { return .success(d) }
        if let e = errors[path] { errors[path] = nil; return .failure(.unreadable(path: path, reason: e)) }
        return .failure(.timedOut(path: path, waited: timeout))
    }

    private func startLocked(_ path: String) {
        guard cache[path] == nil, !inFlight.contains(path) else { return }
        inFlight.insert(path)
        let read = reader
        let t = Thread { [self] in
            let result: Result<Data, Error>
            do { result = .success(try read(path)) } catch { result = .failure(error) }
            cond.lock()
            inFlight.remove(path)
            switch result {
            case let .success(d): cache[path] = d; errors[path] = nil
            case let .failure(e): errors[path] = e.localizedDescription
            }
            cond.broadcast()
            cond.unlock()
        }
        t.name = "carlink.aa.identity-read"
        t.start()
    }
}
