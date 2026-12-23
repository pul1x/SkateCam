import SwiftUI
import AVFoundation
import Combine
import CoreImage.CIFilterBuiltins
import Photos

@main
struct SkateCamApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var cam = Camera()
    @State private var nokia = false
    @State private var recording = false
    @State private var fps = 30

    private let lime = Color(red: 0.7, green: 1, blue: 0)
    private let pink = Color(red: 1, green: 0.1, blue: 0.6)
    private let purple = Color(red: 0.25, green: 0, blue: 0.4)

    var body: some View {
        ZStack {
            LinearGradient(colors: [purple, .black, purple], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 10) {
                Text("SKATE CAM")
                    .font(.custom("MarkerFelt-Wide", size: 40))
                    .foregroundStyle(lime)
                    .shadow(color: pink, radius: 0, x: 4, y: 4)
                    .rotationEffect(.degrees(-4))

                ZStack {
                    Color.black
                    if let img = cam.preview {
                        Image(decorative: img, scale: 1).resizable().scaledToFit()
                    }
                }
                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                .border(lime, width: 4)

                Text(cam.status).font(.custom("MarkerFelt-Thin", size: 16)).foregroundStyle(.white)

                HStack {
                    sticker("СКЕЙТ", on: !nokia) { nokia = false; cam.setNokia(false) }
                    sticker("NOKIA", on: nokia) { nokia = true; cam.setNokia(true) }
                }
                if !nokia {
                    HStack {
                        ForEach(cam.rates, id: \.self) { rate in
                            sticker("\(rate)", on: fps == rate) { fps = rate; cam.setFPS(rate) }
                        }
                    }
                }

                Button {
                    recording.toggle()
                    cam.setRecording(recording)
                } label: {
                    Text(recording ? "СТОП" : "REC")
                        .font(.custom("MarkerFelt-Wide", size: 22))
                        .foregroundStyle(.white)
                        .frame(width: 76, height: 76)
                        .background(Circle().fill(pink))
                        .overlay(Circle().stroke(lime, style: StrokeStyle(lineWidth: 5, dash: [12, 5])))
                }
            }
            .padding(.horizontal)
        }
        .preferredColorScheme(.dark)
        .task { await cam.start() }
    }

    private func sticker(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.custom("MarkerFelt-Wide", size: 18))
                .foregroundStyle(on ? Color.black : Color.white)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(on ? lime : purple)
                .border(pink, width: 2)
                .rotationEffect(.degrees(on ? -3 : 0))
        }
        .disabled(recording)
    }
}

nonisolated final class Camera: NSObject, ObservableObject, @unchecked Sendable,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    @Published var preview: CGImage?
    @Published var status = ""
    @Published var rates: [Int] = []

    private let session = AVCaptureSession()
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "camera")
    private let context = CIContext()
    private let frame = CGRect(x: 0, y: 0, width: 720, height: 1280)

    // всё ниже меняется только на queue
    private var nokia = false
    private var wantsRecording = false
    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var lastNokiaTime = 0.0
    private var lastPreviewTime = 0.0
    private var device: AVCaptureDevice?

    func start() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            show("Разрешите камеру в Настройках"); return
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        queue.async { self.configure() }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        // объектив 0.5x, самый широкий
        if let device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
            session.addInput(input)
            self.device = device
        }
        if let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOut.setSampleBufferDelegate(self, queue: queue)
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        videoOut.connection(with: .video)?.videoRotationAngle = 90
        session.commitConfiguration()
        session.startRunning()

        // показываем только те частоты, которые камера реально умеет в 720p
        let found = [24, 30, 60, 120, 240].filter { format(for: $0) != nil }
        DispatchQueue.main.async { self.rates = found }
        apply(30)
    }

    private func format(for fps: Int) -> AVCaptureDevice.Format? {
        device?.formats.filter { f in
            let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return size.width == 1280 && size.height == 720 &&
                f.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate
                }
        }.max { $0.videoFieldOfView < $1.videoFieldOfView }
    }

    private func apply(_ fps: Int) {
        guard let device, let best = format(for: fps),
              (try? device.lockForConfiguration()) != nil else { return }
        device.activeFormat = best
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
        videoOut.connection(with: .video)?.videoRotationAngle = 90
    }

    func setFPS(_ fps: Int) { queue.async { self.apply(fps) } }

    func setNokia(_ value: Bool) { queue.async { self.nokia = value } }

    func setRecording(_ on: Bool) {
        queue.async {
            self.wantsRecording = on
            if !on { self.finish() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === audioOut {
            guard let audioIn, audioIn.isReadyForMoreMediaData else { return }
            if nokia { crush(sample) }
            audioIn.append(sample)
            return
        }
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        if nokia {
            // примерно 12 кадров в секунду
            if time.seconds - lastNokiaTime < 0.08 { return }
            lastNokiaTime = time.seconds
        }
        let source = CIImage(cvPixelBuffer: pixels)
        let image = nokia ? nokiaLook(source) : fisheye(source)

        if wantsRecording && writer == nil { begin(at: time) }
        if let videoIn, videoIn.isReadyForMoreMediaData, let pool = adaptor?.pixelBufferPool {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            if let buffer {
                context.render(image, to: buffer)
                adaptor?.append(buffer, withPresentationTime: time)
            }
        }
        // экран обновляем не чаще ~30 раз в секунду, чтобы не тормозить запись
        if time.seconds - lastPreviewTime < 0.03 { return }
        lastPreviewTime = time.seconds
        if let cg = context.createCGImage(image, from: frame) {
            DispatchQueue.main.async { self.preview = cg }
        }
    }

    // рыбий глаз: выпуклость и чёрный круг по краям
    private func fisheye(_ image: CIImage) -> CIImage {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let bump = CIFilter.bumpDistortion()
        bump.inputImage = image.clampedToExtent()
        bump.center = center
        bump.radius = 700
        bump.scale = 0.55

        let mask = CIFilter.radialGradient()
        mask.center = center
        mask.radius0 = 420   // где начинается затемнение
        mask.radius1 = 470   // где уже чёрное
        mask.color0 = .white
        mask.color1 = .black

        let blend = CIFilter.blendWithMask()
        blend.inputImage = bump.outputImage
        blend.backgroundImage = CIImage(color: .black)
        blend.maskImage = mask.outputImage
        return (blend.outputImage ?? image).cropped(to: frame)
    }

    // старый телефон: мало пикселей и цветов
    private func nokiaLook(_ image: CIImage) -> CIImage {
        let k: CGFloat = 176.0 / 720.0
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))

        let color = CIFilter.colorControls()
        color.inputImage = small
        color.saturation = 1.3
        color.contrast = 1.15

        let poster = CIFilter.colorPosterize()
        poster.inputImage = color.outputImage
        poster.levels = 10

        return (poster.outputImage ?? small)
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
            .cropped(to: frame)
    }

    // шакальный звук: низкая частота, перегруз, 8 бит
    private func crush(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                    totalLengthOut: &length, dataPointerOut: &pointer)
        guard let pointer else { return }
        let raw = UnsafeMutableRawPointer(pointer)

        func process(_ x: Float) -> Float {
            let loud = max(-1, min(1, x * 6))   // сила перегруза
            return (loud * 127).rounded() / 127
        }
        var held: Float = 0
        if info.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            let data = raw.assumingMemoryBound(to: Float.self)
            for i in 0..<(length / 4) {
                if i % 8 == 0 { held = process(data[i]) }
                data[i] = held
            }
        } else if info.mBitsPerChannel == 16 {
            let data = raw.assumingMemoryBound(to: Int16.self)
            for i in 0..<(length / 2) {
                if i % 8 == 0 { held = process(Float(data[i]) / 32768) }
                data[i] = Int16(held * 32767)
            }
        }
    }

    private func begin(at time: CMTime) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mov")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 720,
            AVVideoHeightKey: 1280,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: nokia ? 250_000 : 16_000_000]
        ])
        video.expectsMediaDataInRealTime = true
        let audio = AVAssetWriterInput(mediaType: .audio,
            outputSettings: audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mov))
        audio.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 720,
                kCVPixelBufferHeightKey as String: 1280
            ])
        w.add(video)
        if w.canAdd(audio) { w.add(audio); audioIn = audio }
        guard w.startWriting() else { show("Ошибка записи"); audioIn = nil; return }
        w.startSession(atSourceTime: time)
        writer = w
        videoIn = video
        show("● Запись")
    }

    private func finish() {
        guard let w = writer else { return }
        videoIn?.markAsFinished()
        audioIn?.markAsFinished()
        writer = nil; videoIn = nil; audioIn = nil; adaptor = nil
        w.finishWriting { self.save(w.outputURL) }
    }

    private func save(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { access in
            guard access == .authorized else { self.show("Нет доступа к Фото"); return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { ok, _ in
                self.show(ok ? "Сохранено в галерею" : "Не удалось сохранить")
                if ok { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private func show(_ text: String) {
        DispatchQueue.main.async { self.status = text }
    }
}
