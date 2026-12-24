import Foundation

final class CaptionHTTPServer {
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.local.JitendexHoverLookup.http", qos: .utility)
    private var listenFD: Int32 = -1
    private var isRunning = false
    private var idleTimer: Timer?
    private var lastPollDate: Date = .distantPast

    var onStartRequested: (() -> Void)?
    var onStopRequested: (() -> Void)?
    var isAllowedToCapture: (() -> Bool)?
    var stateProvider: (() -> (text: String, status: String, active: Bool))?

    init(port: UInt16 = 8767) {
        self.port = port
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        queue.async { [weak self] in
            self?.runAcceptLoop()
        }

        DispatchQueue.main.async { [weak self] in
            self?.idleTimer?.invalidate()
            self?.idleTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let elapsed = Date().timeIntervalSince(self.lastPollDate)
                if elapsed > 10.0, let active = self.stateProvider?().active, active {
                    self.onStopRequested?()
                }
            }
        }
    }

    func stop() {
        isRunning = false
        idleTimer?.invalidate()
        idleTimer = nil
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
    }

    private func runAcceptLoop() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 8) == 0 else {
            close(fd)
            return
        }
        listenFD = fd

        while isRunning {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = accept(fd, &clientAddr, &clientLen)
            if clientFD < 0 {
                if !isRunning { break }
                continue
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(fd, &buf, buf.count - 1, 0)
        guard n > 0 else { return }
        let req = String(decoding: buf[0..<n], as: UTF8.self)
        let firstLine = req.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"

        if method == "OPTIONS" {
            sendResponse(fd, status: "204 No Content", body: "")
            return
        }

        if path.hasPrefix("/stop") {
            DispatchQueue.main.sync {
                self.onStopRequested?()
            }
            sendJSON(fd, ["ok": true, "active": false])
            return
        }

        if path.hasPrefix("/start") {
            var allowed = false
            DispatchQueue.main.sync {
                allowed = self.isAllowedToCapture?() ?? true
                if allowed {
                    self.lastPollDate = Date()
                    self.onStartRequested?()
                } else {
                    self.onStopRequested?()
                }
            }
            sendJSON(fd, ["ok": true, "active": allowed])
            return
        }

        if path.hasPrefix("/caption") {
            var state: (text: String, status: String, active: Bool) = ("", "Paused (Safari not active)", false)
            DispatchQueue.main.sync {
                let allowed = self.isAllowedToCapture?() ?? true
                if allowed {
                    self.lastPollDate = Date()
                    self.onStartRequested?()
                    if let s = self.stateProvider?() {
                        state = s
                    }
                } else {
                    self.onStopRequested?()
                }
            }
            sendJSON(fd, [
                "ok": true,
                "active": state.active,
                "text": state.text,
                "status": state.status
            ])
            return
        }

        sendResponse(fd, status: "404 Not Found", body: "{\"ok\":false}")
    }

    private func sendJSON(_ fd: Int32, _ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            sendResponse(fd, status: "500 Internal Server Error", body: "{\"ok\":false}")
            return
        }
        sendResponse(fd, status: "200 OK", body: str)
    }

    private func sendResponse(_ fd: Int32, status: String, body: String) {
        let bodyBytes = Array(body.utf8)
        let header = "HTTP/1.1 \(status)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(bodyBytes.count)\r\n" +
            "Access-Control-Allow-Origin: *\r\n" +
            "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n" +
            "Connection: close\r\n\r\n"
        let headerBytes = Array(header.utf8)
        let full = headerBytes + bodyBytes
        full.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = send(fd, base, full.count, 0)
        }
    }
}
