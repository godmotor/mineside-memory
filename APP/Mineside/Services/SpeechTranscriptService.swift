//
//  SpeechTranscriptService.swift
//  Mineside/Services
//
//  把一段音频转成文字（本地 whisper.cpp，不联网）。
//
//  用在哪：语音气泡上的「转文字」。她说话时 `content` 本来就有字，走的是
//  「展开」；只有纯音频（别人发来的语音、或者没有文字只有音轨的消息）
//  才真的需要识别。
//
//  为什么不用 `WhisperASRProvider`：那是七域里的「耳」，要经过 ProviderRegistry
//  和事件流。界面上点一下按钮就识别一句话，走那条路等于为了看一眼字先建一次
//  运行时。两者用的是同一个 whisper-cli 和同一份模型，结果一样。
//

import Foundation

enum SpeechTranscriptService {

    /// whisper.cpp 的模型。按「同准确率里最小」排：
    ///
    ///   small-q5_1  181MB  CER 0.04  2.8s   ← 默认
    ///   small       465MB  CER 0.04  2.8s
    ///   base-q5_1    57MB  CER 0.08  1.4s
    ///   tiny         74MB  CER 0.16  1.1s（「会议室」会听成「会议时」，只能当命令词用）
    ///
    /// q5 量化把 small 从 465MB 压到 181MB，中文短句的识别结果逐字相同，
    /// 所以没有理由再加载 fp16 的那份。
    static var modelPath: String? {
        let candidates = [
            NSString(string: "~/models/ggml-small-q5_1.bin").expandingTildeInPath,
            NSString(string: "~/models/ggml-small.bin").expandingTildeInPath,
            NSString(string: "~/models/ggml-base-q5_1.bin").expandingTildeInPath,
            NSString(string: "~/models/ggml-base.bin").expandingTildeInPath,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// 识别一句话。失败返回 nil（界面显示「没听清」，不编内容）。
    static func transcribe(audioPath: String) async -> String? {
        guard FileManager.default.fileExists(atPath: audioPath) else { return nil }
        guard let model = modelPath else { return nil }
        guard let cli = locateCLI() else { return nil }

        var args = [
            "-m", model,
            "-t", "4",
            "-nt",                  // 不要时间戳，只要纯文本
            "--no-prints",
            "-l", "zh",
            "-f", audioPath,
            // 中文模型默认吐繁体，靠这句拉到简体（实测同一段音频差别明显）
            "-p", "以下是普通话的句子，请用简体中文输出。",
        ]
        args.append(contentsOf: ["-np"])   // 关闭额外打印，避免污染 stdout

        let output = await run(cli, args, timeout: 120)
        guard let output else { return nil }
        let text = output
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func locateCLI() -> String? {
        for c in ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"] {
            if FileManager.default.isExecutableFile(atPath: c) { return c }
        }
        return nil
    }

    private static func run(_ executable: String, _ args: [String], timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = args
                let outPipe = Pipe(), errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe

                do { try p.run() } catch {
                    cont.resume(returning: nil)
                    return
                }
                // 卡住不能把线程一直占着
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()

                guard p.terminationStatus == 0 else {
                    cont.resume(returning: nil); return
                }
                cont.resume(returning: String(data: data, encoding: .utf8))
            }
        }
    }
}
