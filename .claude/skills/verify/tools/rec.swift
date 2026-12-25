// rec <視窗編號> <秒數> <輸出目錄>：以 60fps 只錄一個視窗，每格存成「序號_毫秒.png」。
// 畫面先留在記憶體，錄完才寫檔，免得寫檔拖慢錄影；一次錄幾秒就好。
import Cocoa
import ScreenCaptureKit

final class Recorder: NSObject, SCStreamOutput {
    let context = CIContext()
    var frames: [(time: Double, image: CGImage)] = []
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue, let pixels = buffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        if let frame = context.createCGImage(image, from: image.extent) { frames.append((buffer.presentationTimeStamp.seconds, frame)) }
    }
}

let args = CommandLine.arguments
guard args.count == 4, let id = UInt32(args[1]), let seconds = Double(args[2]) else { print("用法：rec <視窗編號> <秒數> <輸出目錄>"); exit(2) }
_ = NSApplication.shared
Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let window = content.windows.first(where: { $0.windowID == id }) else { print("找不到視窗 \(id)"); exit(1) }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width); config.height = Int(window.frame.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = false; config.queueDepth = 8
        let recorder = Recorder(), queue = DispatchQueue(label: "rec")
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
        try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        print("REC"); fflush(stdout)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        try await stream.stopCapture()
        let frames = queue.sync { recorder.frames }
        for (i, frame) in frames.enumerated() {
            let name = String(format: "%04d_%05dms.png", i, Int((frame.time - frames[0].time) * 1000))
            let url = URL(fileURLWithPath: args[3]).appendingPathComponent(name)
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { print("無法寫入 \(url.path)"); exit(1) }
            CGImageDestinationAddImage(file, frame.image, nil)
            guard CGImageDestinationFinalize(file) else { print("無法寫入 \(url.path)"); exit(1) }
        }
        print("frames \(frames.count)"); exit(frames.isEmpty ? 1 : 0)
    } catch { print("錄影失敗：\(error)"); exit(1) }
}
RunLoop.main.run()
