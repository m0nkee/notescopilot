import Foundation
import CryptoKit

// Compile with the application sources (excluding main.swift) and AppDelegateStub.
// Arguments: synthetic cases JSON, private results directory. No note or user prompt is read.
@main struct ExplainEvaluation {
    struct Example: Codable { let selection, title, before, after, rubric: String }
    struct Trial: Codable { let index, arm: Int; let answer: String }
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 3 else { print("Usage: evaluate-explain CASES.json OUTPUT"); exit(2) }
        let input = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let cases = try JSONDecoder().decode([Example].self, from: input)
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let prefs = UserDefaults(suiteName: "local.notescopilot.app"),
              let data = prefs.data(forKey: ProfileStore.key) else { print("Configure a model profile first."); exit(2) }
        let profiles = try JSONDecoder().decode([ModelProfile].self, from: data)
        let active = prefs.string(forKey: ProfileStore.activeKey).flatMap(UUID.init(uuidString:))
        guard let profile = profiles.first(where: { $0.id == active }) ?? profiles.first,
              let base = Config.apiBase(profile.baseURL) else { throw CocoaError(.fileReadUnknown) }
        let config = AIRequestConfiguration(baseURL: base, apiKey: profile.apiKey, model: profile.model,
            systemPrompt: Config.defaultSystem, temperature: AIRequestConfiguration.temperatureIsSupported(for: profile.model) ? 0 : nil,
            maxTokens: 2048, reasoningEffort: .low, profileIdentity: "synthetic")
        let manifest = output.appendingPathComponent("configuration.json")
        let configRecord = ["model": config.model, "effort": "low", "max_tokens": "2048",
                            "temperature": config.temperature.map { String($0) } ?? "omitted",
                            "casesSHA256": SHA256.hash(data: input).map { String(format: "%02x",$0) }.joined()]
        if FileManager.default.fileExists(atPath: manifest.path) {
            guard try JSONDecoder().decode([String:String].self, from: Data(contentsOf: manifest)) == configRecord else {
                print("Use a new output directory for this configuration."); exit(2)
            }
        } else {
            guard try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty else {
                print("Use an empty directory for a new evaluation."); exit(2)
            }
            try JSONEncoder().encode(configRecord).write(to: manifest, options: .atomic)
        }
        let jobs = cases.indices.flatMap { index in (0...2).map { (index, $0) } }.shuffled()
        print("Model \(config.model), temperature \(String(describing: config.temperature)), max_tokens 2048, effort low")
        for offset in stride(from: 0, to: jobs.count, by: 4) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, arm) in jobs[offset..<min(offset + 4, jobs.count)] {
                    let url = output.appendingPathComponent("\(index)-\(arm).json")
                    if FileManager.default.fileExists(atPath: url.path) { continue }
                    group.addTask {
                        let item = cases[index]
                        let all = ExplainReference(application: "Notes", title: item.title, before: item.before, after: item.after)
                        var answer = ""
                        for attempt in 0..<3 {
                            do {
                                answer = try await AIService.complete(instruction: "请简要解释以下内容的关键概念与逻辑。",
                            context: item.selection, contextKind: .selection, configuration: config,
                            reference: all.choosing(.init(source: arm > 0, title: true, nearby: arm == 2)))
                                break
                            } catch {
                                if attempt < 2 { try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000) }
                            }
                        }
                        guard !answer.isEmpty else { print("Unanswered case \(index + 1), arm \(arm)"); return }
                        try JSONEncoder().encode(Trial(index: index, arm: arm, answer: answer)).write(to: url, options: .atomic)
                    }
                }
                try await group.waitForAll()
            }
        }
        let count = jobs.filter { i, arm in
            FileManager.default.fileExists(atPath: output.appendingPathComponent("\(i)-\(arm).json").path)
        }.count
        print("\(count)/\(jobs.count) responses")
        if count != jobs.count { exit(1) }
    }
}
