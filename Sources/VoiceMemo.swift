import AVFoundation
import SwiftUI
import UIKit

/// 음성 메모를 새 노트로 저장한다. 제목은 날짜·시간, 소리 파일은 노트의 녹음 목록에 들어간다.
enum VoiceMemoSaver {
    static func newRecordingURL(noteID: UUID, date: Date) -> URL {
        let folder = AudioRecorder.folder(for: noteID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return uniqueRecordingURL(in: folder, date: date)
    }

    /// 폴더 안에서 겹치지 않는 녹음 파일 이름(노트 녹음 단추도 씀, 2026-11-26).
    static func uniqueRecordingURL(in folder: URL, date: Date) -> URL {
        let formatter = DateFormatter()
        // 읽을 때(startDate)와 같은 달력·24시간으로 쓴다(검토 2026-12-11).
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = formatter.string(from: date)
        // 같은 초에 파일을 또 열면(이어폰을 바로 바꾼 경우 등) 앞 파일을 덮어쓰지 않게 "-2"를 붙인다(2026-11-21).
        var url = folder.appendingPathComponent(base + ".m4a")
        var number = 2
        while FileManager.default.fileExists(atPath: url.path)
                || FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("caf").path) {
            url = folder.appendingPathComponent("\(base)-\(number).m4a")
            number += 1
        }
        return url
    }

    /// m4a(AAC)로 쓸 파일을 연다. 안 되면 caf(압축 없음)로 연다.
    static func openFile(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        let aac: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
        ]
        if let file = try? AVAudioFile(forWriting: url, settings: aac,
                                       commonFormat: format.commonFormat, interleaved: format.isInterleaved) {
            return file
        }
        let caf = url.deletingPathExtension().appendingPathExtension("caf")
        return try AVAudioFile(forWriting: caf, settings: format.settings,
                               commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    @discardableResult
    static func save(id: UUID, date: Date, text: String, fromWatch: Bool, folderID: UUID?, store: NoteStore) -> Note {
        var note = Note()
        note.id = id
        note.folderID = folderID
        note.name = VoiceLink.title(for: date, fromWatch: fromWatch)
        note.texts = [textItem(text)]
        store.add(note)
        return note
    }

    /// 녹음 파일을 다시 글자로 바꿔, 실시간으로 받은 글보다 길면 바꿔 넣는다.
    /// 저장하자마자 노트가 열리므로, 열린 화면에도 넣어야 옛 사본이 덮어쓰지 않는다(NoteStore.replaceText).
    /// 회원님이 그새 그 글을 고쳤으면 지우지 않고 맨 아래에 덧붙인다.
    /// `savedText`: 노트에 실제로 넣은 글(덧붙였으면 머리말 포함). 없으면 실시간 글로 만든 글상자 글.
    /// `appendOnly`: 바꿔 넣지 않고 덧붙이기만(받아 적는 도중 언어를 바꾼 경우).
    static func refine(noteID: UUID, liveText: String, locale: String, store: NoteStore, savedText: String? = nil,
                       appendOnly: Bool = false) {
        let folder = AudioRecorder.folder(for: noteID)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        // 소리 파일 가운데 가장 큰 것(빈 파일·이어폰을 바꿔 새로 연 짧은 파일은 피함).
        let sizes = files.filter { ["m4a", "caf"].contains($0.pathExtension) }.map { url in
            (url, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        guard let audio = sizes.filter({ $0.1 > 0 }).max(by: { $0.1 < $1.1 })?.0 else { return }
        // 이어폰을 바꿔 소리 파일이 둘 넘게 나뉘었으면, 한 파일 글로 노트 글을 통째로 바꾸면 다른 구간 글이 사라지므로
        // 바꾸지 않고 아래에 덧붙인다(검토 2026-11-26).
        let split = sizes.filter { $0.1 > 0 }.count > 1
        // 저장할 때 넣은 글(실시간 글, 비었으면 안내문) — 이 글상자를 찾아 바꾼다.
        let saved = savedText ?? textItem(liveText).text
        // 시각·멈춤 줄은 빼고 말한 글 길이만 견준다(2026-12-11 시각 붙은 줄로 바꾼 뒤).
        let live = TimedLines.spoken(liveText).trimmingCharacters(in: .whitespacesAndNewlines).count
        LiveTranscriber.transcribeFileTimed(audio, start: startDate(of: audio), locale: locale) { timed, plain in
            let plain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
            // 실시간 글이 있었으면 녹음 쪽이 눈에 띄게 길 때만(빠진 말이 있을 때만) 바꾼다 — 노트 마이크와 같은 기준.
            let enough = live == 0 ? !plain.isEmpty : Double(plain.count) > Double(live) * 1.2 + 20
            guard enough else { return }
            // 다시 받은 글도 시각 붙은 줄로, 실시간 글의 멈춤·앱 꺼짐 줄은 시각 순서대로 끼워 남긴다.
            let result = TimedLines.mergeEvents(from: liveText, into: timed.isEmpty ? plain : timed)
            if split || appendOnly {
                let header = split ? "[녹음으로 다시 받아 적은 글 — 가장 긴 녹음 파일]\n" : "[녹음으로 다시 받아 적은 글 — 마지막 언어로]\n"
                store.appendText(header + result, to: noteID)
                return
            }
            store.replaceText(saved, with: result, orAppendWith: "[녹음으로 다시 받아 적은 글]\n", in: noteID)
        }
    }

    /// 소리 파일이 시작된 시각 — 파일 이름("2026-12-11 14.05.32.m4a", 같은 초면 "-2" 붙음)에서 읽는다.
    /// 못 읽으면 파일 만든 시각.
    static func startDate(of url: URL) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = url.deletingPathExtension().lastPathComponent
        if let date = formatter.date(from: String(name.prefix(19))) {
            return date
        }
        return (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
    }

    /// 소리 받기를 걸 형식. 엔진을 다시 쓸 때(이어폰을 바꾼 뒤 등) 옛 형식이 남아 실제 마이크와 다르면,
    /// 그 형식으로 걸 때 앱이 꺼지므로 엔진을 한 번 비우고 다시 읽는다. 그래도 다르면 시작하지 않는다(검토 2026-11-26).
    static func microphoneFormat(of engine: AVAudioEngine) throws -> AVAudioFormat {
        var format = engine.inputNode.outputFormat(forBus: 0)
        var hardware = engine.inputNode.inputFormat(forBus: 0)
        if hardware.sampleRate != format.sampleRate || hardware.channelCount != format.channelCount {
            engine.reset()
            format = engine.inputNode.outputFormat(forBus: 0)
            hardware = engine.inputNode.inputFormat(forBus: 0)
        }
        try checkMicrophone(format)
        guard hardware.sampleRate == format.sampleRate, hardware.channelCount == format.channelCount else {
            throw NSError(domain: "PenNote", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "마이크가 막 바뀌어 준비 중입니다. 잠시 뒤 다시 눌러 주세요.",
            ])
        }
        return format
    }

    /// 통화 중이거나 다른 앱이 마이크를 쥐고 있으면 마이크 형식이 0Hz·0채널로 온다.
    /// 그 형식으로 소리 받기(installTap)를 걸면 앱이 꺼지므로, 걸기 전에 막고 알린다(2026-11-21).
    static func checkMicrophone(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "PenNote", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "지금은 마이크를 쓸 수 없습니다(통화 중이거나 다른 앱이 마이크를 쓰는 중). 잠시 뒤 다시 눌러 주세요.",
            ])
        }
    }

    private static func textItem(_ text: String) -> TextItem {
        TextItem(x: 12, y: PageCanvasView.lineHeight, text: body(for: text))
    }

    /// 노트 글상자에 들어가는 글(비었으면 안내문). 저장·중간 저장·다시 받아 적기가 모두 이 글로 글상자를 찾는다.
    static func body(for text: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? "(글자로 바꾸는 중이거나 바꾼 내용이 없습니다. 녹음을 들어 보세요.)" : body
    }
}

/// 녹음·받아쓰기의 소리 세션 설정(음성 메모·노트 마이크·노트 녹음이 함께 씀).
/// `.mixWithOthers`: 다른 앱에서 소리가 나도(카톡 영상 등) 우리 녹음이 멈추지 않게 한다(2026-11-26).
/// 전화는 그래도 마이크를 가져간다 — 끝나면 저절로 이어 받는다(`AudioResume`).
enum AudioResume {
    /// `mix`: 다른 앱 소리와 같이 쓸지. 음성 메모만 true(회의 중 카톡 영상 등에 끊기지 않게), 노트 녹음·노트 마이크는
    /// 예전처럼 켜면 음악이 멈춘다(2026-11-26 사수 "음성 메모만"). 음성 메모가 켜져 있는 동안은 다른 곳도 같이 쓰기로 둔다
    /// — 안 그러면 녹음 재생 등이 설정을 바꿔 메모가 다른 앱 소리에 끊길 수 있음.
    static func activateRecordingSession(mix: Bool = false) throws {
        let session = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        if mix || VoiceMemoCenter.shared.memo != nil {
            options.insert(.mixWithOthers)
        }
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        try session.setActive(true)
    }

    /// 2초마다 "아직 녹음 중인가"를 살피는 시계. 전화·다른 앱 때문에 엔진이 멈췄는데
    /// 끝났다는 알림이 안 오거나, 왔을 때 다시 켜기에 실패해도 다음 확인 때 또 켜 본다.
    static func watchdog(_ check: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: 2, repeats: true) { _ in check() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// 음성 메모가 켜져 있으면 다른 곳(노트 마이크·녹음 재생)이 소리 세션을 끄지 않게 한다.
    static func deactivateUnlessMemo() {
        // 메모가 시작에 실패해 화면만 떠 있으면(녹음 안 함) 세션을 꺼도 된다.
        guard VoiceMemoCenter.shared.memo?.isRecording != true, micUsers == 0 else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 지금 마이크를 쓰는 노트 쪽 기능 수(노트 마이크 Dictation·노트 녹음 AudioRecorder).
    /// Siri·단축어로 켜는 음성 메모가 이것들과 겹치지 않게 본다(검토 2026-11-26). 화면 스레드에서만 고친다.
    static var micUsers = 0

    /// 음성 메모를 멈출 때: 노트 쪽이 마이크를 쓰는 중이면 세션을 끄지 않는다.
    static func deactivateIfNoMicUsers() {
        guard micUsers == 0 else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// 아이폰 마이크로 하는 음성 메모: 말하는 대로 글자가 보이고, 소리 파일도 남긴다.
/// 화면이 꺼져도 계속된다(백그라운드 오디오). 전화가 오면 멈췄다가 끊으면 이어서 받는다.
final class PhoneVoiceMemo: ObservableObject {
    /// 화면에 보이는 글(시각 붙은 줄). 화면을 자주 다시 그리지 않게 0.3초(화면이 꺼져 있으면 5초)에 한 번만 바꾼다.
    @Published private(set) var text = ""
    /// 가장 새 글(시각 붙은 줄) — 저장·중간 저장은 늘 이것을 쓴다.
    private(set) var latestText = ""
    private var lastPublish = Date.distantPast
    private var publishScheduled = false
    /// 지금 멈춤을 이미 한 줄로 남겼는지(다시 받기 시작하면 false)
    private var pauseMarked = false
    /// 화면이 꺼져 다시 켜기를 못 한다고 이미 남겼는지
    private var backgroundBlockMarked = false
    @Published private(set) var isRecording = false
    /// 전화·다른 앱이 마이크를 가져가 잠깐 멈춘 동안 참. 돌려받으면 저절로 다시 받는다(2026-11-26).
    @Published private(set) var isPaused = false
    @Published private(set) var started = Date()
    @Published private(set) var locale = VoiceLink.savedLocale
    @Published var errorMessage: String?

    let noteID = UUID()
    /// 녹음이 실제로 켜진 때 한 번 부른다(노트를 미리 만들려고).
    var onBegan: (() -> Void)?
    /// 지금 쓰고 있는 소리 파일(녹음 목록에서 빼려고 — 지우거나 바꾸면 녹음이 사라짐).
    var currentFileURL: URL? { isRecording ? file?.url : nil }
    private let engine = AVAudioEngine()
    private let transcriber = LiveTranscriber()
    private var file: AVAudioFile?
    private var observer: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var watchdog: Timer?

    init() {
        // 에어팟을 끼거나 빼면 iOS가 소리 엔진을 멈춘다. 새 마이크로 다시 건다(2026-11-21).
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                               object: engine, queue: .main) { [weak self] _ in
            self?.restartAfterRouteChange()
        }
        // 전화가 오면 멈춤으로 표시하고, 끝나면 다시 켠다. 전에는 끝 알림 때 한 번만 켜 보고
        // 실패하면 그대로 멈춰 있었다(2026-11-26 회원님 "통화가 끝나면 다시 음성메모가 자동으로 시작될수 있게").
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                          object: nil, queue: .main) { [weak self] notification in
            guard let self, self.isRecording,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.isPaused = true
                self.markPause("⏸ 멈춤 — 전화나 다른 앱이 마이크를 가져감")
            } else {
                self.resume()
            }
        }
        // 다른 앱에 갔다가 돌아오면 바로 한 번 더 살핀다(뒤에 있는 동안 아이폰이 앱을 재웠을 수 있음).
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.resume()
            self?.publish()
        }
    }

    /// 받아 적은 글을 받는다. 화면 글은 몰아서 바꾼다 — 긴 회의 글을 1초에 여러 번 다시 그리면 아이폰이 바빠지고,
    /// 화면이 꺼진 동안엔 그릴 필요도 없다(2026-12-11 "화면을 꺼 놓으면 중간에 멈춤" 검토).
    private func receive(_ text: String) {
        latestText = text
        let interval: TimeInterval = UIApplication.shared.applicationState == .active ? 0.3 : 5
        let wait = interval - Date().timeIntervalSince(lastPublish)
        if wait <= 0 {
            publish()
        } else if !publishScheduled {
            publishScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.publishScheduled = false
                self?.publish()
            }
        }
    }

    private func publish() {
        lastPublish = Date()
        if text != latestText {
            text = latestText
        }
    }

    /// 멈춤을 그 시각의 한 줄로 남긴다(한 번 멈출 때 한 줄만).
    private func markPause(_ event: String) {
        guard !pauseMarked else { return }
        pauseMarked = true
        transcriber.mark(event)
    }

    /// 멈췄다가 다시 받기 시작하면 한 줄 남긴다.
    private func markResumed() {
        guard pauseMarked else { return }
        pauseMarked = false
        backgroundBlockMarked = false
        transcriber.mark("▶ 다시 받아 적음")
    }

    /// 다시 켜기가 "화면이 꺼진 동안엔 녹음을 새로 시작할 수 없음"으로 막혔으면 한 번 남긴다.
    private func noteRestartError(_ error: Error) {
        let code = (error as NSError).code
        guard code == AVAudioSession.ErrorCode.cannotStartRecording.rawValue
            || code == AVAudioSession.ErrorCode.insufficientPriority.rawValue,
            !backgroundBlockMarked else { return }
        backgroundBlockMarked = true
        transcriber.mark("⚠ 화면이 꺼진 동안엔 아이폰이 다시 켜기를 막음 — 화면을 켜면 이어짐")
    }

    deinit {
        watchdog?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    /// 엔진이 멈춰 있으면 소리 세션을 다시 켜고 마이크를 다시 건다. 통화 중이라 실패하면 다음 확인 때 또 한다.
    private func resume() {
        guard isRecording else { return }
        guard !engine.isRunning else {
            isPaused = false
            markResumed()
            return
        }
        isPaused = true
        // 전화 알림 없이 멈춘 경우(2초 확인에서 처음 알아챔)도 그 시각을 남긴다.
        markPause("⏸ 멈춤 — 소리 받기가 멈춤(아이폰이 까닭을 알려 주지 않음)")
        do {
            try AudioResume.activateRecordingSession(mix: true)
        } catch {
            noteRestartError(error)
            return
        }
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        // 마이크 형식을 다시 읽는다 — 0Hz(통화 중)면 걸지 않고, 옛 형식이 남았으면 엔진을 비워 새로 읽는다
        // (안 비우면 에어팟을 낀 뒤 "잠깐 멈춤"이 영영 안 풀렸음, 1판 검토 2026-11-26).
        guard let format = try? VoiceMemoSaver.microphoneFormat(of: engine) else { return }
        if let file, file.processingFormat.sampleRate != format.sampleRate
            || file.processingFormat.channelCount != format.channelCount {
            self.file = try? VoiceMemoSaver.openFile(at: VoiceMemoSaver.newRecordingURL(noteID: noteID, date: Date()),
                                                     format: format)
            if self.file == nil {
                // 조용히 소리가 안 남는 일이 없게 알린다(받아 적기는 이어짐, 검토 2026-11-26).
                errorMessage = "소리 파일을 새로 열지 못해, 이 뒤로는 글만 받아 적습니다."
            }
        }
        installTap(on: input, format: format)
        engine.prepare()
        do {
            try engine.start()
            isPaused = false
            markResumed()
        } catch {
            noteRestartError(error)
        }
    }

    /// 마이크가 바뀐 뒤 새 형식으로 다시 건다. 형식이 달라지면 소리 파일을 새로 열어
    /// 녹음이 끊기지 않게 한다(같은 노트의 녹음 목록에 두 파일로 남음).
    private func restartAfterRouteChange() {
        guard isRecording else { return }
        let input = engine.inputNode
        // 소리 받기를 먼저 떼어 소리 스레드가 파일에 쓰는 중에 파일을 바꾸지 않게 한다.
        input.removeTap(onBus: 0)
        // 새 마이크 형식을 읽는다(0Hz면 다음 알림·2초 확인을 기다림, 옛 형식이 남았으면 엔진을 비워 다시 읽음 — 1판 검토).
        guard let format = try? VoiceMemoSaver.microphoneFormat(of: engine) else { return }
        if let file, file.processingFormat.sampleRate != format.sampleRate
            || file.processingFormat.channelCount != format.channelCount {
            self.file = try? VoiceMemoSaver.openFile(at: VoiceMemoSaver.newRecordingURL(noteID: noteID, date: Date()),
                                                     format: format)
            if self.file == nil {
                // 조용히 소리가 안 남는 일이 없게 알린다(받아 적기는 이어짐, 검토 2026-11-26).
                errorMessage = "소리 파일을 새로 열지 못해, 이 뒤로는 글만 받아 적습니다."
            }
        }
        installTap(on: input, format: format)
        engine.prepare()
        if (try? engine.start()) != nil {
            isPaused = false
            markResumed()
        }
    }

    private func installTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            try? self.file?.write(from: buffer)
            self.transcriber.append(buffer)
        }
    }

    /// 받아 적는 도중에도 바꿀 수 있다. 고른 언어는 다음 메모에도 쓴다.
    func setLocale(_ locale: String) {
        // 받아 적는 도중 언어를 바꿨으면, 멈춘 뒤 다시 받아 적기는 한 언어로 전체를 다시 받으므로 바꿔 넣지 않고 덧붙인다
        // (한국어 글이 엉뚱한 영어 글로 통째로 바뀌지 않게, 1판 검토 2026-11-26).
        if isRecording, locale != self.locale {
            localeChanged = true
        }
        self.locale = locale
        UserDefaults.standard.set(locale, forKey: VoiceLink.savedLocaleKey)
        // 처음 언어로 받아 적기를 못 켰으면(그 언어 인식을 못 씀) 새 언어로 처음부터 켜 본다(재검토 2026-11-26).
        if isRecording, speechAllowed, !transcribing {
            transcribing = transcriber.start(locale: locale)
            if transcribing { errorMessage = nil }
        } else {
            transcriber.change(locale: locale)
        }
    }

    /// 음성 인식이 허용됐는지, 받아 적기가 실제로 켜졌는지(begin에서 정함).
    private var speechAllowed = false
    private var transcribing = false
    /// 받아 적는 도중 언어를 바꿨는지
    private var localeChanged = false

    func start() {
        LiveTranscriber.requestPermission { [weak self] speechAllowed in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async {
                    guard granted else {
                        self?.errorMessage = "설정 > PenNote에서 마이크를 허용해 주세요."
                        return
                    }
                    // "녹음만 합니다" 안내는 녹음이 켜진 뒤에 넣는다(begin 안) — 먼저 넣으면 숨겨서 켠 메모가 시작 실패로 보여 화면이 떠 버림(검토 2026-11-26).
                    self?.begin(speechAllowed: speechAllowed)
                }
            }
        }
    }

    private func begin(speechAllowed: Bool) {
        guard !isRecording else { return }
        do {
            // 음성 메모만 다른 앱 소리와 같이 쓴다(2026-11-26 사수 "음성 메모만").
            try AudioResume.activateRecordingSession(mix: true)

            let input = engine.inputNode
            let format = try VoiceMemoSaver.microphoneFormat(of: engine)
            let now = Date()
            file = try VoiceMemoSaver.openFile(at: VoiceMemoSaver.newRecordingURL(noteID: noteID, date: now), format: format)
            transcriber.onText = { [weak self] text in self?.receive(text) }
            // 음성 인식이 허용되지 않았으면 받아 적기는 켜지 않는다(켜면 녹음 내내 2초마다 실패·재시도, 검토 2026-11-26).
            // 그 언어의 받아 적기를 지금 못 쓰면 알린다(녹음은 그대로, 재검토 2026-11-26).
            self.speechAllowed = speechAllowed
            transcribing = speechAllowed && transcriber.start(locale: locale)
            input.removeTap(onBus: 0)
            installTap(on: input, format: format)
            engine.prepare()
            try engine.start()
            started = now
            isRecording = true
            isPaused = false
            watchdog?.invalidate()
            watchdog = AudioResume.watchdog { [weak self] in self?.resume() }
            if !speechAllowed {
                errorMessage = "음성 인식이 꺼져 있어 녹음만 합니다. 설정 > PenNote에서 음성 인식을 허용해 주세요."
            } else if !transcribing {
                errorMessage = "지금은 이 언어로 받아 적기를 할 수 없어 녹음만 합니다. 멈춘 뒤 녹음으로 다시 받아 적습니다."
            }
            // 녹음이 켜졌다 — 노트를 지금 만들어 둔다(앱이 꺼져도 글이 남게, VoiceMemoCenter.memoBegan).
            onBegan?()
        } catch {
            // 반쯤 켠 것을 정리한다(받아 적기·파일·녹음 세션). 세션을 켠 채 두면 다른 앱 소리가 멈춘 채 남는다.
            engine.inputNode.removeTap(onBus: 0)
            transcriber.stop()
            file = nil
            AudioResume.deactivateIfNoMicUsers()
            errorMessage = "음성 메모를 시작하지 못했습니다: \(error.localizedDescription)"
        }
    }

    /// 멈추고 노트로 저장한다. `savedBody`: 시작할 때 미리 만든 노트에 지금 들어 있는 글(중간 저장한 글).
    /// 있으면 그 글상자를 마지막 글로 바꾸고, 없으면(미리 만든 노트가 없거나 지워졌으면) 새 노트를 만든다.
    func stop(into store: NoteStore, folderID: UUID?, savedBody: String? = nil) -> Note? {
        guard isRecording else { return nil }
        isRecording = false
        isPaused = false
        watchdog?.invalidate()
        watchdog = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        transcriber.stop()
        file = nil
        AudioResume.deactivateIfNoMicUsers()
        let note: Note
        // 노트에 실제로 들어간 글 — 다시 받아 적기(refine)가 이 글상자를 찾아 바꾼다.
        let header = "[받아 적은 글]\n"
        // 중간 저장이 새 글상자(머리말 붙음)로 덧붙여 쓰던 중이면 머리말을 그대로 둔다.
        // 화면 글(text)은 몰아서 바뀌므로 늘 가장 새 글(latestText)을 넣는다.
        let text = latestText
        publish()
        var inserted = (savedBody?.hasPrefix(header) == true ? header : "") + VoiceMemoSaver.body(for: text)
        if let savedBody, store.notes.contains(where: { $0.id == noteID }) {
            // 회원님이 그새 그 글을 고쳤으면 지우지 않고 마지막 글을 아래에 덧붙인다.
            // 마지막 중간 저장 뒤 새 글이 없으면 바꾸지 않는다(열린 노트의 되돌리기 기록이 괜히 지워지지 않게, 재검토 2026-11-26).
            // 이미 머리말이 붙은 글이면 덧붙일 때 머리말을 또 붙이지 않는다.
            let appendHeader = inserted.hasPrefix(header) ? "" : header
            if savedBody != inserted,
               !store.replaceText(savedBody, with: inserted, orAppendWith: appendHeader, in: noteID) {
                inserted = appendHeader + inserted
            }
            note = store.notes.first(where: { $0.id == noteID }) ?? VoiceMemoSaver.save(
                id: noteID, date: started, text: text, fromWatch: false, folderID: folderID, store: store)
        } else {
            note = VoiceMemoSaver.save(id: noteID, date: started, text: text, fromWatch: false,
                                       folderID: folderID, store: store)
        }
        // 실시간 글이 비었거나 중간에 끊겼으면(인식 실패·이어폰 바꿈 등) 녹음 파일로 다시 받아 채운다.
        VoiceMemoSaver.refine(noteID: noteID, liveText: text, locale: locale, store: store, savedText: inserted,
                              appendOnly: localeChanged)
        return note
    }
}

/// 지금 받아 적는 음성 메모를 한곳에 둔다. 앱 화면의 버튼뿐 아니라
/// 단축어·Siri로도 같은 메모를 시작하고 멈출 수 있게 하기 위해서다.
final class VoiceMemoCenter: ObservableObject {
    static let shared = VoiceMemoCenter()

    var store: NoteStore? {
        didSet {
            // 앱이 막 켜졌을 때: 지난번 메모가 저장되지 않은 채 앱이 꺼졌으면 그 노트에 한 줄 남긴다.
            DispatchQueue.main.async { [weak self] in self?.noteUnfinishedMemo() }
        }
    }

    // MARK: 녹음 중 앱이 꺼졌는지 남기기 (2026-12-11 "화면을 꺼 놓으면 중간에 자기 혼자 멈춤" 검토)
    // 녹음이 켜지면 "받는 중인 노트·마지막으로 살아 있던 시각"을 적어 두고(10초마다 고침), 멈추고 저장하면 지운다.
    // 앱이 다시 켜졌을 때 이 기록이 남아 있으면 = 저장 전에 아이폰이 앱을 닫았거나 앱이 꺼진 것.

    private static let liveMemoKey = "pennote.liveMemo"

    private func markAlive() {
        guard let memo else { return }
        UserDefaults.standard.set(["id": memo.noteID.uuidString, "alive": Date().timeIntervalSince1970],
                                  forKey: Self.liveMemoKey)
    }

    private func clearAlive() {
        UserDefaults.standard.removeObject(forKey: Self.liveMemoKey)
    }

    private func noteUnfinishedMemo() {
        guard memo == nil, let store,
              let saved = UserDefaults.standard.dictionary(forKey: Self.liveMemoKey) else { return }
        clearAlive()
        guard let idText = saved["id"] as? String, let id = UUID(uuidString: idText),
              store.notes.contains(where: { $0.id == id }) else { return }
        let alive = (saved["alive"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        store.appendText(TimedLines.stamp(alive)
            + " ⚠ 이 뒤로 받아 적기가 끊김 — 저장 전에 앱이 꺼짐(아이폰이 앱을 닫음·앱 오류·직접 위로 밀어 닫음 가운데 하나). 이 시각은 앱이 마지막으로 살아 있던 때",
            to: id)
    }
    @Published private(set) var memo: PhoneVoiceMemo?
    /// 방금 저장한 노트. 목록 화면이 이 노트를 연다.
    @Published var savedNoteID: UUID?
    /// 숨겨서 받아 적는 중: 음성 메모 화면을 띄우지 않고, 노트 위쪽에 작은 회색 점만 둔다.
    /// 회의 중 노트에 손으로 쓰면서, 받아 적는 글은 옆 사람에게 안 보이게(2026-11-26 회원님 요청).
    @Published var hidden = false
    /// 숨겨서 받던 메모를 저장했을 때 알릴 글(목록 화면이 알림 창으로 보여 줌).
    @Published var savedMessage: String?
    private var folderID: UUID?

    var isRecording: Bool { memo?.isRecording == true }

    /// 켰으면 true. 노트 마이크·노트 녹음이 마이크를 쓰는 중이면 켜지 않는다(Siri·단축어로 켤 때 겹치지 않게).
    @discardableResult
    func start(folderID: UUID?, hidden: Bool = false) -> Bool {
        guard memo == nil, AudioResume.micUsers == 0 else { return false }
        // 앱이 켜지자마자 단축어로 시작해도 지난번 "앱 꺼짐" 기록을 먼저 남긴다(검토 2026-12-11).
        noteUnfinishedMemo()
        // 지난 메모가 남긴 "열 노트"가 이번 메모 화면을 닫을 때 엉뚱하게 열리지 않게 비운다(3판 검토 2026-11-26).
        savedNoteID = nil
        self.folderID = folderID
        self.hidden = hidden
        let memo = PhoneVoiceMemo()
        self.memo = memo
        memo.onBegan = { [weak self, weak memo] in
            guard let self, let memo else { return }
            self.memoBegan(memo)
        }
        memo.start()
        return true
    }

    // MARK: 받아 적는 동안 노트에 중간 저장 (2026-11-26 회원님 "같이 고쳐 줘")
    // 전에는 "멈추고 저장"을 누를 때만 노트가 생겨, 녹음 중 앱이 꺼지면 받아 적은 글이 모두 사라졌다.
    // 이제 녹음이 켜지자마자 노트를 만들고, 10초마다·앱이 뒤로 갈 때 글을 그 노트에 고쳐 둔다.

    /// 미리 만든 노트에 지금 들어 있는 글(다음 중간 저장 때 이 글상자를 찾아 바꾼다). nil이면 미리 만든 노트 없음.
    private var savedBody: String?
    private var autosaveTimer: Timer?
    private var backgroundObserver: NSObjectProtocol?

    private func memoBegan(_ memo: PhoneVoiceMemo) {
        guard let store, self.memo === memo, savedBody == nil else { return }
        VoiceMemoSaver.save(id: memo.noteID, date: memo.started, text: "", fromWatch: false,
                            folderID: folderID, store: store)
        savedBody = VoiceMemoSaver.body(for: "")
        markAlive()
        autosaveTimer?.invalidate()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.autosave() }
        RunLoop.main.add(timer, forMode: .common)
        autosaveTimer = timer
        // 앱이 뒤로 가면(다른 앱·화면 잠금) 바로 한 번 저장 — 뒤에서 아이폰이 앱을 닫을 수도 있으므로.
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            self?.autosave()
        }
    }

    /// 지금까지 받아 적은 글을 미리 만든 노트에 넣는다. 노트가 화면에 열려 있으면 건너뛴다(그 화면이 고치는 중일 수 있음).
    func autosave() {
        guard let memo, memo.isRecording, let store, let old = savedBody else { return }
        // 새 글상자로 덧붙여 쓰는 중이면 머리말을 그대로 둔다.
        let header = "[받아 적은 글]\n"
        markAlive()
        let new = (old.hasPrefix(header) ? header : "") + VoiceMemoSaver.body(for: memo.latestText)
        guard new != old else { return }
        if store.quietlyReplace(old, with: new, in: memo.noteID) {
            savedBody = new
        } else if store.openPage(for: memo.noteID) == nil {
            // 바꿀 글상자를 못 찾음(회원님이 고쳐 둠): 새 글상자로 한 번 덧붙이고, 그 뒤로는 그것을 바꾼다.
            let block = header + VoiceMemoSaver.body(for: memo.latestText)
            if store.quietlyAppend(block, to: memo.noteID) {
                savedBody = block
            }
        }
    }

    private func endAutosave() {
        autosaveTimer?.invalidate()
        autosaveTimer = nil
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        backgroundObserver = nil
    }

    /// 멈추고 새 노트로 저장한다. 받아 적는 중이 아니었으면 화면만 닫고 nil.
    /// 숨겨서 받던 것이면 쓰던 노트를 그대로 두고(다른 노트로 넘어가지 않고) 알림만 띄운다.
    @discardableResult
    func stopAndSave() -> Note? {
        guard let memo else { return nil }
        let wasHidden = hidden
        let body = savedBody
        endAutosave()
        clearAlive()
        savedBody = nil
        self.memo = nil
        hidden = false
        guard let store, let note = memo.stop(into: store, folderID: folderID, savedBody: body) else { return nil }
        if wasHidden {
            // 회색 점의 선택 창이 닫히는 중에는 새 알림 창이 안 뜰 수 있어 조금 뒤에 띄운다(검토 2026-11-26).
            // 폴더 안에 저장했으면 폴더 이름도 알린다(맨 위 목록만 보면 못 찾으므로, 재검토 2026-11-26).
            let place = folderID.flatMap { id in store.folders.first(where: { $0.id == id })?.name }
                .map { "'\($0)' 폴더" } ?? "노트 목록"
            let message = "음성 메모를 '\(note.title)' 노트로 저장했습니다. \(place)에서 볼 수 있습니다."
            // 앞 알림이 다른 창에 막혀 값이 남아 있어도 이번 알림은 뜨게, 늘 비웠다가 넣는다(4판 검토 2026-11-26).
            savedMessage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.savedMessage = nil
                DispatchQueue.main.async { self?.savedMessage = message }
            }
        } else {
            savedNoteID = note.id
        }
        return note
    }
}

/// 숨겨서 받아 적는 동안 노트·목록 위쪽에 두는 작은 회색 점. 누르면 멈추고 저장하거나 글을 볼 수 있다.
/// 숨겨서 받는 중이 아니면 아무것도 그리지 않는다.
struct HiddenMemoButton: View {
    @ObservedObject private var center = VoiceMemoCenter.shared

    var body: some View {
        // 메모가 켜져 있으면 늘 점을 그린다 — 다른 창이 떠 있어 메모 화면이 못 뜬 경우(단축어로 켬 등)에도 멈출 곳이 있게
        // (1판 검토 2026-11-26). 메모 화면이 떠 있을 때는 그 화면에 가려 안 보인다.
        if let memo = center.memo {
            HiddenMemoDot(memo: memo)
        }
    }
}

private struct HiddenMemoDot: View {
    @ObservedObject var memo: PhoneVoiceMemo
    @State private var asking = false
    /// 창 제목은 String 속성으로 둔다(제목에 바로 조건식을 쓰면 컴파일러가 헷갈림 — 노트 지우기 창과 같은 까닭, 2026-11-21).
    private var dialogTitle: String {
        if let message = memo.errorMessage, memo.isRecording {
            // 숨긴 동안 생긴 안내(받아 적기 못 함 등)는 여기서 보여 준다(재검토 2026-11-26).
            return "음성 메모 · " + message
        }
        return memo.isPaused ? "음성 메모 · 잠깐 멈춤(끝나면 저절로 이어짐)" : "음성 메모 · 숨겨서 받아 적는 중"
    }

    /// 녹음은 되는데 알릴 것이 있음(받아 적기를 못 함, 소리 파일을 못 엶 등)
    private var needsAttention: Bool { memo.isRecording && memo.errorMessage != nil }

    var body: some View {
        Button {
            asking = true
        } label: {
            // 눈에 띄지 않게 작은 회색 점. 전화 등으로 잠깐 멈춘 동안은 작은 멈춤 표시.
            // 알릴 것이 있으면 작은 주황 느낌표 — 화면은 띄우지 않고(숨긴 뜻 지킴), 누르면 까닭이 나온다.
            Image(systemName: needsAttention ? "exclamationmark.circle" : (memo.isPaused ? "pause.circle" : "circle.fill"))
                .font(.system(size: needsAttention || memo.isPaused ? 13 : 7))
                .foregroundColor(needsAttention ? .orange : Color(.tertiaryLabel))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("숨긴 음성 메모")
        // 켜지 못했으면(마이크 허용 안 됨 등) 숨긴 채 두지 않고 음성 메모 화면을 띄워 까닭을 보여 준다.
        // initial: 점이 그려지기 전에 이미 온 오류도 본다(iOS 17 방식).
        .onChange(of: memo.errorMessage, initial: true) { _, message in
            if message != nil, !memo.isRecording {
                VoiceMemoCenter.shared.hidden = false
            }
        }
        .confirmationDialog(dialogTitle, isPresented: $asking, titleVisibility: .visible) {
            Button("멈추고 저장") {
                // 점은 메모 화면이 안 보일 때만 누를 수 있다 — 늘 "저장했습니다" 알림으로 알린다
                // (메모 화면이 못 뜬 채 켜진 메모는 저장해도 아무 표시가 없었음, 2판 검토 2026-11-26).
                VoiceMemoCenter.shared.hidden = true
                VoiceMemoCenter.shared.stopAndSave()
            }
            Button("받아 적은 글 보기") {
                // 숨김 값을 한 번 켰다가 끈다 — 이미 꺼져 있던 경우(화면이 못 떴던 메모)에도 메모 화면이 다시 뜨게(2판 검토).
                // 선택 창이 닫히는 중엔 화면이 안 뜰 수 있어 끄는 것은 조금 뒤에(검토 2026-11-26).
                VoiceMemoCenter.shared.hidden = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    VoiceMemoCenter.shared.hidden = false
                }
            }
            Button("계속 숨겨 두기", role: .cancel) {}
        }
    }
}

/// 음성 메모 화면: 말하는 대로 글자가 나오고, [멈추고 저장]을 누르면 새 노트가 된다.
struct VoiceMemoView: View {
    @ObservedObject var memo: PhoneVoiceMemo

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: memo.isPaused ? "pause.circle" : "waveform")
                    .foregroundColor(memo.isPaused ? .orange : (memo.isRecording ? .red : .secondary))
                Text(memo.isPaused ? "잠깐 멈춤 · 끝나면 저절로 이어짐" : (memo.isRecording ? "받아 적는 중" : "준비 중"))
                Spacer()
                if memo.isRecording {
                    Text(memo.started, style: .timer)
                        .monospacedDigit()
                }
            }
            .font(.headline)

            Picker("언어", selection: Binding(get: { memo.locale }, set: { memo.setLocale($0) })) {
                Text("한국어").tag(VoiceLink.korean)
                Text("English").tag(VoiceLink.english)
            }
            .pickerStyle(.segmented)
            Text("평소에는 한국어(NFPA 같은 영어 낱말도 받아 적음), 외국 분과 대화할 때만 English")
                .font(.caption)
                .foregroundColor(.secondary)

            // 시각별 줄(PC 회의 도구 음성 메모처럼): 왼쪽 회색 시각, 오른쪽 말한 글. 멈춤 같은 일은 주황.
            // LazyVStack — 긴 회의에서도 보이는 줄만 그린다.
            ScrollViewReader { proxy in
                ScrollView {
                    if memo.text.isEmpty {
                        Text("말씀하시면 여기에 시각별로 글자가 나옵니다.")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(memo.text.split(separator: "\n").enumerated()), id: \.offset) { _, raw in
                                let line = TimedLines.split(raw)
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(line.stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                    Text(line.text)
                                        .foregroundColor(TimedLines.isEvent(line.text) ? .orange : .primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: memo.text) { _ in
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }

            if let message = memo.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
            Text("화면이 꺼져도 계속 받아 적습니다. 소리 파일도 함께 남습니다. 전화가 끝나면 저절로 이어 받습니다. 멈춘 때가 있으면 그 시각이 주황 줄로 남습니다.")
                .font(.footnote)
                .foregroundColor(.secondary)

            // 회의 중 노트에 손으로 쓰면서 받기: 이 화면을 닫고, 위쪽 작은 회색 점만 남긴다(2026-11-26).
            if memo.isRecording {
                Button {
                    VoiceMemoCenter.shared.hidden = true
                } label: {
                    Label("숨기고 노트 쓰기", systemImage: "eye.slash")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }

            Button {
                VoiceMemoCenter.shared.stopAndSave()
            } label: {
                Label(memo.isRecording ? "멈추고 저장" : "닫기", systemImage: "stop.circle.fill")
                    .font(.title2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding()
        .interactiveDismissDisabled()
    }
}
