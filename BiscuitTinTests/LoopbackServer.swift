import Foundation
import Network

/// A real HTTP server on this machine, for behaviour a `URLProtocol` stub bypasses: cookies and
/// redirects are handled inside `URLSession`. One response per connection.
final class LoopbackServer: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        /// Names in lower case.
        let headers: [String: String]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback")
    private let respond: (Request) -> String
    private var received: [Request] = []

    /// `respond` returns a whole HTTP response.
    init(respond: @escaping (Request) -> String) throws {
        self.respond = respond
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    var requests: [Request] { queue.sync { received } }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, buffer: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stop() { listener.cancel() }

    static func response(_ status: String, headers: [String] = [], body: String = "{}") -> String {
        (["HTTP/1.1 \(status)", "Content-Type: application/json", "Content-Length: \(body.utf8.count)",
          "Connection: close"] + headers + ["", body]).joined(separator: "\r\n")
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil { connection.cancel() } else { self.read(connection, buffer: buffer) }
                return
            }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
            }
            // Closing with part of the body unread would reset the connection.
            let length = headers["content-length"].flatMap(Int.init) ?? 0
            guard buffer.count >= end.upperBound + length || done || error != nil else {
                self.read(connection, buffer: buffer)
                return
            }
            let words = lines[0].split(separator: " ")
            guard words.count >= 2 else { return connection.cancel() }
            let request = Request(method: String(words[0]), path: String(words[1]), headers: headers)
            self.received.append(request)
            connection.send(content: Data(self.respond(request).utf8), contentContext: .finalMessage,
                            isComplete: true, completion: .contentProcessed { _ in
                self.queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
            })
        }
    }
}
