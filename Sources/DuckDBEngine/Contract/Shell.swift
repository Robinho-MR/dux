// The DuckDB command line shell, run inside the app on one of the engine's connections.
import Foundation

/// A terminal (the two ends of a pseudo-terminal) with the DuckDB shell behind it: what a terminal view draws and types
/// into. Output arrives through `onOutput`, in the order it was written; `onEnd` comes once, after the last of it.
public protocol ShellTerminal: AnyObject, Sendable {
    /// What the person typed, as the terminal view sends it. A Ctrl-C (0x03) also interrupts the statement that runs.
    func write(_ bytes: [UInt8])
    /// The terminal view's size changed. The shell takes it up when it next draws.
    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int)
    /// Interrupts the statement that runs. Does nothing while the shell waits for input.
    func interrupt()
    /// Ends the shell (interrupting what runs) and gives the connection back. `onEnd` follows.
    func close()
}

/// What the shell runs on.
public enum ShellConnection: Sendable {
    /// The session's own connection: its temporary tables, SESSION settings, variables and open transaction are the
    /// shell's. The session takes no statements while the shell runs; they wait their turn.
    case session
    /// A new connection to the session's database: the catalog and the GLOBAL settings, nothing of the session's own.
    case new
}

public struct ShellEnd: Sendable, Equatable {
    /// 0 when the person quit; the shell's own code otherwise. -1 when the shell could not run.
    public var code: Int32
    public var message: String?
}

public struct ShellTerminalSize: Sendable, Equatable {
    public var columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int
    public init(columns: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.columns = columns; self.rows = rows; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
    }
}
