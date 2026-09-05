import Foundation
import XCTest
@testable import StillCore

final class RuntimeBlockerRegressionTests: XCTestCase {
    private func plan(at root: URL, arguments: [String] = ["-c", "exit 2"]) -> ProcessPlan {
        ProcessPlan(
            applicationID: UUID(), environmentID: UUID(),
            executableURL: URL(filePath: "/bin/sh"), arguments: arguments,
            logURL: root.appending(path: "launch.log"),
            terminationPlan: ProcessTerminationPlan(
                scopeIdentifier: root.path,
                gracefulExecutableURL: URL(filePath: "/usr/bin/true"), gracefulArguments: [],
                forceExecutableURL: URL(filePath: "/usr/bin/true"), forceArguments: [],
                monitorExecutableURL: URL(filePath: "/bin/sleep"), monitorArguments: ["1"],
                environment: [:], workingDirectoryURL: root, acceptedExitCodes: [0]
            )
        )
    }

    func testLauncherStatusTwoAndTimeoutRetainOwnershipUntilObservation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let supervisor = ProcessSupervisor()
        let plan = plan(at: root)
        let session = try await supervisor.launch(plan)
        await supervisor.failLaunch(sessionID: session.id, reason: "observation timed out")
        let pending = await supervisor.session(id: session.id)
        XCTAssertEqual(pending?.state, .launching)
        do {
            _ = try await supervisor.launch(plan)
            XCTFail("A pending launch must still exclude a duplicate")
        } catch let error as StillCoreError {
            XCTAssertEqual(error, .duplicateLaunch(plan.applicationID!))
        }
        await supervisor.reconcileApplications([LiveWineApplicationObservation(
            applicationID: plan.applicationID!, environmentID: plan.environmentID!,
            processIdentifier: 123, processName: "game.exe",
            processIdentity: HostProcessIdentity(processIdentifier: 123, startedAt: .now)
        )])
        let observed = await supervisor.session(id: session.id)
        XCTAssertEqual(observed?.state, .running)
    }

    func testProcessSetSurvivesBootstrapperHandoff() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let supervisor = ProcessSupervisor()
        let plan = plan(at: root)
        let start = Date()
        let session = try await supervisor.adopt(
            plan, observedProcessIdentifier: 123,
            observedProcessName: "bootstrap.exe", observedProcessStartedAt: start
        )
        let identities = [124, 125].map {
            HostProcessIdentity(processIdentifier: Int32($0), startedAt: start)
        }
        await supervisor.reconcileApplications([LiveWineApplicationObservation(
            applicationID: plan.applicationID!, environmentID: plan.environmentID!,
            processIdentifier: 124, processName: "game.exe",
            processIdentity: identities[0], relatedProcessIdentities: identities
        )])
        let result = await supervisor.session(id: session.id)
        XCTAssertEqual(result?.state, .running)
        XCTAssertEqual(result?.rootProcessIdentifier, 124)
        XCTAssertEqual(result?.attributedProcesses.map(\.processIdentifier), [124, 125])
    }

    func testBoundedUtilityWaitDoesNotBlockSupervisorActor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let supervisor = ProcessSupervisor()
        let job = Task {
            try await supervisor.runAndWait(ProcessPlan(
                executableURL: URL(filePath: "/bin/sleep"), arguments: ["10"],
                logURL: root.appending(path: "utility.log")
            ), timeout: 0.3)
        }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        _ = await supervisor.activeSessions()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(200))
        do {
            _ = try await job.value
            XCTFail("Expected bounded timeout")
        } catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
    }

    func testUnknownStartTimeIsNotIdentityEvidence() {
        let snapshot = HostProcessSnapshot(
            processIdentifier: 42, residentMemoryKilobytes: 0, cpuPercent: 0,
            elapsedSeconds: 0, command: "game.exe"
        )
        XCTAssertFalse(snapshot.identity.matches(snapshot))
    }

    func testDeletionGuardRejectsAttributedChildWithoutServer() throws {
        let environment = WindowsEnvironment(name: "Test", prefixURL: URL(filePath: "/prefix"))
        let child = HostProcessSnapshot(
            processIdentifier: 42, residentMemoryKilobytes: 0, cpuPercent: 0,
            elapsedSeconds: 0, command: "C:\\Game\\game.exe WINEPREFIX=/prefix"
        )
        XCTAssertThrowsError(try WineRuntimeProbe.requireStopped(
            environmentID: environment.id, environments: [environment],
            processes: [child], sessions: []
        ))
    }

    func testCwdAttributionRecognizesMacOSSystemAliases() {
        let environment = WindowsEnvironment(name: "Test", prefixURL: URL(filePath: "/var/folders/test/Prefix"))
        let process = HostProcessSnapshot(
            processIdentifier: 42, residentMemoryKilobytes: 0, cpuPercent: 0,
            elapsedSeconds: 0, command: "C:\\game.exe",
            workingDirectoryPath: "/private/var/folders/test/Prefix/drive_c"
        )
        XCTAssertEqual(WineRuntimeProbe.attributedEnvironmentID(for: process, environments: [environment]), environment.id)
    }
}
