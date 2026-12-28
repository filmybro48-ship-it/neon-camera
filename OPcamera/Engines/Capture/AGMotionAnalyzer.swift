import Foundation
@preconcurrency import CoreMotion

public struct AGMotionStamp: Sendable, Equatable {
    public let timestamp: TimeInterval
    public let angularVelocityRadPerSec: Double
    public let linearAccelerationG: Double
    public let pitch: Double
    public let roll: Double
    public let yaw: Double
    public let stability: AGMotionStability

    public static let zero = AGMotionStamp(
        timestamp: 0,
        angularVelocityRadPerSec: 0,
        linearAccelerationG: 0,
        pitch: 0,
        roll: 0,
        yaw: 0,
        stability: .handheldSteady
    )
}

public final class AGMotionAnalyzer: @unchecked Sendable {
    private let motionManager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.opcamera.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private let lock = NSLock()
    private var samples: [AGMotionStamp] = []
    private let maxSamples = 60
    private var latestStamp: AGMotionStamp = .zero
    private var isRunning = false

    public init() {}

    public func start() {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()

        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 100.0
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let r = motion.rotationRate
            let a = motion.userAcceleration
            let angVel = sqrt(r.x * r.x + r.y * r.y + r.z * r.z)
            let linAcc = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)

            self.lock.lock()
            let provisional = AGMotionStamp(
                timestamp: motion.timestamp,
                angularVelocityRadPerSec: angVel,
                linearAccelerationG: linAcc,
                pitch: motion.attitude.pitch,
                roll: motion.attitude.roll,
                yaw: motion.attitude.yaw,
                stability: .handheldSteady
            )
            self.samples.append(provisional)
            if self.samples.count > self.maxSamples {
                self.samples.removeFirst(self.samples.count - self.maxSamples)
            }
            let stability = self.classifyStabilityLocked()
            self.latestStamp = AGMotionStamp(
                timestamp: provisional.timestamp,
                angularVelocityRadPerSec: provisional.angularVelocityRadPerSec,
                linearAccelerationG: provisional.linearAccelerationG,
                pitch: provisional.pitch,
                roll: provisional.roll,
                yaw: provisional.yaw,
                stability: stability
            )
            self.lock.unlock()
        }
    }

    public func stop() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        isRunning = false
        samples.removeAll()
        lock.unlock()
        motionManager.stopDeviceMotionUpdates()
    }

    public func currentStamp() -> AGMotionStamp {
        lock.lock()
        defer { lock.unlock() }
        return latestStamp
    }

    public static func estimatedPixelShiftPrior(
        reference: AGMotionStamp,
        frame: AGMotionStamp,
        focalLengthPixels: Float
    ) -> SIMD2<Float> {
        let dYaw = Float(frame.yaw - reference.yaw)
        let dPitch = Float(frame.pitch - reference.pitch)
        let clampedX = max(-96.0, min(96.0, focalLengthPixels * dYaw))
        let clampedY = max(-96.0, min(96.0, focalLengthPixels * dPitch))
        return SIMD2<Float>(clampedX, clampedY)
    }

    private func classifyStabilityLocked() -> AGMotionStability {
        guard !samples.isEmpty else { return .handheldSteady }
        let avgAng = samples.reduce(0.0) { $0 + $1.angularVelocityRadPerSec } / Double(samples.count)
        let avgAcc = samples.reduce(0.0) { $0 + $1.linearAccelerationG } / Double(samples.count)

        if avgAng < 0.012 && avgAcc < 0.010 && samples.count >= 25 {
            return .tripodStable
        } else if avgAng < 0.14 && avgAcc < 0.08 {
            return .handheldSteady
        } else {
            return .handheldMoving
        }
    }
}
