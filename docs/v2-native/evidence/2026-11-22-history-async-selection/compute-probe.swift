import CoreML
import Foundation
import Vision
let started = ContinuousClock.now
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.automaticallyDetectsLanguage = true
request.usesLanguageCorrection = true
let cpuOnly = CommandLine.arguments[1] == "cpu"
var stages: [String] = []
if cpuOnly {
    for (stage, devices) in try request.supportedComputeStageDevices {
        guard let cpu = devices.first(where: { if case .cpu = $0 { true } else { false } }) else { fatalError("CPU not supported") }
        request.setComputeDevice(cpu, for: stage)
        stages.append(stage.rawValue)
    }
}
let url = URL(fileURLWithPath: CommandLine.arguments[2])
try VNImageRequestHandler(url: url, options: [:]).perform([request])
let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
let elapsed = started.duration(to: .now).components
let report: [String: Any] = ["mode": cpuOnly ? "cpu" : "automatic", "cpuStages": stages.sorted(), "contains7429": text.contains("7429"), "textBytes": text.utf8.count, "elapsedMilliseconds": elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000]
print(String(data: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), encoding: .utf8)!)
