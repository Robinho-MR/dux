// The DuckDB shell inside the app (tools/shell of DuckDB, duckdb_v2_shell.h) on a pseudo-terminal this process owns:
// the terminal view reads and writes the primary side, the shell runs on the replica side on a connection of the
// engine. Internal; the contract is Contract/Shell.swift.
internal import CDuckDB
import CPty
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class LocalShell: ShellTerminal, @unchecked Sendable {
    private let primary: Int32
    private let replica: Int32
    private let writeQueue = DispatchQueue(label: "org.duckdb.DuckDB.shell.write")
    private let lock = NSLock()
    /// Under the lock; nil once the shell is destroyed.
    private var shell: duckdb_v2_shell_handle?
    private var closed = false
    private let onOutput: @Sendable ([UInt8]) -> Void
    private let onEnd: @Sendable (ShellEnd) -> Void
    private let readerDone = DispatchSemaphore(value: 0)

    init(size: ShellTerminalSize, environment: [String: String],
         onOutput: @escaping @Sendable ([UInt8]) -> Void, onEnd: @escaping @Sendable (ShellEnd) -> Void) throws {
        func clamp(_ value: Int) -> UInt16 { UInt16(max(0, min(value, Int(UInt16.max)))) }
        var primary: Int32 = -1, replica: Int32 = -1
        let code = duckdb_pty_open(clamp(size.columns), clamp(size.rows), clamp(size.pixelWidth), clamp(size.pixelHeight), &primary, &replica)
        guard code == 0 else { throw EngineError.failed("A terminal could not be opened: " + String(cString: strerror(code))) }
        self.primary = primary
        self.replica = replica
        self.onOutput = onOutput
        self.onEnd = onEnd
        // The shell reads these from the process's environment.
        for (name, value) in environment { setenv(name, value, 1) }
    }

    /// Creates the shell on `connection` and runs it on the calling thread until it ends. The output is read on
    /// a thread of its own; `onEnd` comes after the last of it.
    func run(on connection: duckdb_connection) {
        var error: duckdb_v2_error_info_handle?
        var handle: duckdb_v2_shell_handle?
        let created = duckdb_v2_shell_create_on_v1_connection(connection, replica, replica, &handle, &error)
        var end = ShellEnd(code: -1, message: nil)
        if created == DUCKDB_V2_ERROR_NONE {
            lock.withLock { shell = handle }
            startReader()
            var exitCode: Int32 = 0
            if duckdb_v2_shell_run(handle, &exitCode, &error) == DUCKDB_V2_ERROR_NONE { end.code = exitCode } else { end.message = LocalShell.message(&error) }
            lock.withLock { shell = nil }
            var destroying = handle
            _ = duckdb_v2_shell_destroy(&destroying)
        } else {
            end.message = LocalShell.message(&error)
            startReader()
        }
        // The replica closes: the reader reads what is left, then sees the end.
        lock.withLock { closed = true }
        Foundation.close(replica)
        readerDone.wait()
        Foundation.close(primary)
        onEnd(end)
    }

    /// The shell could not run at all: the terminal ends with `message`.
    func fail(_ message: String) {
        startReader()
        lock.withLock { closed = true }
        Foundation.close(replica)
        readerDone.wait()
        Foundation.close(primary)
        onEnd(ShellEnd(code: -1, message: message))
    }

    private static func message(_ error: inout duckdb_v2_error_info_handle?) -> String? {
        guard error != nil else { return nil }
        defer { _ = duckdb_v2_error_info_destroy(&error) }
        var text: UnsafePointer<CChar>?
        var length: idx_t = 0
        guard duckdb_v2_error_info_get_text(error, &text, &length) == DUCKDB_V2_ERROR_NONE, let text else { return "The shell failed." }
        return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self), count: Int(length)), as: UTF8.self)
    }

    private func startReader() {
        let primary = primary, onOutput = onOutput, done = readerDone
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 16384)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(primary, $0.baseAddress, $0.count) }
                if count > 0 { onOutput(Array(buffer[0..<count])); continue }
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                break // EOF, or EIO: the replica is closed
            }
            done.signal()
        }
        thread.name = "org.duckdb.DuckDB.shell.read"
        thread.start()
    }

    // MARK: ShellTerminal

    func write(_ bytes: [UInt8]) {
        if bytes.contains(0x03) { interrupt() }
        let primary = primary
        writeQueue.async { [self] in
            var offset = 0
            while offset < bytes.count {
                if lock.withLock({ closed }) { return }
                let written = bytes[offset...].withUnsafeBytes { Foundation.write(primary, $0.baseAddress, $0.count) }
                if written > 0 { offset += written } else if errno != EINTR && errno != EAGAIN { return }
            }
        }
    }

    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) {
        func clamp(_ value: Int) -> UInt16 { UInt16(max(0, min(value, Int(UInt16.max)))) }
        var size = winsize(ws_row: clamp(rows), ws_col: clamp(columns), ws_xpixel: clamp(pixelWidth), ws_ypixel: clamp(pixelHeight))
        lock.withLock { if !closed { _ = ioctl(primary, UInt(TIOCSWINSZ), &size) } }
    }

    func interrupt() {
        lock.withLock { if let shell { _ = duckdb_v2_shell_interrupt(shell, nil) } }
    }

    func close() {
        // Ctrl-C clears a line that was begun, Ctrl-D on an empty line ends the shell. Typed ahead of the prompt both can be
        // lost (the terminal is not in raw mode while a statement runs), so they are sent again until the shell has ended.
        DispatchQueue.global().async { [self] in
            for _ in 0..<100 {
                if lock.withLock({ closed }) { return }
                interrupt()
                write([0x03, 0x04])
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }
}

extension LocalSession {
    /// What the shell needs the connection to say, not what the engine's own questions need (LocalSession.ownSettings).
    static let shellSettings = ["SET errors_as_json = false", "SET enable_progress_bar_print = true"]

    func openShell(connection kind: ShellConnection, size: ShellTerminalSize, environment: [String: String],
                   onOutput: @escaping @Sendable ([UInt8]) -> Void,
                   onEnd: @escaping @Sendable (ShellEnd) -> Void) async throws -> ShellTerminal {
        guard lock.withLock({ !closed }) else { throw EngineError.closed }
        let shell = try LocalShell(size: size, environment: environment, onOutput: onOutput, onEnd: onEnd)
        switch kind {
        case .session:
            // On the session's queue: nothing else runs on its connection until the shell ends.
            worker.queue.async { [self] in
                let connection = worker.connection
                for setting in LocalSession.shellSettings { _ = try? connection.execute(setting) }
                do { try connection.withHandle { shell.run(on: $0!) } } catch { shell.fail("The session is closed.") }
                for setting in LocalSession.ownSettings { _ = try? connection.execute(setting) }
                noteState()
            }
        case .new:
            let connection = try instance.database.connect()
            Thread.detachNewThread {
                for setting in LocalSession.shellSettings { _ = try? connection.execute(setting) }
                do { try connection.withHandle { shell.run(on: $0!) } } catch { shell.fail("The database is closed.") }
                connection.close()
            }
        }
        return shell
    }
}
