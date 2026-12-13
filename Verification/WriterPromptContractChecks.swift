import Foundation

@main
struct WriterPromptContractChecks {
  static func main() {
    let withoutSource = [
      "把上面那份纪要译成韩语。", "帮我把刚才那个文档翻译成英文。", "请翻译成中文",
      "Translate the selected text into Italian.", "Please summarize the previous document.",
    ]
    let withSourceOrDraft = [
      "发票已经到了，麻烦今天核对。把刚才这句改得客气一点。",
      "把‘保持安静’翻成英语，不用解释。",
      "起草一份韩国客户拜访纪要，请写得简短。",
    ]
    for request in withoutSource { precondition(WriterPrompts.referencesMissingSource(request), request) }
    for request in withSourceOrDraft { precondition(!WriterPrompts.referencesMissingSource(request), request) }
    precondition(WriterPrompts.composeIntent.components(separatedBy: "→").count <= 4)
    precondition(WriterPrompts.describesFutureWriting("我过会儿可能要写一份采购报告。"))
    precondition(!WriterPrompts.describesFutureWriting("我打算写报告，先帮我起草一下。"))
    precondition(DictationDraft.isLiteralInstruction("改成英语：会议改在下周二。"))
    precondition(DictationDraft.isLiteralInstruction("Translate into German: thank you."))
    precondition(!DictationDraft.isLiteralInstruction("我今天要把文章翻译成英语。"))
    precondition(WriterPrompts.embeddedEdit("把“保持安静”翻成英语，不用解释。")?.source == "保持安静")
    precondition(WriterPrompts.embeddedEdit("发票已经到了，麻烦今天核对。把刚才这句改得客气一点。")?.source == "发票已经到了，麻烦今天核对。")
    precondition(WriterPrompts.embeddedEdit("Translate \"good evening\" into French.")?.instruction == "Translate into French.")
    precondition(WriterPrompts.embeddedEdit("把“报价单”发给供应商。") == nil)
    precondition(WriterPrompts.hasExplicitDraftTopic("帮我起草一封邮件，预约和供应商讨论退款。日期还没定。"))
    precondition(!WriterPrompts.hasExplicitDraftTopic("帮我起草一封邮件。"))
    precondition(WriterPrompts.removePlaceholderExamples("请告诉我[建议时间，例如：本周三下午或周四上午]。") == "请告诉我[建议时间]。")
    precondition(WriterPrompts.removePlaceholderExamples("会在【日期，具体待定】讨论，例如先列问题。") == "会在【日期，具体待定】讨论，例如先列问题。")
    print("Writer prompt contract checks passed")
  }
}
