import Foundation
import Darwin

private var signalSources: [DispatchSourceSignal] = []
private let signalCleanupQueue = DispatchQueue(label: "e2e.signal.cleanup")

func installCleanupSignals() {
    atexit {
        ProcessRegistry.shared.cleanupAll()
    }
    for (sig, exitCode) in [(SIGINT, Int32(130)), (SIGTERM, Int32(143))] {
        Darwin.signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signalCleanupQueue)
        source.setEventHandler {
            ProcessRegistry.shared.cleanupAll()
            _exit(exitCode)
        }
        source.resume()
        signalSources.append(source)
    }
}

struct CLIArgs {
    var tier: String = "all"
    var repoRoot: String = FileManager.default.currentDirectoryPath
    var strict: Bool = false
    var skipBuild: Bool = false
    var withTCC: Bool = false
    var reportPath: String? = nil

    static func parse(_ args: [String]) -> CLIArgs {
        var parsed = CLIArgs()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--tier":
                if i + 1 < args.count { parsed.tier = args[i + 1]; i += 1 }
            case "--repo-root":
                if i + 1 < args.count { parsed.repoRoot = args[i + 1]; i += 1 }
            case "--strict":
                parsed.strict = true
            case "--skip-build":
                parsed.skipBuild = true
            case "--with-tcc":
                parsed.withTCC = true
            case "--report":
                if i + 1 < args.count { parsed.reportPath = args[i + 1]; i += 1 }
            default:
                break
            }
            i += 1
        }
        return parsed
    }
}

installCleanupSignals()
let cli = CLIArgs.parse(CommandLine.arguments)
let ctx = E2EContext(repoRoot: cli.repoRoot, strict: cli.strict, skipBuild: cli.skipBuild, withTCC: cli.withTCC)

let selectedTiers: [Int]
switch cli.tier.lowercased() {
case "1": selectedTiers = [1]
case "2": selectedTiers = [2]
case "3": selectedTiers = [3]
case "4": selectedTiers = [4]
case "all": selectedTiers = [1, 2, 3, 4]
default:
    fputs("Invalid --tier '\(cli.tier)'. Expected 1|2|3|4|all\n", stderr)
    exit(2)
}

var allResults: [E2ETestResult] = []
let suiteStart = DispatchTime.now().uptimeNanoseconds

for t in selectedTiers {
    print("=== Running Tier \(t) ===")
    let tierResults: [E2ETestResult]
    switch t {
    case 1: tierResults = Tier1Tests.runAll(ctx: ctx)
    case 2: tierResults = Tier2Tests.runAll(ctx: ctx)
    case 3: tierResults = Tier3Tests.runAll(ctx: ctx)
    case 4: tierResults = Tier4Tests.runAll(ctx: ctx)
    default: tierResults = []
    }
    for r in tierResults {
        let dur = String(format: "%.1fms", r.durationMs)
        print("[\(r.status.label)] [T\(r.tier)/\(r.feature.rawValue)] \(r.id): \(r.name) (\(dur)) — \(r.details)")
        fflush(stdout)
    }
    allResults.append(contentsOf: tierResults)
}

let totalMs = Double(DispatchTime.now().uptimeNanoseconds - suiteStart) / 1_000_000.0
let passCount = allResults.filter { if case .pass = $0.status { return true }; return false }.count
let failCount = allResults.filter { if case .fail = $0.status { return true }; return false }.count
let skipCount = allResults.filter { if case .skipPending = $0.status { return true }; return false }.count

print("\n=== E2E Summary (mode: \(cli.strict ? "strict" : "auto"), total time: \(String(format: "%.2fs", totalMs / 1000.0))) ===")
for t in selectedTiers {
    let sub = allResults.filter { $0.tier == t }
    let p = sub.filter { if case .pass = $0.status { return true }; return false }.count
    let f = sub.filter { if case .fail = $0.status { return true }; return false }.count
    let s = sub.filter { if case .skipPending = $0.status { return true }; return false }.count
    print("  Tier \(t): total=\(sub.count), PASS=\(p), FAIL=\(f), SKIP=\(s)")
}
print("  OVERALL: total=\(allResults.count), PASS=\(passCount), FAIL=\(failCount), SKIP=\(skipCount)")

if let reportPath = cli.reportPath {
    let jsonItems: [[String: Any]] = allResults.map { r in
        let statusStr: String
        let milestone: String
        switch r.status {
        case .pass:
            statusStr = "PASS"; milestone = ""
        case .fail:
            statusStr = "FAIL"; milestone = ""
        case .skipPending(let m, _):
            statusStr = "SKIP"; milestone = m
        }
        return [
            "id": r.id,
            "tier": r.tier,
            "feature": r.feature.rawValue,
            "name": r.name,
            "status": statusStr,
            "pendingMilestone": milestone,
            "durationMs": r.durationMs,
            "details": r.details
        ]
    }
    let payload: [String: Any] = [
        "mode": cli.strict ? "strict" : "auto",
        "tier": cli.tier,
        "total": allResults.count,
        "passed": passCount,
        "failed": failCount,
        "skipped": skipCount,
        "durationMs": totalMs,
        "results": jsonItems
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
        let url = URL(fileURLWithPath: reportPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        print("JSON report written to: \(reportPath)")
    }
}

ProcessRegistry.shared.cleanupAll()
exit(failCount == 0 ? 0 : 1)
