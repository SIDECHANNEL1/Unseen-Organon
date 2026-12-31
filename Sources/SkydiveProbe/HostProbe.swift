import Darwin
import Foundation

enum HostProbe {
    static func collect() async -> HostReport {
        let swVersResult = await ProcessRunner.run(executablePath: "/usr/bin/sw_vers")
        let parsedSwVers = parseSwVers(swVersResult.stdout)

        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let fallbackVersion = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"

        let architecture: String = {
            #if arch(arm64)
            return sysctlString("hw.machine") ?? "arm64"
            #elseif arch(x86_64)
            return sysctlString("hw.machine") ?? "x86_64"
            #else
            return sysctlString("hw.machine") ?? "unknown"
            #endif
        }()

        let hwModel = sysctlString("hw.model") ?? "unknown"
        let chip = sysctlString("machdep.cpu.brand_string") ?? "unknown"
        let memoryBytes = ProcessInfo.processInfo.physicalMemory
        let freeDiskBytes = queryFreeDiskBytes()

        return HostReport(
            productName: parsedSwVers.productName ?? "macOS",
            osVersion: parsedSwVers.productVersion ?? fallbackVersion,
            osBuild: parsedSwVers.buildVersion ?? "unknown",
            swVersRaw: swVersResult.combinedTrimmedOutput,
            architecture: architecture,
            hwModel: hwModel,
            chip: chip,
            logicalCores: ProcessInfo.processInfo.activeProcessorCount,
            memoryBytes: memoryBytes,
            freeDiskBytes: freeDiskBytes,
            currentLocale: Locale.current.identifier,
            preferredLanguages: Locale.preferredLanguages
        )
    }

    private static func parseSwVers(_ raw: String) -> (productName: String?, productVersion: String?, buildVersion: String?) {
        var productName: String?
        var productVersion: String?
        var buildVersion: String?

        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "ProductName":
                productName = value
            case "ProductVersion":
                productVersion = value
            case "BuildVersion":
                buildVersion = value
            default:
                break
            }
        }
        return (productName, productVersion, buildVersion)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        if let nulIndex = buffer.firstIndex(of: 0) {
            buffer = Array(buffer[..<nulIndex])
        }
        let decoded = String(decoding: buffer.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    private static func queryFreeDiskBytes() -> Int64 {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let values = try? homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let available = values.volumeAvailableCapacity, available > 0 {
                return Int64(available)
            }
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let freeNumber = attrs[.systemFreeSize] as? NSNumber {
            return freeNumber.int64Value
        }
        return -1
    }
}
