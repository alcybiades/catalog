import Foundation
import Network

// The stand-in server on a real port of this Mac, for trying the app's
// Catalog Cloud window without the server: `sync-stand-in <port>`.
// Sign in as anyone with CATALOG_CLOUD_TEST_USER. Everything is in memory.

let port = CommandLine.arguments.dropFirst().first.flatMap(UInt16.init) ?? 8791
let cloud = StandInCloud()
cloud.base = "http://127.0.0.1:\(port)"
let queue = DispatchQueue(label: "stand-in")
/// `STAND_IN_DELAY` seconds before each answer, to see loading states.
let delay = Double(ProcessInfo.processInfo.environment["STAND_IN_DELAY"] ?? "") ?? 0

func serve(_ connection: NWConnection, _ received: Data = Data()) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, ended, error in
        let all = received + (data ?? Data())
        guard error == nil, !(ended && data == nil) else { connection.cancel(); return }
        guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { serve(connection, all); return }
        let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let headers = Dictionary(head.dropFirst().compactMap { line -> (String, String)? in
            line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        }, uniquingKeysWith: { $1 })
        let body = all[end.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "0")! else { serve(connection, all); return }
        let line = head[0].split(separator: " ")
        let url = URL(string: cloud.base + line[1])!
        if url.path == "/v1/events" { stream(connection); return }
        let answer = cloud.handle(String(line[0]), url, token: headers["authorization"].map { String($0.dropFirst(7)) }, body: Data(body))
        queue.asyncAfter(deadline: .now() + delay) {
            guard let (status, data) = answer else { connection.cancel(); return }
            let reply = Data("HTTP/1.1 \(status) Status\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

func stream(_ connection: NWConnection) {
    connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n".utf8), completion: .idempotent)
    var sent: [UUID: Int64] = [:]
    func tick() {
        for (id, number) in cloud.numbers where sent[id] != number {
            sent[id] = number
            connection.send(content: Data("event: change\ndata: {\"workspaceId\": \"\(id.uuidString.lowercased())\", \"latestChange\": \(number)}\n\n".utf8),
                            completion: .contentProcessed { if $0 != nil { connection.cancel() } })
        }
        if case .cancelled = connection.state { return }
        queue.asyncAfter(deadline: .now() + 0.2, execute: tick)
    }
    tick()
}

let parameters = NWParameters.tcp
parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
parameters.allowLocalEndpointReuse = true
let listener = try NWListener(using: parameters)
listener.newConnectionHandler = { $0.start(queue: queue); serve($0) }
listener.start(queue: queue)
print("stand-in on \(cloud.base)")
RunLoop.main.run()
