import AVFoundation
import OSLog
import SwiftUI
import WatchWallProtocol

@MainActor
public final class VideoLayerController {
    public let displayLayer = AVSampleBufferDisplayLayer()
    public var onStatsUpdate: ((VideoDecoderStats) -> Void)?
    public var stats: VideoDecoderStats { pipeline.stats }

    private let pipeline = VideoStreamPipeline()
    private let logger = Logger(subsystem: "WatchWall", category: "Video")

    public init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
    }

    public func enqueue(frame: MediaFrame) {
        let previousStats = stats
        defer {
            if stats != previousStats { onStatsUpdate?(stats) }
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            pipeline.requestKeyframeRecovery(reason: .rendererFailure)
        }

        let flags = frame.header.flags
        if frame.header.codec.isVideo, !flags.isKeyframe, !flags.isParamSet,
           !flags.isDiscontinuity, !flags.isEndOfStream, !renderer.isReadyForMoreMediaData {
            pipeline.requestKeyframeRecovery(reason: .backpressure)
            return
        }

        do {
            switch try pipeline.process(frame: frame) {
            case .enqueue(let sample, let flushFirst, _):
                if flushFirst { renderer.flush(removingDisplayedImage: false, completionHandler: nil) }
                renderer.enqueue(sample)
            case .flush:
                renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            case .endOfStream:
                renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            case .formatUpdated, .droppedAwaitingKeyframe, .ignoredAudio:
                break
            }
        } catch {
            logger.error("Could not prepare video frame: \(String(describing: error), privacy: .public)")
        }
    }

    public func requestKeyframeRecovery() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        pipeline.requestKeyframeRecovery(reason: .backpressure)
        onStatsUpdate?(stats)
    }

    public func flushAndReset(removingDisplayedImage: Bool = true) {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: removingDisplayedImage, completionHandler: nil)
        pipeline.reset()
        onStatsUpdate?(stats)
    }
}

public struct VideoDisplayLayerView: NSViewRepresentable {
    public let controller: VideoLayerController

    public init(controller: VideoLayerController) {
        self.controller = controller
    }

    public func makeNSView(context: Context) -> NSView {
        let host = LayerHostView()
        host.setDisplayLayer(controller.displayLayer)
        return host
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? LayerHostView)?.setDisplayLayer(controller.displayLayer)
    }

    private final class LayerHostView: NSView {
        private weak var displayLayer: AVSampleBufferDisplayLayer?

        func setDisplayLayer(_ displayLayer: AVSampleBufferDisplayLayer) {
            guard self.displayLayer !== displayLayer else { return }
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            self.displayLayer?.removeFromSuperlayer()
            self.displayLayer = displayLayer
            layer?.addSublayer(displayLayer)
            resizeDisplayLayer()
        }

        override func layout() {
            super.layout()
            resizeDisplayLayer()
        }

        private func resizeDisplayLayer() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer?.frame = bounds
            CATransaction.commit()
        }
    }
}
