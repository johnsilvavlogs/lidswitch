import Foundation

enum LidBrightnessMode: String, CaseIterable {
    case gradual, instant, off

    var title: String {
        switch self {
        case .gradual: "Follow lid angle"
        case .instant: "On close and open"
        case .off: "Off"
        }
    }
}

/// Only a real close commits the next open to 100%. A tilt that reverses
/// before closing returns to the user's original level, even after a restart.
struct LidBrightness {
    enum Phase: Equatable {
        case idle
        case closing(baseline: Float, start: Int)
        case closed
        case opening
        case restoring(Float)
    }

    private(set) var phase: Phase = .idle
    private var previousAngle: Int?
    static let fullAngle = 75

    init(pendingRestore: Float? = nil) {
        if let pendingRestore, (0...1).contains(pendingRestore) {
            phase = .restoring(pendingRestore)
        }
    }

    var pendingRestore: Float? {
        switch phase {
        case .idle: nil
        case .closed, .opening: 1
        case .closing(let level, _), .restoring(let level): level
        }
    }

    mutating func update(mode: LidBrightnessMode, closed: Bool?, angle: Int?,
                         current: @autoclosure () -> Float?, settled: Bool = false) -> Float? {
        let oldAngle = previousAngle
        if let angle { previousAngle = angle }
        if closed == true && mode != .off {
            phase = .closed
            previousAngle = nil
            return 0
        }
        guard closed == false else { return nil }

        if phase == .closed { phase = .opening }
        if mode == .gradual, !settled, let angle, (0..<Self.fullAngle).contains(angle) {
            // Stay visible until the independent clamshell switch confirms closure.
            if phase == .idle, let oldAngle, angle < oldAngle, let baseline = current(), baseline > 0 {
                phase = .closing(baseline: baseline, start: min(oldAngle, Self.fullAngle))
            }
            switch phase {
            case let .closing(baseline, start) where angle < start:
                return baseline * max(0.05, Float(angle) / Float(start))
            case .opening: return max(0.05, Float(angle) / Float(Self.fullAngle))
            default: break
            }
        }
        guard let target = pendingRestore else { return nil }
        phase = .restoring(target)
        return target
    }

    mutating func resetAngle() { previousAngle = nil }

    mutating func confirmedRestore() {
        if case .restoring = phase { phase = .idle }
    }
}
