import Foundation

/// Public protocol constants for the clean-room `RexWire` module.
public enum RexWireModule {
    public static let controlProtocol = "rex.control.v1"
    public static let dataProtocol = "rex.data.terminal.v1"
    public static let apiRevision: Int = 37
    public static let apiMinRevision: Int = 37
    public static let defaultMaxMessageBytes: Int = 1_048_576
    public static let maxHelloWireBytes: Int = 512
    public static let maxHelloTargetBytes: Int = 480
    public static let defaultResumeWindowSeconds: Int = 55
    public static let defaultKeepaliveIntervalSeconds: Int = 30
    public static let defaultMaxPendingOutputBytes: Int = 8 * 1_048_576
    public static let defaultMaxRawWriteChunkBytes: Int = 128 * 1_024
    public static let defaultFormatMaxBytes: Int = 983_040
    public static let minFormatMaxBytes: Int = 4_096
    public static let defaultDataRefId: String = "terminal"
}
