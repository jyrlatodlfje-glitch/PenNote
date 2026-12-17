import AVFoundation
import Speech

/// 들어오는 소리를 계속 글자로 바꾼다. 소리는 아이폰 마이크든 워치에서 온 것이든 상관없다.
/// 인식 작업은 침묵이나 시간 제한으로 끝나므로, 끝날 때마다 앞의 글을 이어 붙이고 다시 시작한다.
final class LiveTranscriber {
    /// 지금까지 받아 적은 글 전체 (말하는 중인 부분 포함, 시각 없이 이어 붙인 글 — 견주기·다시 받아 적기 판단용)
    private(set) var text = ""
    /// 시각을 붙여 줄로 나눈 글. PC 회의 도구의 "_시간포함" 기록처럼 `[14:05:32] 말한 내용` 한 줄씩(2026-12-11 회원님
    /// "시간별로 음성메모를 만들어주잖아. 그런식으로 하게 해줘").
    var timedText: String {
        // 끝난 줄은 미리 만들어 둔 글을 쓴다 — 긴 회의에서 글이 올 때마다 모든 줄을 다시 만들지 않게(검토 2026-12-11).
        let current = TimedLines.format(currentLine)
        if finishedLinesText.isEmpty { return current }
        return current.isEmpty ? finishedLinesText : finishedLinesText + "\n" + current
    }
    /// 끝난 줄(lines)을 시각 붙은 글로 만들어 둔 것
    private var finishedLinesText = ""

    private func appendLine(_ line: TimedLines.Line) {
        lines.append(line)
        let formatted = TimedLines.format([line])
        finishedLinesText = finishedLinesText.isEmpty ? formatted : finishedLinesText + "\n" + formatted
    }
    /// 글이 바뀔 때마다 시각 붙은 글(timedText)을 넘긴다.
    var onText: ((String) -> Void)?

    /// 다 끝난 줄(시각·글). 멈춤 같은 일도 한 줄로 남는다(`mark`).
    private(set) var lines: [TimedLines.Line] = []
    /// 지금 말하는 중인 줄이 시작된 때(첫 글자가 온 때)
    private var lineStart: Date?
    /// 지금 작업의 글(taskHeard) 가운데 이미 앞 줄로 넘긴 앞부분 — 한 작업 안에서 오래 쉬면 줄을 나눈다.
    private var committedPrefix = ""
    /// 받아 적기가 연달아 실패했다고 이미 한 줄 남겼는지(되살아나면 다시 false)
    private var failureMarked = false

    private var finished = ""
    private var locale = VoiceLink.korean
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var running = false
    private var taskStarted = Date()
    private var quickFailures = 0
    /// 지금 작업에서 마지막으로 들은 글. 작업이 끝날 때 빈 글이 와도 이 글을 지키려고 (2026-11-15).
    private var taskHeard = ""
    /// 지금 작업에서 이미 굳힌 글(앞 작업들 + 이 작업 안에서 쉼 전에 들은 글)
    private var taskBase = ""
    private var lastResultAt = Date()
    /// `append`는 소리 스레드에서 불린다.
    private let lock = NSLock()

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async { done(status == .authorized) }
        }
    }

    @discardableResult
    func start(locale: String = VoiceLink.korean) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            return false
        }
        self.locale = locale
        self.recognizer = recognizer
        finished = ""
        text = ""
        // 앞서 남긴 줄(시작 전 `mark`)은 두고 말하던 줄만 비운다.
        lineStart = nil
        committedPrefix = ""
        failureMarked = false
        quickFailures = 0
        running = true
        beginTask()
        return true
    }

    /// 지금 말하는 중인 줄(아직 안 끝남)
    private var currentLine: [TimedLines.Line] {
        let spoken = Self.after(prefix: committedPrefix, in: taskHeard)
        guard let lineStart, !spoken.isEmpty else { return [] }
        return [TimedLines.Line(time: lineStart, text: spoken, event: false)]
    }

    /// `heard`에서 이미 앞 줄로 넘긴 앞부분을 뺀 나머지. 앞부분이 고쳐져 꼭 같지 않으면 글자 수만큼 뺀다.
    private static func after(prefix: String, in heard: String) -> String {
        guard !prefix.isEmpty else { return heard.trimmingCharacters(in: .whitespaces) }
        let rest = heard.hasPrefix(prefix) ? String(heard.dropFirst(prefix.count)) : String(heard.dropFirst(min(prefix.count, heard.count)))
        return rest.trimmingCharacters(in: .whitespaces)
    }

    /// 말하던 줄을 끝난 줄로 넘긴다. 같은 작업 안에서 뒤에 오는 글은 새 줄이 된다.
    private func closeLine() {
        if let line = currentLine.first {
            appendLine(line)
        }
        committedPrefix = taskHeard
        lineStart = nil
    }

    /// 멈춤·다시 받기 같은 일을 그 시각의 한 줄로 남긴다(화면 꺼진 뒤 왜 멈췄는지 알려고, 2026-12-11).
    /// 화면 스레드에서 부른다.
    func mark(_ event: String) {
        closeLine()
        appendLine(TimedLines.Line(time: Date(), text: event, event: true))
        onText?(timedText)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let request = self.request
        lock.unlock()
        request?.append(buffer)
    }

    func stop() {
        guard running else { return }
        running = false
        lock.lock()
        let request = self.request
        self.request = nil
        lock.unlock()
        request?.endAudio()
        // 마지막 말이 확정될 시간을 조금 준 뒤 끝낸다.
        let task = self.task
        self.task = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { task?.cancel() }
    }

    /// 받아 적은 글은 그대로 두고, 이어지는 말부터 다른 언어로 받는다.
    func change(locale: String) {
        guard running, locale != self.locale,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else { return }
        self.locale = locale
        self.recognizer = recognizer
        lock.lock()
        let old = request
        request = nil
        lock.unlock()
        old?.endAudio()
        task?.cancel()
        closeLine()
        finished = text
        quickFailures = 0
        beginTask()
    }

    private var currentRequest: SFSpeechAudioBufferRecognitionRequest? {
        lock.lock()
        defer { lock.unlock() }
        return request
    }

    private func beginTask() {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        lock.lock()
        self.request = request
        lock.unlock()
        taskStarted = Date()
        lastResultAt = Date()
        taskBase = finished
        taskHeard = ""
        committedPrefix = ""
        lineStart = nil
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                // 언어를 바꾸며 버린 작업의 늦은 결과는 받지 않는다. 멈춘 뒤의 마지막 결과는 받는다.
                guard let self, self.currentRequest === request || !self.running else { return }
                if let result {
                    let heard = result.bestTranscription.formattedString
                    let now = Date()
                    let gap = now.timeIntervalSince(self.lastResultAt)
                    self.lastResultAt = now
                    if !heard.isEmpty {
                        self.failureMarked = false
                        // iOS 18부터 잠깐 쉬었다 말하면 앞 글을 빼고 새 말만 보낸다.
                        // 새 글이 앞 글과 이어지지 않으면 앞 글을 굳혀 두고 뒤에 붙인다 (2026-11-15 실기기: "방금 말하는것만 남아").
                        if SpeechText.isRestart(previous: self.taskHeard, new: heard, gap: gap) {
                            self.closeLine()
                            self.taskBase = Self.join(self.taskBase, self.taskHeard)
                            self.committedPrefix = ""
                        } else if TimedLines.shouldSplit(previous: self.taskHeard, new: heard, gap: gap,
                                                         lineAge: self.lineStart.map { now.timeIntervalSince($0) } ?? 0) {
                            // 한 작업 안에서 이어 오는 글이라도 오래 쉬었거나 한 줄이 길어지면 새 줄로(PC 도구와 비슷하게).
                            self.closeLine()
                        }
                        self.taskHeard = heard
                        if self.lineStart == nil, !Self.after(prefix: self.committedPrefix, in: heard).isEmpty {
                            self.lineStart = now
                        }
                    }
                    self.text = Self.join(self.taskBase, self.taskHeard)
                    self.onText?(self.timedText)
                }
                guard result?.isFinal == true || error != nil else { return }
                self.closeLine()
                self.finished = self.text
                guard self.running else {
                    self.onText?(self.timedText)
                    return
                }
                self.quickFailures = Date().timeIntervalSince(self.taskStarted) < 1 ? self.quickFailures + 1 : 0
                if self.quickFailures < 3 {
                    self.beginTask()
                } else {
                    if !self.failureMarked {
                        // 화면이 꺼진 동안 아이폰이 받아 적기를 막는지 알려고 한 번만 남긴다(녹음은 계속됨).
                        self.failureMarked = true
                        self.mark("✎ 글자 받기가 잠시 안 됨 — 녹음은 계속, 멈출 때 녹음으로 다시 받아 적음")
                    }
                    // 연달아 실패해도(전화 직후 등) 그만두지 않고 2초 쉬었다 다시 듣는다 — 노트 마이크(Dictation)와 같게.
                    // 전에는 여기서 멈춰 남은 녹음 내내 글이 안 나왔다(2026-11-21 검토).
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.running, self.currentRequest === request else { return }
                        self.quickFailures = 0
                        self.beginTask()
                    }
                }
            }
        }
    }

    private static func join(_ first: String, _ second: String) -> String {
        if first.isEmpty { return second }
        if second.isEmpty { return first }
        return first + " " + second
    }

    /// 녹음 파일 전체를 글자로 바꾸되, 말한 시각을 붙여 줄로 나눈다(음성 메모 다시 받아 적기, 2026-12-11).
    /// `start`: 소리 파일이 시작된 시각. 전화 등으로 멈췄던 동안은 파일에 소리가 없어, 그 뒤 줄의 시각은 실제보다 이를 수 있다.
    /// `done(시각 붙은 글, 시각 없는 글)`
    static func transcribeFileTimed(_ url: URL, start: Date, locale: String = VoiceLink.korean,
                                    done: @escaping (String, String) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            done("", "")
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        var reported = false
        recognizer.recognitionTask(with: request) { result, error in
            _ = recognizer // 작업이 끝날 때까지 붙잡아 둔다
            guard !reported, result?.isFinal == true || error != nil else { return }
            reported = true
            let plain = result?.bestTranscription.formattedString ?? ""
            let parts = (result?.bestTranscription.segments ?? []).map {
                TimedLines.Piece(offset: $0.timestamp, duration: $0.duration, text: $0.substring)
            }
            let timed = TimedLines.format(TimedLines.group(parts, start: start, fallback: plain))
            DispatchQueue.main.async { done(timed, plain) }
        }
    }

    /// 녹음 파일 전체를 글자로 바꾼다. 실시간으로 다 받지 못했을 때 쓴다.
    static func transcribeFile(_ url: URL, locale: String = VoiceLink.korean, done: @escaping (String) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
            done("")
            return
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        var reported = false
        recognizer.recognitionTask(with: request) { result, error in
            _ = recognizer // 작업이 끝날 때까지 붙잡아 둔다
            guard !reported, result?.isFinal == true || error != nil else { return }
            reported = true
            let text = result?.bestTranscription.formattedString ?? ""
            DispatchQueue.main.async { done(text) }
        }
    }
}

/// 음성 메모를 시각 붙은 줄로 나누고 적는 규칙(2026-12-11). PC 회의 도구의 "_시간포함" 기록과 같은 모양
/// `[14:05:32] 말한 내용` — 그쪽은 0.7초 쉬면 줄을 끊고 한 줄은 20초까지다.
enum TimedLines {
    struct Line {
        var time: Date
        var text: String
        /// 말이 아닌 일(멈춤·다시 받기·앱 꺼짐)
        var event: Bool
    }

    /// 녹음 파일에서 받은 낱말 하나(파일 처음부터 몇 초 뒤인지)
    struct Piece {
        var offset: TimeInterval
        var duration: TimeInterval
        var text: String
    }

    /// 실시간 글: 쉼 뒤 새로 시작하지 않고 이어 오는 글이라도, 이만큼 쉬었으면 줄을 나눈다.
    static let pauseForNewLine: TimeInterval = 1.5
    /// 한 줄이 이만큼 길어지면 조금만 쉬어도(0.8초) 줄을 나눈다.
    static let longLine: TimeInterval = 20

    /// 이어 오는 글(앞 글 뒤에 덧붙음)에서 줄을 나눌지. 앞 글이 고쳐진 경우(앞부분이 다름)는 나누지 않는다 —
    /// 나누면 고친 앞 글이 새 줄에 겹쳐 나올 수 있으므로.
    static func shouldSplit(previous: String, new: String, gap: TimeInterval, lineAge: TimeInterval) -> Bool {
        guard !previous.isEmpty, new.count > previous.count, new.hasPrefix(previous) else { return false }
        return gap >= pauseForNewLine || (gap >= 0.8 && lineAge >= longLine)
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func stamp(_ date: Date) -> String { "[" + clock.string(from: date) + "]" }

    static func format(_ lines: [Line]) -> String {
        lines.map { stamp($0.time) + " " + $0.text }.joined(separator: "\n")
    }

    /// 녹음 파일의 낱말들을 줄로 묶는다: 1초 넘게 쉬었거나 한 줄이 20초를 넘으면 새 줄.
    /// 낱말 시각이 없으면(모두 0) 시작 시각 한 줄에 전체 글.
    static func group(_ pieces: [Piece], start: Date, fallback: String) -> [Line] {
        let words = pieces.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard words.contains(where: { $0.offset > 0 }) else {
            let all = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            return all.isEmpty ? [] : [Line(time: start, text: all, event: false)]
        }
        var lines: [Line] = []
        var lineOffset: TimeInterval = 0
        var lastEnd: TimeInterval = 0
        var current: [String] = []
        for word in words {
            if !current.isEmpty, word.offset - lastEnd >= 1.0 || word.offset - lineOffset >= longLine {
                lines.append(Line(time: start.addingTimeInterval(lineOffset), text: current.joined(separator: " "), event: false))
                current = []
            }
            if current.isEmpty { lineOffset = word.offset }
            current.append(word.text)
            lastEnd = word.offset + word.duration
        }
        if !current.isEmpty {
            lines.append(Line(time: start.addingTimeInterval(lineOffset), text: current.joined(separator: " "), event: false))
        }
        return lines
    }

    /// 시각 붙은 글에서 줄마다 (시각 글, 나머지)를 뗀다. 시각이 없는 줄은 시각 "".
    static func split(_ line: Substring) -> (stamp: String, text: String) {
        let s = String(line)
        guard s.count >= 11, s.hasPrefix("["), s.dropFirst(9).first == "]" else { return ("", s) }
        return (String(s.prefix(10)), String(s.dropFirst(11)))
    }

    /// 말이 아닌 일을 적은 줄의 머리 글자
    static let eventMarks: [Character] = ["⏸", "▶", "⚠", "✎"]

    static func isEvent(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        return eventMarks.contains(first)
    }

    /// 말한 글만(시각·멈춤 줄 빼고) 이어 붙인 글 — 실시간 글과 다시 받은 글의 길이를 견줄 때.
    static func spoken(_ timed: String) -> String {
        timed.split(separator: "\n").map { split($0).text }.filter { !isEvent($0) }.joined(separator: " ")
    }

    /// 다시 받은 시각 글에, 실시간 글에 있던 멈춤·앱 꺼짐 줄을 시각 순서대로 끼워 넣는다(바꿔 넣어도 그 기록이 남게).
    static func mergeEvents(from live: String, into timed: String) -> String {
        let events = live.split(separator: "\n").filter { isEvent(split($0).text) }.map(String.init)
        guard !events.isEmpty else { return timed }
        let all = timed.split(separator: "\n").map(String.init) + events
        // 시각 글자("[HH:mm:ss]")로 줄 세움 — 같은 시각이면 원래 차례 그대로.
        return all.enumerated().sorted { a, b in
            let x = String(a.element.prefix(10)), y = String(b.element.prefix(10))
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element).joined(separator: "\n")
    }
}

/// 음성 인식 글을 견주는 도구 (노트 마이크 `Dictation`, 음성 메모 `LiveTranscriber` 함께 씀).
enum SpeechText {
    /// 글자와 숫자만 남긴다. 쉼표·띄어쓰기가 고쳐져도 같은 말인지 견주려고.
    static func letters(_ text: String) -> [Character] {
        Array(text.filter { $0.isLetter || $0.isNumber })
    }

    /// 새로 온 글이 앞 글을 고쳐 쓴 것(이어짐)이 아니라, 쉼 뒤에 새로 시작한 글인지.
    /// - 말하는 동안의 고쳐 쓰기는 0.1~0.3초 간격으로 오고 앞부분이 거의 같다.
    /// - 쉼 뒤 새 글은 0.8초 넘게 지나서 오고 앞부분이 다르다.
    /// 헷갈리면 "새로 시작"으로 본다 — 같은 말이 두 번 나올 수는 있어도 앞 글을 지우지는 않게.
    static func isRestart(previous: String, new: String, gap: TimeInterval) -> Bool {
        let a = letters(previous), b = letters(new)
        guard !a.isEmpty, !b.isEmpty, gap >= 0.8 else { return false }
        var common = 0
        while common < a.count, common < b.count, a[common] == b[common] { common += 1 }
        return Double(common) < Double(min(a.count, b.count)) * 0.6
    }
}
