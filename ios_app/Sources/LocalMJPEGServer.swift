import Darwin
import Foundation

/// Lightning USB (usbmuxd) üzerinden gelen IPv4 127.0.0.1:8080 bağlantılarına
/// 0 internet ortamında bile kesin olarak yanıt veren POSIX BSD TCP/MJPEG sunucusu.
final class LocalMJPEGServer {
    private final class ClientSession {
        let id = UUID()
        let fd: Int32
        var isStreaming = false
        var isSending = false

        init(fd: Int32) {
            self.fd = fd
        }
    }

    private let port: UInt16
    private let stateQueue = DispatchQueue(label: "com.local.usbmirror.server.state", qos: .userInteractive)
    private let acceptQueue = DispatchQueue(label: "com.local.usbmirror.server.accept", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var isRunning = false
    private var clients: [UUID: ClientSession] = [:]

    var onStatusChange: ((String, Int) -> Void)?

    init(port: UInt16 = 8080) {
        self.port = port
    }

    func start() {
        stateQueue.async { [weak self] in
            self?.startListening()
        }
    }

    func stop() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = false
            if self.listenFD >= 0 {
                Darwin.close(self.listenFD)
                self.listenFD = -1
            }
            for client in self.clients.values {
                Darwin.close(client.fd)
            }
            self.clients.removeAll()
            self.notifyStatus("Durduruldu")
        }
    }

    func broadcast(jpegData: Data) {
        stateQueue.async { [weak self] in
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
                let fd = client.fd
                let clientId = client.id
                DispatchQueue.global(qos: .userInteractive).async { [weak self, weak client] in
                    let ok = Self.sendAll(fd: fd, data: packet)
                    self?.stateQueue.async {
                        guard let self else { return }
                        if !ok {
                            self.removeClient(clientId)
                        } else {
                            client?.isSending = false
                        }
                    }
                }
            }
        }
    }

    private func startListening() {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            notifyStatus("Socket Hatası: \(errno)")
            return
        }

        var yes: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            notifyStatus("Bind Hatası: \(err)")
            return
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            notifyStatus("Listen Hatası: \(err)")
            return
        }

        listenFD = fd
        isRunning = true
        notifyStatus("USB :\(port) Hazır")

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &addrLen)
                }
            }

            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            var noSigPipe: Int32 = 1
            Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let session = ClientSession(fd: clientFD)
            stateQueue.async { [weak self] in
                guard let self, self.isRunning else {
                    Darwin.close(clientFD)
                    return
                }
                self.clients[session.id] = session
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleHTTPHandshake(session: session)
                }
            }
        }
    }

    private func handleHTTPHandshake(session: ClientSession) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = Darwin.recv(session.fd, &buffer, buffer.count, 0)
        guard bytesRead > 0 else {
            stateQueue.async { [weak self] in self?.removeClient(session.id) }
            return
        }

        let requestText = String(bytes: buffer[0..<bytesRead], encoding: .utf8) ?? ""
        let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""

        if firstLine.hasPrefix("OPTIONS ") {
            let cors = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, OPTIONS\r\nConnection: close\r\n\r\n"
            if let data = cors.data(using: .ascii) {
                _ = Self.sendAll(fd: session.fd, data: data)
            }
            stateQueue.async { [weak self] in self?.removeClient(session.id) }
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

            guard let headerData = responseHeader.data(using: .ascii),
                  Self.sendAll(fd: session.fd, data: headerData) else {
                stateQueue.async { [weak self] in self?.removeClient(session.id) }
                return
            }

            stateQueue.async { [weak self] in
                guard let self else { return }
                session.isStreaming = true
                session.isSending = false
                self.notifyStatus("PC Bağlı (:\(self.port))")
            }
        } else {
            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            if let data = notFound.data(using: .ascii) {
                _ = Self.sendAll(fd: session.fd, data: data)
            }
            stateQueue.async { [weak self] in self?.removeClient(session.id) }
        }
    }

    private func removeClient(_ id: UUID) {
        if let removed = clients.removeValue(forKey: id) {
            Darwin.close(removed.fd)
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

    private static func sendAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let basePtr = rawBuf.baseAddress else { return true }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.send(fd, basePtr.advanced(by: totalSent), data.count - totalSent, 0)
                if sent <= 0 {
                    if sent < 0 && errno == EINTR { continue }
                    return false
                }
                totalSent += sent
            }
            return true
        }
    }
}
