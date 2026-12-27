import Foundation

/// The operations on a Pro's `setup.html` channel, replaceable because only a real card answers it.
public struct LedChannel: Sendable {
    /// `shouldSend` is asked once the channel is open, like `LedWriter.write`'s `shouldWrite`. With `replacing`, only
    /// that transfer's program is replaced. Returns the new transfer's ID, or nil when nothing was sent.
    public var send: @Sendable (_ program: String, _ volume: URL, _ replacing: UInt32?, _ shouldSend: () -> Bool) throws -> UInt32?
    /// The ID of the program the device last took this way; nil after it restarted.
    public var showing: @Sendable (_ volume: URL) throws -> UInt32?
    /// Nil when the firmware cannot switch its storage mode.
    public var storage: @Sendable (_ volume: URL, _ change: StorageMode?) throws -> StorageStatus?

    public init(send: @escaping @Sendable (String, URL, UInt32?, () -> Bool) throws -> UInt32?,
                showing: @escaping @Sendable (URL) throws -> UInt32?,
                storage: @escaping @Sendable (URL, StorageMode?) throws -> StorageStatus?) {
        self.send = send; self.showing = showing; self.storage = storage
    }

    public static let live = device(lockTimeout: 5)
    /// The runtime serves every device from one queue and retries by itself, so it never waits out another process's
    /// firmware transfer.
    static let runtime = device(lockTimeout: 0.5)

    private static func device(lockTimeout: TimeInterval) -> LedChannel {
        LedChannel(
            send: { program, volume, replacing, shouldSend in
                try LedText.validate(program)
                return try ReadChannel.open(volume: volume, lockTimeout: lockTimeout) { channel in
                    guard shouldSend(), try replacing.map({ try channel.status().program == $0 }) ?? true else { return nil }
                    return try channel.send(Data(program.utf8), to: .leds)
                }
            },
            showing: { volume in
                try ReadChannel.open(volume: volume, lockTimeout: lockTimeout) { try $0.status().program }
            },
            storage: { volume, change in
                try ReadChannel.open(volume: volume, lockTimeout: lockTimeout) { channel in
                    let current = try channel.status().storage
                    guard current != nil, let change else { return current }
                    _ = try channel.send(Data(change.rawValue.utf8), to: .storage)
                    return try channel.status().storage
                }
            }
        )
    }
}

/// How LED programs reach a device.
public enum LedTransport: Sendable, Equatable {
    /// Writes `LEDS.LED`.
    case file
    /// Preferred wherever it works: a card that loses power while the Mac sleeps no longer matches what macOS
    /// remembers of its file table, and the next write then fails with EIO until the card is remounted.
    case channel

    public static func preferred(for target: URL, firmware: FirmwareInfo?) -> LedTransport {
        guard target.lastPathComponent.uppercased() == DeviceDiscovery.fileName, firmware?.supportsReadChannel == true,
              ReadChannel.isPresent(onVolume: target.deletingLastPathComponent()) else { return .file }
        return .channel
    }

    /// Nil for a device that is not a Pro or says nothing about its firmware. With a control file on the volume an
    /// unreadable `STATUS.TXT` throws instead, because falling back to the file would write to a card that may be stale.
    public static func firmware(for target: URL,
                                read: (URL) throws -> FirmwareInfo = { try FirmwareInfo.read(volume: $0) }) throws -> FirmwareInfo? {
        let volume = target.deletingLastPathComponent()
        guard DeviceDiscovery.ledCount(forTarget: target) == 8 else { return nil }
        guard ReadChannel.isPresent(onVolume: volume) else { return try? read(volume) }
        return try read(volume)
    }
}
