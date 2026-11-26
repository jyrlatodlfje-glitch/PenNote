import PencilKit
import UIKit

enum PageTool: Equatable {
    case select, pen, highlighter, eraser, lasso
}

/// 안에 든 글상자·사진이 터치를 가로채지 않게 한다. 터치는 모두 캔버스의 제스처가 처리한다.
/// (글상자가 터치를 받으면 그 위에서 시작한 끌기가 글상자에 먹혀 이동이 되지 않는다.)
final class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}

/// 노트 한 장. 속지·사진·글자는 필기 레이어 아래에 깔리고, 그 위에 PencilKit으로 그린다.
final class PageCanvasView: UIView, PKCanvasViewDelegate, UITextViewDelegate, UIGestureRecognizerDelegate {
    static let lineHeight: CGFloat = 30

    private static let textAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        return [
            .font: UIFont.systemFont(ofSize: 17),
            .foregroundColor: UIColor.black,
            .paragraphStyle: paragraph,
        ]
    }()

    var onChange: ((Note) -> Void)?
    var onSelectionChange: ((Bool) -> Void)?
    /// 페이지를 눌렀을 때 (커서가 옮겨지기 전에) 알린다.
    var onTap: (() -> Void)?
    var useKeyboard = false {
        didSet { if oldValue != useKeyboard { applyInputView() } }
    }

    private(set) var note: Note
    private let canvas = PKCanvasView()
    private let underlay = PassthroughView()
    private let handle = UIView()
    private var textViews: [UUID: UITextView] = [:]
    private var imageViews: [UUID: UIImageView] = [:]
    private var selectedID: UUID?
    private var currentTool: PageTool?
    private var currentColor: UIColor?
    /// 펜·형광펜으로 그은 선이 거의 직선이면 반듯하게 고친다.
    var straightenLines = true
    private var knownStrokeCount = 0
    private var laidOutWidth: CGFloat = 0
    /// 확대하지 않았을 때의 종이 크기. 글자·사진·필기의 좌표는 모두 이 크기 기준이다.
    private var pageSize = CGSize.zero
    private var separators: [UIView] = []
    private var dragStart = CGRect.zero
    private var isResizing = false

    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    private lazy var movePan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
    private lazy var lassoPan = UIPanGestureRecognizer(target: self, action: #selector(handleLasso))
    /// 글 위를 꾹 누르면 아이폰처럼 돋보기가 뜨고, 누른 채 움직이면 커서가 따라간다(2026-11-26 회원님 요청).
    /// (2026-11-21~25에는 꾹 누르기가 글상자 옮기기였다 → 이제 글상자는 왼쪽 위 손잡이 `moveKnob`를 끌어 옮긴다.)
    /// 그냥 밀면 노트가 스크롤된다.
    private lazy var moveHold: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleHold))
        gesture.minimumPressDuration = 0.35
        // 손가락만(펜은 필기에 쓰게)
        gesture.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        return gesture
    }()
    /// 돋보기로 커서를 옮기는 중인 글상자와 돋보기
    private var loupeTextID: UUID?
    private var loupe: UITextLoupeSession?
    /// 고른 글상자의 왼쪽 위에 뜨는 옮기기 손잡이. 이것을 끌면 글상자가 옮겨진다(사진은 그대로 그냥 끌기).
    private let moveKnob: UIImageView = {
        let knob = UIImageView(image: UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)))
        knob.tintColor = .white
        knob.contentMode = .center
        knob.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.85)
        knob.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
        knob.layer.cornerRadius = 11
        knob.isHidden = true
        return knob
    }()
    /// 손잡이를 잡았다고 보는 거리(화면 기준 pt — isOnKnob이 확대 배율로 나눔). 30이면 첫 글자 위 꾹 누르기까지 손잡이로 잡혀 20으로(흉내 검사 2026-11-26).
    private static let knobReach: CGFloat = 20
    /// 손가락으로 다른 곳을 보러 갔으면, 받아쓰기 글이 들어와도 화면을 커서 쪽으로 끌고 가지 않는다.
    /// 페이지를 누르거나, 글씨 칸·키·마이크로 쓰기 시작하면 다시 커서를 따라간다.
    private var keepPosition = false
    private var userOffset = CGPoint.zero

    // 올가미: 둘러싼 글자·사진·필기를 한꺼번에 옮긴다.
    private let overlay = UIView()
    private let lassoLayer = CAShapeLayer()
    private var lassoPath: UIBezierPath?
    private var lassoItems: [UUID] = []
    private var lassoStrokes: [Int] = []
    private var lassoMoving = false
    private var lassoMoved = CGPoint.zero
    private var lastLassoPoint = CGPoint.zero
    private var lassoGhost: UIImageView?
    private var lassoPicked: [PKStroke] = []
    /// 올가미로 끌기 시작하기 전의 그림(끄는 도중에 풀리면 이것으로 되돌림)
    private var lassoOriginal: PKDrawing?
    private var lassoRest: [PKStroke] = []
    /// 글상자의 일부 글자만 고른 경우: 글상자 ID → 고른 글자 범위들. 옮기기 시작할 때 떼어낸다.
    private var lassoPartial: [UUID: [NSRange]] = [:]
    private var hasLassoSelection: Bool {
        !lassoItems.isEmpty || !lassoStrokes.isEmpty || !lassoPartial.isEmpty
    }

    init(note: Note) {
        self.note = note
        super.init(frame: .zero)
        // 종이는 다크 모드에서도 흰색으로 둔다.
        overrideUserInterfaceStyle = .light
        // 종이 바깥은 회색으로 두어 종이의 끝이 보이게 한다.
        backgroundColor = UIColor(white: 0.88, alpha: 1)

        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.alwaysBounceVertical = true
        canvas.alwaysBounceHorizontal = note.isWhiteboard == true
        canvas.minimumZoomScale = note.isWhiteboard == true ? 0.2 : 0.5
        canvas.maximumZoomScale = 4
        canvas.delegate = self
        // 확대 배율을 transform으로 줄 때 왼쪽 위가 기준이 되게 한다.
        underlay.layer.anchorPoint = .zero
        overlay.layer.anchorPoint = .zero
        if let drawing = try? PKDrawing(data: note.drawing) {
            canvas.drawing = drawing
            knownStrokeCount = drawing.strokes.count
        }
        addSubview(canvas)
        canvas.insertSubview(underlay, at: 0)

        handle.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        handle.backgroundColor = .systemBlue
        handle.layer.cornerRadius = 10
        handle.isHidden = true
        underlay.addSubview(handle)
        underlay.addSubview(moveKnob)

        for item in note.images {
            addImageView(for: item)
        }
        for item in note.texts {
            addTextView(for: item)
        }
        applyTemplate()

        overlay.isUserInteractionEnabled = false
        lassoLayer.strokeColor = UIColor.systemBlue.cgColor
        lassoLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.08).cgColor
        lassoLayer.lineWidth = 1.5
        lassoLayer.lineDashPattern = [6, 4]
        overlay.layer.addSublayer(lassoLayer)
        canvas.addSubview(overlay)

        lassoPan.maximumNumberOfTouches = 1
        for gesture in [tap, movePan, pinch, lassoPan, moveHold] as [UIGestureRecognizer] {
            gesture.delegate = self
            canvas.addGestureRecognizer(gesture)
        }
        canvas.panGestureRecognizer.require(toFail: movePan)
        canvas.panGestureRecognizer.require(toFail: lassoPan)
        // 키보드로 바꾼 직후 키보드가 저절로 내려가면 다시 띄우려고 본다(2026-11-26). 이 방식은 화면이 사라지면 저절로 풀린다.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidHide),
                                               name: UIResponder.keyboardDidHideNotification, object: nil)
        // 사진이 선택되어 있으면 두 손가락 벌리기는 사진 크기 조절이 먼저다.
        canvas.pinchGestureRecognizer?.require(toFail: pinch)
    }

    /// A4 한 장의 높이. 줄 중간에서 쪽이 나뉘지 않게 줄 간격의 배수로 맞춘다.
    private var pageHeight: CGFloat {
        let line = Self.lineHeight
        return (max(bounds.width, 100) * 297 / 210 / line).rounded(.down) * line
    }

    /// 화면 왼쪽 위에 보이는 종이 위의 세로 위치
    private var visibleTop: CGFloat {
        max(0, canvas.contentOffset.y / canvas.zoomScale)
    }

    private var visibleLeft: CGFloat {
        max(0, canvas.contentOffset.x / canvas.zoomScale)
    }

    /// 화이트보드: 쪽 구분 없이 사방으로 넓게 쓰는 판
    private var isBoard: Bool { note.isWhiteboard == true }

    /// 화이트보드의 처음 크기(한 변). 가운데에서 시작해 사방으로 쓰고, 오른쪽·아래로는 내용에 따라 더 늘어난다.
    private static let boardSide: CGFloat = 10000
    private var placedInitially = false

    /// 새 글상자·사진을 놓을 가로 위치의 기준
    private var insertLeft: CGFloat { isBoard ? visibleLeft : 0 }
    /// 글자가 놓일 수 있는 가로 한계
    private var layoutWidth: CGFloat { isBoard ? pageSize.width : bounds.width }

    /// 글자·사진·필기를 모두 둘러싼 영역. 내용이 없으면 nil.
    private func contentBounds() -> CGRect? {
        var rect = CGRect.null
        let inkBounds = canvas.drawing.bounds
        if !inkBounds.isNull, !inkBounds.isInfinite, !inkBounds.isEmpty {
            rect = rect.union(inkBounds)
        }
        for item in note.texts {
            guard let view = textViews[item.id] else { continue }
            view.layoutManager.ensureLayout(for: view.textContainer)
            rect = rect.union(view.layoutManager.usedRect(for: view.textContainer)
                .offsetBy(dx: view.frame.minX, dy: view.frame.minY))
        }
        for view in imageViews.values {
            rect = rect.union(view.frame)
        }
        return rect.isNull ? nil : rect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
        if laidOutWidth != bounds.width {
            laidOutWidth = bounds.width
            note.texts.forEach { layoutText($0.id) }
        }
        updateContentSize()
        if isBoard, !placedInitially, bounds.width > 0 {
            // 화이트보드는 내용이 있으면 그 자리를, 없으면 판의 가운데를 처음에 보여준다.
            placedInitially = true
            let origin: CGPoint
            if let content = contentBounds() {
                origin = CGPoint(x: max(0, content.minX - 24), y: max(0, content.minY - 24))
            } else {
                origin = CGPoint(x: (pageSize.width - bounds.width) / 2, y: (pageSize.height - bounds.height) / 2)
            }
            canvas.contentOffset = origin
        }
        updateVisibleImages()
    }

    // MARK: - 도구

    func setTool(_ tool: PageTool, color: UIColor) {
        guard tool != currentTool || color != currentColor else { return }
        currentTool = tool
        currentColor = color
        switch tool {
        case .select:
            break
        case .pen:
            canvas.tool = PKInkingTool(.pen, color: color, width: 3)
        case .highlighter:
            canvas.tool = PKInkingTool(.marker, color: .yellow, width: 18)
        case .eraser:
            canvas.tool = PKEraserTool(.vector)
        case .lasso:
            break
        }
        let selecting = tool == .select
        let lassoing = tool == .lasso
        // pencilOnly로 두면 손가락은 그리지 않고 스크롤만 한다.
        canvas.drawingPolicy = selecting || lassoing ? .pencilOnly : .anyInput
        tap.isEnabled = selecting || lassoing
        movePan.isEnabled = selecting
        moveHold.isEnabled = selecting
        canvas.isScrollEnabled = true
        pinch.isEnabled = selecting
        lassoPan.isEnabled = lassoing
        if !selecting {
            deselect()
        }
        if !lassoing {
            clearLasso()
        }
    }

    func setTemplate(_ template: PaperTemplate) {
        guard note.template != template else { return }
        note.template = template
        applyTemplate()
        commit()
    }

    func setName(_ name: String) {
        guard note.name != name else { return }
        note.name = name
        commit()
    }

    /// 페이지를 A4 비율로 나눠 PDF로 만든다. 글자는 텍스트로, 필기와 사진은 이미지로 들어간다.
    func makePDF() -> Data {
        let line = Self.lineHeight
        let width = max(bounds.width, 100)
        let pageHeight = self.pageHeight
        let bottom = contentBottom()
        let drawing = canvas.drawing
        let imageFolder = NoteStore.imageFolder(for: note.id)

        // 불러온 PDF는 원래 쪽 경계대로, 그 밖의 부분은 A4 비율로 나눈다.
        var pages: [CGRect] = []
        var top: CGFloat = 0
        if isBoard {
            // 화이트보드는 내용이 있는 부분만 내보낸다. 넓게 흩어 썼으면 2,000pt 칸으로 나눠 여러 쪽으로 —
            // 한 장이면 PDF 쪽 한도(14,400pt)를 넘고 필기 그림이 수백 MB가 되어 앱이 꺼질 수 있음(2026-11-21).
            let content = (contentBounds() ?? CGRect(x: 0, y: 0, width: width, height: pageHeight))
                .insetBy(dx: -24, dy: -24)
            let tile: CGFloat = 2000
            var y = content.minY
            while y < content.maxY {
                var x = content.minX
                while x < content.maxX {
                    pages.append(CGRect(x: x, y: y, width: min(tile, content.maxX - x),
                                        height: min(tile, content.maxY - y)))
                    x += tile
                }
                y += tile
            }
        }
        for pageEnd in note.pageBreaks ?? [] where pageEnd > top {
            pages.append(CGRect(x: 0, y: top, width: width, height: pageEnd - top))
            top = pageEnd
        }
        while pages.isEmpty || (!isBoard && bottom > top + 10) {
            pages.append(CGRect(x: 0, y: top, width: width, height: pageHeight))
            top += pageHeight
        }

        return UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pages[0].size)).pdfData { context in
            let inkBounds = drawing.bounds
            for visible in pages { autoreleasepool {
                // 쪽마다 사진·필기 그림 메모리를 바로 비운다(쪽 많은 노트에서 메모리가 쌓이지 않게).
                context.beginPage(withBounds: CGRect(origin: .zero, size: visible.size), pageInfo: [:])
                context.cgContext.saveGState()
                context.cgContext.translateBy(x: -visible.minX, y: -visible.minY)

                if note.template != .blank {
                    UIColor(white: 0.8, alpha: 1).setFill()
                    var y = ((visible.minY + 1) / line).rounded(.up) * line - 1
                    while y < visible.maxY {
                        context.fill(CGRect(x: visible.minX, y: y, width: visible.width, height: 1))
                        y += line
                    }
                    if note.template == .grid {
                        var x = ((visible.minX + 1) / line).rounded(.up) * line - 1
                        while x < visible.maxX {
                            context.fill(CGRect(x: x, y: visible.minY, width: 1, height: visible.height))
                            x += line
                        }
                    }
                }
                for item in note.images {
                    if let view = imageViews[item.id], view.frame.intersects(visible) {
                        UIImage(contentsOfFile: imageFolder.appendingPathComponent(item.fileName).path)?
                            .draw(in: view.frame)
                    }
                }
                for item in note.texts {
                    if let view = textViews[item.id], view.frame.intersects(visible) {
                        view.attributedText.draw(in: view.frame)
                    }
                }
                // 필기가 이 쪽에 걸칠 때만 그림을 뜬다. 큰 쪽은 배율을 낮춰 그림 한 장이 4,096px를 넘지 않게.
                if !inkBounds.isNull, !inkBounds.isEmpty, inkBounds.intersects(visible) {
                    let scale = min(2, 4096 / max(visible.width, visible.height, 1))
                    var ink: UIImage?
                    UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                        ink = drawing.image(from: visible, scale: scale)
                    }
                    ink?.draw(in: visible)
                }

                context.cgContext.restoreGState()
            } }
        }
    }

    /// 노트의 글자만 위에서 아래 순서로 모은 텍스트. 손필기와 사진은 들어가지 않는다.
    func plainText() -> String {
        note.texts
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // 올가미로 고른 채 되돌리면 고른 획 번호가 밀려 다음에 다른 획이 움직이거나 지워지므로, 먼저 고르기를 푼다(2026-11-21).
    func undo() {
        clearLasso()
        canvas.undoManager?.undo()
    }
    func redo() {
        clearLasso()
        canvas.undoManager?.redo()
    }

    /// 앱이 글·필기를 직접 바꾼 뒤(올가미 옮기기, 녹음 글 바꿔 넣기) 부른다. 시스템 되돌리기 기록은
    /// 그 바뀐 내용을 모르므로, 남겨 두면 ↶가 엉뚱한 범위에 적용돼 앱이 꺼질 수 있다 → 기록을 비운다.
    private func resetUndoHistory() {
        canvas.undoManager?.removeAllActions()
        for textView in textViews.values {
            textView.undoManager?.removeAllActions()
        }
    }

    // MARK: - 글자 입력

    func insertText(_ string: String) {
        if selectedTextView == nil {
            createText(at: CGPoint(x: insertLeft + 16, y: visibleTop + Self.lineHeight))
        }
        guard let textView = selectedTextView else { return }
        textView.typingAttributes = Self.textAttributes
        programmaticEdit = true
        textView.insertText(string)
        programmaticEdit = false
        textViewDidChange(textView)
    }

    /// 앱이 넣는 글(받아쓰기·글씨 칸)인지. 이때는 보던 자리를 지키는 규칙(keepPosition)을 건드리지 않는다.
    private var programmaticEdit = false

    /// 아이폰 키보드로 직접 칠 때: 다시 커서를 따라간다(스크롤해 둔 뒤 치면 커서가 키보드 밑에 숨던 것, 2026-11-21).
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        if !programmaticEdit {
            keepPosition = false
        }
        return true
    }

    /// 키보드로 바꾸기 직전: 글씨 칸으로 쓰던 글상자의 커서를 잠깐 놓는다(고른 것은 그대로).
    /// 커서를 쥔 채 키보드로 바꾸면 화면이 다시 짜이는 동안 키보드가 떴다가 닫힌다(2026-11-26).
    func prepareKeyboard() {
        // 지난번 키보드를 띄운 때를 지운다 — 이 resign으로 생기는 '키보드 내려감'을 다시 띄우기로 착각하지 않게.
        keyboardOpenedAt = nil
        selectedTextView?.resignFirstResponder()
    }

    /// 키보드로 쓰기 시작: 고른 글상자가 없으면 지금 보이는 곳에 만들고, 아이폰 키보드를 띄운다.
    func focusForKeyboard() {
        keepPosition = false
        if selectedTextView == nil {
            createText(at: CGPoint(x: insertLeft + 16, y: visibleTop + Self.lineHeight))
        }
        applyInputView()
        selectedTextView?.becomeFirstResponder()
        keyboardOpenedAt = Date()
        keyboardRetried = false
    }

    /// 키보드를 띄운 때. 그 뒤 1.5초 안에 키보드가 저절로 내려가면 한 번 더 띄운다.
    private var keyboardOpenedAt: Date?
    private var keyboardRetried = false

    @objc private func keyboardDidHide() {
        // 앱이 뒤로 가서 내려간 키보드는 다시 띄우지 않는다.
        guard UIApplication.shared.applicationState == .active,
              useKeyboard, !keyboardRetried, let opened = keyboardOpenedAt,
              Date().timeIntervalSince(opened) < 1.5, selectedTextView != nil else { return }
        keyboardRetried = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.useKeyboard, let textView = self.selectedTextView else { return }
            self.applyInputView()
            textView.becomeFirstResponder()
        }
    }

    /// 커서 앞에 있는 글. 선택된 글상자가 없으면 빈 문자열.
    func textBeforeCursor() -> String {
        guard let textView = selectedTextView else { return "" }
        let text = textView.text as NSString
        return text.substring(to: min(textView.selectedRange.location, text.length))
    }

    /// 기존 내용과 겹치지 않게 페이지 맨 아래에 새 글상자로 넣는다.
    /// `follow`가 false면(녹음을 다시 받아 적은 글처럼 저절로 들어오는 글) 보던 자리를 지킨다.
    func appendBlock(_ string: String, follow: Bool = true) {
        // 화이트보드에는 '맨 아래'가 없으므로 지금 보고 있는 곳에 넣는다.
        let point = isBoard
            ? CGPoint(x: insertLeft + 16, y: visibleTop + Self.lineHeight * 2)
            : CGPoint(x: 16, y: contentBottom() + Self.lineHeight * 1.5)
        guard follow else {
            // 저절로 들어오는 글: 고르지 않고 놓기만 한다. 회원님이 쓰던 글상자의 커서·키보드·
            // 음성 입력 이어 쓰기와 보던 자리를 빼앗지 않게(2026-11-21 검토 지적).
            placeText(at: point, text: string)
            commit()
            return
        }
        keepPosition = false
        deselect()
        createText(at: point)
        insertText(string)
    }

    /// 글씨 칸·키·마이크로 쓰기 시작할 때: 다시 커서를 따라가게 한다.
    func followCursor() {
        keepPosition = false
    }

    func backspace() {
        guard let textView = selectedTextView else { return }
        programmaticEdit = true
        textView.deleteBackward()
        programmaticEdit = false
        textViewDidChange(textView)
    }

    /// 글이 `old` 와 꼭 같은 글상자를 `new` 로 바꾼다(음성 메모 안내문 → 녹음으로 다시 받아 적은 글).
    /// 보던 자리와 커서는 그대로 둔다. 그런 글상자가 없으면 false.
    /// 올가미로 고른 글상자의 글을 앱이 바꾸기 전에 고르기를 푼다 — 고른 글자 범위(NSRange)가 옛 글 기준이라
    /// 그대로 끌거나 지우면 범위를 넘어 앱이 꺼지거나 엉뚱한 글자가 떼어짐(검토 2026-11-26).
    private func releaseLasso(touching id: UUID) {
        if lassoPartial[id] != nil || lassoItems.contains(id) {
            clearLasso()
        }
    }

    func replaceTextItem(_ old: String, with new: String) -> Bool {
        guard let index = note.texts.firstIndex(where: { $0.text == old }) else { return false }
        let id = note.texts[index].id
        releaseLasso(touching: id)
        note.texts[index].text = new
        textViews[id]?.attributedText = NSAttributedString(string: new, attributes: Self.textAttributes)
        layoutText(id)
        resetUndoHistory()
        commit()
        return true
    }

    /// 글씨 칸 글이 시작한 자리: 고른 글상자와, 커서 앞에 있는 `text` 의 첫 글자 위치(UTF-16).
    /// 커서 앞이 `text` 로 끝나지 않으면 nil.
    func sessionAnchor(before text: String) -> (id: UUID, location: Int)? {
        guard let id = selectedID, let textView = textViews[id] else { return nil }
        let cursor = textView.selectedRange.location
        let length = (text as NSString).length
        let all = textView.text as NSString
        guard cursor >= length, cursor <= all.length,
              all.substring(with: NSRange(location: cursor - length, length: length)) == text else { return nil }
        return (id, cursor - length)
    }

    /// 글상자 `id` 의 `location` 자리에 있는 `old` 를 `new` 로 바꾼다 — 커서를 옮긴 뒤 늦게 온 손글씨 결과를
    /// 쓰던 원래 자리에 넣으려고(재검토 2026-11-26). 그 자리 글이 `old` 가 아니면(그새 고쳤거나 글상자가 없어짐) false.
    func replaceText(in id: UUID, at location: Int, old: String, with new: String) -> Bool {
        // 키보드로 한글을 조합하는 중이면 건드리지 않는다(조합이 깨짐).
        guard let textView = textViews[id], textView.markedTextRange == nil else { return false }
        let all = textView.text as NSString
        let range = NSRange(location: location, length: (old as NSString).length)
        guard location >= 0, NSMaxRange(range) <= all.length, all.substring(with: range) == old else { return false }
        releaseLasso(touching: id)
        // 커서가 바꾼 곳보다 뒤에 있으면 늘어난(줄어든) 글자 수만큼 같이 옮긴다 — 다음 글이 낱말 한가운데 들어가지 않게.
        let selection = textView.selectedRange
        let delta = (new as NSString).length - range.length
        programmaticEdit = true
        textView.textStorage.replaceCharacters(in: range,
                                               with: NSAttributedString(string: new, attributes: Self.textAttributes))
        if selection.location >= NSMaxRange(range) {
            let moved = max(0, min(selection.location + delta, (textView.text as NSString).length))
            textView.selectedRange = NSRange(location: moved, length: 0)
        }
        programmaticEdit = false
        textViewDidChange(textView)
        // 앱이 글을 직접 바꿨으므로 옛 되돌리기 기록을 버린다(↶가 엉뚱한 범위에 적용되지 않게).
        resetUndoHistory()
        return true
    }

    /// 커서 바로 앞이 `old`일 때만 `new`로 바꾼다.
    func replaceBeforeCursor(_ old: String, with new: String) -> Bool {
        guard let textView = selectedTextView,
              let selection = textView.selectedTextRange, selection.isEmpty,
              let start = textView.position(from: selection.start, offset: -(old as NSString).length),
              let range = textView.textRange(from: start, to: selection.start),
              textView.text(in: range) == old else { return false }
        programmaticEdit = true
        textView.replace(range, withText: new)
        programmaticEdit = false
        textViewDidChange(textView)
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard let id = textViews.first(where: { $0.value === textView })?.key,
              let index = note.texts.firstIndex(where: { $0.id == id }),
              note.texts[index].text != textView.text else { return }
        note.texts[index].text = textView.text
        layoutText(id)
        commit()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        textView.typingAttributes = Self.textAttributes
    }

    // MARK: - 사진

    func addImage(_ image: UIImage) {
        addImages([image])
    }

    /// 여러 장을 위에서 아래로 이어서 넣는다 (문서 스캔).
    func addImages(_ images: [UIImage]) {
        var top = visibleTop + 20
        var lastID: UUID?
        for image in images {
            guard let item = storeImage(image, top: top) else { continue }
            top = item.y + item.height + 12
            lastID = item.id
        }
        guard let lastID else { return }
        updateVisibleImages()
        select(lastID)
        commit()
    }

    private func storeImage(_ image: UIImage, top: CGFloat) -> ImageItem? {
        let maxSide: CGFloat = 1600
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = resized.jpegData(compressionQuality: 0.8) else { return nil }
        let folder = NoteStore.imageFolder(for: note.id)
        let fileName = UUID().uuidString + ".jpg"
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(fileName))
        } catch {
            return nil
        }
        let width = max(60, bounds.width - 40)
        let item = ImageItem(x: insertLeft + 20, y: top,
                             width: width, height: width * size.height / size.width,
                             fileName: fileName)
        note.images.append(item)
        addImageView(for: item)
        return item
    }

    func deleteSelected() {
        // 올가미로 끄는 도중(획을 빼 둔 상태)에는 획 번호가 안 맞아 엉뚱한 것을 지우므로 하지 않는다(재검토 2026-11-26).
        if lassoMoving {
            return
        }
        if hasLassoSelection {
            splitPartialSelections()
            lassoItems.forEach(removeItem)
            if !lassoStrokes.isEmpty {
                var strokes = canvas.drawing.strokes
                for index in lassoStrokes.sorted(by: >) where index < strokes.count {
                    strokes.remove(at: index)
                }
                canvas.drawing = PKDrawing(strokes: strokes)
                note.drawing = canvas.drawing.dataRepresentation()
            }
            // 앱이 글·필기를 직접 바꿨으므로 옛 되돌리기 기록을 버린다(↶로 앱이 꺼지지 않게, 2026-11-21).
            resetUndoHistory()
            clearLasso()
            commit()
            return
        }
        guard let id = selectedID else { return }
        removeItem(id)
        selectedID = nil
        hideHandles()
        onSelectionChange?(false)
        commit()
    }

    private func removeItem(_ id: UUID) {
        if let view = textViews.removeValue(forKey: id) {
            view.removeFromSuperview()
            note.texts.removeAll { $0.id == id }
        }
        if let view = imageViews.removeValue(forKey: id) {
            view.removeFromSuperview()
            if let item = note.images.first(where: { $0.id == id }) {
                try? FileManager.default.removeItem(
                    at: NoteStore.imageFolder(for: note.id).appendingPathComponent(item.fileName))
            }
            note.images.removeAll { $0.id == id }
        }
    }

    // MARK: - 필기

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !lassoMoving else { return }
        // 방금 그은 획이 거의 직선이면 반듯한 직선으로 바꾼다.
        let strokes = canvasView.drawing.strokes
        let isNewStroke = strokes.count == knownStrokeCount + 1
        knownStrokeCount = strokes.count
        if straightenLines, isNewStroke, currentTool == .pen || currentTool == .highlighter,
           let last = strokes.last, let straight = Self.straightened(last) {
            canvasView.drawing = PKDrawing(strokes: strokes.dropLast() + [straight])
        }
        let data = canvasView.drawing.dataRepresentation()
        guard data != note.drawing else { return }
        note.drawing = data
        commit()
    }

    /// 획이 거의 직선이면 같은 굵기의 반듯한 직선 획을 돌려준다. 곡선이거나 짧은 획(글씨)은 nil.
    private static func straightened(_ stroke: PKStroke) -> PKStroke? {
        let points = stroke.path.map { $0.location.applying(stroke.transform) }
        guard points.count >= 2, let start = points.first, var end = points.last else { return nil }
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length >= 40 else { return nil }

        // 시작점과 끝점을 이은 선에서 가장 멀리 벗어난 거리와, 실제로 그은 길이를 본다.
        var deviation: CGFloat = 0
        var travelled: CGFloat = 0
        var previous = start
        for point in points {
            deviation = max(deviation, abs((point.x - start.x) * dy - (point.y - start.y) * dx) / length)
            travelled += ((point.x - previous.x) * (point.x - previous.x)
                + (point.y - previous.y) * (point.y - previous.y)).squareRoot()
            previous = point
        }
        guard deviation <= max(4, length * 0.06), travelled <= length * 1.15 else { return nil }

        // 가로·세로에 가까우면(약 6도 이내) 정확히 가로·세로로 맞춘다.
        if abs(dy) < length * 0.1 {
            end.y = start.y
        } else if abs(dx) < length * 0.1 {
            end.x = start.x
        }

        // 굵기와 진하기는 원래 획의 가운데 점을 따라 고르게 준다.
        let sample = stroke.path[stroke.path.count / 2]
        let steps = max(4, Int(length / 10))
        let controlPoints = (0...steps).map { step -> PKStrokePoint in
            let ratio = CGFloat(step) / CGFloat(steps)
            let location = CGPoint(x: start.x + (end.x - start.x) * ratio, y: start.y + (end.y - start.y) * ratio)
            return PKStrokePoint(location: location, timeOffset: TimeInterval(ratio), size: sample.size,
                                 opacity: sample.opacity, force: sample.force,
                                 azimuth: sample.azimuth, altitude: sample.altitude)
        }
        let path = PKStrokePath(controlPoints: controlPoints, creationDate: stroke.path.creationDate)
        // 새 획을 만들지 않고 원래 획을 고쳐 쓴다 — ↶(되돌리기)가 "방금 그은 그 획"을 찾아 지울 수 있게(1판 검토 2026-11-26).
        // 점은 이미 transform을 적용한 자리로 만들었으므로 transform은 비운다.
        var straight = stroke
        straight.path = path
        straight.transform = .identity
        return straight
    }

    // MARK: - 선택·이동·크기

    /// 옮기기 끌기(movePan)가 처음 닿은 자리(종이 기준)
    private var panTouchStart: CGPoint?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === movePan {
            panTouchStart = touch.location(in: underlay)
        }
        return true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === movePan {
            // 사진은 그냥 끌어서 옮긴다. 글상자는 왼쪽 위 손잡이를 잡았을 때만 — 글 위에서 밀면 노트가 스크롤된다.
            guard let id = selectedID else { return false }
            // 끌기가 알아챈 때의 자리가 아니라 처음 닿은 자리로 잰다(몇 pt 끈 뒤라 손잡이에서 벗어나 보이지 않게, 검토 2026-11-26).
            // 처음 닿은 자리는 shouldReceive 에서 받아 둔다(이 때의 translation 값은 보장되지 않음 — 재검토).
            let point = panTouchStart ?? gestureRecognizer.location(in: underlay)
            if let view = imageViews[id] {
                return view.frame.insetBy(dx: -20, dy: -20).contains(point)
            }
            guard textViews[id] != nil else { return false }
            return isOnKnob(point)
        }
        if gestureRecognizer === moveHold {
            // 글 위를 꾹 누르면 돋보기. 손잡이 위에서는 시작하지 않는다(손잡이는 옮기기).
            let point = gestureRecognizer.location(in: underlay)
            if isOnKnob(point) {
                return false
            }
            return hitText(at: point) != nil
        }
        if gestureRecognizer === pinch {
            guard let id = selectedID else { return false }
            return imageViews[id] != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func handleLasso(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: underlay)
        switch gesture.state {
        case .began:
            if hasLassoSelection, let path = lassoPath, path.bounds.insetBy(dx: -24, dy: -24).contains(point) {
                beginLassoMove()
            } else {
                clearLasso()
                let path = UIBezierPath()
                path.move(to: point)
                lassoPath = path
            }
            lastLassoPoint = point
        case .changed:
            if lassoMoving {
                translateLasso(by: CGPoint(x: point.x - lastLassoPoint.x, y: point.y - lastLassoPoint.y))
            } else {
                lassoPath?.addLine(to: point)
                lassoLayer.path = lassoPath?.cgPath
            }
            lastLassoPoint = point
        case .ended, .cancelled:
            if lassoMoving {
                finishLassoMove()
            } else {
                finishLassoLoop()
            }
        default:
            break
        }
    }

    private func finishLassoLoop() {
        guard let path = lassoPath else { return }
        path.close()

        // 글자는 낱자 단위로 고른다. 글상자의 글자가 모두 들어오면 글상자째, 일부만 들어오면 그 글자만.
        var wholeTexts: [UUID] = []
        lassoPartial = [:]
        for item in note.texts {
            guard let view = textViews[item.id] else { continue }
            let picked = characters(in: view, inside: path)
            if picked.selected.isEmpty {
                continue
            } else if picked.selected.count == picked.total {
                wholeTexts.append(item.id)
            } else {
                lassoPartial[item.id] = picked.selected
            }
        }
        let images = note.images.filter { item in
            guard item.locked != true, let frame = imageViews[item.id]?.frame else { return false }
            return path.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        lassoItems = wholeTexts + images.map { $0.id }
        lassoStrokes = canvas.drawing.strokes.enumerated().compactMap { index, stroke in
            var inside = 0
            var total = 0
            for strokePoint in stroke.path {
                total += 1
                if path.contains(strokePoint.location.applying(stroke.transform)) {
                    inside += 1
                }
            }
            let bounds = stroke.renderBounds
            let centerInside = path.contains(CGPoint(x: bounds.midX, y: bounds.midY))
            return total > 0 && (inside * 2 > total || centerInside) ? index : nil
        }

        if hasLassoSelection {
            lassoLayer.path = path.cgPath
            onSelectionChange?(true)
        } else {
            clearLasso()
        }
    }

    /// 글상자의 글자(공백 제외) 가운데 중심이 올가미 안에 있는 것들의 범위와, 전체 글자 수.
    private func characters(in view: UITextView, inside path: UIBezierPath) -> (selected: [NSRange], total: Int) {
        let layout = view.layoutManager
        layout.ensureLayout(for: view.textContainer)
        let text = view.text as NSString
        var selected: [NSRange] = []
        var total = 0
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length),
                                 options: .byComposedCharacterSequences) { substring, range, _, _ in
            guard let substring, !substring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            total += 1
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
                .offsetBy(dx: view.frame.minX, dy: view.frame.minY)
            if path.contains(CGPoint(x: rect.midX, y: rect.midY)) {
                selected.append(range)
            }
        }
        return (selected, total)
    }

    /// 일부 글자만 고른 글상자에서 그 글자를 떼어내 새 글상자로 만든다. 떼어낸 글상자는 올가미 선택에 들어간다.
    private func splitPartialSelections() {
        for (id, ranges) in lassoPartial {
            guard let view = textViews[id] else { continue }
            let layout = view.layoutManager
            let text = view.text as NSString
            func lineTop(_ range: NSRange) -> CGFloat {
                layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: range.location),
                                        effectiveRange: nil).minY
            }

            // 같은 줄에서 띄어쓰기만 사이에 둔 글자들은 한 덩어리로 묶는다.
            var runs: [NSRange] = []
            for range in ranges {
                if let last = runs.last {
                    let gap = NSRange(location: NSMaxRange(last), length: range.location - NSMaxRange(last))
                    let onlySpaces = text.substring(with: gap).allSatisfy { $0 == " " || $0 == "\t" }
                    if onlySpaces, lineTop(last) == lineTop(range) {
                        runs[runs.count - 1] = NSRange(location: last.location,
                                                       length: NSMaxRange(range) - last.location)
                        continue
                    }
                }
                runs.append(range)
            }

            let pieces = runs.map { run -> TextItem in
                let glyphs = layout.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
                let rect = layout.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
                return TextItem(x: view.frame.minX + rect.minX, y: view.frame.minY + lineTop(run),
                                text: text.substring(with: run))
            }

            let remaining = NSMutableString(string: text)
            for run in runs.reversed() {
                remaining.deleteCharacters(in: run)
            }
            let rest = remaining as String
            if rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                removeItem(id)
            } else if let index = note.texts.firstIndex(where: { $0.id == id }) {
                note.texts[index].text = rest
                view.attributedText = NSAttributedString(string: rest, attributes: Self.textAttributes)
                layoutText(id)
            }

            for piece in pieces {
                note.texts.append(piece)
                addTextView(for: piece)
                layoutText(piece.id)
                lassoItems.append(piece.id)
            }
        }
        lassoPartial = [:]
    }

    private func translateLasso(by delta: CGPoint) {
        for id in lassoItems {
            if let view = itemView(id) {
                view.frame.origin = CGPoint(x: view.frame.minX + delta.x, y: view.frame.minY + delta.y)
            }
        }
        if let ghost = lassoGhost {
            ghost.frame.origin = CGPoint(x: ghost.frame.minX + delta.x, y: ghost.frame.minY + delta.y)
        }
        lassoPath?.apply(CGAffineTransform(translationX: delta.x, y: delta.y))
        lassoLayer.path = lassoPath?.cgPath
        lassoMoved = CGPoint(x: lassoMoved.x + delta.x, y: lassoMoved.y + delta.y)
    }

    /// 끄는 동안 필기를 매번 다시 그리면 끊기므로, 고른 획은 그림 한 장으로 떠서 그것만 움직인다.
    private func beginLassoMove() {
        splitPartialSelections()
        lassoMoving = true
        lassoMoved = .zero
        guard !lassoStrokes.isEmpty else { return }
        let picked = Set(lassoStrokes)
        let all = canvas.drawing.strokes
        lassoPicked = all.enumerated().filter { picked.contains($0.offset) }.map { $0.element }
        lassoRest = all.enumerated().filter { !picked.contains($0.offset) }.map { $0.element }

        // 끄는 도중에 풀리면 획 순서까지 그대로 되돌리려고 처음 그림을 남겨 둔다(펜·형광펜 겹침 순서, 재검토 2026-11-26).
        lassoOriginal = canvas.drawing
        let pickedDrawing = PKDrawing(strokes: lassoPicked)
        let rect = pickedDrawing.bounds.insetBy(dx: -4, dy: -4)
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = pickedDrawing.image(from: rect, scale: UIScreen.main.scale)
        }
        let ghost = UIImageView(image: image)
        ghost.frame = rect
        overlay.addSubview(ghost)
        lassoGhost = ghost
        canvas.drawing = PKDrawing(strokes: lassoRest)
    }

    private func finishLassoMove() {
        // 줄노트·모눈에서는 줄 간격 단위로 옮겨서 글자가 줄에서 벗어나지 않게 한다.
        if note.template != .blank {
            let line = Self.lineHeight
            let snapped = (lassoMoved.y / line).rounded() * line
            translateLasso(by: CGPoint(x: 0, y: snapped - lassoMoved.y))
        }
        // 종이 왼쪽·위 밖으로 끌어내면 화면이 거기까지 가지 않아 다시 잡을 수 없으므로, 묶음 전체를 안으로 되돌린다(2026-11-21).
        // 줄 맞추기 뒤에 하고, 줄노트면 줄 간격 단위로 올려 글과 필기가 어긋나지 않게 한다.
        // 필기 미리보기 그림은 획보다 사방 4pt 넓게 떴으므로 그만큼 빼고 잰다.
        let frames = lassoItems.compactMap { itemView($0)?.frame }
            + (lassoGhost.map { [$0.frame.insetBy(dx: 4, dy: 4)] } ?? [])
        if let minX = frames.map({ $0.minX }).min(), let minY = frames.map({ $0.minY }).min(), minX < 0 || minY < 0 {
            let line = Self.lineHeight
            let up = minY < 0 ? (note.template != .blank ? (-minY / line).rounded(.up) * line : -minY) : 0
            translateLasso(by: CGPoint(x: max(0, -minX), y: up))
        }
        if let ghost = lassoGhost {
            let move = CGAffineTransform(translationX: lassoMoved.x, y: lassoMoved.y)
            let moved = lassoPicked.map { stroke -> PKStroke in
                var stroke = stroke
                stroke.transform = stroke.transform.concatenating(move)
                return stroke
            }
            canvas.drawing = PKDrawing(strokes: lassoRest + moved)
            lassoStrokes = Array(lassoRest.count..<(lassoRest.count + moved.count))
            ghost.removeFromSuperview()
            lassoGhost = nil
            lassoOriginal = nil
            lassoPicked = []
            lassoRest = []
        }
        for id in lassoItems {
            guard let frame = itemView(id)?.frame else { continue }
            if let index = note.texts.firstIndex(where: { $0.id == id }) {
                note.texts[index].x = max(0, frame.minX)
                note.texts[index].y = max(0, frame.minY)
                layoutText(id)
            } else if let index = note.images.firstIndex(where: { $0.id == id }) {
                note.images[index].x = frame.minX
                note.images[index].y = max(0, frame.minY)
            }
        }
        lassoMoving = false
        note.drawing = canvas.drawing.dataRepresentation()
        // 앱이 필기·글을 직접 바꿨으므로 옛 되돌리기 기록은 버린다(↶로 앱이 꺼지거나 엉뚱한 획이 움직이지 않게).
        resetUndoHistory()
        commit()
    }

    private func clearLasso() {
        // 끄는 도중(고른 획을 잠시 빼 둔 상태)에 불리면 빼 둔 획을 되돌려 놓는다 — 안 그러면 그 필기가 사라진다(2026-11-21).
        if lassoMoving {
            if lassoGhost != nil {
                canvas.drawing = lassoOriginal ?? PKDrawing(strokes: lassoRest + lassoPicked)
                note.drawing = canvas.drawing.dataRepresentation()
                lassoPicked = []
                lassoRest = []
            }
            // 끌던 글상자·사진도 저장된 제자리로 되돌린다(화면과 저장 내용이 어긋나지 않게).
            // 필기 없이 글·사진만 끌던 때도 같다(전엔 필기가 있을 때만 되돌렸음, 검토 2026-11-26).
            for id in lassoItems {
                if note.texts.contains(where: { $0.id == id }) {
                    layoutText(id)
                } else if let item = note.images.first(where: { $0.id == id }) {
                    imageViews[id]?.frame = CGRect(x: item.x, y: item.y, width: item.width, height: item.height)
                }
            }
            // 끌기 시작할 때 글 일부를 떼어 새 글상자로 나눴으므로(splitPartialSelections) 옛 되돌리기 기록을 버린다.
            resetUndoHistory()
        }
        let hadSelection = hasLassoSelection
        lassoPath = nil
        lassoLayer.path = nil
        lassoItems = []
        lassoStrokes = []
        lassoPartial = [:]
        lassoMoving = false
        lassoGhost?.removeFromSuperview()
        lassoGhost = nil
        lassoOriginal = nil
        if hadSelection {
            onSelectionChange?(false)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        keepPosition = false
        if currentTool == .lasso {
            clearLasso()
            return
        }
        let point = gesture.location(in: underlay)
        // 손잡이를 톡 누른 것은 아무 일도 안 한다(전엔 글상자 밖이라 고르기가 풀리고 빈 글상자는 지워졌음, 검토 2026-11-26).
        if isOnKnob(point) {
            return
        }
        onTap?()
        if let id = hitItem(at: point) {
            select(id)
            if let textView = textViews[id],
               let position = textView.closestPosition(to: underlay.convert(point, to: textView)) {
                textView.selectedTextRange = textView.textRange(from: position, to: position)
            }
        } else if selectedID != nil {
            deselect()
        } else {
            createText(at: point)
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let id = selectedID, let view = itemView(id) else { return }
        switch gesture.state {
        case .began:
            dragStart = view.frame
            let point = gesture.location(in: underlay)
            isResizing = imageViews[id] != nil
                && abs(point.x - dragStart.maxX) < 36 && abs(point.y - dragStart.maxY) < 36
        case .changed:
            let move = gesture.translation(in: underlay)
            if isResizing {
                // 화이트보드는 화면 폭이 아니라 판 폭이 한계다(전엔 화면 폭으로 재어 −4,000 pt처럼 튐, 2026-11-21).
                let limit = max(60, layoutWidth - dragStart.minX)
                let width = min(max(60, dragStart.width + move.x), limit)
                view.frame = CGRect(x: dragStart.minX, y: dragStart.minY,
                                    width: width, height: width * dragStart.height / dragStart.width)
            } else {
                view.frame.origin = CGPoint(x: dragStart.minX + move.x, y: max(0, dragStart.minY + move.y))
            }
            layoutHandle()
        case .ended, .cancelled:
            storeFrame(id, view.frame)
        default:
            break
        }
    }

    /// 글 위를 꾹 누르면 아이폰처럼 돋보기가 뜨고, 누른 채 움직이는 동안 커서가 손가락을 따라간다.
    /// 손을 떼면 그 자리에 커서가 남아, 글씨 칸·키보드·마이크로 쓴 글이 거기 들어간다. 그동안 노트는 스크롤되지 않는다.
    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: underlay)
        switch gesture.state {
        case .began:
            guard let id = hitText(at: point), let textView = textViews[id] else { return }
            // 글씨 칸에 쓰던 글을 먼저 확정한다(페이지를 누를 때와 같게) — 안 그러면 다음 인식이 새 커서 앞 글을 바꿔 씀.
            onTap?()
            keepPosition = false
            // 이미 고른 글상자여도 늘 부른다 — 커서를 다시 쥐게(제목란을 누른 뒤 등). 같은 것이면 풀지 않는다.
            select(id)
            loupeTextID = id
            canvas.isScrollEnabled = false
            let caret = placeCursor(in: textView, at: point)
            loupe = UITextLoupeSession.begin(at: CGPoint(x: caret.midX, y: caret.midY),
                                             fromSelectionWidgetView: nil, in: textView)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .changed:
            guard let id = loupeTextID, let textView = textViews[id] else { return }
            let caret = placeCursor(in: textView, at: point)
            loupe?.move(to: CGPoint(x: underlay.convert(point, to: textView).x, y: caret.midY),
                        withCaretRect: caret, trackingCaret: true)
        default:
            // 끝·취소·실패: 돋보기를 닫고 스크롤을 되돌린다.
            loupe?.invalidate()
            loupe = nil
            loupeTextID = nil
            canvas.isScrollEnabled = true
        }
    }

    /// 손가락 자리(종이 기준)에 가장 가까운 글자 사이에 커서를 놓고, 커서 사각형(글상자 기준)을 돌려준다.
    @discardableResult
    private func placeCursor(in textView: UITextView, at point: CGPoint) -> CGRect {
        let local = underlay.convert(point, to: textView)
        guard let position = textView.closestPosition(to: local) else { return .zero }
        textView.selectedTextRange = textView.textRange(from: position, to: position)
        return textView.caretRect(for: position)
    }

    /// 이 자리(종이 기준)가 글상자 옮기기 손잡이 위인지. 손잡이는 확대 배율과 상관없이 화면에서 같은 크기라
    /// 잡는 거리도 화면 기준 20pt로 잰다.
    private func isOnKnob(_ point: CGPoint) -> Bool {
        guard !moveKnob.isHidden else { return false }
        // 고른 글상자의 글자 위는 손잡이로 보지 않는다 — 글 위 누르기·꾹 누르기(돋보기)가 손잡이에 먹히지 않게.
        if let id = selectedID, let view = textViews[id], view.frame.insetBy(dx: 0, dy: 2).contains(point) {
            return false
        }
        let reach = Self.knobReach / max(canvas.zoomScale, 0.01)
        return hypot(point.x - moveKnob.center.x, point.y - moveKnob.center.y) < reach
    }

    /// 이 자리에 있는 글상자(조금 넉넉하게). 사진은 보지 않는다.
    private func hitText(at point: CGPoint) -> UUID? {
        note.texts.last(where: { textViews[$0.id]?.frame.insetBy(dx: -6, dy: -6).contains(point) == true })?.id
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let id = selectedID, let view = imageViews[id] else { return }
        switch gesture.state {
        case .began:
            dragStart = view.frame
        case .changed:
            // 화이트보드는 판 폭까지 키울 수 있다(전엔 화면 폭에서 멈춤, 2026-11-21).
            let width = min(max(60, dragStart.width * gesture.scale), isBoard ? layoutWidth : bounds.width)
            let height = width * dragStart.height / dragStart.width
            view.frame = CGRect(x: dragStart.midX - width / 2, y: max(0, dragStart.midY - height / 2),
                                width: width, height: height)
            layoutHandle()
        case .ended, .cancelled:
            storeFrame(id, view.frame)
        default:
            break
        }
    }

    private var selectedTextView: UITextView? {
        selectedID.flatMap { textViews[$0] }
    }

    private func itemView(_ id: UUID) -> UIView? {
        textViews[id] ?? imageViews[id]
    }

    private func hitItem(at point: CGPoint) -> UUID? {
        if let text = note.texts.last(where: { textViews[$0.id]?.frame.insetBy(dx: -6, dy: -6).contains(point) == true }) {
            return text.id
        }
        return note.images.last { $0.locked != true && imageViews[$0.id]?.frame.contains(point) == true }?.id
    }

    private func select(_ id: UUID) {
        if selectedID != id {
            deselect()
        }
        selectedID = id
        keepPosition = false
        if let view = itemView(id) {
            view.layer.borderColor = UIColor.systemBlue.withAlphaComponent(0.6).cgColor
            view.layer.borderWidth = 1
        }
        if let textView = textViews[id] {
            applyInputView()
            textView.becomeFirstResponder()
        }
        layoutHandle()
        onSelectionChange?(true)
    }

    private func deselect() {
        guard let id = selectedID else { return }
        selectedID = nil
        hideHandles()
        if let view = itemView(id) {
            view.layer.borderWidth = 0
        }
        if let textView = textViews[id] {
            textView.resignFirstResponder()
            if textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textView.removeFromSuperview()
                textViews[id] = nil
                note.texts.removeAll { $0.id == id }
                commit()
            }
        }
        onSelectionChange?(false)
    }

    private func createText(at point: CGPoint) {
        let id = placeText(at: point, text: "")
        select(id)
    }

    /// 글상자를 만들어 종이에 놓기만 한다(고르지 않음 — 쓰던 커서·키보드·보던 자리를 그대로 둔다).
    @discardableResult
    private func placeText(at point: CGPoint, text: String) -> UUID {
        let line = Self.lineHeight
        let x = min(max(12, point.x), max(12, layoutWidth - 80))
        let y = note.template == .blank ? max(0, point.y - line / 2) : max(0, (point.y / line).rounded(.down) * line)
        let item = TextItem(x: x, y: y, text: text)
        note.texts.append(item)
        addTextView(for: item)
        layoutText(item.id)
        return item.id
    }

    private func storeFrame(_ id: UUID, _ frame: CGRect) {
        if let index = note.texts.firstIndex(where: { $0.id == id }) {
            let line = Self.lineHeight
            note.texts[index].x = min(max(8, frame.minX), max(8, layoutWidth - 60))
            note.texts[index].y = note.template == .blank ? frame.minY : max(0, (frame.minY / line).rounded() * line)
            layoutText(id)
        } else if let index = note.images.firstIndex(where: { $0.id == id }) {
            note.images[index].x = frame.minX
            note.images[index].y = frame.minY
            note.images[index].width = frame.width
            note.images[index].height = frame.height
        }
        layoutHandle()
        commit()
    }

    // MARK: - 배치

    private func addTextView(for item: TextItem) {
        let textView = UITextView()
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.attributedText = NSAttributedString(string: item.text, attributes: Self.textAttributes)
        textView.typingAttributes = Self.textAttributes
        textView.delegate = self
        // 화면 맨 위(시계) 누르기는 종이만 받게 한다 — 글상자들도 받으면 iOS가 아무 곳에도 보내지 않는다.
        textView.scrollsToTop = false
        underlay.addSubview(textView)
        textViews[item.id] = textView
    }

    private func addImageView(for item: ImageItem) {
        // 이미지 내용은 화면 근처에 올 때 읽는다(updateVisibleImages).
        let imageView = UIImageView()
        imageView.contentMode = .scaleToFill
        imageView.frame = CGRect(x: item.x, y: item.y, width: item.width, height: item.height)
        if item.locked == true {
            imageView.layer.borderColor = UIColor(white: 0.8, alpha: 1).cgColor
            imageView.layer.borderWidth = 0.5
        }
        // 사진은 글자 아래에 둔다.
        underlay.insertSubview(imageView, at: imageViews.count)
        imageViews[item.id] = imageView
    }

    /// 쪽수가 많은 PDF에서도 메모리가 넘치지 않게, 화면 근처의 이미지만 올려 둔다.
    private func updateVisibleImages() {
        let visibleHeight = canvas.bounds.height / canvas.zoomScale
        let visibleWidth = canvas.bounds.width / canvas.zoomScale
        let near = CGRect(x: visibleLeft, y: visibleTop, width: visibleWidth, height: visibleHeight)
            .insetBy(dx: -visibleWidth, dy: -visibleHeight)
        let folder = NoteStore.imageFolder(for: note.id)
        for item in note.images {
            guard let view = imageViews[item.id] else { continue }
            if view.frame.intersects(near) {
                if view.image == nil {
                    view.image = UIImage(contentsOfFile: folder.appendingPathComponent(item.fileName).path)
                }
            } else if view.image != nil {
                view.image = nil
            }
        }
    }

    // 글상자(UITextView)도 이 화면을 delegate로 두므로 같은 알림이 온다. 종이(canvas)의 것만 본다(2026-11-21).
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === canvas else { return }
        keepPosition = true
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard scrollView === canvas else { return false }
        // 화면 맨 위(시계)를 눌러 맨 위로 가는 것은 회원님이 하신 것이므로 막지 않는다.
        keepPosition = false
        return true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === canvas else { return }
        if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            || scrollView.isZooming || scrollView.isZoomBouncing {
            userOffset = scrollView.contentOffset
        } else if keepPosition {
            // 손으로 옮긴 것이 아닌데 화면이 움직였다(받아쓰기 글이 들어와 커서 쪽으로 끌려감) → 보던 자리로 되돌린다.
            let held = heldOffset()
            if scrollView.contentOffset != held {
                scrollView.contentOffset = held
            }
        }
        updateVisibleImages()
    }

    /// 손으로 옮겨 둔 자리. 글이 줄어 종이가 짧아졌으면 갈 수 있는 끝까지만.
    private func heldOffset() -> CGPoint {
        let inset = canvas.adjustedContentInset
        let maxX = max(-inset.left, canvas.contentSize.width + inset.right - canvas.bounds.width)
        let maxY = max(-inset.top, canvas.contentSize.height + inset.bottom - canvas.bounds.height)
        return CGPoint(x: min(max(userOffset.x, -inset.left), maxX),
                       y: min(max(userOffset.y, -inset.top), maxY))
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        applyZoom()
        updateVisibleImages()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // 확대한 배율에 맞춰 글자를 다시 그려 흐려지지 않게 한다.
        let sharpness = UIScreen.main.scale * max(1, scale)
        func sharpen(_ view: UIView) {
            view.contentScaleFactor = sharpness
            view.subviews.forEach(sharpen)
        }
        textViews.values.forEach(sharpen)
    }

    /// 종이(글자·사진·속지)와 올가미 표시를 필기 레이어와 같은 배율로 맞춘다.
    private func applyZoom() {
        let scale = canvas.zoomScale
        let scaled = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
        if canvas.contentSize != scaled {
            canvas.contentSize = scaled
        }
        for view in [underlay, overlay] {
            view.bounds = CGRect(origin: .zero, size: pageSize)
            view.center = .zero
            view.transform = CGAffineTransform(scaleX: scale, y: scale)
        }
        // 글상자 손잡이는 확대해도 화면에서 같은 크기로(작게 줄면 잡기 어렵고, 크게 늘면 글을 가림).
        let inverse = 1 / max(scale, 0.01)
        moveKnob.transform = CGAffineTransform(scaleX: inverse, y: inverse)
        if selectedID != nil {
            layoutHandle()
        }
        // 축소해서 종이가 화면보다 좁아지면 가운데에 둔다.
        let side = max(0, (canvas.bounds.width - scaled.width) / 2)
        if canvas.contentInset.left != side {
            canvas.contentInset = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
        }
    }

    /// A4 한 장이 끝나는 자리마다 구분선을 긋는다. 불러온 PDF는 원래 쪽 테두리가 있어 긋지 않는다.
    private func updateSeparators() {
        let pages = note.pageBreaks == nil && !isBoard ? Int((pageSize.height / pageHeight).rounded()) : 0
        let needed = max(0, pages - 1)
        while separators.count < needed {
            let line = UIView()
            line.backgroundColor = UIColor(white: 0.55, alpha: 1)
            underlay.addSubview(line)
            separators.append(line)
        }
        while separators.count > needed {
            separators.removeLast().removeFromSuperview()
        }
        for (index, line) in separators.enumerated() {
            line.frame = CGRect(x: 0, y: CGFloat(index + 1) * pageHeight - 1, width: pageSize.width, height: 2)
        }
    }

    private func layoutText(_ id: UUID) {
        guard bounds.width > 0, let textView = textViews[id],
              let item = note.texts.first(where: { $0.id == id }) else { return }
        // 화이트보드에서는 글상자가 끝없이 길어지지 않게 폭을 정해 둔다.
        let width = isBoard ? 600 : max(60, bounds.width - item.x - 12)
        let fitted = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        textView.frame = CGRect(x: item.x, y: item.y, width: width, height: max(Self.lineHeight, fitted.height))
        // 글이 늘어 글상자가 길어지면 아래쪽 손잡이도 따라 내려가게(안 그러면 새 줄 글자를 덮고 잡을 수도 없음, 검토 2026-11-26).
        if id == selectedID {
            layoutHandle()
        }
    }

    /// 사진: 오른쪽 아래 크기 손잡이 / 글상자: 왼쪽 위 옮기기 손잡이(2026-11-26).
    private func layoutHandle() {
        guard let id = selectedID else {
            hideHandles()
            return
        }
        if let view = imageViews[id] {
            moveKnob.isHidden = true
            handle.center = CGPoint(x: view.frame.maxX, y: view.frame.maxY)
            handle.isHidden = false
            underlay.bringSubviewToFront(handle)
        } else if let view = textViews[id] {
            handle.isHidden = true
            // 첫 줄 글자 위가 아니라 그 위쪽에 둔다(첫 글자 꾹 누르기 = 돋보기가 되게). 종이 끝에서는 화면 안으로.
            // 손잡이는 화면에서 늘 같은 크기라 떨어진 거리도 화면 기준으로(확대 배율로 나눔, 검토 2026-11-26).
            let inverse = 1 / max(canvas.zoomScale, 0.01)
            // 위에 자리가 없으면(맨 윗줄 글상자) 첫 글자를 덮지 않게 왼쪽 바깥, 거기도 없으면 글상자 아래로(검토 2026-11-26).
            var center = CGPoint(x: view.frame.minX - 4 * inverse, y: view.frame.minY - 12 * inverse)
            if center.y < 11 * inverse {
                center = view.frame.minX >= 26 * inverse
                    ? CGPoint(x: view.frame.minX - 13 * inverse, y: view.frame.minY + Self.lineHeight / 2)
                    : CGPoint(x: view.frame.minX + 11 * inverse, y: view.frame.maxY + 12 * inverse)
            }
            moveKnob.center = CGPoint(x: max(11 * inverse, center.x), y: center.y)
            moveKnob.isHidden = false
            underlay.bringSubviewToFront(moveKnob)
        } else {
            hideHandles()
        }
    }

    private func hideHandles() {
        handle.isHidden = true
        moveKnob.isHidden = true
    }

    private func applyInputView() {
        guard let textView = selectedTextView else { return }
        // 빈 inputView를 주면 커서는 유지되고 시스템 키보드만 숨겨진다.
        textView.inputView = useKeyboard ? nil : UIView()
        textView.reloadInputViews()
    }

    private func applyTemplate() {
        guard note.template != .blank else {
            underlay.backgroundColor = .white
            return
        }
        let line = Self.lineHeight
        let grid = note.template == .grid
        let tile = UIGraphicsImageRenderer(size: CGSize(width: line, height: line)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: line, height: line))
            UIColor(white: 0.8, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: line - 1, width: line, height: 1))
            if grid {
                context.fill(CGRect(x: line - 1, y: 0, width: 1, height: line))
            }
        }
        underlay.backgroundColor = UIColor(patternImage: tile)
    }

    private func updateContentSize() {
        guard bounds.width > 0 else { return }
        if isBoard {
            let content = contentBounds() ?? .zero
            pageSize = CGSize(width: max(Self.boardSide, content.maxX + 2000),
                              height: max(Self.boardSide, content.maxY + 2000))
            applyZoom()
            updateSeparators()
            return
        }
        let bottom = contentBottom()
        let height: CGFloat
        if let lastBreak = note.pageBreaks?.last {
            height = max(lastBreak, bottom) + 600
        } else {
            // A4 단위로 늘린다. 마지막 장을 절반 넘게 쓰면 다음 장이 생긴다.
            height = max(1, ((bottom + pageHeight / 2) / pageHeight).rounded(.up)) * pageHeight
        }
        pageSize = CGSize(width: bounds.width, height: height)
        applyZoom()
        updateSeparators()
    }

    private func contentBottom() -> CGFloat {
        var bottom: CGFloat = 0
        let inkBounds = canvas.drawing.bounds
        if !inkBounds.isNull, !inkBounds.isInfinite {
            bottom = inkBounds.maxY
        }
        for view in textViews.values {
            bottom = max(bottom, view.frame.maxY)
        }
        for view in imageViews.values {
            bottom = max(bottom, view.frame.maxY)
        }
        return bottom
    }

    private func commit() {
        note.modified = Date()
        updateContentSize()
        let snapshot = note
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(snapshot)
        }
    }
}
