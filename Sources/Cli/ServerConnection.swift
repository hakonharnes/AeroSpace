import Common
import Darwin
import Foundation

/// The client side of the socket protocol, on a plain blocking unix socket. See NWConnectionEx.swift for the server side.
///
/// The CLI is a short-living process that does a single round trip. Network.framework (NWConnection) needs ~3ms to
/// load and to set up a connection, that's a third of the time of a query like `aerospace list-workspaces --focused`
struct ServerConnection {
    private let fd: Int32

    enum InitError: Error {
        case cantConnect(String)
        case customError(String)
    }

    struct IoError: Error, CustomStringConvertible {
        let description: String
        static var errno: IoError { IoError(description: unsafe String(cString: strerror(Darwin.errno))) }
    }

    static func connect(toSocket path: String = socketPath) -> Result<ServerConnection, InitError> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return .failure(.cantConnect(IoError.errno.description)) }
        let result = setUp(fd, path)
        if case .failure = result { close(fd) }
        return result
    }

    private static func setUp(_ fd: Int32, _ path: String) -> Result<ServerConnection, InitError> {
        // Report a server that went away as an error instead of dying from SIGPIPE
        var on: Int32 = 1
        if unsafe setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            return .failure(.cantConnect(IoError.errno.description))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        if pathBytes.count >= capacity { return .failure(.cantConnect("The socket path is too long: \(path)")) }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            unsafe buffer.copyBytes(from: pathBytes)
        }
        let result = withUnsafePointer(to: &addr) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                unsafe Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // An interrupted connect() keeps connecting in the background, wait for it to finish
        if result != 0 && errno == EINTR {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            while unsafe poll(&pfd, 1, -1) < 0 {
                if errno != EINTR { return .failure(.cantConnect(IoError.errno.description)) }
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            if unsafe getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) != 0 {
                return .failure(.cantConnect(IoError.errno.description))
            }
            if soError != 0 { return .failure(.cantConnect(unsafe String(cString: strerror(soError)))) }
        } else if result != 0 {
            return .failure(.cantConnect(IoError.errno.description))
        }

        let connection = ServerConnection(fd: fd)
        if let error = connection.write(bytes: withUnsafeBytes(of: SOCKET_PROTOCOL_VERSION) { unsafe Data($0) }) {
            return .failure(.cantConnect(error.description))
        }
        switch connection.readUInt32() {
            case .success(let serverVersion) where serverVersion != SOCKET_PROTOCOL_VERSION:
                let msg = """
                    Client SOCKET_PROTOCOL_VERSION: \(SOCKET_PROTOCOL_VERSION)
                    Server SOCKET_PROTOCOL_VERSION: \(serverVersion)

                    The client and server versions are incompatible. (Potential fix: restart AeroSpace)
                    """
                return .failure(.customError(msg))
            case .success: return .success(connection)
            case .failure(let error): return .failure(.cantConnect(error.description))
        }
    }

    /// Writes the length of the message followed by the message
    func write(_ msg: some Encodable) -> IoError? {
        let payload = Result { try JSONEncoder().encode(msg) }.getOrDie()
        var data = withUnsafeBytes(of: UInt32(payload.count)) { unsafe Data($0) }
        data.append(payload)
        return write(bytes: data)
    }

    /// Reads a message that is prefixed by its length
    func read() -> Result<Data, IoError> {
        readUInt32().flatMap { read(bytes: Int($0)) }
    }

    private func readUInt32() -> Result<UInt32, IoError> {
        read(bytes: MemoryLayout<UInt32>.size).map { data in
            unsafe data.withUnsafeBytes { unsafe $0.loadUnaligned(as: UInt32.self) }
        }
    }

    private func write(bytes data: Data) -> IoError? {
        unsafe data.withUnsafeBytes { buffer -> IoError? in
            var written = 0
            while written < buffer.count {
                let n = unsafe Darwin.write(fd, buffer.baseAddress! + written, buffer.count - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return .errno }
                written += n
            }
            return nil
        }
    }

    private func read(bytes size: Int) -> Result<Data, IoError> {
        var data = Data(count: size)
        let error = unsafe data.withUnsafeMutableBytes { buffer -> IoError? in
            var received = 0
            while received < size {
                let n = unsafe Darwin.read(fd, buffer.baseAddress! + received, size - received)
                if n < 0 && errno == EINTR { continue }
                if n < 0 { return .errno }
                if n == 0 { return IoError(description: "The server closed the connection") }
                received += n
            }
            return nil
        }
        return error.map(Result.failure) ?? .success(data)
    }
}
