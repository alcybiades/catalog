import SwiftUI
import SceneKit
import CatalogCore

/// 3D models (OBJ with its materials and textures, USD / USDZ, STL, PLY,
/// glTF / GLB), on the Mac's studio set (`Model/Model3D.swift`,
/// `Model/GLTF.swift`, ported): loaded off the main thread, framed,
/// lit by key, fill and rim lights over a soft environment, a shadow and a
/// grid on the floor, the backdrop in the theme's colours. One finger
/// orbits, two pan, pinch zooms, double tap (or the frame button) resets.
struct ModelViewer: FileViewer {
    static let identifier = "model"
    static let kinds: Set<FileKind> = [.model]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(ModelFileView(file: file))
    }
}

struct ModelFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var watcher: FileVersionWatcher
    @State private var controller = ModelController()
    @State private var phase: Phase = .loading

    enum Phase: Equatable { case loading, ready, failed(String) }

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    var body: some View {
        ZStack {
            ModelSceneRepresentable(view: controller.view)
                .ignoresSafeArea(edges: .bottom)
                .opacity(phase == .ready ? 1 : 0)
                .accessibilityIdentifier("model.viewer")
            switch phase {
            case .loading: ProgressView("Loading “\(file.name)”…").font(theme.interface(.callout))
            case .failed(let message):
                ContentUnavailableView("Can’t Show This Model", systemImage: "cube.transparent", description: Text(message))
            case .ready: EmptyView()
            }
        }
        .overlay(alignment: .bottom) {
            if phase == .ready {
                VStack(spacing: 10) {
                    controls
                    ViewerMetadataLine(parts: controller.status + [ViewerFormat.size(of: file.url)])
                        .padding(.horizontal, 12)
                }
                .padding(.bottom, 10)
            }
        }
        .watching(watcher)
        .task(id: watcher.version) { await load() }
        .onChange(of: theme) { controller.applyTheme(theme) }
        .onDisappear { controller.view.isPlaying = false }
    }

    private var controls: some View {
        HStack(spacing: 20) {
            button("viewfinder", "Reset View", on: false) { controller.frame(animated: true) }
                .accessibilityIdentifier("model.reset")
            button("cube.transparent", "Wireframe", on: controller.wireframe) { controller.toggleWireframe() }
            button("grid", "Grid", on: controller.showsGrid) { controller.toggleGrid() }
            button("rotate.3d", "Turntable", on: controller.autoRotate) { controller.toggleRotate() }
            Button { controller.toggleAxis() } label: {
                Text(controller.zUp ? "Z↑" : "Y↑").font(.system(size: 15, weight: .semibold)).frame(minWidth: 28)
            }
            .accessibilityLabel(controller.zUp ? "Treated as Z-up" : "Treated as Y-up")
        }
        .foregroundStyle(theme.foreground)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
    }

    private func button(_ symbol: String, _ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(on ? theme.accent : theme.foreground)
        }
        .accessibilityLabel(label)
    }

    private func load() async {
        let url = file.url
        let result = await Task.detached(priority: .userInitiated) { Result { try ModelLoader.load(url) } }.value
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let model):
            controller.present(model, keepCamera: phase == .ready, theme: theme)
            phase = .ready
        case .failure(let error):
            phase = .failed((error as? ModelError)?.message ?? error.localizedDescription)
        }
    }
}

/// The stage, the view and the toggles.
@MainActor @Observable
final class ModelController {
    let view = ModelSceneView(frame: .zero)
    private(set) var wireframe = false
    private(set) var showsGrid = true
    private(set) var autoRotate = false
    private(set) var zUp = false
    private(set) var status: [String] = []
    @ObservationIgnored private var stage: ModelStage?

    init() {
        view.onFrame = { [weak self] in self?.frame(animated: true) }
    }

    func present(_ model: LoadedModel, keepCamera: Bool, theme: AppTheme) {
        let orbit = view.orbit
        let stage = ModelStage(model: model, style: .viewer, zUp: keepCamera ? zUp : nil)
        self.stage = stage
        zUp = stage.zUp
        applyTheme(theme)
        stage.gridVisible = showsGrid
        stage.setWireframe(wireframe)
        view.stage = stage
        view.scene = stage.scene
        view.pointOfView = stage.cameraNode
        if keepCamera { view.orbit = orbit } else { frame(animated: false) }
        applyRotation()
        status = Self.status(stage)
    }

    func applyTheme(_ theme: AppTheme) {
        guard let stage else { return }
        let palette = theme.palette
        let base = UIColor(red: palette.background.red, green: palette.background.green, blue: palette.background.blue, alpha: 1)
        let dark = palette.isDark
        let center = Self.blend(base, .white, dark ? 0.09 : 0.55)
        let edge = Self.blend(base, .black, dark ? 0.12 : 0.05)
        stage.scene.background.contents = ModelStage.backdrop(center: center, edge: edge)
        let wash = palette.wash
        stage.gridColor = UIColor(red: wash.red, green: wash.green, blue: wash.blue, alpha: dark ? 0.18 : 0.24)
        view.backgroundColor = base
    }

    func frame(animated: Bool) {
        guard let stage else { return }
        let aspect = view.bounds.height > 0 ? Float(view.bounds.width / view.bounds.height) : 0.6
        view.setOrbit(stage.framing(aspect: aspect, margin: 1.25), animated: animated)
    }

    func toggleWireframe() { wireframe.toggle(); stage?.setWireframe(wireframe) }
    func toggleGrid() { showsGrid.toggle(); stage?.gridVisible = showsGrid }
    func toggleRotate() { autoRotate.toggle(); applyRotation() }

    func toggleAxis() {
        guard let stage else { return }
        stage.setZUp(!stage.zUp)
        zUp = stage.zUp
        stage.gridVisible = showsGrid
        frame(animated: true)
        status = Self.status(stage)
    }

    private func applyRotation() {
        guard let stage else { return }
        stage.turntable.removeAction(forKey: "turntable")
        if autoRotate {
            stage.turntable.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 16)), forKey: "turntable")
        }
        // Renders continuously only while something moves.
        view.isPlaying = autoRotate || stage.model.hasAnimation
    }

    static func status(_ stage: ModelStage) -> [String] {
        let numbers = NumberFormatter()
        numbers.numberStyle = .decimal
        func count(_ value: Int, _ singular: String, _ plural: String) -> String {
            (numbers.string(from: NSNumber(value: value)) ?? "\(value)") + " " + (value == 1 ? singular : plural)
        }
        let formatter = NumberFormatter()
        formatter.usesSignificantDigits = true
        formatter.maximumSignificantDigits = 3
        let size = stage.size
        let dimensions = [size.x, size.y, size.z].map { formatter.string(from: NSNumber(value: $0)) ?? "\($0)" }.joined(separator: " × ")
        return [stage.model.format.displayName, count(stage.model.vertexCount, "vertex", "vertices"),
                count(stage.model.triangleCount, "triangle", "triangles"), dimensions]
    }

    static func blend(_ a: UIColor, _ b: UIColor, _ fraction: CGFloat) -> UIColor {
        var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * fraction, green: g1 + (g2 - g1) * fraction, blue: b1 + (b2 - b1) * fraction, alpha: 1)
    }
}

struct ModelSceneRepresentable: UIViewRepresentable {
    let view: ModelSceneView
    func makeUIView(context: Context) -> ModelSceneView { view }
    func updateUIView(_ view: ModelSceneView, context: Context) {}
}

/// SceneKit's view with the Mac viewer's orbit camera, driven by touch:
/// one finger orbits, two fingers pan, pinch zooms, double tap frames.
final class ModelSceneView: SCNView, UIGestureRecognizerDelegate {
    weak var stage: ModelStage?
    var onFrame: (() -> Void)?
    var orbit = ModelFraming.Orbit(target: .zero, yaw: ModelFraming.defaultYaw, pitch: ModelFraming.defaultPitch, distance: 5) {
        didSet { stage?.apply(orbit) }
    }
    private var lastPan: CGPoint = .zero
    private var lastOrbitPoint: CGPoint = .zero

    override init(frame: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frame, options: options)
        allowsCameraControl = false
        autoenablesDefaultLighting = false
        antialiasingMode = .multisampling4X
        rendersContinuously = false
        let orbitGesture = UIPanGestureRecognizer(target: self, action: #selector(orbitPan(_:)))
        orbitGesture.maximumNumberOfTouches = 1
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(twoFingerPan(_:)))
        panGesture.minimumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        for gesture in [orbitGesture, panGesture, pinch, doubleTap] as [UIGestureRecognizer] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unused") }

    func setOrbit(_ target: ModelFraming.Orbit, animated: Bool) {
        guard animated, !UIAccessibility.isReduceMotionEnabled else { orbit = target; return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.35
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        orbit = target
        SCNTransaction.commit()
    }

    private var radius: Float { max(stage?.radius ?? 1, 1e-6) }

    @objc private func orbitPan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.translation(in: self)
        if gesture.state == .began { lastOrbitPoint = point }
        let dx = point.x - lastOrbitPoint.x, dy = point.y - lastOrbitPoint.y
        lastOrbitPoint = point
        var next = orbit
        next.yaw -= Float(dx) * 0.01
        next.pitch = min(max(next.pitch + Float(dy) * 0.01, -1.55), 1.55)
        orbit = next
    }

    @objc private func twoFingerPan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.translation(in: self)
        if gesture.state == .began { lastPan = point }
        pan(dx: point.x - lastPan.x, dy: point.y - lastPan.y)
        lastPan = point
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.scale > 0 else { return }
        var next = orbit
        next.distance = min(max(next.distance / Float(gesture.scale), radius * 0.05), radius * 60)
        orbit = next
        gesture.scale = 1
    }

    @objc private func doubleTapped() { onFrame?() }

    /// Moves the target across the view at the speed the model moves.
    private func pan(dx: CGFloat, dy: CGFloat) {
        guard bounds.height > 0 else { return }
        var next = orbit
        let back = next.direction
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        let perPoint = 2 * next.distance * tan(ModelFraming.fieldOfView * .pi / 360) / Float(bounds.height)
        next.target += (-right * Float(dx) + up * Float(dy)) * perPoint
        orbit = next
    }

    /// iOS 26's back swipe from anywhere in the content waits for the
    /// orbit and pan drags here (the edge swipe still goes back).
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard gesture is UIPanGestureRecognizer, gesture.view == self else { return false }
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let controller = next as? UIViewController, let navigation = controller.navigationController ?? (controller as? UINavigationController) {
                return other === navigation.interactiveContentPopGestureRecognizer
            }
            responder = next
        }
        return false
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Pinch and two-finger pan together; nothing else.
        (gesture is UIPinchGestureRecognizer && other is UIPanGestureRecognizer && other.view == self)
            || (other is UIPinchGestureRecognizer && gesture is UIPanGestureRecognizer && other.view == self)
    }
}
