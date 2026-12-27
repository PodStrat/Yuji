import Foundation

@main struct SpeechTextPolicyChecks {
  static func main() {
    let routeCases: [(String, FileVoiceIntent.Route)] = [
      ("不用合并逐个转成 PNG", .operation), ("不用合并，逐个转成 PNG", .operation),
      ("把三张图都改成 JPG 格式的", .operation), ("把这三张图修改成 PNG", .operation), ("把照片换成 WebP", .operation),
      ("将图片长边缩小到 800 像素以内，输出小于 90 KB 的 JPG。", .operation), ("把这三个文件给合并，成为一个长图。", .operation),
      ("不要修改尺寸压缩到 150KB", .operation), ("不要修改尺寸，压缩到 150KB", .operation),
      ("把照片压成 JPG，不用翻译文件名", .operation), ("Do not merge, convert to PNG", .operation),
      ("不用合并", .blocked), ("不要压缩照片", .blocked), ("取消操作，逐个转成 PNG", .blocked),
      ("把照片转成 PNG，再翻译内容", .blocked), ("翻成日语", .blocked),
      ("把这些照片剪裁一下", .classify), ("“把这些照片转成 PNG”", .blocked),
      ("不要修改尺寸，删除原件", .blocked), ("他说要把它转成 PNG", .blocked),
    ]
    for (input, expected) in routeCases {
      precondition(FileVoiceIntent.route(input) == expected, input)
    }
    let cases: [(String, String, String, String)] = [
      ("今天下午开会。", "今天下午开会", "zh", "今天下午开会"),
      ("他说：“去吧！”", "他说：“去吧！”", "zh", "他说：“去吧！”"),
      ("他说：“去吧！”。", "他说：“去吧！”", "zh", "他说：“去吧！”"),
      ("我觉得，可能需要 3.14。", "我觉得可能需要 3.14", "zh", "我觉得，可能需要 3.14"),
      ("打开 https://a.example/search?q=3.14?.", "打开 https://a.example/search?q=3.14?", "zh", "打开 https://a.example/search?q=3.14?"),
      ("打开 https://a.example/docs/2.1", "打开 https://a.example/docs/2.1?", "zh", "打开 https://a.example/docs/2.1?"),
      ("打开 https://a.example/docs/2.1", "打开 https://a.example/docs/2.1", "zh", "打开 https://a.example/docs/2.1"),
      ("Here is a new plan.", "这是新计划", "zh", "这是新计划"),
      ("检查 API token!", "检查 API token", "zh", "检查 API token"),
      ("Check the API token!", "Check the API token", "en", "Check the API token"),
      ("检查 API token。", "Check the API token", "en", "Check the API token"),
      ("他问我怎么打开 Mac。然后就挂了！", "他问我怎么打开 Mac 然后就挂了", "zh", "他问我怎么打开 Mac。然后就挂了"),
      ("1. 第一项  \n\n2. 第二项。", "第一点第一项，第二点第二项。", "zh", "1. 第一项\n\n2. 第二项"),
      ("第一段\n\n\n\n第二段。", "第一段，第二段。", "zh", "第一段\n\n第二段"),
      ("她问：“这周还能交付吗？”", "她问：「这周还能交付吗？」", "zh", "她问：「这周还能交付吗？」"),
      ("她说：“好的。”", "她说：“好的。”", "zh", "她说：“好的。”"),
    ]
    for (draft, source, language, expected) in cases {
      precondition(SpeechTextPolicy.finishDictation(draft, source: source, language: language) == expected, draft)
    }
    let English = "Here's a simpler way: copy the file first."
    precondition(SpeechTextPolicy.removingRewriteLabel(English) == English)
    precondition(SpeechTextPolicy.removingRewriteLabel("Here's the revised version:\n\n" + English) == English)
    precondition(SpeechTextPolicy.removingRewriteLabel("以下是解决这个问题的简单方法。") == "以下是解决这个问题的简单方法。")
    precondition(!SpeechTextPolicy.retryEnglishAfterAmbiguousHeader("下午开会"))
    precondition(!SpeechTextPolicy.retryEnglishAfterAmbiguousHeader("我在检查 GitHub"))
    precondition(SpeechTextPolicy.retryEnglishAfterAmbiguousHeader("Please check the draft"))
    precondition(SpeechTextPolicy.acceptEnglishRetry("A better draft", original: "draft"))
    precondition(!SpeechTextPolicy.acceptEnglishRetry("", original: "draft"))
    precondition(!SpeechTextPolicy.acceptEnglishRetry("English translation", original: "真正的中文"))

    // Spoken content checks reject punctuation-only or blank ASR transcripts.
    for empty in ["", "   ", "...", "。", "，、？！", "…\n"] {
      precondition(!SpeechTextPolicy.hasSpokenContent(empty), "Expected no spoken content: \(empty)")
    }
    for spoken in ["嗯", "OK", "123", "语记", "Worktree."] {
      precondition(SpeechTextPolicy.hasSpokenContent(spoken), "Expected spoken content: \(spoken)")
    }

    // Dictionary echo detection catches verbatim, subset, single-term, and filler-wrapped echoes,
    // while leaving normal dictation containing dictionary terms untouched.
    let dictTerms = ["药丸", "只", "Worktree", "语记", "mac", "Claude"]
    for echo in [
      "药丸、只、Worktree、语记。",
      "药丸、只、Worktree、语记、mac、Claude。",
      "药丸、语记。",
      "Worktree.",
      "嗯，药丸、只、Worktree、语记。",
      "药丸、只、Work tree、语记。",
      "语记。",
      "只。",
    ] {
      precondition(SpeechTextPolicy.isDictionaryEchoCandidate(echo, terms: dictTerms),
        "Expected dictionary echo candidate: \(echo)")
    }
    for normal in [
      "今天下午三点开会。",
      "把语记的药丸改一下。",
      "machine learning is great",
      "只要做好就行",
      "请核对 Kafka topic、consumer group 和 offset，再把结果贴进 issue。",
    ] {
      let terms = normal.contains("Kafka")
        ? ["Kafka", "topic", "consumer group", "offset", "issue"] : dictTerms
      precondition(!SpeechTextPolicy.isDictionaryEchoCandidate(normal, terms: terms),
        "Unexpected dictionary echo candidate: \(normal)")
    }

    // Context-free corroboration keeps genuinely spoken terms and rejects silence/noise hallucinations.
    for (biased, unbiased) in [
      ("药丸之 Worktree 语记。", "药丸之Work Tree雨季。"),
      ("语记。", "预计。"),
      ("语记。", "雨季。"),
      ("药丸。", "要玩。"),
      ("只。", "指。"),
      ("Worktree.", "Work tree."),
      ("Worktree.", "Worktry."),
      ("mac.", "麦克。"),
      ("Claude.", "克劳德。"),
      ("API", "A P I"),
      ("Looma", "Luma"),
    ] {
      precondition(SpeechTextPolicy.unbiasedCorroborates(biased, unbiased: unbiased),
        "Expected corroboration: \(biased) vs \(unbiased)")
    }
    for (biased, unbiased) in [
      ("药丸、只、Worktree、语记。", ""),
      ("药丸、只、Worktree、语记。", "..."),
      ("药丸、只、Worktree、语记。", "嗯。"),
      ("药丸、只、Worktree、语记。", "我呢，比你聪明，聪明。"),
      ("药丸、只、Worktree、语记。", "我平时不不不不。"),
      ("药丸、语记。", "我平时不不不不。"),
      ("Worktree.", ""),
      ("Worktree.", "嗯。"),
      ("语记。", "嗯。"),
      ("只。", "嗯。"),
      ("mac.", "嗯。"),
    ] {
      precondition(!SpeechTextPolicy.unbiasedCorroborates(biased, unbiased: unbiased),
        "Unexpected corroboration: \(biased) vs \(unbiased)")
    }

    let extracted = SpeechTextPolicy.hintedTerms(from: """
      Preferred spelling: Worktree
      In this context the user previously corrected 雨季 to 语记
      Prefer concise wording while preserving every fact.
      """)
    precondition(extracted == ["Worktree", "语记"], "Unexpected hintedTerms: \(extracted)")
    print("Speech routing, literal translation, punctuation and language guard checks passed")
  }
}
