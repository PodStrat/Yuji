import Foundation

/// Only the description and validation feedback reach the model. File bytes stay in the sandbox path.
enum FileScriptLoop {
  typealias Generate = @Sendable (_ feedback: String) async throws -> String
  typealias Attempt = @MainActor @Sendable (_ number: Int, _ limit: Int) -> Void
  static let limit = 5
  // One shared deadline across generation, validation and repair. A slower round may borrow time.
  static let timeLimit: Duration = .seconds(limit * 50)

  static func separateOutputs(_ request: String) -> Bool {
    request.range(of: #"(?i)逐个|逐份|分别|各自|独立(?:保存|输出|处理)|每(?:一)?(?:个|份)文件内|(?:不要|不用|不需(?:要)?|不|别)(?:再)?(?:合并|拼接)|\b(?:individually|separately|one by one|each file|do not merge)\b"#,
      options: .regularExpression) != nil
  }

  static func combines(_ request: String) -> Bool {
    guard !separateOutputs(request) else { return false }
    return request.range(of: #"(?i)合并(?!重复行|单元格)|拼接|拼成|汇总到|汇总成|合成一|(?:拼|合成)(?:为|成)?(?:一张|一个)?长图|整合成|合为一|合在一起|拼在一起|并成一|组合成|\b(?:merge|combine|concatenate|stitch)\b|join\s+(?:the|these|all)\b"#,
      options: .regularExpression) != nil
  }

  struct Verified: Sendable {
    let script: PythonScript
    let output: AuditedFile?
    let repairedAudit: Bool
    let repairedDraft: Bool
    let repairRounds: Int
  }

  /// Owned sequentially by one FileScriptLoop or FileBatch invocation.
  final class Session: @unchecked Sendable {
    let instruction: String
    let many: Bool
    let inputTypes: String
    let timeout: Duration
    let attempt: Attempt
    let generate: Generate

    private let startTime = ContinuousClock.now
    private(set) var roundsUsed = 0
    private var failures: [String: Error] = [:]
    private var ledger: [String] = []
    private var rawDraftByCode: [String: String] = [:]
    private(set) var lastPreflightValid: PythonScript?
    private(set) var failedInRealAudit = false
    private(set) var exhausted = false

    init(instruction: String, many: Bool, inputTypes: String = "", timeout: Duration = FileScriptLoop.timeLimit,
      attempt: @escaping Attempt = { _, _ in }, generate: @escaping Generate
    ) {
      self.instruction = instruction
      self.many = many
      self.inputTypes = inputTypes
      self.timeout = timeout
      self.attempt = attempt
      self.generate = generate
    }

    var canRepair: Bool {
      !exhausted && roundsUsed < FileScriptLoop.limit && PythonSandbox.available
        && startTime.duration(to: .now) < timeout
    }

    func markExhausted() {
      exhausted = true
    }

    private var remainingTimeout: Duration {
      let elapsed = startTime.duration(to: .now)
      return elapsed < timeout ? timeout - elapsed : .zero
    }

    func prepare(trial: @escaping @Sendable (PythonScript) async throws -> AuditedFile? = { _ in nil }) async throws -> Verified {
      try await runWithTimeout {
        try await self.loop(initialFeedback: "", trial: trial)
      }
    }

    func recordRuntimeFailure(script: PythonScript, error: Error) {
      let raw = rawDraftByCode[script.code] ?? script.code
      failures[raw] = error
      failures[script.code] = error
      if error is FileAuditFailure { failedInRealAudit = true }
      appendLedger(round: max(1, roundsUsed), stage: "real input and output audit", error: error, source: script.code)
    }

    func repairFromFailure(script: PythonScript, initialError: Error,
      trial: @escaping @Sendable (PythonScript) async throws -> AuditedFile?
    ) async throws -> Verified {
      recordRuntimeFailure(script: script, error: initialError)
      let feedback = buildFeedback(stage: "real input and output audit", error: initialError, code: script.code)
      return try await runWithTimeout {
        try await self.loop(initialFeedback: feedback, trial: trial)
      }
    }

    private func runWithTimeout(_ work: @escaping @Sendable () async throws -> Verified) async throws -> Verified {
      try Task.checkCancellation()
      _ = try FileRequirements(instruction)
      let budget = remainingTimeout
      guard budget > .zero else {
        throw VoiceError("生成脚本超时，已停止。请简化要求后重试。")
      }
      let (stream, continuation) = AsyncStream<Result<Verified, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
      let worker = Task {
        do {
          let value = try await work()
          continuation.yield(.success(value))
        } catch { continuation.yield(.failure(error)) }
      }
      let timer = Task {
        do { try await Task.sleep(for: budget) } catch { return }
        continuation.yield(.failure(VoiceError("生成脚本超时，已停止。请简化要求后重试。")))
      }
      defer { worker.cancel(); timer.cancel(); continuation.finish() }
      for await result in stream {
        try Task.checkCancellation()
        return try result.get()
      }
      throw CancellationError()
    }

    private func loop(initialFeedback: String,
      trial: @Sendable (PythonScript) async throws -> AuditedFile?
    ) async throws -> Verified {
      var feedback = initialFeedback
      while roundsUsed < FileScriptLoop.limit {
        try Task.checkCancellation()
        let round = roundsUsed + 1
        roundsUsed = round
        await attempt(round, FileScriptLoop.limit)
        let draft = try await generate(feedback).trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        guard draft != "UNSUPPORTED" else {
          exhausted = true
          throw VoiceError("暂不支持这个文件操作，未生成脚本")
        }
        if let previous = failures[draft] {
          exhausted = true
          if let failure = previous as? FileAuditFailure { throw FileAuditFailure(failure.reason + "。脚本重复，已停止", dimension: failure.dimension) }
          throw VoiceError("脚本重复，已停止。\(previous.localizedDescription)")
        }
        var code = draft
        var stage = "source validation"
        do {
          let candidate = try PythonScript(draft, instruction: instruction, inputTypes: inputTypes)
          guard candidate.combinesFiles == many else {
            throw VoiceError(many ? "合并文件需要 def process_many(files)" : "逐个处理需要 def process(data)")
          }
          let script = try await candidate.repairingDraft()
          code = script.code
          rawDraftByCode[code] = draft
          if let previous = failures[code] {
            exhausted = true
            if let failure = previous as? FileAuditFailure { throw FileAuditFailure(failure.reason + "。脚本重复，已停止", dimension: failure.dimension) }
            throw VoiceError("脚本重复，已停止。\(previous.localizedDescription)")
          }
          stage = "sandbox preflight"
          try await script.preflight(requireProgress: true)
          try Task.checkCancellation()
          lastPreflightValid = script
          stage = "real input and output audit"
          let output = try await trial(script)
          return Verified(
            script: script,
            output: output,
            repairedAudit: failures.values.contains { $0 is FileAuditFailure },
            repairedDraft: code != candidate.code || round > 1,
            repairRounds: round - 1
          )
        } catch is CancellationError { throw CancellationError() }
        catch let empty as EmptyFileResult { throw empty }
        catch let limit as ScriptResourceLimit { throw limit }
        catch let issue as ScriptPackageIssue { throw issue }
        catch {
          try Task.checkCancellation()
          if stage == "real input and output audit" { failedInRealAudit = true }
          if stage == "real input and output audit", error is VoiceError { throw error }
          // System I/O errors may include a private path and cannot be fixed by rewriting Python.
          guard error is VoiceError || error is FileAuditFailure || error is ScriptDiagnostic else { throw error }
          let issue = error.localizedDescription
          failures[draft] = error
          if code != draft { failures[code] = error }
          appendLedger(round: round, stage: stage, error: error, source: code)
          guard round < FileScriptLoop.limit, PythonSandbox.available else {
            exhausted = true
            if let failure = error as? FileAuditFailure {
              throw FileAuditFailure("第\(round)轮，\(failure.reason)", dimension: failure.dimension, retryable: failure.retryable)
            }
            throw VoiceError("脚本验证未通过（第\(round)轮）\(issue)")
          }
          feedback = buildFeedback(stage: stage, error: error, code: code)
        }
      }
      exhausted = true
      throw VoiceError("脚本验证未通过，已停止")
    }

    private func appendLedger(round: Int, stage: String, error: Error, source: String) {
      let tag: String
      let summary: String
      if let diagnostic = error as? ScriptDiagnostic {
        tag = diagnostic.kind
        summary = diagnostic.feedback(source: source).replacingOccurrences(of: "\n", with: " ")
      } else if let audit = error as? FileAuditFailure {
        tag = audit.dimension ?? "AuditFailure"
        summary = audit.reason
      } else {
        tag = "ValidationError"
        summary = error.localizedDescription
      }
      let entry = "- Round \(round) [\(stage)] \(tag): \(String(summary.prefix(180)))"
      if ledger.count >= FileScriptLoop.limit {
        ledger.removeFirst()
      }
      ledger.append(entry)
    }

    private func buildFeedback(stage: String, error: Error, code: String) -> String {
      let round = max(1, roundsUsed)
      let issue = error.localizedDescription
      let detail = (error as? ScriptDiagnostic)?.feedback(source: code) ?? String(issue.prefix(300))
      let history = ledger.isEmpty ? "" : "\nFailure history (do not repeat these mistakes):\n" + ledger.joined(separator: "\n")
      return """

        Previous attempt (failed during \(stage)):
        \(code.prefix(5000))\(history)
        Attempt \(round) failed during \(stage) with this exact error:
        \(detail)
        You MUST fix this failing line and return the COMPLETE corrected Python 3.13 program. Keep working parts. Never hide exceptions or return a placeholder. Do not repeat any failed program.
        """
    }
  }

  /// Bound the caller's wait even if an inference backend does not cooperate with cancellation.
  /// The worker may validate copies, but it cannot publish files.
  static func prepare(instruction: String, many: Bool, inputTypes: String = "", timeout: Duration = timeLimit,
    attempt: @escaping Attempt = { _, _ in }, generate: @escaping Generate,
    trial: @escaping @Sendable (PythonScript) async throws -> AuditedFile? = { _ in nil }
  ) async throws -> Verified {
    let session = Session(instruction: instruction, many: many, inputTypes: inputTypes,
                          timeout: timeout, attempt: attempt, generate: generate)
    return try await session.prepare(trial: trial)
  }
}

struct FileBatchResult {
  var program: PythonScript?
  var outputs: [TaskFile.Result] = []
  var failures: [String] = []
  var emptyCount = 0
  var cancelled = false
  var stopped: String?
  private(set) var auditChecks: [String: Int] = [:]
  var auditFailures = 0
  var repairedAudit = false
  var repairedDraft = false
  var repairRounds = 0
  let total: Int
  let combined: Bool

  var successful: Bool { !outputs.isEmpty && failures.isEmpty && stopped == nil && !cancelled }

  mutating func record(_ output: TaskFile.Result, checks: [String]) {
    outputs.append(output)
    for check in Set(checks) { auditChecks[check, default: 0] += 1 }
  }

  var auditSummary: String? {
    var lines: [String] = []
    if !outputs.isEmpty {
      let items = auditChecks.keys.sorted().map { key in
        let count = auditChecks[key] ?? 0
        return count == outputs.count ? key : "\(key)（\(count) 份）"
      }
      lines.append("已检查 \(outputs.count) 份结果的格式和可读性。")
      if items.isEmpty { lines.append("仅做了基础检查，未核对具体内容。") }
      else { lines.append("还核对了" + items.joined(separator: "、") + "。") }
      if repairedAudit { lines.append("发现问题后已自动修正脚本并重新核对。") }
      else if repairedDraft { lines.append("脚本已自动修正并通过验证。") }
    }
    if auditFailures > 0 { lines.append("\(auditFailures) 份结果未通过审计，未保存。") }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
  var summary: String {
    if let stopped { return stopped }
    let prefix = cancelled ? "已取消，" : ""
    if combined && successful { return "已将 \(total) 个文件合并为 1 个文件" }
    if (total == 1 || combined) && !cancelled, let failure = failures.first { return failure }
    return "\(prefix)已保存 \(outputs.count) 个，失败 \(failures.count) 个"
  }
  var historySummary: String {
    var lines = ["选中 \(total) 个文件", summary]
    if total > 1 && !combined { lines.append(contentsOf: failures) }
    return lines.joined(separator: "\n")
  }
}

enum FileBatch {
  typealias Begin = @MainActor @Sendable (_ input: String, _ index: Int, _ total: Int) -> Void

  @concurrent static func snapshot(_ paths: [String]) async -> [TaskFile] {
    var files: [TaskFile] = []
    files.reserveCapacity(paths.count)
    for path in paths {
      guard !Task.isCancelled else { return [] }
      files.append(TaskFile(path: path))
    }
    return files
  }

  static func inputTypes(_ files: [TaskFile]) -> String {
    Set(files.lazy.map { $0.url.pathExtension.lowercased() }.filter(InputProfile.supportedExtensions.contains))
      .sorted().joined(separator: ", ")
  }

  static func run(files: [TaskFile], instruction: String,
    generate: @escaping FileScriptLoop.Generate, attempt: @escaping FileScriptLoop.Attempt = { _, _ in },
    begin: @escaping Begin = { _, _, _ in }, progress: @escaping TaskFile.Progress = { _ in }
  ) async -> FileBatchResult {
    let many = FileScriptLoop.combines(instruction)
    var result = FileBatchResult(total: files.count, combined: many)
    guard !files.isEmpty, !many || files.count > 1 else {
      result.stopped = many ? "合并操作需要至少两个文件" : "请先在 Finder 中选中文件"
      return result
    }
    // Independent files share a single validated program and repair budget, audited on real inputs.
    let tasks = many ? 1 : files.count
    let session = FileScriptLoop.Session(instruction: instruction, many: many,
      inputTypes: inputTypes(files), attempt: attempt, generate: generate)
    do {
      for index in 0..<tasks {
        try Task.checkCancellation()
        let file = files[index]
        let input = many ? "合并 \(files.count) 个文件" : file.url.lastPathComponent
        if result.program != nil {
          await begin(input, index + 1, tasks)
        }
        do {
          var checks: [String] = []
          let output = try await file.exportCopy(progress: progress) { copy in
            let audited: AuditedFile
            let suffix: String
            if let script = result.program {
              do {
                audited = try await transform(script, copy: copy, files: files, progress: progress)
                suffix = script.format.rawValue
              } catch {
                if isRepairable(error), session.canRepair {
                  do {
                    let repaired = try await session.repairFromFailure(script: script, initialError: error) { candidate in
                      await begin(input, index + 1, tasks)
                      return try await transform(candidate, copy: copy, files: files, progress: progress)
                    }
                    guard let value = repaired.output else { throw VoiceError("未收到验证结果") }
                    result.program = repaired.script
                    result.repairedAudit = result.repairedAudit || repaired.repairedAudit || (error is FileAuditFailure)
                    result.repairedDraft = result.repairedDraft || repaired.repairedDraft
                    result.repairRounds = repaired.repairRounds
                    audited = value
                    suffix = repaired.script.format.rawValue
                  } catch is CancellationError { throw CancellationError() }
                  catch let issue as ScriptPackageIssue { throw issue }
                  catch let limit as ScriptResourceLimit { throw limit }
                  catch {
                    session.markExhausted()
                    throw error
                  }
                } else {
                  throw error
                }
              }
            } else {
              // Keep the exact audited bytes within the shared generation/repair budget. Never execute twice to save.
              let verified = try await session.prepare { script in
                await begin(input, index + 1, tasks)
                return try await transform(script, copy: copy, files: files, progress: progress)
              }
              guard let value = verified.output else { throw VoiceError("未收到验证结果") }
              result.program = verified.script
              result.repairedAudit = verified.repairedAudit
              result.repairedDraft = verified.repairedDraft
              result.repairRounds = verified.repairRounds
              audited = value
              suffix = verified.script.format.rawValue
            }
            checks = audited.checks
            return (suffix, audited.data)
          }
          result.record(output, checks: checks)
        } catch is CancellationError { throw CancellationError() }
        catch {
          if error is FileAuditFailure { result.auditFailures += 1 }
          if error is EmptyFileResult { result.emptyCount += 1 }
          let label = tasks > 1 ? file.url.lastPathComponent + " · " : ""
          result.failures.append(label + error.localizedDescription)
          if error is ScriptPackageIssue { result.stopped = error.localizedDescription; break }
          if error is ScriptResourceLimit && tasks > 1 {
            result.stopped = "任务超时或资源不足，已停止。已保存 \(result.outputs.count) 个"
            break
          }
          if tasks == 1 { break }
          if result.program == nil {
            let timedOut = (error as? VoiceError)?.message.contains("超时") == true
            if !timedOut, session.failedInRealAudit, let fallback = session.lastPreflightValid {
              result.program = fallback
            } else {
              result.stopped = error.localizedDescription
              break
            }
          }
        }
      }
    } catch is CancellationError { result.cancelled = true }
    catch { result.stopped = error.localizedDescription }
    return result
  }

  private static func isRepairable(_ error: Error) -> Bool {
    if error is ScriptDiagnostic { return true }
    if let audit = error as? FileAuditFailure { return audit.retryable }
    return false
  }

  private static func transform(_ script: PythonScript, copy: Data, files: [TaskFile],
    progress: TaskFile.Progress
  ) async throws -> AuditedFile {
    let additional = script.combinesFiles ? files.count - 1 : 0
    let data = try await script.run(on: copy, additionalCount: additional, load: { index, remaining in
      try files[index + 1].additionalCopy(remaining: remaining)
    }, progress: progress)
    if script.combinesFiles {
      for file in files.dropFirst() { try Task.checkCancellation(); try file.verifyUnchanged() }
    }
    return data
  }
}
