import Foundation
import Network

struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]  // keys lowercased
    let body: Data
}

struct HTTPResponse: Sendable {
    var status: Int
    var body: Data

    static func json(_ status: Int, _ object: [String: String]) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONEncoder().encode(object)) ?? Data())
    }
}

/// Minimal HTTP/1.1 server bound to the loopback interface. One request per connection.
final class LocalServer: @unchecked Sendable {
    typealias Handler = @MainActor (HTTPRequest) -> HTTPResponse

    private let listener: NWListener
    private let queue = DispatchQueue(label: "cvstudio.recorder.server")
    private let handler: Handler
    private static let maxRequestSize = 1_000_000

    init(port: UInt16, handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        self.handler = handler

        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                NSLog("CV Studio Recorder: HTTP server failed on port \(port): \(error)")
            }
        }
        listener.start(queue: queue)
    }

    deinit { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }

            switch Self.parse(buffer) {
            case .complete(let request):
                self.dispatch(request, on: connection)
            case .incomplete where !isComplete && error == nil && buffer.count < Self.maxRequestSize:
                self.receive(on: connection, buffer: buffer)
            case .incomplete, .invalid:
                self.send(.json(400, ["error": "bad request"]), on: connection)
            }
        }
    }

    private func dispatch(_ request: HTTPRequest, on connection: NWConnection) {
        if request.method == "OPTIONS" {  // CORS preflight
            send(HTTPResponse(status: 204, body: Data()), on: connection)
            return
        }
        let handler = self.handler
        Task { @MainActor in
            let response = handler(request)
            self.send(response, on: connection)
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: response.status).capitalized
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        head += "Access-Control-Allow-Headers: *\r\n"
        head += "Access-Control-Allow-Private-Network: true\r\n"
        head += "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + response.body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Parsing

    private enum ParseResult {
        case complete(HTTPRequest), incomplete, invalid
    }

    private static func parse(_ data: Data) -> ParseResult {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[data.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .invalid }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length < maxRequestSize else { return .invalid }
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= length else { return .incomplete }

        let target = String(requestLine[1])
        let path = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        return .complete(HTTPRequest(
            method: String(requestLine[0]).uppercased(),
            path: path,
            headers: headers,
            body: Data(data[bodyStart..<(bodyStart + length)])
        ))
    }
}
