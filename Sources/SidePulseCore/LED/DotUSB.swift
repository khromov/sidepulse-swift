import Foundation
import IOKit
import IOKit.usb
import IOKit.usb.IOUSBLib

/// Asks a mounted Dot for its hardware revision over USB. The request needs no claim on the device and changes
/// nothing; firmware up to 1.1.14 refuses it.
enum DotUSB {
    struct Info: Equatable {
        var version: String
        var serial: String
        var boardRevision: Int
        var storageActive: Bool
    }

    struct InvalidReply: Error {}

    private static let vendorID = 0x1a86
    private static let productID = 0xfe10
    private static let replyLength = 48

    /// Nil when the volume is no USB Dot or its firmware does not answer.
    static func info(forVolume root: URL) throws -> Info? {
        guard let device = usbDevice(forVolume: root) else { return nil }
        defer { IOObjectRelease(device) }
        guard property("idVendor", of: device) == vendorID, property("idProduct", of: device) == productID,
              let reply = request(device) else { return nil }
        return try decode(reply)
    }

    static func decode(_ reply: [UInt8]) throws -> Info {
        guard reply.count == replyLength, Array(reply[..<4]) == Array("SPI1".utf8), reply[4] == 1,
              [1, 2, 3, 5].contains(reply[5]), reply[6] == 2 || reply[6] == 4, reply[7] & ~7 == 0,
              reply[43...].allSatisfy({ $0 == 0 }) else { throw InvalidReply() }
        let text = reply[12..<44].prefix { $0 != 0 }
        guard !text.isEmpty, text.allSatisfy({ (33...126).contains($0) }) else { throw InvalidReply() }
        let serial = reply[8..<12].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Info(version: String(decoding: text, as: UTF8.self),
                    serial: serial == 0 ? FirmwareInfo.unassignedSerial : String(format: "SPD-%06d", serial),
                    boardRevision: Int(reply[5]), storageActive: reply[7] & 1 != 0)
    }

    // MARK: IOKit

    /// Climbs from the volume's own disk, because several Dots share one vendor and product ID.
    private static func usbDevice(forVolume root: URL) -> io_service_t? {
        var info = statfs()
        guard statfs(root.path, &info) == 0 else { return nil }
        let mountPoint = withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let device = withUnsafeBytes(of: &info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard mountPoint == root.resolvingSymlinksInPath().path, device.hasPrefix("/dev/") else { return nil }
        var service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, String(device.dropFirst("/dev/".count))))
        while service != 0, IOObjectConformsTo(service, "IOUSBHostDevice") == 0 {
            var parent: io_registry_entry_t = 0
            let found = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS
            IOObjectRelease(service)
            service = found ? parent : 0
        }
        return service == 0 ? nil : service
    }

    private static func property(_ name: String, of device: io_service_t) -> Int? {
        let value = IORegistryEntryCreateCFProperty(device, name as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? NSNumber)?.intValue
    }

    // The header's UUID macros are not imported into Swift.
    private static let userClientType = uuid("9DC7B780-9EC0-11D4-A54F-000A27052861")
    private static let plugInInterface = uuid("C244E858-109C-11D4-91D4-0050E4C6426F")
    /// The oldest device interface with a timeout on requests.
    private static let deviceInterface = uuid("152FC496-4891-11D5-9D52-000A27801E86")

    private static func uuid(_ text: String) -> CFUUID { CFUUIDCreateFromString(kCFAllocatorDefault, text as CFString) }

    private static func request(_ device: io_service_t) -> [UInt8]? {
        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        guard IOCreatePlugInInterfaceForService(device, userClientType, plugInInterface, &plugIn, &score) == KERN_SUCCESS,
              let plugIn, let plugInFunctions = plugIn.pointee?.pointee else { return nil }
        defer { IODestroyPlugInInterface(plugIn) }
        var pointer: LPVOID?
        guard plugInFunctions.QueryInterface(plugIn, CFUUIDGetUUIDBytes(deviceInterface), &pointer) == S_OK,
              let pointer else { return nil }
        let usb = pointer.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface182>?.self)
        guard let functions = usb.pointee?.pointee else { return nil }
        defer { _ = functions.Release(usb) }

        var reply = [UInt8](repeating: 0, count: replyLength)
        let received = reply.withUnsafeMutableBytes { buffer -> Int? in
            var request = IOUSBDevRequestTO(bmRequestType: 0xc0, bRequest: 0x54, wValue: 0, wIndex: 0x5350,
                                            wLength: UInt16(replyLength), pData: buffer.baseAddress, wLenDone: 0,
                                            noDataTimeout: 1000, completionTimeout: 1000)
            return functions.DeviceRequestTO(usb, &request) == kIOReturnSuccess ? Int(request.wLenDone) : nil
        }
        return received == replyLength ? reply : nil
    }
}
