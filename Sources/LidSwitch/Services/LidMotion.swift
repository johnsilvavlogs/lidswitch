import Foundation

/// The sensor's passive reports can be a second apart. Read the latest
/// angle during movement only, then return to passive notifications.
@MainActor
final class LidMotion {
    private var sampling: Task<Void, Never>?
    private var fading: Task<Void, Never>?
    private var lastAngle: Int?
    private var target: Float = 0

    func observe(_ angle: Int?, sensor: any LidReading, apply: @escaping @MainActor (Int?) -> Void) {
        let last = lastAngle
        if let angle, angle == last { return }
        let start = angle ?? sensor.angle()
        lastAngle = start
        apply(start)
        guard let start, sensor.closed == false, last == nil || angle == nil || abs(start - (last ?? start)) >= 2
                || start < LidBrightness.fullAngle else { return }
        sampling?.cancel()
        sampling = Task { [weak self] in
            var quiet = 0
            while quiet < 12 {
                do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                guard let self, let next = sensor.angle() else { return }
                quiet += 1
                if next != self.lastAngle {
                    self.lastAngle = next
                    apply(next)
                    quiet = 0
                }
            }
        }
    }

    nonisolated static func step(from level: Float, to target: Float) -> Float {
        let delta = target - level
        guard abs(delta) > 0.002 else { return target }
        return level + min(0.032, max(-0.032, delta * 0.28))
    }

    func fade(to goal: Float, from current: Float, write: @escaping @MainActor (Float, Bool) -> Void) {
        target = goal
        guard fading == nil else { return }
        fading = Task { [weak self] in
            var frame = current
            while !Task.isCancelled {
                guard let self else { return }
                let target = self.target
                let next = Self.step(from: frame, to: target)
                frame = next
                write(next, next == target)
                if next == target { self.fading = nil; return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    func cancelFade() {
        fading?.cancel()
        fading = nil
    }

    func cancel() {
        sampling?.cancel()
        cancelFade()
        lastAngle = nil
    }
}
