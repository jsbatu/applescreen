import Foundation
import Network

/// Lightning USB (usbmuxd) üzerinden gelen bağlantılara sıfır internetle
/// düşük gecikmeli MJPEG akışı sunan yerel TCP/HTTP sunucusu.
final class LocalMJPEGServer {
    private final class ClientSession {
        let id = UUID()
        let connection: NWConnection
        var isStreaming = false
        var isSending = false

        init(connection: NWConnection) {
            self.connection = connection
        }
    }

    private let port: UInt16
    private let queue = DispatchQueue(label: "com.local.usbmirror.server", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [UUID: ClientSession] = [:]

    var onStatusChange: ((String, Int) -> Void)?

    init(port: UInt16 = 8080) {
        self.port = port
    }

    func start() {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.notifyStatus("USB :\(self.port) Hazır")
                case .failed(let error):
                    self.notifyStatus("Sunucu Hatası: \(error.localizedDescription)")
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn)
            }

            newListener.start(queue: queue)
            self.listener = newListener
        } catch {
            notifyStatus("Başlatılamadı: \(error.localizedDescription)")
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            for client in self.clients.values {
                client.connection.cancel()
            }
            self.clients.removeAll()
            self.notifyStatus("Durduruldu")
        }
    }

    func hasStreamingClients(completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            completion(self.clients.values.contains { $0.isStreaming })
        }
    }

    func broadcast(jpegData: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            let header = "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpegData.count)\r\n\r\n"
            guard let headerData = header.data(using: .ascii),
                  let trailerData = "\r\n".data(using: .ascii) else { return }

            var packet = Data(capacity: headerData.count + jpegData.count + trailerData.count)
            packet.append(headerData)
            packet.append(jpegData)
            packet.append(trailerData)

            for client in self.clients.values where client.isStreaming && !client.isSending {
                client.isSending = true
                client.connection.send(content: packet, completion: .contentProcessed { [weak self, weak client] error in
                    self?.queue.async {
                        guard let self, let client else { return }
                        if error != nil {
                            self.removeClient(client.id)
                        } else {
                            client.isSending = false
                        }
                    }
                })
            }
        }
    }

    private func handleNewConnection(_ connection: NWConnection) {
        let session = ClientSession(connection: connection)
        clients[session.id] = session

        connection.stateUpdateHandler = { [weak self, weak session] state in
            self?.queue.async {
                guard let self, let session else { return }
                switch state {
                case .failed, .cancelled:
                    self.removeClient(session.id)
                default:
                    break
                }
            }
        }

        connection.start(queue: queue)
        receiveHTTPRequest(for: session)
    }

    private func receiveHTTPRequest(for session: ClientSession) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak session] data, _, isComplete, error in
            self?.queue.async {
                guard let self, let session else { return }
                if error != nil || (isComplete && (data == nil || data?.isEmpty == true)) {
                    self.removeClient(session.id)
                    return
                }
                guard let data, let requestText = String(data: data, encoding: .utf8) else {
                    self.removeClient(session.id)
                    return
                }

                let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
                if firstLine.hasPrefix("OPTIONS ") {
                    let cors = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, OPTIONS\r\nConnection: close\r\n\r\n"
                    session.connection.send(content: cors.data(using: .ascii), completion: .contentProcessed { [weak self, weak session] _ in
                        if let id = session?.id {
                            self?.queue.async { self?.removeClient(id) }
                        }
                    })
                    return
                }

                if firstLine.hasPrefix("GET /stream") {
                    let responseHeader = [
                        "HTTP/1.1 200 OK",
                        "Content-Type: multipart/x-mixed-replace; boundary=frame",
                        "Cache-Control: no-store, no-cache, must-revalidate",
                        "Access-Control-Allow-Origin: *",
                        "Connection: close",
                        "",
                        ""
                    ].joined(separator: "\r\n")

                    session.isSending = true
                    session.connection.send(content: responseHeader.data(using: .ascii), completion: .contentProcessed { [weak self, weak session] err in
                        self?.queue.async {
                            guard let self, let session else { return }
                            if err != nil {
                                self.removeClient(session.id)
                            } else {
                                session.isStreaming = true
                                session.isSending = false
                                self.notifyStatus("PC Bağlı (:\(self.port))")
                            }
                        }
                    })
                } else {
                    let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    session.connection.send(content: notFound.data(using: .ascii), completion: .contentProcessed { [weak self, weak session] _ in
                        if let id = session?.id {
                            self?.queue.async { self?.removeClient(id) }
                        }
                    })
                }
            }
        }
    }

    private func removeClient(_ id: UUID) {
        if let removed = clients.removeValue(forKey: id) {
            removed.connection.cancel()
        }
        let streamingCount = clients.values.filter { $0.isStreaming }.count
        notifyStatus(streamingCount > 0 ? "PC Bağlı (:\(port))" : "USB :\(port) Hazır")
    }

    private func notifyStatus(_ text: String) {
        let count = clients.values.filter { $0.isStreaming }.count
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?(text, count)
        }
    }
}
