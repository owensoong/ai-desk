import AppKit
import UniformTypeIdentifiers

/// A real, local AppKit text document. Agent edits mutate its own text storage.
/// No keyboard events, clipboard or "makeFirstResponder" calls are involved.
@MainActor
final class DeskNote: NSObject, NSTextViewDelegate {
    static let byteLimit = 180_000
    let view = NSScrollView()
    private let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
    private(set) var dirty = false
    var value: String { editor.string }
    var isComposing: Bool { editor.hasMarkedText() }
    var changed: (() -> Void)?
    var interactive: Bool = true {
        didSet { editor.isEditable = interactive; editor.isSelectable = interactive }
    }

    override init() {
        super.init()
        view.frame = editor.frame
        view.hasVerticalScroller = true
        view.autohidesScrollers = true
        view.drawsBackground = true
        view.backgroundColor = .textBackgroundColor
        editor.isRichText = false
        editor.allowsUndo = true
        editor.importsGraphics = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.usesFindBar = true
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 34, height: 28)
        editor.font = .systemFont(ofSize: 17)
        editor.textColor = .textColor
        editor.smartInsertDeleteEnabled = false
        editor.delegate = self
        view.documentView = editor
    }

    func textDidChange(_ notification: Notification) {
        dirty = true
        changed?()
    }

    func perform(_ op: String, text: String) throws -> JSON {
        guard !editor.hasMarkedText() else { throw DeskError("正在组词，请先让用户完成输入。") }
        switch op {
        case "read":
            guard value.utf8.count <= Self.byteLimit else { throw DeskError("文本太长，请分为多份后再操作。") }
            return ["text":value]
        case "write", "append":
            let new = op == "append" ? value + text : text
            guard new.utf8.count <= Self.byteLimit else { throw DeskError("草稿最多 180 KB。") }
            editor.string = new
            dirty = true
            changed?()
            return ["length": new.count, "applied": editor.string == new]
        default: throw DeskError("文稿仅支持 read、write 和 append。")
        }
    }

    func load(_ file: URL) throws {
        let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let bytes = info.fileSize, bytes <= Self.byteLimit else {
            throw DeskError("请选择不超过 180 KB 的 UTF-8 纯文本。")
        }
        let text = try String(contentsOf: file, encoding: .utf8)
        editor.string = text
        dirty = false
    }
    func save(_ file: URL) throws {
        try editor.string.write(to: file, atomically: true, encoding: .utf8)
        dirty = false
    }
}
