import AVFoundation
import UIKit

/// 노트 하나에 딸린 녹음. 전화 등으로 끊기면 같은 파일에 자동으로 이어서 녹음한다.
final class AudioRecorder: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var isInterrupted = false
    @Published private(set) var recordings: [URL] = []
    @Published private(set) var playing: URL?
    @Published var errorMessage: String?

    private let folder: URL
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    /// 2초마다 녹음이 멈춰 있지 않은지 살핀다 — 통화 끝 알림이 안 와도 저절로 이어 녹음(2026-11-26).
    private var watchdog: Timer?

    static func folder(for noteID: UUID) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings")
            .appendingPathComponent(noteID.uuidString)
    }

    init(noteID: UUID) {
        folder = Self.folder(for: noteID)
        super.init()

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            guard let self, self.isRecording,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.isInterrupted = true
            case .ended:
                self.resumeAfterInterruption()
            @unknown default:
                break
            }
        })
        // 통화 종료 알림이 오지 않거나 백그라운드에서 재개에 실패한 경우, 앱으로 돌아올 때 다시 시도한다.
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isRecording, self.isInterrupted else { return }
            self.resumeAfterInterruption()
        })
        reload()
    }

    deinit {
        watchdog?.invalidate()
        let wasRecording = isRecording
        if wasRecording {
            AudioResume.micUsers = max(0, AudioResume.micUsers - 1)
        }
        recorder?.stop()
        // 녹음하던 채로 없어지면 소리 세션도 놓는다(검토 2026-11-26).
        if wasRecording {
            AudioResume.deactivateUnlessMemo()
        }
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func checkStillRecording() {
        guard isRecording, let recorder else { return }
        guard !recorder.isRecording else { return }
        if isInterrupted {
            // 전화 등으로 잠깐 멈춘 것: 같은 파일에 이어 녹음한다.
            resumeAfterInterruption()
        } else {
            // 끊김 알림 없이 녹음기가 스스로 끝났다(오류 등). 여기서 record()를 부르면 같은 파일을 지우고
            // 처음부터 써서 그때까지 녹음이 사라질 수 있으므로, 멈추고 저장된 파일을 지킨다(검토 2026-11-26).
            stop()
            errorMessage = "녹음이 저절로 멈췄습니다. 그때까지 녹음한 파일은 녹음 목록에 있습니다. 이어서 녹음하려면 다시 눌러 주세요."
        }
    }

    var elapsed: TimeInterval {
        recorder?.currentTime ?? 0
    }

    func toggleRecording() {
        if isRecording {
            stop()
            return
        }
        // 음성 메모(숨긴 것 포함)가 마이크를 쓰는 중이면 같이 켜지 않는다(2026-11-26).
        guard VoiceMemoCenter.shared.memo == nil else {
            errorMessage = NoteEditorView.memoBusyMessage
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                if granted {
                    self?.start()
                } else {
                    self?.errorMessage = "설정 > 펜노트에서 마이크 접근을 허용해 주세요."
                }
            }
        }
    }

    func togglePlayback(_ url: URL) {
        if playing == url {
            stopPlayback()
            releaseSessionIfIdle()
            return
        }
        stopPlayback()
        do {
            try activateSession()
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.play()
            self.player = player
            playing = url
        } catch {
            errorMessage = "재생하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func delete(_ url: URL) {
        if playing == url { stopPlayback() }
        try? FileManager.default.removeItem(at: url)
        reload()
    }

    /// 파일 앱에서 고른 녹음 파일을 이 노트로 복사한다.
    func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var target = folder.appendingPathComponent(url.lastPathComponent)
            if FileManager.default.fileExists(atPath: target.path) {
                let name = url.deletingPathExtension().lastPathComponent + " " + UUID().uuidString.prefix(4)
                target = folder.appendingPathComponent(name).appendingPathExtension(url.pathExtension)
            }
            try FileManager.default.copyItem(at: url, to: target)
            reload()
        } catch {
            errorMessage = "파일을 불러오지 못했습니다: \(error.localizedDescription)"
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        playing = nil
        self.player = nil
        releaseSessionIfIdle()
    }

    /// 재생·녹음을 다 끝냈으면 소리 세션을 놓아, 멈췄던 음악 앱이 다시 이어지게 한다(2026-11-21).
    private func releaseSessionIfIdle() {
        guard !isRecording, player == nil else { return }
        // 숨긴 음성 메모가 받아 적는 중이면 세션을 끄지 않는다(끄면 메모가 멈춤).
        AudioResume.deactivateUnlessMemo()
    }

    private func start() {
        // 마이크 허락을 기다리는 사이 Siri로 음성 메모가 켜졌을 수 있어 한 번 더 본다(검토 2026-11-26).
        guard VoiceMemoCenter.shared.memo == nil else {
            errorMessage = NoteEditorView.memoBusyMessage
            return
        }
        // 허락 창을 기다리는 사이 단추를 두 번 누르면 두 번 시작되던 것을 막는다(마이크 수가 어긋남, 재검토 2026-11-26).
        guard !isRecording, recorder == nil else { return }
        stopPlayback()
        do {
            try activateSession()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // 같은 초에 만든 파일(방금 멈춘 음성 입력 녹음 등)을 덮어쓰지 않게 이름 뒤에 "-2"를 붙인다(재검토 2026-11-26).
            let url = VoiceMemoSaver.uniqueRecordingURL(in: folder, date: Date())
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            guard recorder.record() else {
                // 켜 둔 소리 세션을 놓는다(다른 앱 소리가 멈춘 채 남지 않게, 검토 2026-11-26).
                AudioResume.deactivateUnlessMemo()
                errorMessage = "녹음을 시작하지 못했습니다."
                return
            }
            self.recorder = recorder
            isRecording = true
            AudioResume.micUsers += 1
            isInterrupted = false
            watchdog?.invalidate()
            watchdog = AudioResume.watchdog { [weak self] in self?.checkStillRecording() }
        } catch {
            AudioResume.deactivateUnlessMemo()
            errorMessage = "녹음을 시작하지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func stop() {
        watchdog?.invalidate()
        watchdog = nil
        recorder?.stop()
        recorder = nil
        if isRecording {
            AudioResume.micUsers = max(0, AudioResume.micUsers - 1)
        }
        isRecording = false
        isInterrupted = false
        AudioResume.deactivateUnlessMemo()
        reload()
    }

    private func resumeAfterInterruption() {
        guard let recorder else { return }
        do {
            try activateSession()
            if recorder.record() {
                isInterrupted = false
            }
        } catch {
            // 통화가 아직 진행 중이면 실패한다. 다음 알림에서 다시 시도한다.
        }
    }

    private func stopPlayback() {
        player?.stop()
        player = nil
        playing = nil
    }

    /// 녹음·재생 모두 같은 설정. 예전처럼 켜면 다른 앱 음악이 멈춘다 — 다른 앱 소리와 같이 쓰는 것은 음성 메모만
    /// (2026-11-26 사수 "음성 메모만"; 음성 메모가 켜져 있으면 그 메모가 끊기지 않게 같이 씀 — AudioResume).
    private func activateSession() throws {
        try AudioResume.activateRecordingSession()
    }

    /// 녹음 목록을 다시 읽는다. 음성 입력이 남긴 소리 파일을 목록에 보이게 할 때도 부른다.
    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        // 음성 메모가 지금 쓰고 있는 소리 파일은 목록에 넣지 않는다 — 지우거나 바꾸면 녹음이 통째로 사라짐(재검토 2026-11-26).
        let writing = VoiceMemoCenter.shared.memo?.currentFileURL?.standardizedFileURL
        // 이 노트가 지금 녹음 중인 파일도 뺀다(목록에서 밀어 지우면 녹음이 통째로 사라짐, 검토 2026-11-26).
        let recordingNow = isRecording ? recorder?.url.standardizedFileURL : nil
        recordings = files
            .filter { $0.standardizedFileURL != writing && $0.standardizedFileURL != recordingNow }
            // 파일 앱에서 불러온 aiff·flac·m4b도 목록에 보이게(전엔 복사만 되고 안 보였음, 2026-11-21).
            .filter { ["m4a", "mp3", "wav", "aac", "caf", "mp4", "aif", "aiff", "flac", "m4b"]
                .contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
