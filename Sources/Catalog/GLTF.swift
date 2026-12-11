import AppKit
import ImageIO
import SceneKit

/// A compact glTF 2.0 reader (.gltf with external or embedded buffers, and
/// .glb) for what most files use: the node hierarchy, triangle meshes
/// (indexed or not, strips and fans too), and metallic-roughness PBR
/// materials with base colour, metallic-roughness, normal, occlusion and
/// emissive textures. Skins, morph targets, animations, cameras and Draco
/// compression aren't read; meshes show in their rest pose.
enum GLTFLoader {
    struct Loaded {
        let scene: SCNScene
        let dependencies: [URL]
        /// No mesh had a material of its own.
        let usesClay: Bool
    }

    /// Extensions a file may require that don't change the geometry.
    private static let understood: Set<String> = [
        "KHR_mesh_quantization", "KHR_materials_emissive_strength", "KHR_materials_unlit",
        "KHR_texture_transform", "KHR_materials_ior", "KHR_materials_specular",
    ]

    static func load(_ url: URL) throws -> Loaded {
        let name = url.lastPathComponent
        func damaged(_ why: String) -> ModelError { .unreadable("“\(name)” can’t be opened: \(why).") }
        guard let file = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw damaged("it can’t be read") }
        var jsonData = file
        var binary: Data?
        if file.count >= 12, file.prefix(4) == Data("glTF".utf8) {
            // GLB: a 12-byte header, then chunks of (length, type, bytes).
            var offset = 12
            jsonData = Data()
            while offset + 8 <= file.count {
                let length = Int(file.readUInt32(at: offset)), type = file.readUInt32(at: offset + 4)
                let start = offset + 8
                guard start + length <= file.count else { throw damaged("a chunk runs past the end of the file") }
                let chunk = file.subdata(in: (file.startIndex + start)..<(file.startIndex + start + length))
                if type == 0x4E4F_534A { jsonData = chunk } else if type == 0x004E_4942 { binary = chunk }
                offset = start + ((length + 3) & ~3)
            }
        }
        guard let json = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            throw damaged("it isn’t valid glTF")
        }
        let asset = json["asset"] as? [String: Any]
        if let version = asset?["version"] as? String, !version.hasPrefix("2") {
            throw ModelError.unsupported("“\(name)” is glTF \(version); Catalog reads glTF 2.")
        }
        let required = (json["extensionsRequired"] as? [String] ?? []).filter { !understood.contains($0) }
        if let first = required.first {
            throw ModelError.unsupported("“\(name)” needs the glTF extension \(first), which Catalog can’t read.")
        }
        let document = GLTFDocument(json: json, directory: url.deletingLastPathComponent(), binary: binary)
        let root = SCNNode()
        let sceneIndex = json["scene"] as? Int ?? 0
        let scenes = json["scenes"] as? [[String: Any]] ?? []
        var roots = (scenes.indices.contains(sceneIndex) ? scenes[sceneIndex]["nodes"] as? [Int] : nil) ?? []
        if scenes.isEmpty {
            // No scene: show every node that isn't another's child.
            let nodes = json["nodes"] as? [[String: Any]] ?? []
            let children = Set(nodes.flatMap { $0["children"] as? [Int] ?? [] })
            roots = nodes.indices.filter { !children.contains($0) }
        }
        for index in roots {
            if let node = try document.node(index, depth: 0) { root.addChildNode(node) }
        }
        let scene = SCNScene()
        scene.rootNode.addChildNode(root)
        return Loaded(scene: scene, dependencies: document.externalFiles, usesClay: !document.anyMaterial)
    }

    /// The parsed file, with buffers, images and materials read once each.
    private final class GLTFDocument {
        let json: [String: Any]
        let directory: URL
        let binary: Data?
        var externalFiles: [URL] = []
        var anyMaterial = false
        private var buffers: [Int: Data] = [:]
        private var images: [String: CGImage] = [:]
        private var materials: [Int: SCNMaterial] = [:]
        private lazy var clay = ModelLoader.clayMaterial()

        init(json: [String: Any], directory: URL, binary: Data?) {
            self.json = json
            self.directory = directory
            self.binary = binary
        }

        private func array(_ key: String) -> [[String: Any]] { json[key] as? [[String: Any]] ?? [] }

        private func failure(_ why: String) -> ModelError { .unreadable("This glTF file can’t be opened: \(why).") }

        // MARK: Data

        private func uriData(_ uri: String) throws -> Data {
            if uri.hasPrefix("data:") {
                guard let comma = uri.firstIndex(of: ","), uri[..<comma].hasSuffix(";base64"),
                      let data = Data(base64Encoded: String(uri[uri.index(after: comma)...])) else { throw failure("an embedded buffer is malformed") }
                return data
            }
            let path = uri.removingPercentEncoding ?? uri
            let file = directory.appendingPathComponent(path).standardizedFileURL
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                throw failure("“\(path)” is missing")
            }
            if !externalFiles.contains(file) { externalFiles.append(file) }
            return data
        }

        private func buffer(_ index: Int) throws -> Data {
            if let cached = buffers[index] { return cached }
            let all = array("buffers")
            guard all.indices.contains(index) else { throw failure("a buffer is missing") }
            let data: Data
            if let uri = all[index]["uri"] as? String { data = try uriData(uri) } else {
                guard let binary else { throw failure("its binary chunk is missing") }
                data = binary
            }
            buffers[index] = data
            return data
        }

        /// A buffer view's bytes and stride (0: tightly packed).
        private func bufferView(_ index: Int) throws -> (data: Data, stride: Int) {
            let views = array("bufferViews")
            guard views.indices.contains(index), let bufferIndex = views[index]["buffer"] as? Int else { throw failure("a buffer view is missing") }
            let data = try buffer(bufferIndex)
            let offset = views[index]["byteOffset"] as? Int ?? 0
            let length = views[index]["byteLength"] as? Int ?? 0
            guard offset >= 0, length >= 0, offset + length <= data.count else { throw failure("a buffer view runs past its buffer") }
            let start = data.startIndex + offset
            return (data.subdata(in: start..<(start + length)), views[index]["byteStride"] as? Int ?? 0)
        }

        private static func components(_ type: String) -> Int {
            switch type {
            case "SCALAR": 1
            case "VEC2": 2
            case "VEC3": 3
            case "VEC4", "MAT2": 4
            case "MAT3": 9
            case "MAT4": 16
            default: 0
            }
        }

        /// An accessor's values as floats (normalised integers scaled to
        /// 0…1 or −1…1), `components` to an element.
        func floats(_ index: Int) throws -> (values: [Float], components: Int) {
            let accessors = array("accessors")
            guard accessors.indices.contains(index) else { throw failure("an accessor is missing") }
            let accessor = accessors[index]
            let count = accessor["count"] as? Int ?? 0
            let components = Self.components(accessor["type"] as? String ?? "")
            let componentType = accessor["componentType"] as? Int ?? 5126
            let normalized = accessor["normalized"] as? Bool ?? false
            guard components > 0, count >= 0 else { throw failure("an accessor has an unknown type") }
            var values = [Float](repeating: 0, count: count * components)
            // No buffer view (sparse only): zeros.
            guard let viewIndex = accessor["bufferView"] as? Int else { return (values, components) }
            let (data, viewStride) = try bufferView(viewIndex)
            let size: Int
            switch componentType {
            case 5120, 5121: size = 1
            case 5122, 5123: size = 2
            case 5125, 5126: size = 4
            default: throw failure("an accessor has an unknown component type")
            }
            let offset = accessor["byteOffset"] as? Int ?? 0
            let stride = viewStride > 0 ? viewStride : size * components
            guard count == 0 || offset + stride * (count - 1) + size * components <= data.count else {
                throw failure("an accessor runs past its buffer view")
            }
            data.withUnsafeBytes { raw in
                for element in 0..<count {
                    for component in 0..<components {
                        let at = offset + element * stride + component * size
                        let value: Float
                        switch componentType {
                        case 5120:
                            let v = Float(raw.load(fromByteOffset: at, as: Int8.self))
                            value = normalized ? max(v / 127, -1) : v
                        case 5121:
                            let v = Float(raw.load(fromByteOffset: at, as: UInt8.self))
                            value = normalized ? v / 255 : v
                        case 5122:
                            let v = Float(raw.loadUnaligned(fromByteOffset: at, as: Int16.self))
                            value = normalized ? max(v / 32767, -1) : v
                        case 5123:
                            let v = Float(raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))
                            value = normalized ? v / 65535 : v
                        case 5125: value = Float(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                        default: value = raw.loadUnaligned(fromByteOffset: at, as: Float.self)
                        }
                        values[element * components + component] = value
                    }
                }
            }
            return (values, components)
        }

        func indices(_ index: Int) throws -> [UInt32] {
            let accessors = array("accessors")
            guard accessors.indices.contains(index) else { throw failure("an index accessor is missing") }
            let accessor = accessors[index]
            let count = accessor["count"] as? Int ?? 0
            guard let viewIndex = accessor["bufferView"] as? Int else { return [UInt32](repeating: 0, count: count) }
            let (data, viewStride) = try bufferView(viewIndex)
            let componentType = accessor["componentType"] as? Int ?? 5125
            let size = componentType == 5121 ? 1 : componentType == 5123 ? 2 : 4
            let offset = accessor["byteOffset"] as? Int ?? 0
            let stride = viewStride > 0 ? viewStride : size
            guard count == 0 || offset + stride * (count - 1) + size <= data.count else { throw failure("indices run past their buffer view") }
            var result = [UInt32](repeating: 0, count: count)
            data.withUnsafeBytes { raw in
                for element in 0..<count {
                    let at = offset + element * stride
                    switch size {
                    case 1: result[element] = UInt32(raw.load(fromByteOffset: at, as: UInt8.self))
                    case 2: result[element] = UInt32(raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))
                    default: result[element] = raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)
                    }
                }
            }
            return result
        }

        // MARK: Nodes

        func node(_ index: Int, depth: Int) throws -> SCNNode? {
            let nodes = array("nodes")
            guard nodes.indices.contains(index), depth < 64 else { return nil }
            let description = nodes[index]
            let node = SCNNode()
            node.name = description["name"] as? String
            if let matrix = description["matrix"] as? [NSNumber], matrix.count == 16 {
                let m = matrix.map(\.floatValue)
                node.simdTransform = simd_float4x4(SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                                                   SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15]))
            } else {
                if let t = description["translation"] as? [NSNumber], t.count == 3 {
                    node.simdPosition = SIMD3(t[0].floatValue, t[1].floatValue, t[2].floatValue)
                }
                if let r = description["rotation"] as? [NSNumber], r.count == 4 {
                    node.simdOrientation = simd_quatf(ix: r[0].floatValue, iy: r[1].floatValue, iz: r[2].floatValue, r: r[3].floatValue)
                }
                if let s = description["scale"] as? [NSNumber], s.count == 3 {
                    node.simdScale = SIMD3(s[0].floatValue, s[1].floatValue, s[2].floatValue)
                }
            }
            if let meshIndex = description["mesh"] as? Int {
                for geometry in try mesh(meshIndex) { node.addChildNode(SCNNode(geometry: geometry)) }
            }
            for child in description["children"] as? [Int] ?? [] {
                if let childNode = try self.node(child, depth: depth + 1) { node.addChildNode(childNode) }
            }
            return node
        }

        // MARK: Meshes

        private var meshes: [Int: [SCNGeometry]] = [:]

        private func mesh(_ index: Int) throws -> [SCNGeometry] {
            if let cached = meshes[index] { return cached.map { $0.copy() as! SCNGeometry } }
            let all = array("meshes")
            guard all.indices.contains(index) else { throw failure("a mesh is missing") }
            var geometries: [SCNGeometry] = []
            for primitive in all[index]["primitives"] as? [[String: Any]] ?? [] {
                if let geometry = try self.primitive(primitive) { geometries.append(geometry) }
            }
            meshes[index] = geometries
            return geometries
        }

        private func primitive(_ primitive: [String: Any]) throws -> SCNGeometry? {
            guard let attributes = primitive["attributes"] as? [String: Int], let positionIndex = attributes["POSITION"] else { return nil }
            if (primitive["extensions"] as? [String: Any])?["KHR_draco_mesh_compression"] != nil {
                throw ModelError.unsupported("This glTF file’s meshes are Draco-compressed, which Catalog can’t read.")
            }
            let positions = try floats(positionIndex)
            guard positions.components == 3 else { throw failure("positions aren’t 3D") }
            let vertexCount = positions.values.count / 3
            guard vertexCount > 0 else { return nil }
            var normals = try attributes["NORMAL"].map(floats)
            var texcoords = try attributes["TEXCOORD_0"].map(floats)
            var colors = try attributes["COLOR_0"].map(floats)
            if normals?.components != 3 || normals?.values.count != vertexCount * 3 { normals = nil }
            if texcoords?.components != 2 || texcoords?.values.count != vertexCount * 2 { texcoords = nil }
            if let c = colors, c.components < 3 || c.values.count != vertexCount * c.components { colors = nil }
            var indices = try (primitive["indices"] as? Int).map(self.indices) ?? (0..<UInt32(vertexCount)).map { $0 }
            indices = indices.filter { Int($0) < vertexCount }
            let mode = primitive["mode"] as? Int ?? 4
            let type: SCNGeometryPrimitiveType
            switch mode {
            case 0: type = .point
            case 1: type = .line
            case 2, 3:
                // Line loop or strip, as separate segments.
                var segments: [UInt32] = []
                if indices.count > 1 { for i in 1..<indices.count { segments += [indices[i - 1], indices[i]] } }
                if mode == 2, indices.count > 2 { segments += [indices[indices.count - 1], indices[0]] }
                indices = segments
                type = .line
            case 5:
                // Strip: alternate the winding of every other triangle.
                var triangles: [UInt32] = []
                if indices.count > 2 {
                    for i in 2..<indices.count {
                        triangles += i % 2 == 0 ? [indices[i - 2], indices[i - 1], indices[i]] : [indices[i - 1], indices[i - 2], indices[i]]
                    }
                }
                indices = triangles
                type = .triangles
            case 6:
                var triangles: [UInt32] = []
                if indices.count > 2 { for i in 2..<indices.count { triangles += [indices[0], indices[i - 1], indices[i]] } }
                indices = triangles
                type = .triangles
            default: type = .triangles
            }
            if type == .triangles { indices = Array(indices.prefix(indices.count - indices.count % 3)) }
            guard !indices.isEmpty else { return nil }

            var positionValues = positions.values
            var normalValues = normals?.values
            var texcoordValues = texcoords?.values
            var colorValues = colors?.values
            let colorComponents = colors?.components ?? 4
            if type == .triangles, normalValues == nil {
                // The spec asks for flat normals when a mesh has none: give
                // each triangle its own corners.
                var flatPositions: [Float] = [], flatNormals: [Float] = []
                var flatTexcoords: [Float]? = texcoordValues == nil ? nil : []
                var flatColors: [Float]? = colorValues == nil ? nil : []
                flatPositions.reserveCapacity(indices.count * 3)
                flatNormals.reserveCapacity(indices.count * 3)
                func position(_ i: UInt32) -> SIMD3<Float> {
                    let at = Int(i) * 3
                    return SIMD3(positionValues[at], positionValues[at + 1], positionValues[at + 2])
                }
                for triangle in stride(from: 0, to: indices.count, by: 3) {
                    let corners = [indices[triangle], indices[triangle + 1], indices[triangle + 2]]
                    let a = position(corners[0]), b = position(corners[1]), c = position(corners[2])
                    var normal = simd_cross(b - a, c - a)
                    let length = simd_length(normal)
                    normal = length > 0 ? normal / length : SIMD3(0, 1, 0)
                    for corner in corners {
                        let p = position(corner)
                        flatPositions += [p.x, p.y, p.z]
                        flatNormals += [normal.x, normal.y, normal.z]
                        if let t = texcoordValues { flatTexcoords? += [t[Int(corner) * 2], t[Int(corner) * 2 + 1]] }
                        if let c = colorValues {
                            let at = Int(corner) * colorComponents
                            flatColors? += Array(c[at..<(at + colorComponents)])
                        }
                    }
                }
                positionValues = flatPositions
                normalValues = flatNormals
                texcoordValues = flatTexcoords
                colorValues = flatColors
                indices = (0..<UInt32(flatPositions.count / 3)).map { $0 }
            }
            let count = positionValues.count / 3
            var sources = [Self.source(positionValues, semantic: .vertex, components: 3, count: count)]
            if let normalValues { sources.append(Self.source(normalValues, semantic: .normal, components: 3, count: count)) }
            if let texcoordValues { sources.append(Self.source(texcoordValues, semantic: .texcoord, components: 2, count: count)) }
            if let colorValues { sources.append(Self.source(colorValues, semantic: .color, components: colorComponents, count: count)) }
            let element = SCNGeometryElement(indices: indices, primitiveType: type)
            if type == .point { element.pointSize = 2; element.minimumPointScreenSpaceRadius = 1; element.maximumPointScreenSpaceRadius = 4 }
            let geometry = SCNGeometry(sources: sources, elements: [element])
            if let materialIndex = primitive["material"] as? Int {
                geometry.materials = [try material(materialIndex)]
                anyMaterial = true
            } else if colorValues != nil {
                let material = ModelLoader.clayMaterial()
                material.diffuse.contents = NSColor.white
                geometry.materials = [material]
                anyMaterial = true
            } else {
                geometry.materials = [clay]
            }
            return geometry
        }

        private static func source(_ values: [Float], semantic: SCNGeometrySource.Semantic, components: Int, count: Int) -> SCNGeometrySource {
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            return SCNGeometrySource(data: data, semantic: semantic, vectorCount: count, usesFloatComponents: true,
                                     componentsPerVector: components, bytesPerComponent: 4, dataOffset: 0,
                                     dataStride: components * 4)
        }

        // MARK: Materials

        private func material(_ index: Int) throws -> SCNMaterial {
            if let cached = materials[index] { return cached }
            let all = array("materials")
            guard all.indices.contains(index) else { throw failure("a material is missing") }
            let description = all[index]
            let material = SCNMaterial()
            material.name = description["name"] as? String
            let extensions = description["extensions"] as? [String: Any] ?? [:]
            material.lightingModel = extensions["KHR_materials_unlit"] != nil ? .constant : .physicallyBased
            let pbr = description["pbrMetallicRoughness"] as? [String: Any] ?? [:]
            let factor = (pbr["baseColorFactor"] as? [NSNumber])?.map(\.doubleValue) ?? [1, 1, 1, 1]
            let baseColor = NSColor(srgbRed: factor[0], green: factor[1], blue: factor[2], alpha: factor.count > 3 ? factor[3] : 1)
            if let texture = pbr["baseColorTexture"] as? [String: Any], let image = try self.texture(texture, color: true) {
                material.diffuse.contents = image
                apply(texture, to: material.diffuse)
                if factor.prefix(3).contains(where: { $0 < 0.999 }) || (factor.count > 3 && factor[3] < 0.999) {
                    material.multiply.contents = baseColor
                }
            } else {
                material.diffuse.contents = baseColor
            }
            material.metalness.contents = NSNumber(value: (pbr["metallicFactor"] as? NSNumber)?.doubleValue ?? 1)
            material.roughness.contents = NSNumber(value: (pbr["roughnessFactor"] as? NSNumber)?.doubleValue ?? 1)
            if let texture = pbr["metallicRoughnessTexture"] as? [String: Any], let image = try self.texture(texture, color: false) {
                // Roughness in green, metalness in blue; the factors scale them.
                material.metalness.contents = image
                material.metalness.textureComponents = .blue
                material.metalness.intensity = CGFloat((pbr["metallicFactor"] as? NSNumber)?.doubleValue ?? 1)
                material.roughness.contents = image
                material.roughness.textureComponents = .green
                material.roughness.intensity = CGFloat((pbr["roughnessFactor"] as? NSNumber)?.doubleValue ?? 1)
                apply(texture, to: material.metalness)
                apply(texture, to: material.roughness)
            }
            if let texture = description["normalTexture"] as? [String: Any], let image = try self.texture(texture, color: false) {
                material.normal.contents = image
                material.normal.intensity = CGFloat((texture["scale"] as? NSNumber)?.doubleValue ?? 1)
                apply(texture, to: material.normal)
            }
            if let texture = description["occlusionTexture"] as? [String: Any], let image = try self.texture(texture, color: false) {
                material.ambientOcclusion.contents = image
                material.ambientOcclusion.textureComponents = .red
                material.ambientOcclusion.intensity = CGFloat((texture["strength"] as? NSNumber)?.doubleValue ?? 1)
                apply(texture, to: material.ambientOcclusion)
            }
            let emissive = (description["emissiveFactor"] as? [NSNumber])?.map(\.doubleValue) ?? [0, 0, 0]
            let strength = ((extensions["KHR_materials_emissive_strength"] as? [String: Any])?["emissiveStrength"] as? NSNumber)?.doubleValue ?? 1
            if let texture = description["emissiveTexture"] as? [String: Any], let image = try self.texture(texture, color: true) {
                material.emission.contents = image
                material.emission.intensity = CGFloat(max(emissive.max() ?? 1, 0) * strength)
                apply(texture, to: material.emission)
            } else if emissive.count == 3, emissive.contains(where: { $0 > 0 }) {
                material.emission.contents = NSColor(srgbRed: emissive[0], green: emissive[1], blue: emissive[2], alpha: 1)
                material.emission.intensity = CGFloat(strength)
            }
            material.isDoubleSided = description["doubleSided"] as? Bool ?? false
            switch description["alphaMode"] as? String {
            case "BLEND":
                material.blendMode = .alpha
                material.transparencyMode = .aOne
                material.writesToDepthBuffer = false
            case "MASK":
                let cutoff = (description["alphaCutoff"] as? NSNumber)?.doubleValue ?? 0.5
                material.shaderModifiers = [.fragment: "if (_output.color.a < \(cutoff)) { discard_fragment(); }"]
            default:
                break
            }
            materials[index] = material
            return material
        }

        /// Texture sampling: wrap modes and mipmaps.
        private func apply(_ reference: [String: Any], to property: SCNMaterialProperty) {
            property.mipFilter = .linear
            property.mappingChannel = 0
            let textures = array("textures")
            guard let index = reference["index"] as? Int, textures.indices.contains(index),
                  let samplerIndex = textures[index]["sampler"] as? Int else { return }
            let samplers = array("samplers")
            guard samplers.indices.contains(samplerIndex) else { return }
            func wrap(_ value: Int?) -> SCNWrapMode {
                switch value {
                case 33071: .clamp
                case 33648: .mirror
                default: .repeat
                }
            }
            property.wrapS = wrap(samplers[samplerIndex]["wrapS"] as? Int)
            property.wrapT = wrap(samplers[samplerIndex]["wrapT"] as? Int)
            if samplers[samplerIndex]["magFilter"] as? Int == 9728 { property.magnificationFilter = .nearest }
        }

        /// A texture's image; data textures (normals, metal-roughness,
        /// occlusion) are tagged linear so they aren't colour-converted.
        private func texture(_ reference: [String: Any], color: Bool) throws -> CGImage? {
            let textures = array("textures"), images = array("images")
            guard let index = reference["index"] as? Int, textures.indices.contains(index),
                  let imageIndex = textures[index]["source"] as? Int, images.indices.contains(imageIndex) else { return nil }
            let key = "\(imageIndex)-\(color)"
            if let cached = self.images[key] { return cached }
            let description = images[imageIndex]
            let data: Data
            if let uri = description["uri"] as? String {
                // A missing texture leaves the material untextured.
                guard let loaded = try? uriData(uri) else { return nil }
                data = loaded
            } else if let view = description["bufferView"] as? Int {
                data = try bufferView(view).data
            } else {
                return nil
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  var image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            if !color {
                let linear = CGColorSpace(name: image.colorSpace?.model == .monochrome ? CGColorSpace.linearGray : CGColorSpace.linearSRGB)
                if let linear, let tagged = image.copy(colorSpace: linear) { image = tagged }
            }
            self.images[key] = image
            return image
        }
    }
}

private extension Data {
    func readUInt32(at offset: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }
}
