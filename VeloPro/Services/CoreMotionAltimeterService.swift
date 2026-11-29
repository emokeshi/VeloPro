//
//  CoreMotionAltimeterService.swift
//  VeloPro
//

import CoreMotion
import Foundation

/// 气压计服务错误类型。
nonisolated enum AltimeterServiceError: Error, Sendable, Equatable {
    case unavailable
    case authorizationDenied
    case sensorFailure(String)
}

/// 基于 CoreMotion `CMAltimeter` 的气压计相对高度采集服务。
actor CoreMotionAltimeterService: AltimeterServiceProtocol {
    private let availabilityCheck: @Sendable () -> Bool
    private let authorizationStatusCheck: @Sendable () -> CMAuthorizationStatus

    private var altimeter: CMAltimeter?
    private var operationQueue: OperationQueue?
    private var activeContinuation: AsyncStream<AltimeterSample>.Continuation?
    private var activeSessionID: UUID?

    nonisolated var isRelativeAltitudeAvailable: Bool {
        availabilityCheck()
    }

    init(
        availabilityCheck: @escaping @Sendable () -> Bool = { CMAltimeter.isRelativeAltitudeAvailable() },
        authorizationStatusCheck: @escaping @Sendable () -> CMAuthorizationStatus = { CMAltimeter.authorizationStatus() }
    ) {
        self.availabilityCheck = availabilityCheck
        self.authorizationStatusCheck = authorizationStatusCheck
    }

    func startUpdates() async throws -> AsyncStream<AltimeterSample> {
        guard isRelativeAltitudeAvailable else {
            throw AltimeterServiceError.unavailable
        }

        let authStatus = authorizationStatusCheck()
        if authStatus == .denied || authStatus == .restricted {
            throw AltimeterServiceError.authorizationDenied
        }

        stopUpdatesInternal()

        let sessionID = UUID()
        activeSessionID = sessionID

        let queue = OperationQueue()
        queue.name = "com.aaron.VeloPro.altimeter"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated

        let altimeterInstance = CMAltimeter()
        self.operationQueue = queue
        self.altimeter = altimeterInstance

        let (stream, continuation) = AsyncStream.makeStream(of: AltimeterSample.self)
        self.activeContinuation = continuation

        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.stopUpdatesInternal(ifSessionMatches: sessionID)
            }
        }

        altimeterInstance.startRelativeAltitudeUpdates(to: queue) { [weak self] data, error in
            if error != nil {
                continuation.finish()
                Task { [weak self] in
                    await self?.stopUpdatesInternal(ifSessionMatches: sessionID)
                }
                return
            }

            guard let data else { return }
            let sample = AltimeterSample(
                timestamp: Date(),
                relativeAltitude: data.relativeAltitude.doubleValue,
                pressureKPa: data.pressure.doubleValue
            )
            continuation.yield(sample)
        }

        return stream
    }

    func stopUpdates() async {
        stopUpdatesInternal()
    }

    private func stopUpdatesInternal(ifSessionMatches expectedID: UUID? = nil) {
        if let expectedID, activeSessionID != expectedID {
            return
        }

        altimeter?.stopRelativeAltitudeUpdates()
        altimeter = nil
        operationQueue?.cancelAllOperations()
        operationQueue = nil
        activeSessionID = nil

        let continuation = activeContinuation
        activeContinuation = nil
        continuation?.finish()
    }
}
