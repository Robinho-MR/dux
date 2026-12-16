// The DuckDB shell inside the app, on the session's own connection and on a new one, driven through the pseudo-terminal
// as a terminal view would: what is typed goes in, what the terminal receives comes out.
import Foundation
import Testing
@testable import DuckDBEngine

/// A temporary directory and an engine whose databases never touch `~/.duckdb`.
private final class Scratch {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("duckdb-shell-tests-\(UUID().uuidString)", isDirectory: true)
    let engine: LocalEngine
    init() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("home"), withIntermediateDirectories: true)
        engine = try LocalEngine(configuration: LocalEngine.Configuration(resultStoreDirectory: directory.appendingPathComponent("results")))
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func options() -> InstanceOptions {
        InstanceOptions(readOnly: false, autoinstallExtensions: false, autoloadExtensions: true,
                        extensionDirectory: directory.appendingPathComponent("extensions"),
                        settings: ["home_directory": directory.appendingPathComponent("home").path,
                                   "secret_directory": directory.appendingPathComponent("home/secrets").path])
    }
}

private final class Terminal: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    private var endings: [ShellEnd] = []
    var shell: ShellTerminal?
    var output: String { lock.withLock { text } }
    var ending: ShellEnd? { lock.withLock { endings.first } }
    var endCount: Int { lock.withLock { endings.count } }

    func open(_ session: Session, _ kind: ShellConnection) async throws {
        shell = try await session.openShell(
            connection: kind, size: ShellTerminalSize(columns: 100, rows: 30),
            environment: ["TERM": "xterm-256color", "COLORFGBG": "15;0", "DUCKDB_HISTORY": "/dev/null"],
            onOutput: { [self] bytes in lock.withLock { text += String(decoding: bytes, as: UTF8.self) } },
            onEnd: { [self] end in lock.withLock { endings.append(end) } })
    }
    func type(_ line: String) { shell?.write(Array((line + "\r").utf8)) }
    /// Waits until the output holds `needle` after what was there when this was called.
    func expect(_ needle: String, seconds: Double = 20, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) async {
        let start = lock.withLock { text.count }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if lock.withLock({ String(text.dropFirst(start)) }).contains(needle) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("the terminal never showed \(needle.debugDescription); it showed \(lock.withLock { String(text.dropFirst(start)) }.debugDescription)", sourceLocation: sourceLocation)
    }
    /// A statement that has been answered: the marker comes back only when everything before it has run.
    func sync(_ n: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async {
        type("SELECT 'sy' || 'nc\(n)';")
        await expect("sync\(n)", sourceLocation: sourceLocation)
    }
    func waitForEnd(seconds: Double = 20) async -> ShellEnd? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let ending { return ending }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }
}

@Suite(.serialized)
struct ShellTests {
    @Test func theShellSharesTheSessionsTemporaryTablesAndGivesItBack() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.engine.open(.memory, options: scratch.options())
        let session = try instance.newSession()
        _ = await session.run("CREATE TEMP TABLE mine AS SELECT 42 AS answer", onProgress: nil)

        let terminal = Terminal()
        try await terminal.open(session, .session)
        await terminal.sync(1)
        terminal.type("SELECT answer FROM mine;")
        await terminal.expect("42")
        // Errors come as the shell prints them, not as the engine's own JSON.
        terminal.type("SELECT * FROM nothing_here;")
        await terminal.expect("Table with name nothing_here does not exist")
        #expect(!terminal.output.contains("exception_type"))
        // What the shell changes stays in the session.
        terminal.type("CREATE TEMP TABLE made_in_shell AS SELECT 7 AS seven;")
        await terminal.sync(2)

        // The session waits while the shell has its connection ...
        let waiting = Task { await session.run("SELECT seven FROM made_in_shell", onProgress: nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(terminal.endCount == 0)
        terminal.type(".quit")
        let end = await terminal.waitForEnd()
        #expect(end?.code == 0)
        #expect(end?.message == nil)
        // ... and takes it back when the person quits.
        let outcome = await waiting.value
        guard case .result = outcome.status else { Issue.record("the session did not run after the shell: \(outcome.status)"); return }
        // The engine's own settings are back: an error is the engine's structured one again.
        let failed = await session.run("SELECT * FROM nothing_here", onProgress: nil)
        guard case .failed(let error) = failed.status else { Issue.record("expected a failure"); return }
        #expect(error.message.contains("nothing_here"))
        #expect(terminal.endCount == 1)
        await session.close()
        await instance.close()
    }

    @Test func aNewConnectionSeesTheDatabaseButNotTheSessionsOwn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.engine.open(.memory, options: scratch.options())
        let session = try instance.newSession()
        _ = await session.run("CREATE TEMP TABLE mine AS SELECT 42 AS answer", onProgress: nil)

        let terminal = Terminal()
        try await terminal.open(session, .new)
        await terminal.sync(1)
        terminal.type("SELECT * FROM mine;")
        await terminal.expect("does not exist")
        terminal.type(".quit")
        #expect(await terminal.waitForEnd()?.code == 0)
        // The session was free all along.
        let outcome = await session.run("SELECT answer FROM mine", onProgress: nil)
        guard case .result = outcome.status else { Issue.record("\(outcome.status)"); return }
        await session.close()
        await instance.close()
    }

    @Test func controlCInterruptsAStatementAndTheShellGoesOn() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.engine.open(.memory, options: scratch.options())
        let session = try instance.newSession()
        let terminal = Terminal()
        try await terminal.open(session, .session)
        await terminal.sync(1)
        terminal.type("SELECT count(*) FROM range(100000000000) a, range(1000) b;")
        try await Task.sleep(nanoseconds: 700_000_000)
        terminal.shell?.write([0x03])
        await terminal.sync(2)
        terminal.type(".quit")
        #expect(await terminal.waitForEnd()?.code == 0)
        await session.close()
        await instance.close()
    }

    @Test func closingTheTerminalEndsTheShellWhileAStatementRuns() async throws {
        let scratch = try Scratch()
        let instance = try await scratch.engine.open(.memory, options: scratch.options())
        let session = try instance.newSession()
        let terminal = Terminal()
        try await terminal.open(session, .session)
        await terminal.sync(1)
        terminal.type("SELECT count(*) FROM range(100000000000) a, range(1000) b;")
        try await Task.sleep(nanoseconds: 700_000_000)
        terminal.shell?.close()
        #expect(await terminal.waitForEnd() != nil)
        let outcome = await session.run("SELECT 1", onProgress: nil)
        guard case .result = outcome.status else { Issue.record("\(outcome.status)"); return }
        await session.close()
        await instance.close()
    }
}
