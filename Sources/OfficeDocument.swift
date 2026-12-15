import Foundation

/// OOXML files are ZIP containers. Inspect and reopen a result in a fresh, offline helper
/// before allowing the application to publish it; never trust the generating interpreter.
enum OfficeDocument {
  static func isOffice(_ format: PythonScript.Format) -> Bool {
    [.xlsx, .docx, .pptx].contains(format)
  }

  static func fixture(for requirements: FileRequirements, code: String) async throws -> Data? {
    var input = requirements.inputFormat
    if input == nil {
      if code.contains("load_workbook(") { input = "xlsx" }
      else if code.range(of: #"\bDocument\(\s*\w"#, options: .regularExpression) != nil { input = "docx" }
      else if code.range(of: #"\bPresentation\(\s*\w"#, options: .regularExpression) != nil { input = "pptx" }
    }
    let body: String
    switch input {
    case "xls":
      // Minimal BIFF2 worksheet with one LABEL record, readable by xlrd.
      return Data([0x09,0,4,0,2,0,0x10,0, 4,0,12,0,0,0,0,0,0,0,0,4,65,66,67,68, 10,0,0,0])
    case "xlsx":
      body = """
        import xlsxwriter
        book = xlsxwriter.Workbook(out, {'in_memory': True})
        sheet = book.add_worksheet()
        sheet.write_row(0, 0, ['name', 'value'])
        sheet.write_row(1, 0, ['Alice', 12])
        book.close()
        """
    case "docx":
      body = """
        from docx import Document
        doc = Document()
        doc.add_paragraph('Yuji sample')
        doc.save(out)
        """
    case "pptx":
      body = """
        from pptx import Presentation
        slides = Presentation()
        slide = slides.slides.add_slide(slides.slide_layouts[0])
        slide.shapes.title.text = 'Yuji sample'
        slides.save(out)
        """
    default: return nil
    }
    let script = "import io\nout = io.BytesIO()\n" + body + "\ndef process(data): return out.getvalue()"
    return try await PythonSandbox.run(script, input: Data())
  }

  static func validate(_ data: Data, as format: PythonScript.Format) async throws {
    do { _ = try await validate(data, as: format, instruction: "", input: nil) }
    catch let failure as FileAuditFailure { throw VoiceError(failure.localizedDescription) }
  }

  static func validate(_ data: Data, as format: PythonScript.Format, instruction: String,
                       input: Data?) async throws -> [String] {
    let invalid = FileAuditFailure("未生成可读取的无宏 \(format.rawValue.uppercased()) 文档", dimension: "格式与解码")
    guard isOffice(format), data.starts(with: [0x50, 0x4b, 3, 4]) else { throw invalid }
    let request = instruction.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    let wantsBlank = request.range(of: #"(?:生成|新建|创建|制作|输出|导出|做)(?:一个|一份)?(?:空白|空的|空模板)|(?:空白|空的)(?:工作簿|表格|文档|模板|演示文稿|幻灯片)|\b(?:blank|empty) (?:\w+ )?(?:template|document|workbook|presentation|slides?)\b"#, options: .regularExpression) != nil
      && request.range(of: #"不要|不能|不应|禁止|不得|别|避免|\b(?:no|not|never)\b"#, options: .regularExpression) == nil
    var payload = data
    // Only compare a direct conversion. Filtering or summarizing a table legitimately changes cells.
    // Pass the original CSV as bytes after the ZIP, never as Python source or feedback.
    if format == .xlsx, let input, input.count <= 8_000_000, directCSVConversion(request) {
      payload.append(input)
    }
    let source = """
      import csv, io, zipfile
      from defusedxml import ElementTree as XML

      def has_content(root):
          # Look inside the actual page, not the slide master, theme, or document metadata.
          for node in root.iter():
              if not isinstance(node.tag, str):
                  continue
              tag = node.tag.rsplit('}', 1)[-1]
              if tag == 't' and (node.text or '').strip():
                  return True
              if tag in ('blip', 'imagedata', 'chart', 'prstGeom', 'custGeom'):
                  return True
          return False

      def compare_csv(raw, sheet):
          from itertools import zip_longest
          from decimal import Decimal
          import re
          try:
              text = raw.decode('utf-8-sig')
              header = text.partition('\\n')[0]
              if ',' not in header or ';' in header or '\\t' in header:
                  return b'OK'
              expected = csv.reader(io.StringIO(text, newline=''), strict=True)
              rows = (row for row in expected if any(s.strip() for s in row))
              actual = (row for row in sheet.iter_rows() if any(c.value is not None and str(c.value).strip() for c in row))
              remaining = 250000
              for fields, cells in zip_longest(rows, actual):
                  if fields is None or cells is None:
                      return b'changed'
                  remaining -= max(len(fields), len(cells))
                  if remaining < 0:
                      return b'OK'
                  for field, cell in zip_longest(fields, cells):
                      value = cell.value if cell else None
                      if cell and cell.data_type == 'f':
                          return b'changed'
                      if (field or '') == ('' if value is None else str(value)):
                          continue
                      if type(value) in (int, float) and re.fullmatch(r'-?(?:0|[1-9][0-9]*)(?:[.][0-9]+)?', field or ''):
                          if Decimal(field) == Decimal(str(value)):
                              continue
                      return b'changed'
              return b'csv'
          except (csv.Error, UnicodeError):
              return b'OK'

      def process(payload):
          data, original = payload[:\(data.count)], payload[\(data.count):]
          kind = '\(format.rawValue)'
          part, mime = {
              'xlsx': ('xl/workbook.xml', 'spreadsheetml.sheet'),
              'docx': ('word/document.xml', 'wordprocessingml.document'),
              'pptx': ('ppt/presentation.xml', 'presentationml.presentation')
          }[kind]
          try:
              content = False
              with zipfile.ZipFile(io.BytesIO(data)) as archive:
                  entries = archive.infolist()
                  names = set()
                  if sum(e.file_size for e in entries) > 128000000:
                      return b'bad'
                  for e in entries:
                      path = e.filename.casefold()
                      # python-pptx includes an ordinary printer settings part in its built-in template.
                      printer = kind == 'pptx' and path == 'ppt/printersettings/printersettings1.bin'
                      if (path in names or path.startswith('/') or '..' in path.split('/') or '\\\\' in path
                          or e.flag_bits & 1 or '/activex/' in path or '/embeddings/' in path
                          or (not printer and not e.is_dir() and not path.endswith((
                              '.xml', '.rels', '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.tif', '.tiff', '.wmf', '.emf')))):
                          return b'bad'
                      names.add(path)
                  if archive.testzip() is not None:
                      return b'bad'
                  types = XML.fromstring(archive.read('[Content_Types].xml'), forbid_dtd=True)
                  expected = 'application/vnd.openxmlformats-officedocument.' + mime + '.main+xml'
                  if not any(t.get('PartName') == '/' + part and t.get('ContentType') == expected for t in types):
                      return b'bad'
                  for declaration in types:
                      value = declaration.get('ContentType', '').casefold()
                      if any(token in value for token in ['macroenabled', 'vbaproject', 'activex', 'oleobject']):
                          return b'bad'
                  for e in entries:
                      path = e.filename.casefold()
                      if path.endswith('.rels'):
                          links = XML.fromstring(archive.read(e), forbid_dtd=True)
                          if any(link.get('TargetMode', '').casefold() == 'external' for link in links):
                              return b'bad'
                      # openpyxl's streaming reader omits charts and pictures.
                      if kind == 'xlsx' and path.startswith('xl/drawings/') and path.endswith('.xml'):
                          content |= has_content(XML.fromstring(archive.read(e), forbid_dtd=True))
              stream = io.BytesIO(data)
              if kind == 'xlsx':
                  from openpyxl import load_workbook
                  book = load_workbook(stream, read_only=True, keep_links=False)
                  try:
                      if not book.worksheets:
                          return b'bad'
                      for sheet in book.worksheets:
                          sheet.reset_dimensions()
                          rows = sheet.iter_rows(values_only=True)
                          if content or sheet.sheet_state != 'visible':
                              next(rows, None)
                          else:
                              content = any(v is not None and str(v).strip() for row in rows for v in row)
                      if original and content and len(book.worksheets) == 1:
                          return compare_csv(original, book.worksheets[0])
                  finally:
                      book.close()
              elif kind == 'docx':
                  from docx import Document
                  body = Document(stream).element.body
                  if body is None:
                      return b'bad'
                  content = has_content(body)
              else:
                  from pptx import Presentation
                  slides = Presentation(stream).slides
                  if not slides:
                      return b'bad'
                  content = any(has_content(slide.element) for slide in slides)
              return b'OK' if content else b'empty'
          except Exception:
              return b'bad'
      """
    let result = try await PythonSandbox.run(source, input: payload)
    switch String(decoding: result, as: UTF8.self) {
    case "OK": return ["文档非空"]
    case "csv": return ["文档非空", "CSV 非空行的内容与顺序"]
    case "changed": throw FileAuditFailure("表格与原 CSV 不一致，请按原顺序保留每行、每个字段及表头", dimension: "表格内容")
    case "empty" where wantsBlank: return []
    case "empty": throw FileAuditFailure("\(format.rawValue.uppercased()) 文档没有实际内容", dimension: "文档非空")
    default: throw invalid
    }
  }

  private static func directCSVConversion(_ request: String) -> Bool {
    let compact = request.replacingOccurrences(of: #"[\s,。.!！]"#, with: "", options: .regularExpression)
    let chinese = #"^(?:请)?(?:帮我)?(?:把|将)?(?:输入的?|这个|此|所选的?)?csv(?:文件|表格|数据)?(?:转(?:换)?[成为]?|导出为?|另存为)(?:一个|一份)?(?:xlsx|excel)(?:表格|文件|工作簿)?(?:保留(?:首行)?表头和(?:每一行内容|原始行))?(?:导出xlsx)?$"#
    let english = #"^(?:please)?(?:convert|export|save)(?:this|the)?csv(?:file)?(?:to|as|into)(?:an?)?(?:xlsx|excel)(?:file|workbook)?$"#
    return compact.range(of: chinese, options: .regularExpression) != nil
      || compact.range(of: english, options: .regularExpression) != nil
  }
}

extension OfficeDocument {
  /// Keep the short text and image prompts unchanged unless the request actually involves Office.
  static func prompt(for requirements: FileRequirements, many: Bool, inputTypes: String) -> String? {
    let knownInputs = inputTypes.components(separatedBy: ", ")
    let sources = inputTypes.isEmpty ? [requirements.inputFormat ?? ""] : knownInputs
    let output = requirements.format
    let officeInput = sources.contains { ["xls", "xlsx", "docx", "pptx"].contains($0) }
    guard officeInput || output.map(isOffice) == true else { return nil }
    let target = output?.rawValue ?? "EXT"
    var prompt = """
      Return Python 3.13 source only. First two lines:
      # output: \(target)
      from yuji_progress import progress, track
      Then imports and def \(many ? "process_many(files)" : "process(data)"):
      \(many ? "files is a list of bytes. Combine ALL inputs in order into ONE output. Use for data in track(files):" : "data is file bytes. Call progress(1, 3) after reading, progress(2, 3) after processing, progress(3, 3) after encoding.")
      Use import io and in-memory streams only. Return bytes. Never create paths, external links,
      macros, shell commands or downloads. No comments after the first line. Do not catch exceptions.
      """
    if sources.count > 1 {
      prompt += "\nDetect each format from bytes. Inspect ZIP member names for Office types."
    }
    for source in sources {
      switch source {
      case "xlsx":
        prompt += "\nRead XLSX with openpyxl.load_workbook(io.BytesIO(data), read_only=True, data_only=True). Use sheet.iter_rows(values_only=True)."
      case "xls":
        prompt += "\nRead legacy XLS with xlrd.open_workbook(file_contents=data) and sheet.row_values(i)."
      case "docx":
        prompt += "\nRead DOCX with docx.Document(io.BytesIO(data)). Use p.text for p in doc.paragraphs."
      case "pptx":
        prompt += "\nRead PPTX with pptx.Presentation(io.BytesIO(data)). Iterate slides and shapes where shape.has_text_frame."
      case "csv":
        prompt += "\nRead CSV with from yuji_ops import read_csv (rows = read_csv(data)), preserving quoted fields."
      case "json": prompt += "\nParse JSON with json.loads(data.decode('utf-8-sig'))."
      case "pdf": prompt += "\nUse pypdf.PdfReader(io.BytesIO(data)). Read page.extract_text() or ''."
      case "jpg", "jpeg", "png", "webp", "heic", "heif": prompt += "\nPass each image as io.BytesIO(data)."
      default:
        if !officeInput || sources.count > 1 { prompt += "\nFor text input read data.decode('utf-8-sig').splitlines()." }
      }
    }
    switch output {
    case .xlsx:
      if sources == ["csv"] {
        prompt += """

          Use from yuji_ops import write_xlsx:
          return write_xlsx(rows)
          Each row must be a list or tuple. For one text cell use [line].
          """
      } else {
        prompt += """

          Use from yuji_ops import write_xlsx (return write_xlsx(rows)) or import xlsxwriter directly:
          out = io.BytesIO()
          book = xlsxwriter.Workbook(out, {'in_memory': True, 'strings_to_formulas': False, 'strings_to_urls': False})
          sheet = book.add_worksheet()
          for i, row in enumerate(rows):
              sheet.write_row(i, 0, row)
          book.close()
          return out.getvalue()
          Each row must be a list or tuple. For one text cell use [line].
          """
      }
    case .docx:
      prompt += "\nUse from docx import Document. Create a Document(), add_paragraph(line) per paragraph, save to out = io.BytesIO(), return out.getvalue()."
    case .pptx:
      prompt += """

        Use from pptx import Presentation. Create deck = Presentation().
        Add at least one slide via slide = deck.slides.add_slide(deck.slide_layouts[1]).
        Set slide.shapes.title.text and slide.placeholders[1].text. For image slides use slide_layouts[6].
        Save with out = io.BytesIO(); deck.save(out); return out.getvalue().
        """
    case .csv:
      prompt += "\nUse out = io.StringIO(newline='') and csv.writer(out).writerows(rows). Return out.getvalue().encode('utf-8')."
    case .txt, .md, .json:
      prompt += "\nEncode the final text as UTF-8 bytes."
    case nil:
      prompt += "\nReplace EXT with the requested output format: txt, md, csv, json, xlsx, docx or pptx."
    default: break
    }
    return prompt + "\nIf impossible, return only UNSUPPORTED."
  }
}
