import Foundation

struct Action: Codable, Equatable {
    var verb: String
    var text: String?
    var id: Int?
    var x: Int?, y: Int?, x2: Int?, y2: Int?
    var times: Int?
    var labels: [Label]?
}

/// A short text for the screen, beside a control or a pixel.
struct Label: Codable, Equatable {
    var text: String
    var id: Int?
    var x: Int?, y: Int?
    /// "good" or "warn", for the color of its first line.
    var kind: String?
}

struct PlanRequest: Encodable {
    var id = 0
    let goal: String
    /// Finished goals of this session with their results, oldest first.
    let earlier: [String]
    let steps: [String]
    let app: String, bundle: String, window: String, focus: String, selected: String
    let controls: [String]
    let image: String
    /// The part to read, enlarged. Models shrink a whole screen too much for small print.
    var detail = ""
    let width: Int, height: Int
    /// Take the time to read and think.
    let closely: Bool
}

struct Plan: Equatable {
    let note: String
    let action: Action
    var usage: Usage?
}

struct Failure: Error, Equatable {
    let code: String
    init(_ code: String) { self.code = code }
}

/// Owns the Python child that holds the API key and talks to DeepSeek.
/// It stays alive between steps so the interpreter and the TLS connection are reused.
@MainActor
final class Planner {
    private struct Link {
        let child: Process
        let socket: URLSessionWebSocketTask

        func close() {
            socket.cancel(with: .goingAway, reason: nil)
            if child.isRunning { child.terminate() }
        }
    }

    private struct Hello: Decodable { let port: Int, nonce: String }
    private struct Ready: Decodable { let type: String, `protocol`: String, endpoint: String, model: String }
    private struct Reply: Decodable { let type: String, id: Int, code: String?, note: String?, action: Action?, metrics: Usage? }

    private let root: URL
    private let offline: Bool
    private var link: Task<Link, Error>?
    private var sequence = 0
    private var reading: URLSessionWebSocketTask?
    /// Only the newest request matters. The child cancels an older one by itself.
    private var waiting: (id: Int, reply: CheckedContinuation<Reply, Error>)?

    init(root: URL, offline: Bool) {
        self.root = root
        self.offline = offline
    }

    func warm() {
        guard link == nil else { return }
        link = Task { [root, offline] in try await Self.connect(root: root, offline: offline) }
    }

    /// Closing the socket cancels the request in flight and ends the child.
    func close() {
        settle(.failure(Failure("connection")))
        reading = nil
        guard let old = link else { return }
        link = nil
        old.cancel()
        Task { if let open = try? await old.value { open.close() } }
    }

    /// The warmed child, or one fresh attempt if it failed to start or has died since.
    private func connected() async throws -> URLSessionWebSocketTask {
        if let open = try? await link?.value, open.child.isRunning { return open.socket }
        // Stopping closes the link, which must not start a new child.
        try Task.checkCancellation()
        close()
        warm()
        guard let link else { throw Failure("launch") }
        do { return try await link.value.socket } catch {
            if self.link == link { close() }
            throw error
        }
    }

    func plan(_ request: PlanRequest) async throws -> Plan {
        let socket = try await connected()
        read(from: socket)
        sequence += 1
        var request = request
        request.id = sequence
        let id = request.id, text = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        settle(.failure(CancellationError()))
        // A little longer than the child's own limits.
        let limit = Duration.seconds(request.closely ? 65 : 20)
        let timeout = Task { try await Task.sleep(for: limit); if waiting?.id == id { close() } }
        defer { timeout.cancel() }

        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Reply, Error>) in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                waiting = (id, continuation)
                Task {
                    do { try await socket.send(.string(text)) } catch { if waiting?.id == id { close() } }
                }
            }
        } onCancel: {
            Task { @MainActor in if self.waiting?.id == id { self.settle(.failure(CancellationError())) } }
        }
        if reply.type == "plan", let action = reply.action { return Plan(note: reply.note ?? "", action: action, usage: reply.metrics) }
        throw Failure(reply.code ?? "protocol")
    }

    /// One reader per connection. Replies to replaced requests may still arrive, and are dropped here.
    private func read(from socket: URLSessionWebSocketTask) {
        guard reading !== socket else { return }
        reading = socket
        Task {
            while reading === socket {
                do {
                    let reply: Reply = try await Self.receive(socket)
                    if reply.id == waiting?.id { settle(.success(reply)) }
                } catch { if reading === socket { close() } }
            }
        }
    }

    private func settle(_ result: Result<Reply, Error>) {
        let reply = waiting?.reply
        waiting = nil
        reply?.resume(with: result)
    }

    private static func receive<T: Decodable>(_ socket: URLSessionWebSocketTask) async throws -> T {
        guard case .string(let text) = try await socket.receive() else { throw Failure("protocol") }
        do { return try JSONDecoder().decode(T.self, from: Data(text.utf8)) } catch { throw Failure("protocol") }
    }

    private static func connect(root: URL, offline: Bool) async throws -> Link {
        let child = Process(), pipe = Pipe()
        child.currentDirectoryURL = root
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "PYTHONNOUSERSITE": "1",
                             "PYTHONPATH": root.appendingPathComponent("src").path]
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        child.arguments = ["--noprofile", "--norc", "-c", """
        set -eu
        if [[ "$1" != --mock ]]; then
          file="$HOME/Library/Application Support/Cielibredive/credentials.env"
          [[ -f "$file" && ! -L "$file" && -O "$file" && "$(stat -f %Lp "$file")" == 600 ]] || exit 24
          source "$file"
          [[ -n "${CIELIBREDIVE_DEEPSEEK_API_KEY:-}" ]] || exit 24
          export CIELIBREDIVE_DEEPSEEK_API_KEY
        fi
        exec .venv/bin/python -B -m cielibredive.planner "$1"
        """, "cielibredive", offline ? "--mock" : "--live"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { throw Failure("launch") }

        let timeout = Task { try await Task.sleep(for: .seconds(15)); child.terminate() }
        defer { timeout.cancel() }
        do {
            return try await withTaskCancellationHandler {
                var lines = pipe.fileHandleForReading.bytes.lines.makeAsyncIterator()
                guard let line = try await lines.next() else {
                    child.waitUntilExit()
                    throw Failure(child.terminationStatus == 24 ? "credential" : "launch")
                }
                let hello = try JSONDecoder().decode(Hello.self, from: Data(line.utf8))
                guard let url = URL(string: "ws://127.0.0.1:\(hello.port)") else { throw Failure("launch") }
                let configuration = URLSessionConfiguration.ephemeral
                configuration.connectionProxyDictionary = [:]
                // The connection is idle while the user is not asking for anything.
                configuration.timeoutIntervalForRequest = 7 * 86400
                let session = URLSession(configuration: configuration)
                let socket = session.webSocketTask(with: url)
                session.finishTasksAndInvalidate()
                socket.resume()
                try await socket.send(.string(#"{"nonce":"\#(hello.nonce)"}"#))
                let ready: Ready = try await receive(socket)
                guard ready.type == "ready", ready.protocol == "cielibredive/8", ready.model == "deepseek-flash",
                      ready.endpoint == "https://api.deepseek.com/chat/completions" else { throw Failure("protocol") }
                try Task.checkCancellation()
                return Link(child: child, socket: socket)
            } onCancel: { child.terminate() }
        } catch {
            if child.isRunning { child.terminate() }
            throw error as? Failure ?? Failure("launch")
        }
    }
}
