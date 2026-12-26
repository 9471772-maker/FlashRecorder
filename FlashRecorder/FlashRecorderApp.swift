import SwiftUI
import AVFoundation
import Photos

@main struct FlashRecorderApp: App {
    var body: some Scene { WindowGroup { RecorderView() } }
}

final class Recorder: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    @Published var status = "Ready"
    @Published var busy = false
    @Published var recording = false
    @Published var flashlightEnabled = true
    private let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "recorder.capture")
    private var camera: AVCaptureDevice?
    private var stopping = false
    private var stoppedByBackground = false

    func start() {
        guard !busy else { return }
        busy = true
        status = "Requesting permissions"
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video),
                  await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                status = "Camera and Photos permissions required"; busy = false; return
            }
            guard UIApplication.shared.applicationState == .active else {
                busy = false; status = "Open the app to record"; return
            }
            status = "Starting recording"
            let wantTorch = flashlightEnabled
            queue.async { self.configure(useTorch: wantTorch) }
        }
    }

    private func configure(useTorch: Bool) {
        do {
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                session.commitConfiguration(); throw NSError(domain: "Camera unavailable", code: 1)
            }
            let input: AVCaptureDeviceInput
            do { input = try AVCaptureDeviceInput(device: device) }
            catch { session.commitConfiguration(); throw error }
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration(); throw NSError(domain: "Camera unavailable", code: 2)
            }
            session.addInput(input)
            session.addOutput(output)
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            session.commitConfiguration()
            camera = device
            session.startRunning()
            if useTorch && device.hasTorch {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                try device.setTorchModeOn(level: 0.5)
            } else if device.hasTorch {
                try device.lockForConfiguration()
                device.torchMode = .off
                device.unlockForConfiguration()
            }
            stopping = false
            stoppedByBackground = false
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            output.startRecording(to: url, recordingDelegate: self)
        } catch {
            cleanup()
            DispatchQueue.main.async { self.status = error.localizedDescription; self.busy = false }
        }
    }

    func stop() {
        stop(byBackground: false)
    }

    func stop(byBackground: Bool) {
        queue.async {
            self.stopping = true
            self.stoppedByBackground = byBackground
            if self.output.isRecording { self.output.stopRecording() }
            self.torchOff()
        }
    }

    private func torchOff() {
        if let camera, camera.hasTorch, (try? camera.lockForConfiguration()) != nil {
            camera.torchMode = .off
            camera.unlockForConfiguration()
        }
    }

    private func cleanup() {
        torchOff()
        if session.isRunning { session.stopRunning() }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        queue.async {
            if self.stopping { self.output.stopRecording(); return }
            DispatchQueue.main.async {
                self.recording = true
                self.status = "Recording video"
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        let wasBackground = stoppedByBackground
        queue.async { self.cleanup() }
        DispatchQueue.main.async {
            self.recording = false
            self.status = wasBackground ? "Stopped (app backgrounded) — saving" : "Saving video"
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
            DispatchQueue.main.async { self.status = error.localizedDescription; self.busy = false }
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }) { success, error in
            if success { try? FileManager.default.removeItem(at: url) }
            DispatchQueue.main.async {
                if success {
                    self.status = wasBackground ? "Saved to Photos (stopped on background)" : "Saved to Photos"
                } else {
                    self.status = "Save failed: " + (error?.localizedDescription ?? "Unknown error")
                }
                self.busy = false
            }
        }
    }
}

struct RecorderView: View {
    @StateObject private var recorder = Recorder()
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack(spacing: 24) {
            Text("Flash Recorder").font(.largeTitle.bold())
            Image(systemName: recorder.recording ? "record.circle.fill" : "flashlight.off.fill")
                .font(.system(size: 76))
                .foregroundStyle(recorder.recording ? Color.red : Color.primary)
            Text(recorder.status).font(.headline).accessibilityAddTraits(.updatesFrequently)
            Toggle(isOn: $recorder.flashlightEnabled) {
                Text("Flashlight during recording")
            }
            .disabled(recorder.busy)
            .padding(.horizontal)
            Button(recorder.busy ? "Stop recording" : "Start recording") {
                if recorder.busy { recorder.stop() } else { recorder.start() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text("No preview is shown. Recording stops if you leave the app. Video only.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
        .onChange(of: phase) { newPhase in
            if newPhase != .active && recorder.busy {
                recorder.stop(byBackground: true)
            }
        }
    }
}
