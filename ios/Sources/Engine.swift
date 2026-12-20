import Foundation

/// Runs the embedded Python download engine (ytgrab_ios.py) on background threads.
final class Engine: @unchecked Sendable {
    static let shared = Engine()

    /// Receives every event Python emits (progress, log). Called on a background thread.
    var onEvent: (([String: Any]) -> Void)?

    private let startLock = NSLock()
    private var started = false
    private(set) var startError: String?
    private(set) var versions: [String: Any] = [:]

    private init() {}

    static var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("engine")
    }

    /// Starts Python once. Safe to call from any thread; returns the start error, if any.
    @discardableResult
    func start() -> String? {
        startLock.lock(); defer { startLock.unlock() }
        if started { return startError }
        started = true
        let res = Bundle.main.resourcePath!
        let home = res + "/python"
        let paths = [res + "/app", res + "/app_packages"].joined(separator: ":")
        let emitter: ytg_emit_fn = { cstr in
            guard let cstr, let data = String(cString: cstr).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            Engine.shared.onEvent?(obj)
        }
        if let err = ytg_py_start(home, paths, emitter) {
            startError = String(cString: err)
            ytg_free(err)
            return startError
        }
        let setup = callSync("setup", ["cache_dir": Engine.cacheDir.path])
        if setup["ok"] as? Bool != true {
            startError = setup["error"] as? String ?? "The download engine did not start"
        }
        versions = setup
        return startError
    }

    /// Blocking call into Python. Use from a background thread.
    func callSync(_ function: String, _ args: [String: Any]) -> [String: Any] {
        let data = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
        guard let out = ytg_py_call(function, json) else { return ["ok": false, "error": "No answer"] }
        defer { ytg_free(out) }
        let text = String(cString: out)
        if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { return obj }
        return ["ok": false, "error": text]
    }

    /// Async wrapper: starts the engine if needed, then calls Python off the main thread.
    func call(_ function: String, _ args: [String: Any]) async -> [String: Any] {
        await withCheckedContinuation { cont in
            Thread.detachNewThread {
                if let err = self.start() {
                    cont.resume(returning: ["ok": false, "error": "The download engine did not start: \(err)"])
                    return
                }
                cont.resume(returning: self.callSync(function, args))
            }
        }
    }

    func setCancelled(_ value: Bool) { ytg_set_cancelled(value ? 1 : 0) }
}
