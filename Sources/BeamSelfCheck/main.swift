import Foundation

var duration: Double = 60.0
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--duration"), idx + 1 < args.count,
   let parsed = Double(args[idx + 1]), parsed > 0 {
    duration = parsed
}

let code = args.contains("--sharpness") ? SharpnessReport.run(arguments: args) : LocalUDPSelfCheck.run(durationSeconds: duration)
Foundation.exit(code)
