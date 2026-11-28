struct TerminalViewportSize: Equatable, Sendable {
    static let `default` = TerminalViewportSize(
        columns: 120,
        rows: 40,
        pixelWidth: 0,
        pixelHeight: 0
    )

    let columns: UInt16
    let rows: UInt16
    let pixelWidth: UInt32
    let pixelHeight: UInt32
}
