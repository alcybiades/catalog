import UIKit
import CoreImage
import ImageIO
import Metal
import ModelIO
import SceneKit
import SceneKit.ModelIO

// A port of the Mac's Sources/Catalog/Model3D.swift: the same loader,
// framing and studio, with UIColor for NSColor (and `UIColor(srgbRed:…)`
// below). Keep the two in step until the 3D code moves to CatalogCore.

extension UIColor {
    convenience init(srgbRed red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }
}

/// 3D model files: what Catalog recognises, how each is read, and the
/// studio a model is shown in (lights, environment, ground) for the
/// viewer tab and for thumbnails. Everything here runs off the main thread
/// too (loading, framing, offscreen rendering).
enum ModelFormat: String, CaseIterable {
    case obj, stl, ply, usd, abc, dae, gltf, blend, fbx

    static let extensions: [String: ModelFormat] = [
        "obj": .obj, "stl": .stl, "ply": .ply,
        "usd": .usd, "usda": .usd, "usdc": .usd, "usdz": .usd,
        "abc": .abc, "dae": .dae, "gltf": .gltf, "glb": .gltf,
        "blend": .blend, "fbx": .fbx,
    ]

    init?(url: URL) {
        guard let format = Self.extensions[url.pathExtension.lowercased()] else { return nil }
        self = format
    }

    /// STL comes from CAD and slicers, which put Z up; the rest are Y-up
    /// by convention or say so themselves (USD's and COLLADA's up axis).
    var isZUpByDefault: Bool { self == .stl }

    /// Read without help: Blender files need Blender, FBX has no reader.
    var rendersDirectly: Bool { self != .blend && self != .fbx }

    var displayName: String {
        switch self {
        case .obj: "Wavefront OBJ"
        case .stl: "STL"
        case .ply: "PLY"
        case .usd: "USD"
        case .abc: "Alembic"
        case .dae: "COLLADA"
        case .gltf: "glTF"
        case .blend: "Blender"
        case .fbx: "FBX"
        }
    }
}

enum ModelFile {
    static func isModel(_ url: URL) -> Bool { ModelFormat(url: url) != nil }

    /// Files the thumbnail pipeline renders: everything with a reader but
    /// COLLADA, which macOS 26 refuses (its tab still tries).
    static func isThumbnailable(_ url: URL) -> Bool {
        guard let format = ModelFormat(url: url) else { return false }
        return format.rendersDirectly && format != .dae
    }

    /// Thumbnails skip very large files rather than tie up the queue.
    static let thumbnailByteLimit: Int64 = 256 * 1024 * 1024
}

enum ModelError: Error, Equatable {
    case empty
    case unreadable(String)
    case needsBlender
    case unsupported(String)

    var message: String {
        switch self {
        case .empty: "This model has no geometry to show."
        case .unreadable(let detail): detail
        case .needsBlender: "Blender files can’t be previewed here: open it on a Mac with Blender, or export it as USDZ, glTF or OBJ."
        case .unsupported(let detail): detail
        }
    }
}

/// A model read from disk, ready to place in a stage.
final class LoadedModel: @unchecked Sendable {
    /// The file's nodes, under one node, as the file has them.
    let content: SCNNode
    let format: ModelFormat
    let vertexCount: Int
    let triangleCount: Int
    let hasAnimation: Bool
    /// Neutral clay stands in for missing materials.
    let usesClay: Bool
    /// Files it reads besides itself (materials, textures, buffers), to
    /// watch for changes.
    let dependencies: [URL]

    init(content: SCNNode, format: ModelFormat, usesClay: Bool, dependencies: [URL]) {
        self.content = content
        self.format = format
        self.usesClay = usesClay
        self.dependencies = dependencies
        var vertices = 0, triangles = 0, animated = false
        content.enumerateHierarchy { node, _ in
            if !node.animationKeys.isEmpty { animated = true }
            guard let geometry = node.geometry else { return }
            vertices += geometry.sources(for: .vertex).first?.vectorCount ?? 0
            triangles += Self.triangles(in: geometry)
        }
        vertexCount = vertices
        triangleCount = triangles
        hasAnimation = animated
    }

    static func triangles(in geometry: SCNGeometry) -> Int {
        geometry.elements.reduce(0) { total, element in
            switch element.primitiveType {
            case .triangles, .triangleStrip: return total + element.primitiveCount
            case .polygon:
                // A polygon element's data starts with each polygon's
                // vertex count; a polygon of n vertices is n − 2 triangles.
                let count = element.primitiveCount, size = element.bytesPerIndex
                guard element.data.count >= count * size else { return total + count }
                var sum = 0
                element.data.withUnsafeBytes { raw in
                    for index in 0..<count {
                        let offset = index * size
                        let sides: Int
                        switch size {
                        case 1: sides = Int(raw.load(fromByteOffset: offset, as: UInt8.self))
                        case 2: sides = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                        default: sides = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                        }
                        sum += max(0, sides - 2)
                    }
                }
                return total + sum
            default: return total
            }
        }
    }
}

enum ModelLoader {
    /// Reads `url` as `format` (by default its extension's). Throws
    /// `ModelError`; never touches the main thread's state.
    static func load(_ url: URL, as format: ModelFormat? = nil) throws -> LoadedModel {
        guard let format = format ?? ModelFormat(url: url) else {
            throw ModelError.unsupported("“\(url.lastPathComponent)” isn’t a 3D model Catalog knows.")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value else {
            throw ModelError.unreadable("“\(url.lastPathComponent)” can’t be read.")
        }
        if size == 0 { throw ModelError.empty }
        let content = SCNNode()
        content.name = "content"
        var dependencies: [URL] = []
        var clay = false
        switch format {
        case .blend: throw ModelError.needsBlender
        case .fbx:
            throw ModelError.unsupported("Catalog can’t preview FBX files: iOS has no reader for them.")
        case .gltf:
            let loaded = try GLTFLoader.load(url)
            loaded.scene.rootNode.childNodes.forEach(content.addChildNode)
            dependencies = loaded.dependencies
            clay = loaded.usesClay
        case .dae:
            // macOS 26 refuses COLLADA for security; older systems read it.
            do {
                let scene = try SCNScene(url: url, options: [.convertToYUp: true, .animationImportPolicy: SCNSceneSource.AnimationImportPolicy.playRepeatedly])
                scene.rootNode.childNodes.forEach(content.addChildNode)
            } catch {
                throw ModelError.unsupported("COLLADA (.dae) files can’t be opened here. Open it in another app, or export it as USD, glTF or OBJ.")
            }
        case .usd:
            do {
                let scene = try SCNScene(url: url, options: [.convertToYUp: true, .animationImportPolicy: SCNSceneSource.AnimationImportPolicy.playRepeatedly])
                scene.rootNode.childNodes.forEach(content.addChildNode)
            } catch {
                throw ModelError.unreadable("“\(url.lastPathComponent)” can’t be opened. It may be damaged or not a USD file.")
            }
        case .obj, .stl, .ply, .abc:
            if format == .stl || format == .ply || format == .obj, !looksLikeModel(url, format: format) {
                throw ModelError.unreadable("“\(url.lastPathComponent)” can’t be opened. It may be damaged or not a \(format.displayName) file.")
            }
            var error: NSError?
            let asset = MDLAsset(url: url, vertexDescriptor: nil, bufferAllocator: nil, preserveTopology: false, error: &error)
            if error != nil || asset.count == 0 {
                throw error == nil ? ModelError.empty
                    : ModelError.unreadable("“\(url.lastPathComponent)” can’t be opened. It may be damaged or not a \(format.displayName) file.")
            }
            asset.loadTextures()
            // Normals are made here, before SceneKit's copy, which keeps
            // the materials (a SceneKit round trip loses their textures).
            addMissingNormals(asset)
            let scene = SCNScene(mdlAsset: asset)
            scene.rootNode.childNodes.forEach(content.addChildNode)
            if format == .obj {
                let objDependencies = OBJDependencies.scan(url)
                dependencies = objDependencies.materials + objDependencies.textures
                clay = objDependencies.materials.isEmpty
            }
            clay = clay || format == .stl
        }
        prepare(content, format: format, clay: &clay)
        let model = LoadedModel(content: content, format: format, usesClay: clay, dependencies: dependencies)
        if model.vertexCount == 0 { throw ModelError.empty }
        return model
    }

    private static func addMissingNormals(_ asset: MDLAsset) {
        func visit(_ object: MDLObject) {
            if let mesh = object as? MDLMesh, mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal) == nil {
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.6)
            }
            object.children.objects.forEach(visit)
        }
        for index in 0..<asset.count { visit(asset.object(at: index)) }
    }

    /// A cheap sniff so a renamed text or image file reads as damaged
    /// rather than as an empty scene.
    private static func looksLikeModel(_ url: URL, format: ModelFormat) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        switch format {
        case .ply: return head.starts(with: Data("ply".utf8))
        case .stl:
            // ASCII starts "solid"; binary is an 80-byte header, a count,
            // and 50 bytes a triangle.
            if head.starts(with: Data("solid".utf8)), let text = String(data: head, encoding: .ascii), text.contains("facet") { return true }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard head.count >= 84 else { return false }
            let count = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) }
            return count > 0 && 84 + Int(count) * 50 == size
        case .obj:
            // Text (no NULs) with vertex lines, or a long comment header.
            guard !head.contains(0), let text = String(data: head, encoding: .isoLatin1) else { return false }
            return text.contains("\nv ") || text.hasPrefix("v ") || text.contains("mtllib") || text.contains("\no ") || text.contains("\ng ")
                || head.count == 4096
        default: return true
        }
    }

    /// Drops the file's own lights (the studio lights it), gives meshes
    /// without normals generated ones, and dresses bare meshes in clay.
    private static func prepare(_ content: SCNNode, format: ModelFormat, clay: inout Bool) {
        var geometryNodes: [SCNNode] = []
        content.enumerateHierarchy { node, _ in
            node.light = nil
            if node.geometry != nil { geometryNodes.append(node) }
        }
        var anyMaterial = false
        for node in geometryNodes {
            guard var geometry = node.geometry else { continue }
            if geometry.sources(for: .normal).isEmpty, node.skinner == nil, node.morpher == nil,
               geometry.elements.contains(where: { $0.primitiveType == .triangles || $0.primitiveType == .triangleStrip || $0.primitiveType == .polygon }) {
                let materials = geometry.materials.map { $0.copy() as! SCNMaterial }
                let mesh = MDLMesh(scnGeometry: geometry)
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.6)
                let rebuilt = SCNGeometry(mdlMesh: mesh)
                if rebuilt.sources(for: .vertex).first?.vectorCount ?? 0 > 0 {
                    rebuilt.materials = materials
                    node.geometry = rebuilt
                    geometry = rebuilt
                }
            }
            if !geometry.materials.isEmpty { anyMaterial = true }
            // Blinn and Phong (OBJ's materials) become physically based, so
            // every model answers the studio's lights the same way.
            for material in geometry.materials where [.blinn, .phong, .lambert].contains(material.lightingModel) {
                let shininess = Double(material.shininess)
                material.lightingModel = .physicallyBased
                material.metalness.contents = NSNumber(value: 0)
                material.roughness.contents = NSNumber(value: shininess > 1 ? max(0.25, min(0.9, (2 / (shininess + 2)).squareRoot() * 1.4)) : 0.6)
            }
        }
        if format == .ply {
            // A PLY's colours are per vertex; without them, it's bare.
            let colored = geometryNodes.contains { !($0.geometry?.sources(for: .color).isEmpty ?? true) }
            clay = !colored
            if colored {
                for node in geometryNodes { node.geometry?.materials = [vertexColorMaterial()] }
                return
            }
        }
        if !anyMaterial { clay = true }
        if clay {
            let material = clayMaterial()
            for node in geometryNodes { node.geometry?.materials = [material] }
        }
    }

    /// The neutral material bare meshes wear: a light, matte grey.
    static func clayMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.name = "Catalog Clay"
        material.lightingModel = .physicallyBased
        material.diffuse.contents = UIColor(srgbRed: 0.74, green: 0.73, blue: 0.71, alpha: 1)
        material.roughness.contents = NSNumber(value: 0.62)
        material.metalness.contents = NSNumber(value: 0.0)
        material.isDoubleSided = true
        return material
    }

    private static func vertexColorMaterial() -> SCNMaterial {
        let material = clayMaterial()
        material.name = "Catalog Vertex Color"
        material.diffuse.contents = UIColor.white
        return material
    }
}

/// An OBJ's material libraries and the textures they name, resolved
/// relative to the file (and the library), for loading and watching.
enum OBJDependencies {
    static func scan(_ url: URL) -> (materials: [URL], textures: [URL]) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return ([], []) }
        let directory = url.deletingLastPathComponent()
        var libraries: [URL] = []
        var searchStart = data.startIndex
        let token = Data("mtllib".utf8)
        while let range = data.range(of: token, in: searchStart..<data.endIndex) {
            searchStart = range.upperBound
            // Only at the start of a line.
            if range.lowerBound > data.startIndex, data[range.lowerBound - 1] != 0x0A, data[range.lowerBound - 1] != 0x0D { continue }
            let lineEnd = data[range.upperBound...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) ?? data.endIndex
            guard let line = String(data: data[range.upperBound..<lineEnd], encoding: .utf8) else { continue }
            let name = line.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let library = resolve(name, in: directory)
            if FileManager.default.fileExists(atPath: library.path), !libraries.contains(library) { libraries.append(library) }
        }
        var textures: [URL] = []
        for library in libraries {
            guard let text = (try? String(contentsOf: library, encoding: .utf8)) ?? (try? String(contentsOf: library, encoding: .isoLatin1)) else { continue }
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                let lower = line.lowercased()
                guard lower.hasPrefix("map_") || lower.hasPrefix("bump") || lower.hasPrefix("disp") || lower.hasPrefix("norm") else { continue }
                // The file name is the last word (options come first).
                guard let name = line.split(separator: " ").last.map(String.init), name.contains(".") else { continue }
                let texture = resolve(name, in: library.deletingLastPathComponent())
                if FileManager.default.fileExists(atPath: texture.path), !textures.contains(texture) { textures.append(texture) }
            }
        }
        return (libraries, textures)
    }

    private static func resolve(_ name: String, in directory: URL) -> URL {
        let cleaned = name.replacingOccurrences(of: "\\", with: "/")
        return cleaned.hasPrefix("/") ? URL(fileURLWithPath: cleaned) : directory.appendingPathComponent(cleaned).standardizedFileURL
    }
}

// MARK: - Framing

/// The camera math: an orbit around a target, how far back a camera must
/// sit to see a bounding sphere, and clip planes that suit the model's
/// scale (a millimetre part or a building).
enum ModelFraming {
    static let fieldOfView: Float = 30 // vertical, degrees
    static let defaultYaw: Float = 0.62
    static let defaultPitch: Float = 0.38

    struct Orbit: Equatable {
        var target: SIMD3<Float>
        var yaw: Float
        var pitch: Float
        var distance: Float

        var direction: SIMD3<Float> {
            SIMD3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw))
        }
        var position: SIMD3<Float> { target + direction * distance }
    }

    /// The distance at which a sphere of `radius` fills the narrower of
    /// the view's two angles, with `margin` to spare.
    static func distance(radius: Float, fieldOfView: Float = fieldOfView, aspect: Float, margin: Float = 1.12) -> Float {
        let vertical = fieldOfView * .pi / 180 / 2
        let horizontal = atan(tan(vertical) * max(aspect, 0.01))
        let half = min(vertical, horizontal)
        return max(radius, 1e-6) * margin / sin(half)
    }

    /// Near and far planes around what's visible from `distance`: tight
    /// enough for depth precision, never clipping the model or its grid.
    static func clipPlanes(distance: Float, radius: Float) -> (near: Float, far: Float) {
        let radius = max(radius, 1e-6)
        let near = max(min(distance - radius * 2, distance * 0.5), distance * 0.01, radius * 1e-4)
        let far = distance + radius * 12
        return (near, max(far, near * 10))
    }

    /// The orbit that frames bounds `min`…`max` from the given angle: the
    /// nearest distance at which all eight corners of the box are in view
    /// (tighter than the bounding sphere for flat or long models).
    static func frame(min: SIMD3<Float>, max: SIMD3<Float>, aspect: Float, margin: Float = 1.12,
                      yaw: Float = defaultYaw, pitch: Float = defaultPitch) -> Orbit {
        let target = (min + max) / 2
        let radius = Swift.max(simd_length(max - min) / 2, 1e-6)
        var orbit = Orbit(target: target, yaw: yaw, pitch: pitch, distance: 1)
        let back = orbit.direction
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        let tanVertical = tan(fieldOfView * .pi / 180 / 2)
        let tanHorizontal = tanVertical * Swift.max(aspect, 0.01)
        var needed: Float = 0
        for corner in 0..<8 {
            let point = SIMD3<Float>(corner & 1 == 0 ? min.x : max.x, corner & 2 == 0 ? min.y : max.y, corner & 4 == 0 ? min.z : max.z) - target
            let toward = simd_dot(point, back)
            needed = Swift.max(needed, toward + abs(simd_dot(point, right)) * margin / tanHorizontal,
                               toward + abs(simd_dot(point, up)) * margin / tanVertical)
        }
        // Never inside the model.
        orbit.distance = Swift.max(needed, radius * 1.05)
        return orbit
    }

    /// Grid spacing for a model of `radius`: 1, 2 or 5 times a power of
    /// ten, about a quarter of the radius.
    static func gridStep(radius: Float) -> Float {
        let raw = Swift.max(radius, 1e-6) / 4
        let power = pow(10, floor(log10(raw)))
        for factor: Float in [5, 2, 1] where factor * power <= raw { return factor * power }
        return power
    }
}

// MARK: - Stage

/// A model on a studio set: placed on the ground, centred, lit by a key,
/// fill and rim light over a soft environment (for PBR materials), with a
/// shadow and a grid under it, and a camera.
final class ModelStage: @unchecked Sendable {
    enum Style { case viewer, thumbnail }

    let scene = SCNScene()
    let model: LoadedModel
    /// Turns for auto-rotate, about the model's centre.
    let turntable = SCNNode()
    private let placement = SCNNode()
    /// Turns Z-up models upright.
    private let orient = SCNNode()
    let cameraNode = SCNNode()
    private let lights = SCNNode()
    private let ground = SCNNode()
    private let grid = SCNNode()
    private let style: Style
    private(set) var zUp: Bool
    /// The placed model's bounds, in scene space (sitting on y = 0).
    private(set) var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) = (.zero, .zero)
    var radius: Float { simd_length(bounds.max - bounds.min) / 2 }
    var size: SIMD3<Float> { bounds.max - bounds.min }
    var gridColor = UIColor(white: 0.5, alpha: 0.18) { didSet { rebuildGrid() } }

    init(model: LoadedModel, style: Style, zUp: Bool? = nil) {
        self.model = model
        self.style = style
        self.zUp = zUp ?? model.format.isZUpByDefault
        orient.addChildNode(model.content)
        placement.addChildNode(orient)
        turntable.addChildNode(placement)
        scene.rootNode.addChildNode(turntable)
        scene.rootNode.addChildNode(ground)
        scene.rootNode.addChildNode(grid)
        scene.rootNode.addChildNode(lights)
        let camera = SCNCamera()
        camera.fieldOfView = CGFloat(ModelFraming.fieldOfView)
        camera.projectionDirection = .vertical
        cameraNode.camera = camera
        cameraNode.name = "Catalog Camera"
        scene.rootNode.addChildNode(cameraNode)
        scene.lightingEnvironment.contents = Self.environment
        scene.lightingEnvironment.intensity = 0.85
        layout()
    }

    func setZUp(_ on: Bool) {
        guard on != zUp else { return }
        zUp = on
        layout()
    }

    var gridVisible: Bool {
        get { !grid.isHidden }
        set { grid.isHidden = !newValue }
    }

    /// Shows the model's triangles as lines.
    func setWireframe(_ on: Bool) {
        model.content.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { $0.fillMode = on ? .lines : .fill }
        }
    }

    /// Places the model: upright, centred over the origin, on the ground.
    private func layout() {
        orient.simdOrientation = zUp ? simd_quatf(angle: -.pi / 2, axis: SIMD3(1, 0, 0)) : simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        placement.simdPosition = .zero
        turntable.simdOrientation = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        let raw = Self.bounds(of: model.content, in: placement)
        let center = (raw.min + raw.max) / 2
        placement.simdPosition = SIMD3(-center.x, -raw.min.y, -center.z)
        bounds = (SIMD3(raw.min.x - center.x, 0, raw.min.z - center.z),
                  SIMD3(raw.max.x - center.x, raw.max.y - raw.min.y, raw.max.z - center.z))
        buildLights()
        buildGround()
        rebuildGrid()
    }

    /// The tight box of every mesh's (local) bounds, carried into `space`.
    static func bounds(of root: SCNNode, in space: SCNNode) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        root.enumerateHierarchy { node, _ in
            guard node.geometry != nil else { return }
            let (a, b) = node.boundingBox
            let lo = SIMD3<Float>(Float(a.x), Float(a.y), Float(a.z)), hi = SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z))
            guard lo.x <= hi.x, lo.y <= hi.y, lo.z <= hi.z else { return }
            for corner in 0..<8 {
                let point = SIMD3<Float>(corner & 1 == 0 ? lo.x : hi.x, corner & 2 == 0 ? lo.y : hi.y, corner & 4 == 0 ? lo.z : hi.z)
                let placed = node.simdConvertPosition(point, to: space)
                guard placed.x.isFinite, placed.y.isFinite, placed.z.isFinite else { continue }
                low = simd_min(low, placed)
                high = simd_max(high, placed)
            }
        }
        guard low.x <= high.x else { return (.zero, .zero) }
        return (low, high)
    }

    private func buildLights() {
        lights.childNodes.forEach { $0.removeFromParentNode() }
        let radius = max(self.radius, 1e-5)
        let target = SIMD3<Float>(0, size.y / 2, 0)
        func directional(_ intensity: CGFloat, color: UIColor, yaw: Float, pitch: Float, shadow: Bool) {
            let light = SCNLight()
            light.type = .directional
            light.intensity = intensity
            light.color = color
            if shadow {
                light.castsShadow = true
                light.shadowMode = .deferred
                light.shadowColor = UIColor(white: 0, alpha: style == .thumbnail ? 0.32 : 0.38)
                light.shadowSampleCount = 16
                light.shadowRadius = 6
                light.shadowMapSize = CGSize(width: 2048, height: 2048)
                light.automaticallyAdjustsShadowProjection = false
                light.orthographicScale = CGFloat(radius * 2.6)
                light.zNear = CGFloat(radius * 0.5)
                light.zFar = CGFloat(radius * 12)
                light.shadowBias = CGFloat(radius * 0.002)
            }
            let node = SCNNode()
            node.light = light
            let direction = SIMD3<Float>(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw))
            node.simdPosition = target + direction * radius * 5
            node.simdLook(at: target)
            lights.addChildNode(node)
        }
        // Key from above front-left, casting the ground shadow; a cooler
        // fill from the right; a rim from behind to separate the outline.
        directional(820, color: UIColor(srgbRed: 1, green: 0.97, blue: 0.92, alpha: 1), yaw: -0.6, pitch: 1.0, shadow: true)
        directional(260, color: UIColor(srgbRed: 0.88, green: 0.92, blue: 1, alpha: 1), yaw: 1.2, pitch: 0.35, shadow: false)
        directional(380, color: .white, yaw: 2.9, pitch: 0.7, shadow: false)
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 90
        let ambientNode = SCNNode()
        ambientNode.light = ambient
        lights.addChildNode(ambientNode)
    }

    /// A shadow catcher: invisible itself, it only darkens where shadows fall.
    private func buildGround() {
        let radius = max(self.radius, 1e-5)
        let plane = SCNPlane(width: CGFloat(radius * 10), height: CGFloat(radius * 10))
        let material = SCNMaterial()
        material.lightingModel = .shadowOnly
        material.writesToDepthBuffer = true
        plane.materials = [material]
        ground.geometry = plane
        ground.castsShadow = false
        ground.simdEulerAngles = SIMD3(-.pi / 2, 0, 0)
        ground.simdPosition = SIMD3(0, -radius * 0.002, 0)
    }

    /// Lines every grid step across the floor, fading out from the middle.
    private func rebuildGrid() {
        grid.geometry = nil
        guard style == .viewer else { return }
        let radius = max(self.radius, 1e-5)
        let step = ModelFraming.gridStep(radius: radius)
        let lines = min(40, Int(ceil(radius * 3 / step)))
        let extent = Float(lines) * step
        var positions: [SIMD3<Float>] = []
        var colors: [SIMD4<Float>] = []
        var indices: [UInt32] = []
        var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0.5, 0.5, 0.5, 0.2)
        gridColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let base = SIMD4<Float>(Float(red), Float(green), Float(blue), Float(alpha))
        let pieces = lines * 2
        func fade(_ point: SIMD2<Float>) -> Float { max(0, 1 - simd_length(point) / extent) }
        for index in -lines...lines {
            let offset = Float(index) * step
            for axis in 0..<2 {
                // Each line in short pieces, so the alpha fades along it.
                for piece in 0...pieces {
                    let along = -extent + 2 * extent * Float(piece) / Float(pieces)
                    let point = axis == 0 ? SIMD2(along, offset) : SIMD2(offset, along)
                    if piece > 0 { indices += [UInt32(positions.count - 1), UInt32(positions.count)] }
                    positions.append(SIMD3(point.x, 0, point.y))
                    let weight = fade(point) * (index == 0 ? 1.6 : 1)
                    colors.append(SIMD4(base.x, base.y, base.z, base.w * weight))
                }
            }
        }
        let vertexSource = SCNGeometrySource(vertices: positions.map { SCNVector3($0.x, $0.y, $0.z) })
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: colors.count, usesFloatComponents: true,
                                            componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0,
                                            dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [vertexSource, colorSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.white
        material.blendMode = .alpha
        material.writesToDepthBuffer = false
        material.isDoubleSided = true
        geometry.materials = [material]
        grid.geometry = geometry
        grid.castsShadow = false
        grid.renderingOrder = -1
        grid.simdPosition = SIMD3(0, -radius * 0.001, 0)
    }

    /// Puts the camera at `orbit`, with clip planes to suit.
    func apply(_ orbit: ModelFraming.Orbit) {
        cameraNode.simdPosition = orbit.position
        cameraNode.simdLook(at: orbit.target, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        let planes = ModelFraming.clipPlanes(distance: orbit.distance, radius: radius)
        cameraNode.camera?.zNear = Double(planes.near)
        cameraNode.camera?.zFar = Double(planes.far)
    }

    func framing(aspect: Float, margin: Float = 1.12) -> ModelFraming.Orbit {
        ModelFraming.frame(min: bounds.min, max: bounds.max, aspect: aspect, margin: margin)
    }

    /// A studio's light for reflections: a bright sky over a darker floor,
    /// with two soft boxes, as an equirectangular image.
    static let environment: CGImage? = {
        let width = 512, height = 256
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(gray: 0.98, alpha: 1), CGColor(gray: 0.78, alpha: 1), CGColor(gray: 0.42, alpha: 1), CGColor(gray: 0.22, alpha: 1)] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.48, 0.52, 1]) {
            // Row 0 (the image's top) is the sky.
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: .zero, options: [])
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        for box in [CGRect(x: 70, y: 170, width: 90, height: 50), CGRect(x: 330, y: 160, width: 70, height: 60)] {
            context.addPath(CGPath(roundedRect: box, cornerWidth: 12, cornerHeight: 12, transform: nil))
            context.fillPath()
        }
        guard let image = context.makeImage() else { return nil }
        // Soften the boxes' edges.
        let blurred = CIImage(cgImage: image).clampedToExtent().applyingGaussianBlur(sigma: 6).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(blurred, from: blurred.extent) ?? image
    }()

    /// A soft radial backdrop, lighter in the middle, behind the model.
    static func backdrop(center: UIColor, edge: UIColor, side: Int = 256) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: [center.cgColor, edge.cgColor] as CFArray, locations: [0, 1]) else { return nil }
        let middle = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) * 0.56)
        context.drawRadialGradient(gradient, startCenter: middle, startRadius: 0, endCenter: middle,
                                   endRadius: CGFloat(side) * 0.8, options: [.drawsAfterEndLocation])
        return context.makeImage()
    }

    /// Shared by offscreen renders (thumbnails).
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
}

// MARK: - Thumbnails

/// A model's picture: the framed model on a soft studio card, rendered
/// offscreen with SceneKit. The thumbnail pipeline's decoder for models;
/// runs off the main thread.
enum ModelThumbnail {
    static func handles(_ url: URL) -> Bool { ModelFile.isThumbnailable(url) }

    static func render(_ url: URL, pixels: Int) -> CGImage? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size <= ModelFile.thumbnailByteLimit, let model = try? ModelLoader.load(url) else { return nil }
        return render(model, pixels: pixels)
    }

    static func render(_ model: LoadedModel, pixels: Int, zUp: Bool? = nil) -> CGImage? {
        guard let device = ModelStage.device else { return nil }
        let side = max(16, pixels)
        let stage = ModelStage(model: model, style: .thumbnail, zUp: zUp)
        stage.apply(stage.framing(aspect: 1, margin: 1.04))
        // A still: first frame of any animation.
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = stage.scene
        renderer.pointOfView = stage.cameraNode
        renderer.autoenablesDefaultLighting = false
        // The card is the scene's background: the shadow-only ground
        // darkens what's behind it, so it needs something there.
        stage.scene.background.contents = ModelStage.backdrop(center: UIColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1),
                                                              edge: UIColor(srgbRed: 0.79, green: 0.80, blue: 0.82, alpha: 1))
        let rendered = renderer.snapshot(atTime: 0, with: CGSize(width: side, height: side), antialiasingMode: .multisampling4X)
        return rendered.cgImage
    }
}
