import MetalKit
import SwiftUI

/// The picture itself. Dragging it moves the window; double-clicking fills the screen.
final class PictureView: MTKView {
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.toggleFullScreen(nil)
        } else if event.clickCount == 1 {
            window?.performDrag(with: event)
        }
    }
}

/// Hosts the `MTKView` that the renderer draws into.
struct MetalView: NSViewRepresentable {
    let renderer: Renderer

    func makeNSView(context: Context) -> MTKView {
        let view = PictureView(frame: .zero, device: renderer.device)
        // Half-float target + extended-linear color space lets highlights run past
        // 1.0 into XDR headroom instead of clipping to white.
        view.colorPixelFormat = .rgba16Float
        view.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        view.framebufferOnly = true
        view.depthStencilPixelFormat = .invalid
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.autoResizeDrawable = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.delegate = renderer
        if let layer = view.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
        }
        renderer.mtkView(view, drawableSizeWillChange: view.drawableSize)
        context.coordinator.watch(view)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Stops drawing while the window is minimised or completely covered.
    final class Coordinator {
        private var observer: NSObjectProtocol?

        func watch(_ view: MTKView) {
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak view] note in
                    MainActor.assumeIsolated {
                        guard let view, let window = view.window, note.object as? NSWindow === window else { return }
                        view.isPaused = !window.occlusionState.contains(.visible)
                    }
                }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

/// Creates the renderer once and surfaces a compile failure instead of crashing.
@MainActor
final class RenderHost: ObservableObject {
    @Published private(set) var renderer: Renderer?
    @Published private(set) var error: String?

    init() {
        do {
            guard let device = MTLCreateSystemDefaultDevice() else { throw RendererError.noDevice }
            let source = try ShaderLoader.source()
            renderer = try Renderer(device: device, shaderSource: source, pixelFormat: .rgba16Float)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
