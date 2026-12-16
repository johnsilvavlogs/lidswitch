import Foundation
import IOKit
import IOKit.hid

@MainActor
protocol LidReading: AnyObject {
    var onChange: ((Int?) -> Void)? { get set }
    var hasSwitchEvents: Bool { get }
    var hasAngle: Bool { get }
    var closed: Bool? { get }
    func start()
    func setAngleEnabled(_ enabled: Bool)
    func angle() -> Int?
    func stop()
}

/// Both sources deliver on the main run loop. The lid switch remains available
/// independently of the optional Apple hinge sensor and its report format.
@MainActor
final class LidSensor: LidReading {
    private let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    private let port = IONotificationPortCreate(kIOMainPortDefault)
    private var interest: io_object_t = 0
    private var device: IOHIDDevice?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 8)
    var onChange: ((Int?) -> Void)?

    var hasSwitchEvents: Bool { interest != 0 }
    var hasAngle: Bool { device != nil }
    var closed: Bool? {
        guard root != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?
            .takeRetainedValue() as? Bool
    }

    func start() {
        guard root != 0, let port else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IONotificationPortSetDispatchQueue(port, .main)
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, message, _ in
            // kIOPMMessageClamshellStateChange is a function-like macro in IOPM.h.
            guard message == 0xe0034100, let context else { return }
            let sensor = Unmanaged<LidSensor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { sensor.onChange?(nil) }
        }, context, &interest)
    }

    func setAngleEnabled(_ enabled: Bool) {
        if !enabled, let device {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(device, 0)
            self.device = nil
        }
        guard enabled, device == nil else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"),
                                           &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { return }
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Int? {
                IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue() as? Int
            }
            guard property("VendorID") == 0x05ac, property("PrimaryUsagePage") == 0x20,
                  property("PrimaryUsage") == 0x8a,
                  let device = IOHIDDeviceCreate(nil, service),
                  IOHIDDeviceOpen(device, 0) == kIOReturnSuccess else { continue }
            self.device = device
            guard angle() != nil else {
                IOHIDDeviceClose(device, 0)
                self.device = nil
                continue
            }
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 8, { context, result, _, type, id, bytes, length in
                guard result == kIOReturnSuccess, type == kIOHIDReportTypeInput, id == 1,
                      let context, length == 3,
                      let degrees = LidSensor.decode(UnsafeBufferPointer(start: bytes, count: length)) else { return }
                let sensor = Unmanaged<LidSensor>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { sensor.onChange?(degrees) }
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            return
        }
    }

    nonisolated static func decode(_ report: UnsafeBufferPointer<UInt8>) -> Int? {
        guard report.count == 3, report[0] == 1 else { return nil }
        let angle = Int(report[1]) | Int(report[2]) << 8
        return angle <= 180 ? angle : nil
    }

    func angle() -> Int? {
        guard let device else { return nil }
        var data = [UInt8](repeating: 0, count: 8)
        var count = data.count
        guard IOHIDDeviceGetReport(device, kIOHIDReportTypeInput, 1, &data, &count) == kIOReturnSuccess,
              count == 3 else { return nil }
        return data.withUnsafeBufferPointer { Self.decode(UnsafeBufferPointer(rebasing: $0.prefix(count))) }
    }

    func stop() {
        onChange = nil
        setAngleEnabled(false)
        if interest != 0 { IOObjectRelease(interest) }
        if let port { IONotificationPortDestroy(port) }
        if root != 0 { IOObjectRelease(root) }
        buffer.deallocate()
    }
}
