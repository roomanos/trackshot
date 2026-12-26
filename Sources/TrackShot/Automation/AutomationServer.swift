import Foundation

extension Notification.Name {
    /// Posted with the project's id after a tool rewrote its edit.
    static let trackShotProjectChanged = Notification.Name("trackShotProjectChanged")
}

/// Listens on a private Unix socket for tool calls from `MCPBridge`. One JSON
/// line in, one JSON line out, one connection per call.
///
/// Off unless the user turns it on in Settings. The socket is readable by this
/// user only; nothing is reachable over the network.
final class AutomationServer {
    static let shared = AutomationServer()
    static let enabledKey = "mcpEnabled"

    static var socketPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackShot/mcp.sock").path
    }

    private var listener: Int32 = -1
    private var source: DispatchSourceRead?

    func applyPreference() {
        if UserDefaults.standard.bool(forKey: Self.enabledKey) { start() } else { stop() }
    }

    private func start() {
        guard listener < 0 else { return }
        let path = Self.socketPath
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        unlink(path)
        guard let fd = UnixSocket.make() else { return }
        let bound = UnixSocket.withAddress(path) { bind(fd, $0, $1) == 0 }
        guard bound, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            Diagnostics.log("automation — could not open the socket (errno \(errno))")
            close(fd)
            return
        }
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            UnixSocket.configure(client)
            Self.serve(client)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        Diagnostics.log("automation — listening for AI assistants")
    }

    private func stop() {
        guard listener >= 0 else { return }
        source?.cancel()
        source = nil
        listener = -1
        unlink(Self.socketPath)
        Task { @MainActor in AutomationController.shared.shutDown() }
    }

    private static func serve(_ client: Int32) {
        DispatchQueue.global(qos: .userInitiated).async {
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid(),
                  let line = UnixSocket.readLine(client),
                  let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let tool = request["tool"] as? String else { close(client); return }
            let arguments = request["arguments"] as? [String: Any] ?? [:]
            Task { @MainActor in
                let result = await AutomationController.shared.call(tool, arguments)
                let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
                DispatchQueue.global(qos: .userInitiated).async {
                    UnixSocket.write(client, data + Data("\n".utf8))
                    close(client)
                }
            }
        }
    }
}

enum UnixSocket {
    static func make() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        configure(fd)
        return fd
    }

    static func configure(_ fd: Int32) {
        var on: Int32 = 1   // a peer that went away is an error, not a SIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func readLine(_ fd: Int32) -> Data? {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count < 64_000_000 {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return data.isEmpty ? nil : data }
            if let end = chunk[..<n].firstIndex(of: 10) {
                data.append(contentsOf: chunk[..<end])
                return data
            }
            data.append(contentsOf: chunk[..<n])
        }
        return nil
    }

    @discardableResult
    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }
}
