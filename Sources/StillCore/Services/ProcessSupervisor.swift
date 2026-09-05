import Darwin
import Foundation

public actor ProcessSupervisor {
    private struct ManagedSession {
        var process: Process?
        var logHandle: FileHandle?
        let terminationPlan: ProcessTerminationPlan?
        var session: LaunchSession
    }

    private struct EnvironmentMonitor {
        let process: Process
        let logHandle: FileHandle
        let plan: ProcessTerminationPlan
    }

    private var sessions: [LaunchSession.ID: ManagedSession] = [:]
    private var monitors: [String: EnvironmentMonitor] = [:]
    private var completedSessions: [LaunchSession.ID: LaunchSession] = [:]
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func launch(_ plan: ProcessPlan) async throws -> LaunchSession {
        try validate(plan)
        reapTerminatedState()
        try rejectDuplicateApplication(plan.applicationID)

        var managed = try makeManagedSession(plan)
        try managed.session.transition(to: .launching)
        // Reserve ownership before an await permits another launch to enter.
        sessions[managed.session.id] = managed
        do {
            guard let terminationPlan = plan.terminationPlan,
                  terminationPlan.monitorExecutableURL != nil else {
                guard let process = managed.process else {
                    throw StillCoreError.invalidStore("The launch process was not prepared.")
                }
                try process.run()
                try managed.session.transition(
                    to: .running,
                    rootProcessIdentifier: process.processIdentifier
                )
                managed.session.replaceAttributedProcesses([
                    AttributedProcess(
                        processIdentifier: process.processIdentifier,
                        name: process.executableURL?.lastPathComponent ?? "Process",
                        applicationID: plan.applicationID,
                        environmentID: plan.environmentID,
                        launchSessionID: plan.sessionID,
                        isRootProcess: true
                    )
                ])
                sessions[managed.session.id] = managed
                return managed.session
            }

            guard let logHandle = managed.logHandle,
                  let launchProcess = managed.process else {
                throw StillCoreError.invalidStore("The Wine launch process was not prepared.")
            }
            if !terminationPlan.monitorPrepareArguments.isEmpty,
               monitors[terminationPlan.scopeIdentifier] == nil,
               let monitorExecutableURL = terminationPlan.monitorExecutableURL {
                try await runAndWait(
                    executableURL: monitorExecutableURL,
                    arguments: terminationPlan.monitorPrepareArguments,
                    environment: terminationPlan.environment,
                    workingDirectoryURL: terminationPlan.workingDirectoryURL,
                    logHandle: logHandle,
                    acceptedExitCodes: terminationPlan.acceptedExitCodes
                )
            }
            guard sessions[managed.session.id]?.session.state == .launching else {
                throw CancellationError()
            }
            try launchProcess.run()
            // Wine start is a submission process, not the application's lifetime.
            // Observe the target even when this launcher exits with status 2.
            // Allow server initialization before attaching wineserver -w; attaching
            // it before the first server exists can falsely report prefix shutdown.
            let submissionDeadline = ContinuousClock.now.advanced(by: .seconds(30))
            while launchProcess.isRunning && ContinuousClock.now < submissionDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard sessions[managed.session.id]?.session.state == .launching else {
                throw CancellationError()
            }
            try ensureEnvironmentMonitor(terminationPlan, logURL: plan.logURL)
            sessions[managed.session.id] = managed
            return managed.session
        } catch {
            sessions.removeValue(forKey: managed.session.id)
            fail(&managed, error: error)
            throw error
        }
    }

    public func confirmRunning(
        sessionID: LaunchSession.ID,
        observation: LiveWineApplicationObservation
    ) throws -> LaunchSession {
        reapTerminatedState()
        guard var managed = sessions[sessionID] else {
            throw StillCoreError.sessionNotFound(sessionID)
        }
        guard managed.session.state == .launching || managed.session.state == .running,
              managed.session.applicationID == observation.applicationID,
              managed.session.environmentID == observation.environmentID else {
            throw StillCoreError.invalidApplicationState(managed.session.state.rawValue)
        }
        if managed.session.state == .running {
            managed.session.updateObservation(observation)
            sessions[sessionID] = managed
            return managed.session
        }
        try managed.session.transition(
            to: .running,
            rootProcessIdentifier: observation.processIdentifier,
            rootProcessStartedAt: observation.processIdentity.startedAt
        )
        managed.session.replaceAttributedProcesses(observation.relatedProcessIdentities.map { identity in
            AttributedProcess(
                processIdentifier: identity.processIdentifier,
                name: observation.processName,
                applicationID: observation.applicationID,
                environmentID: observation.environmentID,
                launchSessionID: sessionID,
                isRootProcess: identity.processIdentifier == observation.processIdentifier,
                processStartedAt: identity.startedAt
            )
        })
        sessions[sessionID] = managed
        return managed.session
    }

    public func failLaunch(sessionID: LaunchSession.ID, reason: String) {
        reapTerminatedState()
        guard var managed = sessions[sessionID] else { return }
        // A readiness timeout cannot prove that the Windows application died.
        // Keep the reservation until observation or prefix shutdown settles it.
        if let scope = managed.terminationPlan?.scopeIdentifier,
           monitors[scope]?.process.isRunning == true {
            managed.session.recordObservationWarning(reason)
            sessions[sessionID] = managed
            return
        }
        sessions.removeValue(forKey: sessionID)
        if managed.session.state == .launching {
            try? managed.session.transition(to: .failed, failureDescription: reason)
        }
        closeResources(&managed)
        completedSessions[sessionID] = managed.session
    }

    public func adopt(
        _ plan: ProcessPlan,
        observedProcessIdentifier: Int32,
        observedProcessName: String,
        observedProcessStartedAt: Date? = nil
    ) throws -> LaunchSession {
        try validate(plan)
        reapTerminatedState()
        try rejectDuplicateApplication(plan.applicationID)
        guard let terminationPlan = plan.terminationPlan,
              terminationPlan.monitorExecutableURL != nil else {
            throw StillCoreError.invalidStore("An adopted Wine session requires a prefix monitor.")
        }

        var managed = try makeManagedSession(plan)
        try managed.session.transition(to: .launching)
        do {
            closeResources(&managed)
            try ensureEnvironmentMonitor(terminationPlan, logURL: plan.logURL)
            try managed.session.transition(
                to: .running,
                rootProcessIdentifier: observedProcessIdentifier,
                rootProcessStartedAt: observedProcessStartedAt
            )
            managed.session.replaceAttributedProcesses([
                AttributedProcess(
                    processIdentifier: observedProcessIdentifier,
                    name: observedProcessName,
                    applicationID: plan.applicationID,
                    environmentID: plan.environmentID,
                    launchSessionID: plan.sessionID,
                    isRootProcess: true,
                    processStartedAt: observedProcessStartedAt
                )
            ])
            sessions[managed.session.id] = managed
            return managed.session
        } catch {
            fail(&managed, error: error)
            throw error
        }
    }

    public func reconcileApplications(_ observations: [LiveWineApplicationObservation]) {
        reapTerminatedState()
        let byApplication = Dictionary(grouping: observations, by: \.applicationID)
        for id in Array(sessions.keys) {
            guard var managed = sessions[id],
                  managed.terminationPlan != nil,
                  managed.session.state == .running || managed.session.state == .launching,
                  let applicationID = managed.session.applicationID else { continue }
            guard let observation = byApplication[applicationID]?.first(where: {
                $0.environmentID == managed.session.environmentID
            }) else {
                if managed.session.state == .launching { continue }
                sessions.removeValue(forKey: id)
                try? managed.session.transition(to: .exited)
                completedSessions[id] = managed.session
                continue
            }
            if managed.session.state == .launching {
                _ = try? confirmRunning(sessionID: id, observation: observation)
            } else {
                if managed.session.rootProcessIdentifier == observation.processIdentifier,
                   let previous = managed.session.rootProcessStartedAt,
                   let current = observation.processIdentity.startedAt,
                   abs(previous.timeIntervalSince(current)) > 2 {
                    sessions.removeValue(forKey: id)
                    try? managed.session.transition(to: .exited)
                    completedSessions[id] = managed.session
                    continue
                }
                managed.session.updateObservation(observation)
                sessions[id] = managed
            }
        }
    }

    @discardableResult
    public func runAndWait(_ plan: ProcessPlan, timeout: TimeInterval = 30) async throws -> Int32 {
        try validate(plan)
        var managed = try makeManagedSession(plan)
        guard let process = managed.process else {
            throw StillCoreError.invalidStore("The process was not prepared.")
        }
        defer { closeResources(&managed) }
        try process.run()
        try await waitForExit(process, timeout: timeout)
        return process.terminationStatus
    }

    public func stop(sessionID: LaunchSession.ID) async throws {
        try await terminate(sessionID: sessionID, force: false)
    }

    public func forceStop(sessionID: LaunchSession.ID) async throws {
        try await terminate(sessionID: sessionID, force: true)
    }

    public func stopAll() async throws {
        try await terminateAll(force: false)
    }

    public func forceStopAll() async throws {
        try await terminateAll(force: true)
    }

    public func session(id: LaunchSession.ID) -> LaunchSession? {
        reapTerminatedState()
        return sessions[id]?.session ?? completedSessions[id]
    }

    public func activeSessions() -> [LaunchSession] {
        reapTerminatedState()
        return sessions.values
            .map(\.session)
            .filter { $0.state.isActive }
            .sorted { $0.startedAt < $1.startedAt }
    }

    private func terminate(sessionID: LaunchSession.ID, force: Bool) async throws {
        reapTerminatedState()
        guard let managed = sessions[sessionID] else {
            throw StillCoreError.sessionNotFound(sessionID)
        }
        guard managed.session.state.isActive else { return }
        if let plan = managed.terminationPlan,
           plan.monitorExecutableURL != nil {
            try markScopeStopping(plan.scopeIdentifier)
            try await runTerminationPlan(plan, force: force, logURL: managed.session.logURL)
        } else {
            guard var candidate = sessions[sessionID] else { return }
            if candidate.session.state == .running || candidate.session.state == .launching {
                try candidate.session.transition(to: .stopping)
            }
            if let process = candidate.process, process.isRunning {
                if force {
                    Darwin.kill(process.processIdentifier, SIGKILL)
                } else {
                    process.terminate()
                }
            }
            sessions[sessionID] = candidate
        }
        reapTerminatedState()
    }

    private func terminateAll(force: Bool) async throws {
        reapTerminatedState()
        let scopedPlans = Dictionary(
            grouping: sessions.values.compactMap {
                $0.terminationPlan?.monitorExecutableURL == nil ? nil : $0.terminationPlan
            },
            by: \.scopeIdentifier
        )
        var failures: [String] = []
        for (scope, plans) in scopedPlans {
            guard let plan = plans.first else { continue }
            do {
                let logURL = sessions.values.first {
                    $0.terminationPlan?.scopeIdentifier == scope
                }?.session.logURL
                try markScopeStopping(scope)
                try await runTerminationPlan(plan, force: force, logURL: logURL)
            } catch {
                failures.append("\(scope): \(error.localizedDescription)")
            }
        }
        for id in Array(sessions.keys) where sessions[id]?.terminationPlan?.monitorExecutableURL == nil {
            do {
                try await terminate(sessionID: id, force: force)
            } catch {
                failures.append("\(id): \(error.localizedDescription)")
            }
        }
        reapTerminatedState()
        if !failures.isEmpty { throw StillCoreError.terminationFailed(failures) }
    }

    private func markScopeStopping(_ scopeIdentifier: String) throws {
        for id in Array(sessions.keys) {
            guard var managed = sessions[id],
                  managed.terminationPlan?.scopeIdentifier == scopeIdentifier,
                  managed.session.state == .running || managed.session.state == .launching else {
                continue
            }
            try managed.session.transition(to: .stopping)
            sessions[id] = managed
        }
    }

    private func rejectDuplicateApplication(_ applicationID: LibraryApplication.ID?) throws {
        if let applicationID,
           sessions.values.contains(where: {
               $0.session.applicationID == applicationID && $0.session.state.isActive
           }) {
            throw StillCoreError.duplicateLaunch(applicationID)
        }
    }

    private func validate(_ plan: ProcessPlan) throws {
        guard fileManager.isExecutableFile(atPath: plan.executableURL.path) else {
            throw StillCoreError.engineBinaryUnavailable(plan.executableURL)
        }
    }

    private func makeManagedSession(_ plan: ProcessPlan) throws -> ManagedSession {
        try fileManager.createDirectory(
            at: plan.logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !fileManager.fileExists(atPath: plan.logURL.path) {
            fileManager.createFile(atPath: plan.logURL.path, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: plan.logURL)
        return ManagedSession(
            process: makeProcess(
                executableURL: plan.executableURL,
                arguments: plan.arguments,
                environment: plan.environment,
                workingDirectoryURL: plan.workingDirectoryURL,
                logHandle: logHandle
            ),
            logHandle: logHandle,
            terminationPlan: plan.terminationPlan,
            session: LaunchSession(
                id: plan.sessionID,
                applicationID: plan.applicationID,
                environmentID: plan.environmentID,
                logURL: plan.logURL
            )
        )
    }

    private func ensureEnvironmentMonitor(
        _ plan: ProcessTerminationPlan,
        logURL: URL
    ) throws {
        if let existing = monitors[plan.scopeIdentifier], existing.process.isRunning { return }
        if let stale = monitors.removeValue(forKey: plan.scopeIdentifier) {
            try? stale.logHandle.close()
        }
        guard let executableURL = plan.monitorExecutableURL else {
            throw StillCoreError.invalidStore("The Environment monitor is unavailable.")
        }
        let handle = try FileHandle(forWritingTo: logURL)
        try handle.seekToEnd()
        let process = makeProcess(
            executableURL: executableURL,
            arguments: plan.monitorArguments,
            environment: plan.environment,
            workingDirectoryURL: plan.workingDirectoryURL,
            logHandle: handle
        )
        do {
            try process.run()
            monitors[plan.scopeIdentifier] = EnvironmentMonitor(
                process: process,
                logHandle: handle,
                plan: plan
            )
        } catch {
            try? handle.close()
            throw error
        }
    }

    private func makeProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL?,
        logHandle: FileHandle
    ) -> Process {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectoryURL
        process.standardOutput = logHandle
        process.standardError = logHandle
        return process
    }

    private func runTerminationPlan(
        _ plan: ProcessTerminationPlan,
        force: Bool,
        logURL: URL?
    ) async throws {
        let process = Process()
        process.executableURL = force ? plan.forceExecutableURL : plan.gracefulExecutableURL
        process.arguments = force ? plan.forceArguments : plan.gracefulArguments
        process.environment = plan.environment
        process.currentDirectoryURL = plan.workingDirectoryURL
        var handle: FileHandle?
        if let logURL {
            handle = try FileHandle(forWritingTo: logURL)
            try handle?.seekToEnd()
            process.standardOutput = handle
            process.standardError = handle
        }
        defer { try? handle?.close() }
        guard let executableURL = process.executableURL,
              fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw StillCoreError.engineBinaryUnavailable(
                process.executableURL ?? plan.gracefulExecutableURL
            )
        }
        try process.run()
        try await waitForExit(process, timeout: 15)
        guard plan.acceptedExitCodes.contains(process.terminationStatus) else {
            throw StillCoreError.processFailed(process.terminationStatus)
        }
    }

    private func runAndWait(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL?,
        logHandle: FileHandle,
        acceptedExitCodes: Set<Int32>
    ) async throws {
        guard fileManager.isExecutableFile(atPath: executableURL.path) else {
            throw StillCoreError.engineBinaryUnavailable(executableURL)
        }
        let process = makeProcess(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectoryURL: workingDirectoryURL,
            logHandle: logHandle
        )
        try process.run()
        try await waitForExit(process, timeout: 30)
        guard acceptedExitCodes.contains(process.terminationStatus) else {
            throw StillCoreError.processFailed(process.terminationStatus)
        }
    }

    private func reapTerminatedState() {
        if completedSessions.count > 128 {
            let retained = completedSessions.values.sorted { $0.startedAt > $1.startedAt }.prefix(128)
            completedSessions = Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0) })
        }
        let stoppedScopes = monitors.compactMap { scope, monitor in
            monitor.process.isRunning ? nil : scope
        }
        for scope in stoppedScopes {
            guard let monitor = monitors.removeValue(forKey: scope) else { continue }
            try? monitor.logHandle.close()
            for id in Array(sessions.keys) {
                guard var managed = sessions[id],
                      managed.terminationPlan?.scopeIdentifier == scope else { continue }
                sessions.removeValue(forKey: id)
                if managed.session.state == .launching {
                    try? managed.session.transition(
                        to: .failed,
                        failureDescription: "The Environment monitor exited before the application was observed."
                    )
                } else if managed.session.state == .running || managed.session.state == .stopping {
                    try? managed.session.transition(
                        to: .exited,
                        exitCode: monitor.process.terminationStatus
                    )
                }
                completedSessions[id] = managed.session
            }
        }

        for id in Array(sessions.keys) {
            guard var managed = sessions[id],
                  managed.terminationPlan?.monitorExecutableURL == nil,
                  let process = managed.process,
                  !process.isRunning else { continue }
            sessions.removeValue(forKey: id)
            if managed.session.state == .running || managed.session.state == .stopping {
                try? managed.session.transition(
                    to: .exited,
                    exitCode: process.terminationStatus
                )
            }
            closeResources(&managed)
            completedSessions[id] = managed.session
        }
    }

    private func fail(_ managed: inout ManagedSession, error: Error) {
        if managed.session.state == .launching {
            try? managed.session.transition(
                to: .failed,
                failureDescription: error.localizedDescription
            )
        }
        closeResources(&managed)
        completedSessions[managed.session.id] = managed.session
    }

    private func closeResources(_ managed: inout ManagedSession) {
        if let process = managed.process, process.isRunning { process.terminate() }
        try? managed.logHandle?.close()
        managed.process = nil
        managed.logHandle = nil
    }

    private func waitForExit(_ process: Process, timeout: TimeInterval) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard clock.now < deadline else {
                    throw StillCoreError.verificationFailed("Command timed out: \(process.executableURL?.lastPathComponent ?? "process")")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            // Only this owned command is cancelled, never its Wine prefix.
            if process.isRunning { process.terminate() }
            throw error
        }
    }
}
