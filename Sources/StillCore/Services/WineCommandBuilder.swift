import Foundation

public enum WineCommandBuilder {
    public static func launchPlan(
        sessionID: UUID = UUID(),
        engine: EngineDescriptor,
        request: LaunchRequest,
        logURL: URL
    ) -> ProcessPlan {
        let environment = wineEnvironment(
            bottle: request.bottle,
            engine: engine,
            overrides: request.environment
        )
        var monitorEnvironment = environment
        monitorEnvironment["STILL_MONITOR_TOKEN"] = sessionID.uuidString
        monitorEnvironment["STILL_MONITOR_PREFIX"] = request.bottle.prefixURL.standardizedFileURL.path
        return ProcessPlan(
            sessionID: sessionID,
            applicationID: request.applicationID,
            environmentID: request.environmentID,
            executableURL: engine.wineBinaryURL,
            arguments: [
                "start",
                "/unix",
                request.executableURL.path
            ] + request.arguments,
            environment: environment,
            workingDirectoryURL: request.workingDirectoryURL
                ?? request.executableURL.deletingLastPathComponent(),
            logURL: logURL,
            terminationPlan: ProcessTerminationPlan(
                scopeIdentifier: request.bottle.prefixURL.standardizedFileURL.path,
                gracefulExecutableURL: engine.wineBinaryURL,
                gracefulArguments: ["wineboot", "--end-session", "--shutdown"],
                forceExecutableURL: engine.wineBinaryURL
                    .deletingLastPathComponent()
                    .appending(path: "wineserver"),
                forceArguments: ["-k", "-w"],
                monitorExecutableURL: engine.wineBinaryURL
                    .deletingLastPathComponent()
                    .appending(path: "wineserver"),
                monitorPrepareArguments: ["-p5"],
                monitorArguments: ["-w"],
                environment: monitorEnvironment,
                workingDirectoryURL: request.bottle.prefixURL
            ),
            runtimeEvidence: request.runtimeEvidence
        )
    }

    public static func windowsDirectoryPrefix(_ directoryURL: URL, bottle: Bottle) -> String? {
        windowsDirectoryPrefix(directoryURL, prefixURL: bottle.prefixURL)
    }

    public static func windowsDirectoryPrefix(
        _ directoryURL: URL,
        prefixURL: URL
    ) -> String? {
        let driveCURL = prefixURL
            .appending(path: "drive_c", directoryHint: .isDirectory)
            .standardizedFileURL
        let directory = directoryURL.standardizedFileURL
        let driveCPath = driveCURL.path.hasSuffix("/") ? driveCURL.path : driveCURL.path + "/"
        guard directory.path.hasPrefix(driveCPath) else { return nil }
        let relativePath = directory.path.dropFirst(driveCPath.count)
        let windowsPath = relativePath.replacingOccurrences(of: "/", with: "\\")
        return "C:\\" + windowsPath + (windowsPath.hasSuffix("\\") ? "" : "\\")
    }

    public static func preparePlan(
        sessionID: UUID = UUID(),
        engine: EngineDescriptor,
        bottle: Bottle,
        logURL: URL
    ) -> ProcessPlan {
        ProcessPlan(
            sessionID: sessionID,
            executableURL: engine.wineBinaryURL,
            arguments: ["wineboot", "--init"],
            environment: wineEnvironment(bottle: bottle, engine: engine),
            workingDirectoryURL: bottle.prefixURL,
            logURL: logURL
        )
    }

    public static func stopPlan(
        sessionID: UUID = UUID(),
        engine: EngineDescriptor,
        bottle: Bottle,
        logURL: URL
    ) -> ProcessPlan {
        ProcessPlan(
            sessionID: sessionID,
            executableURL: engine.wineBinaryURL,
            arguments: ["wineboot", "--end-session", "--shutdown"],
            environment: wineEnvironment(bottle: bottle, engine: engine),
            workingDirectoryURL: bottle.prefixURL,
            logURL: logURL
        )
    }

    public static func forceStopPlan(
        sessionID: UUID = UUID(),
        engine: EngineDescriptor,
        bottle: Bottle,
        logURL: URL
    ) -> ProcessPlan {
        ProcessPlan(
            sessionID: sessionID,
            executableURL: engine.wineBinaryURL
                .deletingLastPathComponent()
                .appending(path: "wineserver"),
            arguments: ["-k", "-w"],
            environment: wineEnvironment(bottle: bottle, engine: engine),
            workingDirectoryURL: bottle.prefixURL,
            logURL: logURL
        )
    }

    public static func utilityPlan(
        sessionID: UUID = UUID(),
        engine: EngineDescriptor,
        bottle: Bottle,
        arguments: [String],
        logURL: URL
    ) -> ProcessPlan {
        ProcessPlan(
            sessionID: sessionID,
            executableURL: engine.wineBinaryURL,
            arguments: arguments,
            environment: wineEnvironment(bottle: bottle, engine: engine),
            workingDirectoryURL: bottle.prefixURL,
            logURL: logURL
        )
    }

    static func wineEnvironment(
        bottle: Bottle,
        engine: EngineDescriptor,
        overrides: [String: String] = [:]
    ) -> [String: String] {
        let inheritedEnvironment = ProcessInfo.processInfo.environment
        var environment = Dictionary(
            uniqueKeysWithValues: inheritedEnvironment.compactMap { key, value in
                Self.inheritedEnvironmentKeys.contains(key)
                    ? (key, value)
                    : nil
            }
        )
        environment["WINEPREFIX"] = bottle.prefixURL.path
        environment["WINEDEBUG"] = inheritedEnvironment["WINEDEBUG"]
            ?? "fixme-all"
        environment["MVK_CONFIG_LOG_LEVEL"] = inheritedEnvironment["MVK_CONFIG_LOG_LEVEL"]
            ?? "0"
        if let timeZone = inheritedEnvironment["TZ"]
            ?? wineCompatibleTimeZoneIdentifier() {
            environment["TZ"] = timeZone
        }
        switch bottle.enhancedSync {
        case .automatic:
            if engine.capabilities.contains(.msync) {
                environment["WINEMSYNC"] = "1"
                environment["WINEESYNC"] = "1"
            } else if engine.capabilities.contains(.esync) {
                environment["WINEESYNC"] = "1"
            }
        case .none:
            break
        case .esync:
            if engine.capabilities.contains(.esync) {
                environment["WINEESYNC"] = "1"
            }
        case .msync:
            if engine.capabilities.contains(.msync) {
                environment["WINEMSYNC"] = "1"
                environment["WINEESYNC"] = "1"
            }
        }
        if bottle.metalHUDEnabled {
            environment["MTL_HUD_ENABLED"] = "1"
        }
        if bottle.metalTraceEnabled {
            environment["METAL_CAPTURE_ENABLED"] = "1"
        }
        if bottle.graphicsBackend == .dxmt {
            environment["WINEDLLOVERRIDES"] = "dxgi,d3d9,d3d10core,d3d11=b"
        }
        environment.merge(overrides, uniquingKeysWith: { _, replacement in replacement })
#if DEBUG
        if environment.removeValue(forKey: "STILL_ENABLE_DXMT_DIAGNOSTIC_SHIM") == "1",
           bottle.graphicsBackend == .dxmt {
            let bridgeURL = dxmtDiagnosticShimURL(for: engine)
            if FileManager.default.fileExists(atPath: bridgeURL.path) {
                environment["DYLD_INSERT_LIBRARIES"] = bridgeURL.path
            }
        }
#else
        environment.removeValue(forKey: "STILL_ENABLE_DXMT_DIAGNOSTIC_SHIM")
#endif
        return environment
    }

    /// Returns a host time zone that Wine 11.14 can map to a Windows time zone.
    ///
    /// Alberta moved to permanent UTC-6 on 2026-11-01. Wine finds no Windows
    /// zone with that rule for `America/Edmonton`, leaves `TimeZoneKeyName`
    /// empty, and ICU in Chromium-based clients then reports `Etc/Unknown`.
    /// `America/Regina` has the same permanent UTC-6 rule and maps to
    /// "Canada Central Standard Time". The rule is read through libc, the same
    /// tzdata Wine reads; Foundation's ICU copy can lag behind it. Older tzdata
    /// that still switches between MST and MDT keeps the host zone.
    static func wineCompatibleTimeZoneIdentifier(
        hostIdentifier: String = TimeZone.current.identifier,
        now: Date = Date(),
        utcOffset: (Date) -> Int? = hostUTCOffset
    ) -> String? {
        let halfYearLater = now.addingTimeInterval(182 * 24 * 60 * 60)
        guard hostIdentifier == "America/Edmonton",
              utcOffset(now) == -6 * 3600,
              utcOffset(halfYearLater) == -6 * 3600 else {
            return nil
        }
        return "America/Regina"
    }

    static func hostUTCOffset(_ date: Date) -> Int? {
        var seconds = time_t(date.timeIntervalSince1970)
        var components = tm()
        guard localtime_r(&seconds, &components) != nil else { return nil }
        return components.tm_gmtoff
    }

    static func dxmtDiagnosticShimURL(for engine: EngineDescriptor) -> URL {
        engine.wineBinaryURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "lib/wine/x86_64-unix/libstill-dxmt-macdrv-bridge.dylib")
    }

    private static let inheritedEnvironmentKeys: Set<String> = [
        "DISPLAY",
        "HOME",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "LOGNAME",
        "PATH",
        "SHELL",
        "TMPDIR",
        "USER"
    ]
}
