//
//  PortsStageSurface.swift
//
//  The stage's render surface, after RDMALink's StageSurface:
//  `RealityRenderer` drawing into a `CAMetalLayer` a frame at a time, and
//  only while something on stage is moving.
//
//  `RealityView` renders on a display link for as long as it is on screen,
//  and RotorFS sits in the menu bar all day. Here the display link runs
//  while the scene reports something still moving — the camera gliding to
//  a Mac, or turning — and pauses on the frame it settles, and while the
//  window cannot be seen at all. Input, a resize, the window coming back
//  into view or a change to what the scene reads from the model starts it
//  again. Traffic moves nothing: a busy cable steps brighter when the rates
//  are read, once a second, so a busy stage draws a frame a second.
//

import AppKit
import Metal
import Observation
import QuartzCore
import RealityKit
import SwiftUI

struct PortsStageSurface: NSViewRepresentable {
    let scene: PortsStageScene
    let model: PortsStageModel
    let appearance: StageAppearance
    /// What the scene is built for: the topology's shape and the look.
    let buildKey: [String]
    let install: (RealityRenderer) -> Void

    func makeNSView(context: Context) -> PortsStageSurfaceView {
        let view = PortsStageSurfaceView(scene: scene, model: model)
        update(view)
        return view
    }

    func updateNSView(_ view: PortsStageSurfaceView, context: Context) {
        update(view)
    }

    static func dismantleNSView(_ view: PortsStageSurfaceView, coordinator: ()) {
        view.tearDown()
    }

    private func update(_ view: PortsStageSurfaceView) {
        scene.appearance = appearance
        view.wanted = (buildKey, install)
        view.installIfNeeded()
    }
}

@MainActor
final class PortsStageSurfaceView: NSView {
    /// Nil when RealityKit would not make one: the stage is then blank and
    /// the port list is the whole page.
    let renderer: RealityRenderer?
    var wanted: (key: [String], install: (RealityRenderer) -> Void)?
    private var installedKey: [String]?

    private let scene: PortsStageScene
    private let model: PortsStageModel
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval?
    private var undrawn = 0
    private static let redrawAttempts = 10
    private var observing: Task<Void, Never>?
    private var occlusion: (any NSObjectProtocol)?

    init(scene: PortsStageScene, model: PortsStageModel) {
        self.scene = scene
        self.model = model
        renderer = try? RealityRenderer()
        renderer?.cameraSettings.antialiasing = .multisample4X
        super.init(frame: .zero)
        wantsLayer = true
        // Everything the scene reads from the model, as one value: a change
        // to any of it is a frame owed, whether or not anything was moving.
        observing = Task { [weak self, model] in
            let changes = Observations {
                (model.topology, model.selectedPortID, model.openMacID,
                 model.hoveredPortID, model.traffic, model.fitToken)
            }
            for await _ in changes {
                self?.setNeedsFrames()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        // `RealityRenderer` writes linear light into a half-float target.
        layer.pixelFormat = .rgba16Float
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        layer.framebufferOnly = false
        layer.isOpaque = true
        return layer
    }

    /// The pointer and the wheel belong to the SwiftUI gestures laid over
    /// the stage, not to the layer.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        guard let window else {
            link?.invalidate()
            link = nil
            lastFrame = nil
            return
        }
        occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsFrames() }
        }
        if link == nil {
            let link = displayLink(target: self, selector: #selector(frame(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        resize()
        installIfNeeded()
        setNeedsFrames()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resize()
    }

    func setNeedsFrames() {
        link?.isPaused = false
    }

    func installIfNeeded() {
        guard window != nil, let renderer, let wanted else { return }
        let holds = scene.surface === self
        guard !holds || installedKey != wanted.key else { return }
        scene.surface = self
        wanted.install(renderer)
        installedKey = wanted.key
        setNeedsFrames()
    }

    func tearDown() {
        observing?.cancel()
        observing = nil
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        link?.invalidate()
        link = nil
        if scene.surface === self { scene.surface = nil }
        renderer?.entities.removeAll()
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    private func resize() {
        guard let metalLayer, let window else { return }
        let scale = window.backingScaleFactor
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width >= 1, size.height >= 1, metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        setNeedsFrames()
    }

    @objc private func frame(_ link: CADisplayLink) {
        // A window nobody can see is not drawn into; its occlusion
        // notification starts the loop again.
        guard window?.occlusionState.contains(.visible) == true else {
            pause()
            return
        }
        let deltaTime = lastFrame.map { min(max(link.timestamp - $0, 0), 0.1) }
            ?? (link.targetTimestamp - link.timestamp)
        lastFrame = link.timestamp
        let moving = scene.update(deltaTime: deltaTime, model: model)
        let drawn = render(deltaTime: deltaTime)
        undrawn = drawn ? 0 : undrawn + 1
        guard (!moving && drawn) || undrawn >= Self.redrawAttempts else { return }
        pause()
    }

    private func pause() {
        link?.isPaused = true
        lastFrame = nil
        undrawn = 0
    }

    private func render(deltaTime: TimeInterval) -> Bool {
        guard
            let renderer, let metalLayer,
            metalLayer.drawableSize.width >= 1, metalLayer.drawableSize.height >= 1,
            let drawable = metalLayer.nextDrawable(),
            let output = try? RealityRenderer.CameraOutput(
                .singleProjection(colorTexture: drawable.texture)
            )
        else { return false }
        let presentable = Presentable(drawable: drawable)
        do {
            try renderer.updateAndRender(
                deltaTime: deltaTime, cameraOutput: output,
                whenScheduled: { _ in presentable.drawable.present() }
            )
            return true
        } catch {
            return false
        }
    }
}

/// A drawable handed to the renderer's scheduling callback, which runs off
/// the main actor. It is presented there and touched nowhere else.
private struct Presentable: @unchecked Sendable {
    let drawable: any CAMetalDrawable
}

/// One frame of the stage rendered off screen, for a review picture.
@MainActor
enum PortsStageSnapshot {
    static func image(
        model: PortsStageModel, appearance: StageAppearance, size: CGSize, scale: CGFloat,
        orbit: (deltaX: Double, deltaY: Double)? = nil
    ) async -> CGImage? {
        let reserve = model.hasPanel ? PortsStageMetrics.panelReserve(stageWidth: size.width) : 0
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width > 0, height > 0, let device = MTLCreateSystemDefaultDevice() else {
            return nil
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard
            let texture = device.makeTexture(descriptor: descriptor),
            let renderer = try? RealityRenderer(),
            let output = try? RealityRenderer.CameraOutput(
                .singleProjection(colorTexture: texture))
        else { return nil }
        renderer.cameraSettings.antialiasing = .multisample4X
        let palette = StagePalette(appearance: appearance)
        if let environment = try? StageMesh.environment(
            background: palette.background.cgColor, lift: palette.backgroundLift.cgColor
        ) {
            renderer.lighting.resource = environment
        }
        renderer.cameraSettings.colorBackground = .color(palette.background.cgColor)
        let scene = PortsStageScene()
        scene.appearance = appearance
        scene.viewport = size
        scene.panelReserve = reserve
        scene.install(
            topology: model.topology, palette: palette, into: renderer, keepingPose: false)
        if let orbit { scene.orbit(deltaX: orbit.deltaX, deltaY: orbit.deltaY) }
        scene.settle(model: model)
        let rendered: Bool = await withCheckedContinuation { continuation in
            do {
                try renderer.update(0)
                try renderer.updateAndRender(deltaTime: 1.0 / 60.0, cameraOutput: output) { _ in
                    continuation.resume(returning: true)
                }
            } catch {
                continuation.resume(returning: false)
            }
        }
        guard
            rendered,
            let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let frame = CIImage(mtlTexture: texture, options: [.colorSpace: linear])
        else { return nil }
        let flipped = frame.transformed(
            by: CGAffineTransform(1, 0, 0, -1, 0, frame.extent.height))
        return CIContext(mtlDevice: device).createCGImage(
            flipped, from: flipped.extent, format: .RGBA8, colorSpace: space)
    }
}
