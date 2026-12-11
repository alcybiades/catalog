import AppKit

/// 3D model fixtures for the tests, written as text (or built in memory)
/// so no binaries are committed: a torus OBJ with a material library and a
/// texture, a cube OBJ, ASCII STL and PLY, and glTF with an embedded buffer
/// and texture (also as GLB).
enum ModelFixtures {
    /// A checkerboard PNG: red and blue squares, with a yellow top-left
    /// square so orientation shows.
    static func checkerPNG(_ url: URL, size: Int = 64) {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let cell = size / 8
        for y in 0..<8 {
            for x in 0..<8 {
                let color = (x + y) % 2 == 0 ? CGColor(srgbRed: 0.86, green: 0.28, blue: 0.2, alpha: 1)
                    : CGColor(srgbRed: 0.18, green: 0.36, blue: 0.82, alpha: 1)
                context.setFillColor(color)
                context.fill(CGRect(x: x * cell, y: y * cell, width: cell, height: cell))
            }
        }
        // CoreGraphics' origin is the bottom left: this is the image's top-left cell.
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.8, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: size - cell, width: cell, height: cell))
        let data = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        try! data.write(to: url)
    }

    /// A torus (ring radius 1, tube 0.38) of `segments` × `sides` quads,
    /// lying in the XZ plane, with texture coordinates and no normals (so
    /// the loader makes them). Its material library colours it with a
    /// checker texture unless `material` is false.
    @discardableResult
    static func torusOBJ(in directory: URL, name: String = "Torus", segments: Int = 48, sides: Int = 20, material: Bool = true) -> URL {
        var lines = ["# Catalog test torus"]
        if material { lines.append("mtllib \(name).mtl") }
        let ring: Double = 1, tube: Double = 0.38
        for i in 0...segments {
            let u = Double(i) / Double(segments) * 2 * .pi
            for j in 0...sides {
                let v = Double(j) / Double(sides) * 2 * .pi
                let x = (ring + tube * cos(v)) * cos(u), z = (ring + tube * cos(v)) * sin(u), y = tube * sin(v)
                lines.append(String(format: "v %.5f %.5f %.5f", x, y, z))
                lines.append(String(format: "vt %.5f %.5f", Double(i) / Double(segments) * 4, Double(j) / Double(sides)))
            }
        }
        if material { lines.append("usemtl Checker") }
        for i in 0..<segments {
            for j in 0..<sides {
                let a = i * (sides + 1) + j + 1, b = (i + 1) * (sides + 1) + j + 1
                lines.append("f \(a)/\(a) \(a + 1)/\(a + 1) \(b + 1)/\(b + 1) \(b)/\(b)")
            }
        }
        let url = directory.appendingPathComponent("\(name).obj")
        try! lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        if material {
            checkerPNG(directory.appendingPathComponent("\(name)-checker.png"))
            try! "newmtl Checker\nKa 0 0 0\nKd 1 1 1\nKs 0.2 0.2 0.2\nNs 40\nmap_Kd \(name)-checker.png\n"
                .write(to: directory.appendingPathComponent("\(name).mtl"), atomically: true, encoding: .utf8)
        }
        return url
    }

    /// A 2 × 2 × 2 cube (8 vertices, 12 triangles) with a coloured material.
    @discardableResult
    static func cubeOBJ(in directory: URL, name: String = "Cube") -> URL {
        let obj = """
        mtllib \(name).mtl
        o Cube
        v -1 -1 -1
        v 1 -1 -1
        v 1 1 -1
        v -1 1 -1
        v -1 -1 1
        v 1 -1 1
        v 1 1 1
        v -1 1 1
        usemtl Orange
        f 1 4 3 2
        f 5 6 7 8
        f 1 2 6 5
        f 2 3 7 6
        f 3 4 8 7
        f 5 8 4 1
        """
        let url = directory.appendingPathComponent("\(name).obj")
        try! obj.write(to: url, atomically: true, encoding: .utf8)
        try! "newmtl Orange\nKd 0.9 0.45 0.1\n".write(to: directory.appendingPathComponent("\(name).mtl"), atomically: true, encoding: .utf8)
        return url
    }

    /// An ASCII STL wedge, Z-up: a 2 × 1 base on the XY plane rising 3
    /// along Z (8 triangles).
    @discardableResult
    static func wedgeSTL(in directory: URL, name: String = "Wedge") -> URL {
        let p: [[Double]] = [[0, 0, 0], [2, 0, 0], [2, 1, 0], [0, 1, 0], [0, 0, 3], [0, 1, 3]]
        let faces = [[0, 2, 1], [0, 3, 2], [0, 1, 4], [3, 5, 2], [1, 2, 5], [1, 5, 4], [0, 4, 5], [0, 5, 3]]
        var text = "solid \(name)\n"
        for face in faces {
            let a = p[face[0]], b = p[face[1]], c = p[face[2]]
            let u = [b[0] - a[0], b[1] - a[1], b[2] - a[2]], v = [c[0] - a[0], c[1] - a[1], c[2] - a[2]]
            var n = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]]
            let length = max(1e-9, (n[0] * n[0] + n[1] * n[1] + n[2] * n[2]).squareRoot())
            n = n.map { $0 / length }
            text += "  facet normal \(n[0]) \(n[1]) \(n[2])\n    outer loop\n"
            for vertex in [a, b, c] { text += "      vertex \(vertex[0]) \(vertex[1]) \(vertex[2])\n" }
            text += "    endloop\n  endfacet\n"
        }
        text += "endsolid \(name)\n"
        let url = directory.appendingPathComponent("\(name).stl")
        try! text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// An ASCII PLY tetrahedron (4 vertices, 4 triangles), with vertex
    /// colours when `colored`.
    @discardableResult
    static func tetraPLY(in directory: URL, name: String = "Tetra", colored: Bool = false) -> URL {
        var header = "ply\nformat ascii 1.0\nelement vertex 4\nproperty float x\nproperty float y\nproperty float z\n"
        if colored { header += "property uchar red\nproperty uchar green\nproperty uchar blue\n" }
        header += "element face 4\nproperty list uchar int vertex_indices\nend_header\n"
        let vertices = ["0 0 0", "1 0 0", "0.5 0 0.866", "0.5 0.816 0.289"]
        let colors = ["255 0 0", "0 255 0", "0 0 255", "255 255 255"]
        var body = ""
        for (index, vertex) in vertices.enumerated() { body += vertex + (colored ? " " + colors[index] : "") + "\n" }
        body += "3 0 1 2\n3 0 3 1\n3 1 3 2\n3 2 3 0\n"
        let url = directory.appendingPathComponent("\(name).ply")
        try! (header + body).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// A glTF pyramid: a 2 × 2 base, 1.5 tall, under a parent node moved
    /// up by 1 (5 vertices, 6 triangles, indexed, no normals), with a PBR
    /// material and the checker as its base colour texture. Everything is
    /// embedded as data URIs; `glb` writes the binary container instead.
    @discardableResult
    static func pyramidGLTF(in directory: URL, name: String = "Pyramid", glb: Bool = false) -> URL {
        let positions: [Float] = [-1, 0, -1, 1, 0, -1, 1, 0, 1, -1, 0, 1, 0, 1.5, 0]
        let uvs: [Float] = [0, 0, 1, 0, 1, 1, 0, 1, 0.5, 0.5]
        let indices: [UInt16] = [0, 1, 2, 0, 2, 3, 0, 4, 1, 1, 4, 2, 2, 4, 3, 3, 4, 0]
        var buffer = Data()
        positions.withUnsafeBufferPointer { buffer.append(Data(buffer: $0)) }
        uvs.withUnsafeBufferPointer { buffer.append(Data(buffer: $0)) }
        indices.withUnsafeBufferPointer { buffer.append(Data(buffer: $0)) }
        while buffer.count % 4 != 0 { buffer.append(0) }
        let png = directory.appendingPathComponent("\(name)-texture.png")
        checkerPNG(png)
        let pngData = try! Data(contentsOf: png)
        try? FileManager.default.removeItem(at: png)
        let indexOffset = (positions.count + uvs.count) * 4
        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Catalog tests"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["name": "Lift", "translation": [0, 1, 0], "children": [1]], ["name": "Pyramid", "mesh": 0]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0, "TEXCOORD_0": 1], "indices": 2, "material": 0]]]],
            "materials": [["name": "Checker", "pbrMetallicRoughness": [
                "baseColorFactor": [1, 1, 1, 1], "baseColorTexture": ["index": 0], "metallicFactor": 0, "roughnessFactor": 0.6]]],
            "textures": [["source": 0, "sampler": 0]],
            "samplers": [["wrapS": 10497, "wrapT": 10497]],
            "accessors": [
                ["bufferView": 0, "componentType": 5126, "count": 5, "type": "VEC3", "min": [-1, 0, -1], "max": [1, 1.5, 1]],
                ["bufferView": 1, "componentType": 5126, "count": 5, "type": "VEC2"],
                ["bufferView": 2, "componentType": 5123, "count": indices.count, "type": "SCALAR"],
            ],
            "bufferViews": [
                ["buffer": 0, "byteOffset": 0, "byteLength": positions.count * 4],
                ["buffer": 0, "byteOffset": positions.count * 4, "byteLength": uvs.count * 4],
                ["buffer": 0, "byteOffset": indexOffset, "byteLength": indices.count * 2],
            ],
        ]
        if glb {
            // The image goes in the binary chunk too, after the geometry.
            let imageOffset = buffer.count
            buffer.append(pngData)
            while buffer.count % 4 != 0 { buffer.append(0) }
            var views = json["bufferViews"] as! [[String: Any]]
            views.append(["buffer": 0, "byteOffset": imageOffset, "byteLength": pngData.count])
            json["bufferViews"] = views
            json["images"] = [["bufferView": 3, "mimeType": "image/png"]]
            json["buffers"] = [["byteLength": buffer.count]]
            var jsonData = try! JSONSerialization.data(withJSONObject: json)
            while jsonData.count % 4 != 0 { jsonData.append(0x20) }
            var file = Data()
            func u32(_ value: Int) { var v = UInt32(value).littleEndian; file.append(Data(bytes: &v, count: 4)) }
            file.append(Data("glTF".utf8)); u32(2); u32(12 + 8 + jsonData.count + 8 + buffer.count)
            u32(jsonData.count); u32(0x4E4F_534A); file.append(jsonData)
            u32(buffer.count); u32(0x004E_4942); file.append(buffer)
            let url = directory.appendingPathComponent("\(name).glb")
            try! file.write(to: url)
            return url
        }
        json["images"] = [["uri": "data:image/png;base64," + pngData.base64EncodedString()]]
        json["buffers"] = [["byteLength": buffer.count, "uri": "data:application/octet-stream;base64," + buffer.base64EncodedString()]]
        let url = directory.appendingPathComponent("\(name).gltf")
        try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted]).write(to: url)
        return url
    }
}
