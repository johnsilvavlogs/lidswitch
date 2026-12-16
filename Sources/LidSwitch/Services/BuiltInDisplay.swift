import CoreGraphics
import Darwin

@MainActor
protocol DisplayBrightness {
    func brightness() -> Float?
    func set(_ level: Float) -> Bool
}

/// DisplayServices is optional. Resolve the built-in panel again after every
/// topology change. Never fall back to the main display, which can be external.
struct BuiltInDisplay: DisplayBrightness {
    private typealias Read = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Write = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private let read: Read
    private let write: Write

    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                                   RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let getter = dlsym(library, "DisplayServicesGetBrightness"),
              let setter = dlsym(library, "DisplayServicesSetBrightness") else {
            dlclose(library)
            return nil
        }
        // The app owns one provider for its lifetime. Keep the code loaded.
        read = unsafeBitCast(getter, to: Read.self)
        write = unsafeBitCast(setter, to: Write.self)
    }

    private var panel: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    func brightness() -> Float? {
        guard let id = panel else { return nil }
        var level: Float = 0
        guard read(id, &level) == 0, (0...1).contains(level) else { return nil }
        return level
    }

    func set(_ level: Float) -> Bool {
        guard (0...1).contains(level), let id = panel else { return false }
        return write(id, level) == 0
    }
}
