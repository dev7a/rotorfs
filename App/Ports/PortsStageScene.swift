//
//  PortsStageScene.swift
//
//  The Ports page's RealityKit scene: this Mac in the middle, every other
//  Mac RotorFS knows placed around it, a tube per cable between the two
//  receptacles it is plugged into, a dotted line on the floor to a Mac the
//  network reaches, a grid on the floor they stand on, and the orbit
//  camera, which glides to a Mac opened and back. Built on RDMALink's
//  chassis builder (StageSceneBuilder), which draws one Mac; this file
//  places several and joins them.
//
//  Everything here is in centimetres until it reaches an entity, as the
//  catalogue is.
//

import AppKit
import Foundation
import Metal
import Observation
import RealityKit
import simd

/// Where things on the stage are on screen, for the SwiftUI drawn over it.
@MainActor
@Observable
final class PortsStageProjection {
    /// Each receptacle's centre, in the stage view's coordinates.
    var receptacles: [PortsStagePort.ID: CGPoint] = [:]
    /// Where each Mac's name goes.
    var macs: [PortsStageMac.ID: Anchor] = [:]

    struct Anchor: Equatable {
        /// The top of the Mac as it is seen, or, for a Mac with another
        /// standing on it, the middle of its left edge.
        var point: CGPoint
        var isBeside: Bool
        /// How far the Mac is from the camera: of two names in one place,
        /// the nearer Mac's is the one drawn.
        var distance: Float
    }
}

@MainActor
final class PortsStageScene {
    static let verticalFieldOfView = 2 * atan(12.0 / 35.0)

    let projection = PortsStageProjection()
    let camera = PerspectiveCamera()
    weak var surface: PortsStageSurfaceView?
    /// What the installed graph was built for, and where its Macs stand.
    var installedShape: [String]?
    var installedLayout: [String]?
    var viewport = CGSize(width: 640, height: 548)
    var appearance = StageAppearance() {
        didSet { if appearance != oldValue { surface?.setNeedsFrames() } }
    }
    /// How much of the stage's width a docked panel covers, from its
    /// leading edge, with the margins round it: a Mac opened is centred in
    /// what is left.
    var panelReserve = 0.0
    /// How much of the stage's width the sidebar floating over it covers,
    /// from its trailing edge, with the margins round it: the stage is
    /// framed in what is left.
    var trailingReserve = 0.0

    // MARK: Graph

    private struct PlacedMac {
        var id: PortsStageMac.ID
        var body: Entity
        /// The middle of the chassis's underside.
        var centre: SIMD3<Double>
        var across: Double
        var height: Double
        /// The corners of its top, in the body's own space and in metres:
        /// what its name has to stand clear of.
        var crown: [SIMD3<Float>]
        /// Another Mac stands on it, so its name goes beside it.
        var isCovered: Bool
        var isHome: Bool
        /// How it is turned about the vertical.
        var yaw: Double
        /// The face its cables are on, turned towards this Mac: what the
        /// camera looks at when it is opened. Nil for this Mac's rack.
        var facing: PortFace?
    }

    private final class Cable {
        let id: String
        /// The Macs whose traffic the cable's brightness shows.
        let farMacs: [PortsStageMac.ID]
        /// This Mac's Ethernet cable, which is no cable of the topology's
        /// and is drawn only while it carries.
        let isEthernet: Bool
        let lit: ModelEntity
        let unlit: Entity
        /// The cable as dashes, for a Mac that is not paired and for a
        /// connection on its way back.
        let dashed: ModelEntity?
        /// The style `dashed` is coloured for.
        var dashedStyle: PortsStageCable.Style?
        /// The traffic step `lit` is coloured for.
        var step = 0

        init(
            id: String, farMacs: [PortsStageMac.ID], isEthernet: Bool = false,
            lit: ModelEntity, unlit: Entity, dashed: ModelEntity? = nil
        ) {
            self.id = id
            self.farMacs = farMacs
            self.isEthernet = isEthernet
            self.lit = lit
            self.unlit = unlit
            self.dashed = dashed
        }
    }

    private var root: Entity?
    private var macs: [PlacedMac] = []
    private var nodes: [PortsStagePort.ID: StageReceptacleNode] = [:]
    private var cables: [Cable] = []
    /// Which Macs are drawn faint now, as `apply` last set them.
    private var faint: [PortsStageMac.ID: Bool] = [:]
    /// The lights, which turn about the stage with the camera.
    private var lightRig: Entity?

    // MARK: Camera rig

    /// How far off the cables' side the camera rests, so the scene reads as
    /// solid and not as an elevation.
    private static let restingOffset = 0.5
    private static let restingPitch = 0.66
    /// Where the camera rests: on the side of this Mac the other Macs are.
    private var restingYaw = Double.pi - PortsStageScene.restingOffset
    private static let minimumPitch = 0.06
    private static let maximumPitch = 1.25
    private var yaw = Double.pi - PortsStageScene.restingOffset
    private var pitch = PortsStageScene.restingPitch
    private var radius = 1.0
    /// What the camera turns about, in metres.
    private var pivot = SIMD3<Float>(0, 0, 0)
    /// How far right of and below the view's middle the pivot is drawn, in
    /// points: in the middle of what the sidebar leaves, and of what the
    /// panel leaves while a Mac is opened, or wherever a drag moved it.
    private var shift = SIMD2<Double>(0, 0)
    /// The sphere everything on the stage fits in, in metres.
    private var boundsCentre = SIMD3<Float>(0, 0, 0)
    private var boundsRadius = 0.3

    /// Everything the camera's place is made of.
    private struct Pose: Equatable {
        var pivot: SIMD3<Float>
        var yaw: Double
        var pitch: Double
        var radius: Double
        var shift: SIMD2<Double>
    }

    private var pose: Pose {
        get { Pose(pivot: pivot, yaw: yaw, pitch: pitch, radius: radius, shift: shift) }
        set {
            pivot = newValue.pivot
            yaw = newValue.yaw
            pitch = clampPitch(newValue.pitch)
            radius = newValue.radius
            shift = newValue.shift
        }
    }

    private struct Arc {
        var from: Pose
        var to: Pose
        var elapsed = 0.0
        var duration: Double
    }
    private var arc: Arc?
    private var handledFitToken = 0
    /// What the camera was last turned to, as the model had it.
    private var handledFocus: PortsStageFocus?
    /// Where the camera was before a Mac was opened, to go back to when
    /// it closes.
    private var home: Pose?
    /// A frame is owed for input that moved the camera since the last one.
    private var inputPending = false

    init() {
        camera.components.set(
            PerspectiveCameraComponent(
                near: 0.01, far: 20,
                fieldOfViewInDegrees: Float(Self.verticalFieldOfView * 180 / .pi),
                fieldOfViewOrientation: .vertical
            )
        )
    }

    // MARK: - Building

    func install(
        topology: PortsStageTopology, palette: StagePalette,
        into renderer: RealityRenderer, keepingPose: Bool, stacked: Bool = false
    ) {
        renderer.entities.removeAll()
        let root = Entity()
        root.name = "ports.root"
        macs = []
        nodes = [:]
        cables = []
        faint = [:]

        let placements = Self.layout(topology, stacked: stacked)
        for mac in topology.macs {
            guard let placement = placements[mac.id] else { continue }
            let body: Entity
            let across: Double, height: Double
            let crown: [SIMD3<Float>]
            if let chassis = mac.chassis {
                let graph = StageSceneBuilder.build(
                    ports: mac.ports.map { StagePort(id: $0.id, face: $0.face) },
                    chassis: chassis, palette: palette, appearance: appearance)
                body = graph.body
                for node in graph.receptacles { nodes[node.id] = node }
                across = chassis.footprintAcross
                height = chassis.visibleHeight
                crown = Self.crown(of: chassis)
            } else {
                body = Self.placeholder(palette: palette)
                across = Self.placeholderSide * 2.0.squareRoot()
                height = Self.placeholderHeight
                let half = Self.placeholderSide / 2
                crown = Self.crown(
                    halfWidth: half, front: half, back: half, height: height)
            }
            body.position = SIMD3(
                StageMesh.metres(placement.centre.x), StageMesh.metres(placement.centre.y),
                StageMesh.metres(placement.centre.z))
            body.orientation = simd_quatf(angle: Float(placement.yaw), axis: SIMD3(0, 1, 0))
            root.addChild(body)
            macs.append(PlacedMac(
                id: mac.id, body: body, centre: placement.centre, across: across,
                height: height, crown: crown, isCovered: placement.isCovered,
                isHome: placement.isHome, yaw: placement.yaw, facing: placement.facing))
        }

        // The cables come after every Mac is placed: each is drawn between
        // two receptacles' places in the world.
        renderer.entities.append(root)
        for cable in topology.cables {
            guard let made = makeCable(cable, topology: topology, palette: palette, root: root)
            else { continue }
            cables.append(made)
        }
        if let made = makeEthernetCable(topology: topology, palette: palette, root: root) {
            cables.append(made)
        }
        for id in topology.networkMacs {
            if let line = makeNetworkLine(to: id, topology: topology) { root.addChild(line) }
        }

        if let chassis = topology.thisMac?.chassis ?? topology.macs.compactMap(\.chassis).first {
            let lights = StageSceneBuilder.makeLights(
                chassis: chassis, palette: palette, appearance: appearance)
            // Several Macs lie at several angles to the key light, and at its
            // single-Mac strength the ones that catch it square burn out.
            lights.key.light.intensity *= 0.75
            // The three lights are aimed for a camera in front of one Mac.
            // Here the camera goes all the way round, so they go round with
            // it: fixed, they would leave the far side of every Mac black
            // and, from opposite the key, mirror it off every flat top.
            // The fill is what lights a face that looks at the camera and not
            // up, such as the back of an open lid.
            if appearance.isDark { lights.fill.light.intensity = 1000 }
            let rig = Entity()
            rig.addChild(lights.key)
            rig.addChild(lights.fill)
            rig.addChild(lights.rim)
            root.addChild(rig)
            lightRig = rig
        } else {
            lightRig = nil
        }

        renderer.entities.append(camera)
        renderer.activeCamera = camera
        self.root = root
        measure()
        if let floor = makeFloor() { root.addChild(floor) }
        if keepingPose {
            // The same Macs, drawn again: a Mac that is open stays open,
            // wherever the new layout put it, and the way back is to the
            // new layout's middle.
            if var back = home {
                back.pivot = boundsCentre
                back.radius = StageMath.clamp(back.radius, dollyRange)
                home = back
            }
            if let handledFocus,
               let focused = focusPose(handledFocus, topology: topology, keepingSide: true) {
                arc = nil
                pose = focused
            } else {
                pivot = boundsCentre
                radius = StageMath.clamp(radius, dollyRange)
            }
        } else {
            // The Macs stand somewhere else: the camera rests, and a Mac
            // that is open stays open, with the way back to the rest.
            arc = nil
            let resting = Pose(
                pivot: boundsCentre, yaw: restingYaw, pitch: Self.restingPitch,
                radius: fitDistance, shift: restingShift)
            if let handledFocus, let focused = focusPose(handledFocus, topology: topology) {
                home = resting
                pose = focused
            } else {
                handledFocus = nil
                home = nil
                pose = resting
            }
        }
        place()
        surface?.setNeedsFrames()
    }

    // MARK: Floor

    /// The grid on the floor the Macs stand on: a line every `floorCell`
    /// centimetres, out to `floorReach` past the stage, fading from a third
    /// of the way out to nothing at its edge. It gives the Macs ground to
    /// stand on and the stage a scale, and it moves with the stage as it
    /// turns and is dragged.
    private static let floorCell = 10.0
    private static let floorReach = 60.0
    /// The grid's texture: how many pixels across, how wide a line, and
    /// where on the way out from the middle the fade starts.
    private static let floorPixels = 2048
    private static let floorLine = 3.0
    private static let floorHold = 1.0 / 3
    /// The grid drawn last, and how many cells it has across: a new layout
    /// of another size draws its own.
    private static var floorTexture: (cells: Int, texture: TextureResource)?

    private func makeFloor() -> Entity? {
        let cell = Self.floorCell
        let half = ((boundsRadius * 100 + Self.floorReach) / cell).rounded(.up) * cell
        guard let texture = Self.floorTexture(cells: Int((half * 2 / cell).rounded())) else {
            return nil
        }
        let sampler = MTLSamplerDescriptor()
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        sampler.mipFilter = .linear
        // The far side of the floor is seen at a slant.
        sampler.maxAnisotropy = 16
        // Faint: a ground, not a pattern. Light needs more of it to show at
        // all, and Increase Contrast doubles it.
        var strength: Float = appearance.isDark ? 0.06 : 0.14
        if appearance.increaseContrast { strength *= 2 }
        var material = UnlitMaterial(color: appearance.isDark ? .white : .black)
        material.blending = .transparent(
            opacity: .init(scale: strength, texture: .init(texture, sampler: .init(sampler))))
        let side = StageMesh.metres(half * 2)
        let floor = ModelEntity(
            mesh: .generatePlane(width: side, depth: side), materials: [material])
        floor.name = "ports.floor"
        // Its middle on a line, so the lines keep their places in the world
        // when the stage grows, and just under the Macs' feet.
        func onLine(_ metres: Float) -> Float {
            StageMesh.metres((Double(metres) * 100 / cell).rounded() * cell)
        }
        floor.position = SIMD3(onLine(boundsCentre.x), -0.0002, onLine(boundsCentre.z))
        return floor
    }

    /// White lines on clear, faded out from the middle, `cells` squares
    /// across: the grid's opacity.
    private static func floorTexture(cells: Int) -> TextureResource? {
        if let drawn = floorTexture, drawn.cells == cells { return drawn.texture }
        let size = Double(floorPixels)
        guard
            cells > 0,
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: floorPixels, height: floorPixels, bitsPerComponent: 8,
                bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: size, height: size))
        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.setLineWidth(floorLine)
        for index in 0...cells {
            let at = Double(index) * size / Double(cells)
            context.move(to: CGPoint(x: at, y: 0))
            context.addLine(to: CGPoint(x: at, y: size))
            context.move(to: CGPoint(x: 0, y: at))
            context.addLine(to: CGPoint(x: size, y: at))
        }
        context.strokePath()
        let solid = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let clear = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0)
        guard
            let fade = CGGradient(
                colorsSpace: space, colors: [solid, solid, clear] as CFArray,
                locations: [0, floorHold, 1])
        else { return nil }
        let middle = CGPoint(x: size / 2, y: size / 2)
        context.setBlendMode(.destinationIn)
        context.drawRadialGradient(
            fade, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: size / 2,
            options: [])
        guard
            let image = context.makeImage(),
            let texture = try? TextureResource(
                image: image, withName: "ports.floor",
                options: .init(
                    semantic: PhysicallyBasedMaterial.Opacity.textureSemantic,
                    mipmapsMode: .allocateAndGenerateAll))
        else { return nil }
        floorTexture = (cells, texture)
        return texture
    }

    private static let placeholderSide = 18.0
    private static let placeholderHeight = 3.0

    /// A Mac the catalogue cannot draw: a plain slab, with nothing on it that
    /// would claim to be a port.
    private static func placeholder(palette: StagePalette) -> Entity {
        let body = Entity()
        body.name = "ports.placeholder"
        guard let mesh = try? StageMesh.prism(
            width: placeholderSide, height: placeholderSide, cornerRadius: 2.4,
            depth: placeholderHeight, bevel: 0.2)
        else { return body }
        let shell = ModelEntity(mesh: mesh, materials: [palette.baseInsetMaterial])
        shell.orientation = StageMesh.standing
        body.addChild(shell)
        return body
    }

    /// The corners of a chassis's top: its body's four and, on a notebook,
    /// the two of the open lid's far edge.
    private static func crown(of chassis: Chassis) -> [SIMD3<Float>] {
        var corners = crown(
            halfWidth: chassis.width / 2, front: chassis.depth / 2,
            back: chassis.depth / 2, height: chassis.height)
        if chassis.lid != nil {
            let z = -chassis.depth / 2 - chassis.lidLean
            for x in [-chassis.width / 2, chassis.width / 2] {
                corners.append(SIMD3(
                    StageMesh.metres(x), StageMesh.metres(chassis.visibleHeight),
                    StageMesh.metres(z)))
            }
        }
        return corners
    }

    private static func crown(
        halfWidth: Double, front: Double, back: Double, height: Double
    ) -> [SIMD3<Float>] {
        [(-halfWidth, front), (halfWidth, front), (-halfWidth, -back), (halfWidth, -back)].map {
            SIMD3(StageMesh.metres($0.0), StageMesh.metres(height), StageMesh.metres($0.1))
        }
    }

    // MARK: Layout

    struct Placement: Equatable {
        /// The chassis's centre on the floor, and how far it is lifted off
        /// it: a desktop Mac stands on the one under it.
        var centre: SIMD3<Double>
        var yaw: Double
        /// Whether another Mac stands on this one.
        var isCovered = false
        /// Whether it stands with this Mac, in this Mac's rack.
        var isHome = false
        /// The face its cables are on, which is turned towards this Mac.
        /// Nil for a Mac in this Mac's rack.
        var facing: PortFace?
    }

    /// The gap between this Mac and each Mac around it, in centimetres.
    private static let gap = 20.0
    /// How far apart two Macs on the same side of this Mac are turned.
    private static let spread = 62.0 * Double.pi / 180
    /// How many desktop Macs stand on each other, and the gaps in a rack of
    /// them.
    private static let stackHeight = 2
    private static let stackSeam = 0.35
    private static let columnGap = 5.0

    /// Macs that are placed as one: a rack of desktop Macs, or one Mac.
    private struct Unit {
        struct Member {
            var mac: PortsStageMac
            /// Where it is in the unit, about the unit's middle.
            var offset: SIMD3<Double>
            var isCovered: Bool
        }
        var members: [Member]
        var across: Double
        var height: Double
        var ids: Set<PortsStageMac.ID> { Set(members.map(\.mac.id)) }
    }

    private static func isDesktop(_ mac: PortsStageMac) -> Bool {
        guard let chassis = mac.chassis else { return false }
        return !chassis.isNotebook
    }

    private static func single(_ mac: PortsStageMac) -> Unit {
        Unit(
            members: [Unit.Member(mac: mac, offset: .zero, isCovered: false)],
            across: mac.chassis?.footprintAcross ?? placeholderSide * 2.0.squareRoot(),
            height: mac.chassis?.visibleHeight ?? placeholderHeight)
    }

    /// Desktop Macs as they are kept: on top of each other, two high, in
    /// columns side by side, their backs in one plane. Macs of one width
    /// share columns. `first` stands at the bottom of the first column.
    private static func rack(_ desktops: [PortsStageMac]) -> Unit {
        var widths: [Int] = []
        var byWidth: [Int: [PortsStageMac]] = [:]
        for mac in desktops {
            let key = Int(((mac.chassis?.width ?? 0) * 10).rounded())
            if byWidth[key] == nil { widths.append(key) }
            byWidth[key, default: []].append(mac)
        }
        var members: [Unit.Member] = []
        var edge = 0.0
        var top = 0.0
        var deepest = 0.0
        for key in widths {
            let group = byWidth[key] ?? []
            for start in stride(from: 0, to: group.count, by: stackHeight) {
                let column = group[start..<min(start + stackHeight, group.count)]
                let width = column.compactMap { $0.chassis?.width }.max() ?? 0
                let x = edge + width / 2
                var lift = 0.0
                for (index, mac) in column.enumerated() {
                    // Backs in one plane: a shallower Mac stands at the back
                    // of the one under it.
                    members.append(Unit.Member(
                        mac: mac, offset: SIMD3(x, lift, 0),
                        isCovered: index < column.count - 1))
                    lift += (mac.chassis?.height ?? 0) + stackSeam
                    deepest = max(deepest, mac.chassis?.depth ?? 0)
                }
                top = max(top, lift)
                edge += width + columnGap
            }
        }
        let width = max(edge - columnGap, 0)
        // About the first Mac when it is this Mac, so this Mac stays where
        // the camera looks; `layout` moves a rack of other Macs as a whole.
        let origin = members.first?.offset.x ?? 0
        for index in members.indices {
            members[index].offset.x -= origin
            let depth = members[index].mac.chassis?.depth ?? deepest
            members[index].offset.z = -(deepest - depth) / 2
        }
        return Unit(
            members: members,
            across: (width * width + deepest * deepest).squareRoot(), height: top)
    }

    /// This Mac in the middle and the others around it, each on the side its
    /// cables leave this Mac from, turned so its own cabled side faces in.
    ///
    /// - Parameter stacked: desktop Macs stand in a rack, as they are often
    ///   kept, and only notebooks stand around it. When this Mac is a
    ///   notebook, the rack of the others is placed as one.
    static func layout(
        _ topology: PortsStageTopology, stacked: Bool = false
    ) -> [PortsStageMac.ID: Placement] {
        var placements: [PortsStageMac.ID: Placement] = [:]
        guard let this = topology.thisMac ?? topology.macs.first else { return [:] }
        let others = topology.macs.filter { $0.id != this.id }

        let home: Unit
        var around: [Unit] = []
        if !stacked {
            home = single(this)
            around = others.filter(isDesktop).map(single)
        } else if isDesktop(this) {
            home = rack([this] + others.filter(isDesktop))
        } else {
            home = single(this)
            let desktops = others.filter(isDesktop)
            if !desktops.isEmpty {
                var unit = rack(desktops)
                // A rack of other Macs is placed about its own middle.
                let xs = unit.members.map(\.offset.x)
                let widths = unit.members.map { ($0.mac.chassis?.width ?? 0) / 2 }
                let low = zip(xs, widths).map { $0 - $1 }.min() ?? 0
                let high = zip(xs, widths).map { $0 + $1 }.max() ?? 0
                for index in unit.members.indices {
                    unit.members[index].offset.x -= (low + high) / 2
                }
                around.append(unit)
            }
        }
        around += others.filter { !isDesktop($0) }.map(single)
        for member in home.members {
            placements[member.mac.id] = Placement(
                centre: member.offset, yaw: 0, isCovered: member.isCovered,
                isHome: stacked)
        }
        // How far the home unit reaches from this Mac, whichever way.
        var reach = 0.0
        for member in home.members {
            let across = member.mac.chassis?.footprintAcross
                ?? placeholderSide * 2.0.squareRoot()
            let flat = SIMD2(member.offset.x, member.offset.z)
            reach = max(reach, simd_length(flat) + across / 2)
        }

        // The side of this Mac each unit's cables leave from, as an angle
        // about the vertical: 0 is out of the front, π out of the back. A
        // unit no cable goes to — a Mac the network reaches, one nothing
        // reaches — has no side yet.
        var sides: [(unit: Unit, angle: Double?)] = []
        for unit in around {
            let ids = unit.ids
            var sum = SIMD2<Double>(0, 0)
            for cable in topology.cables {
                guard let far = topology.mac(of: cable.far)?.id, ids.contains(far),
                      let near = topology.port(cable.near)
                else { continue }
                let angle = StageSceneBuilder.yaw(for: near.face)
                sum += SIMD2(sin(angle), cos(angle))
            }
            sides.append((unit, simd_length(sum) > 0.001 ? atan2(sum.x, sum.y) : nil))
        }
        // Units on the same side fan out about it: the lowest in the middle
        // and the tallest at the ends, so an open lid stands beside the
        // cables and not in front of them.
        func key(_ angle: Double) -> Int { Int((angle * 180 / .pi).rounded()) }
        var angles: [Int: Double] = [:]
        let cabled = sides.enumerated().compactMap { index, side in
            side.angle.map { (index: index, unit: side.unit, angle: $0) }
        }
        for group in Dictionary(grouping: cabled, by: { key($0.angle) }).values {
            let middle = Double(group.count - 1) / 2
            var slots: [Double] = (0..<group.count).map { Double($0) - middle }
            slots.sort { (left: Double, right: Double) -> Bool in
                abs(left) == abs(right) ? left < right : abs(left) < abs(right)
            }
            let ordered = group.sorted { $0.unit.height < $1.unit.height }
            for (member, slot) in zip(ordered, slots) {
                angles[member.index] = member.angle + slot * spread
            }
        }
        // A unit with no side takes the middle of the widest gap the others
        // leave, or the back of this Mac when it is the first.
        for (index, side) in sides.enumerated() where side.angle == nil {
            angles[index] = widestGap(in: Array(angles.values))
                ?? StageSceneBuilder.yaw(for: .back)
        }
        // Then no two units stand in each other: each pair closer than
        // their sizes allow is turned apart about this Mac.
        let distances = sides.map { reach + $0.unit.across / 2 + gap }
        var turned = sides.indices.map { angles[$0] ?? 0 }
        for _ in 0..<48 {
            var moved = false
            for i in turned.indices {
                for j in turned.indices where j > i {
                    let chord = (sides[i].unit.across + sides[j].unit.across) / 2 + gap / 2
                    let radius = min(distances[i], distances[j])
                    let needed = 2 * asin(min(chord / (2 * radius), 0.99))
                    let apart = StageMath.shortestAngleDelta(from: turned[i], to: turned[j])
                    guard abs(apart) < needed - 1e-4 else { continue }
                    let push = (needed - abs(apart)) / 2 * (apart < 0 ? -1 : 1)
                    turned[i] -= push
                    turned[j] += push
                    moved = true
                }
            }
            if !moved { break }
        }
        for (index, side) in sides.enumerated() {
            let angle = turned[index]
            let direction = SIMD3(sin(angle), 0, cos(angle))
            let distance = reach + side.unit.across / 2 + gap

            // The side of the unit its cables are on, turned to face in.
            let ids = side.unit.ids
            var faces: [PortFace: Int] = [:]
            for cable in topology.cables {
                guard let far = topology.port(cable.far),
                      let mac = topology.mac(of: cable.far)?.id, ids.contains(mac)
                else { continue }
                faces[far.face, default: 0] += 1
            }
            // As many cables on one face as on another: the face cables are
            // usually on, and then the first in the faces' own order, so the
            // unit is turned the same way every time it is drawn.
            let usual = side.unit.members.first?.mac.chassis?.usualCableFace
            let most = faces.values.max()
            let face = faces.filter { $0.value == most }.keys.min {
                ($0 == usual ? -1 : $0.physicalRank) < ($1 == usual ? -1 : $1.physicalRank)
            } ?? usual ?? .back
            let yaw = atan2(-direction.x, -direction.z) - StageSceneBuilder.yaw(for: face)
            let centre = direction * distance
            for member in side.unit.members {
                let turned = SIMD3(
                    member.offset.x * cos(yaw) + member.offset.z * sin(yaw),
                    member.offset.y,
                    -member.offset.x * sin(yaw) + member.offset.z * cos(yaw))
                placements[member.mac.id] = Placement(
                    centre: centre + turned, yaw: yaw, isCovered: member.isCovered,
                    facing: face)
            }
        }
        return placements
    }

    /// The middle of the widest gap between `angles` round the circle, nil
    /// for none.
    static func widestGap(in angles: [Double]) -> Double? {
        let sorted = angles.map {
            let turn = $0.truncatingRemainder(dividingBy: 2 * .pi)
            return turn < 0 ? turn + 2 * .pi : turn
        }.sorted()
        guard let first = sorted.first, let last = sorted.last else { return nil }
        var best = (start: last, width: first + 2 * .pi - last)
        for (start, end) in zip(sorted, sorted.dropFirst()) where end - start > best.width {
            best = (start, end - start)
        }
        return best.start + best.width / 2
    }

    // MARK: Cables

    private static let cableRadius = 0.24
    private static let floor = 0.45

    private func makeCable(
        _ cable: PortsStageCable, topology: PortsStageTopology, palette: StagePalette,
        root: Entity
    ) -> Cable? {
        guard
            let near = nodes[cable.near], let far = nodes[cable.far],
            let farMac = topology.mac(of: cable.far)
        else { return nil }
        func place(_ node: StageReceptacleNode) -> (SIMD3<Double>, SIMD3<Double>) {
            let position = node.root.position(relativeTo: nil)
            let normal = node.root.convert(direction: SIMD3<Float>(0, 0, 1), to: nil)
            return (
                SIMD3(Double(position.x), Double(position.y), Double(position.z)) * 100,
                simd_normalize(SIMD3(Double(normal.x), Double(normal.y), Double(normal.z)))
            )
        }
        let (a, outA) = place(near)
        let (b, outB) = place(far)
        let a1 = a + outA * 4.2, b1 = b + outB * 4.2
        func curve(
            _ p0: SIMD3<Double>, _ p1: SIMD3<Double>, _ p2: SIMD3<Double>,
            _ p3: SIMD3<Double>, samples: Int
        ) -> [SIMD3<Double>] {
            (0...samples).map { step in
                let t = Double(step) / Double(samples), s = 1 - t
                let point = p0 * (s * s * s) + p1 * (3 * s * s * t)
                    + p2 * (3 * s * t * t) + p3 * (t * t * t)
                return SIMD3(point.x, max(point.y, Self.floor), point.z)
            }
        }
        var path = [a + outA * 0.25]
        let span = b1 - a1
        let flat = simd_length(SIMD2(span.x, span.z))
        let facing = simd_dot(outA, outB)
        if facing > 0.5 {
            // Two receptacles on one side of a rack: a loop out of that side,
            // which hangs and does not go down to the floor.
            let reach = max(4.5, simd_length(span) * 0.45)
            path += curve(a1, a1 + outA * reach, b1 + outB * reach, b1, samples: 32)
        } else if facing < -0.5, flat < 30,
                  macs.first(where: { $0.id == farMac.id })?.isHome == true {
            // The front of one Mac to the back of one it is stacked with:
            // round the side of the rack, not through it.
            let along = simd_normalize(SIMD3(span.x, 0, span.z))
            var side = simd_cross(SIMD3(0, 1, 0), along)
            let middle = (a1 + b1) / 2
            let home = macs.first(where: \.isHome)?.centre ?? .zero
            if simd_dot(side, middle - SIMD3(home.x, middle.y, home.z)) < 0 { side = -side }
            let clear = (macs.filter(\.isHome).map(\.across).max() ?? 28) / 2 + 3
            let turn = middle + side * clear
            let reach = max(5, flat * 0.35)
            path += curve(a1, a1 + outA * reach, turn - along * reach, turn, samples: 24)
            path += curve(turn, turn + along * reach, b1 + outB * reach, b1, samples: 24)
                .dropFirst()
        } else {
            func footprint(_ id: PortsStageMac.ID?) -> Footprint? {
                macs.first { $0.id == id }.map {
                    Footprint(centre: $0.centre, radius: $0.across / 2)
                }
            }
            path += Self.floorRoute(
                from: a1, out: outA, mac: footprint(topology.mac(of: cable.near)?.id),
                to: b1, out: outB, mac: footprint(farMac.id))
        }
        path.append(b + outB * 0.25)
        guard
            let mesh = StageMesh.tube(along: path, radius: Self.cableRadius, name: "cable")
        else { return nil }

        let lit = ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: Self.cableColor)])
        var dull = PhysicallyBasedMaterial()
        dull.baseColor = .init(tint: palette.stub)
        dull.roughness = 0.8
        dull.blending = .transparent(opacity: .init(scale: 0.55))
        let unlit = ModelEntity(mesh: mesh, materials: [dull])
        root.addChild(lit)
        root.addChild(unlit)
        let dashed = Self.dashedMesh(along: path, radius: Self.cableRadius).map {
            ModelEntity(mesh: $0, materials: [UnlitMaterial(color: Self.notPairedColor)])
        }
        if let dashed {
            dashed.isEnabled = false
            root.addChild(dashed)
        }

        return Cable(
            id: cable.id, farMacs: [farMac.id], lit: lit, unlit: unlit, dashed: dashed)
    }

    /// The length of each dash of a dashed cable, and of the gap after it,
    /// in centimetres.
    private static let dashLength = 1.6
    private static let dashGap = 1.1

    /// A cable's path cut into dashes, each a tube of its own, as one mesh.
    static func dashes(
        along path: [SIMD3<Double>], dash: Double = dashLength, gap: Double = dashGap
    ) -> [[SIMD3<Double>]] {
        guard var from = path.first, dash > 0, gap > 0 else { return [] }
        var pieces: [[SIMD3<Double>]] = []
        var piece = [from]
        var drawing = true
        var left = dash
        for to in path.dropFirst() {
            var span = simd_distance(from, to)
            while span > 1e-6 {
                let step = min(left, span)
                let point = from + (to - from) * (step / span)
                if drawing { piece.append(point) }
                span -= step
                left -= step
                from = point
                guard left <= 1e-6 else { continue }
                if drawing {
                    if piece.count > 1 { pieces.append(piece) }
                    piece = []
                } else {
                    piece = [point]
                }
                drawing.toggle()
                left = drawing ? dash : gap
            }
        }
        if drawing, piece.count > 1 { pieces.append(piece) }
        return pieces
    }

    private static func dashedMesh(along path: [SIMD3<Double>], radius: Double) -> MeshResource? {
        let descriptors = dashes(along: path).enumerated().compactMap {
            index, piece -> MeshDescriptor? in
            let spine = piece.map {
                SIMD3(StageMesh.metres($0.x), StageMesh.metres($0.y), StageMesh.metres($0.z))
            }
            guard
                let swept = StageMath.sweep(
                    along: spine, sides: 8, radius: { _ in StageMesh.metres(radius) })
            else { return nil }
            var descriptor = MeshDescriptor(name: "dash-\(index)")
            descriptor.positions = MeshBuffers.Positions(swept.positions)
            descriptor.normals = MeshBuffers.Normals(swept.normals)
            descriptor.primitives = .triangles(swept.indices)
            return descriptor
        }
        guard !descriptors.isEmpty else { return nil }
        return try? MeshResource.generate(from: descriptors)
    }

    /// The spacing of the dots on a network line, and each dot's radius, in
    /// centimetres.
    private static let networkDotSpacing = 2.6
    private static let networkDotRadius = 0.42

    /// A dotted line on the floor from this Mac to a Mac the network
    /// reaches, from the edge of the one to the edge of the other: the
    /// network is not a cable, and the line goes to no port.
    private func makeNetworkLine(
        to id: PortsStageMac.ID, topology: PortsStageTopology
    ) -> Entity? {
        guard
            let thisID = topology.thisMac?.id,
            let this = macs.first(where: { $0.id == thisID }),
            let other = macs.first(where: { $0.id == id })
        else { return nil }
        let a = SIMD3(this.centre.x, 0, this.centre.z)
        let b = SIMD3(other.centre.x, 0, other.centre.z)
        let span = simd_distance(a, b)
        let start = this.across / 2 + 2, end = span - other.across / 2 - 2
        guard span > 0.001, end - start > Self.networkDotSpacing else { return nil }
        let along = (b - a) / span
        let count = Int((end - start) / Self.networkDotSpacing)
        let dot = MeshResource.generateSphere(radius: StageMesh.metres(Self.networkDotRadius))
        let material = UnlitMaterial(color: Self.networkColor)
        let line = Entity()
        line.name = "ports.network.\(id)"
        for step in 0...count {
            let point = a + along * (start + Double(step) * Self.networkDotSpacing)
            let bead = ModelEntity(mesh: dot, materials: [material])
            bead.position = SIMD3(
                StageMesh.metres(point.x), StageMesh.metres(Self.floor * 0.5),
                StageMesh.metres(point.z))
            // Flat on the floor: a dot, not a bead.
            bead.scale = SIMD3(1, 0.35, 1)
            line.addChild(bead)
        }
        return line
    }

    /// The floor a Mac stands on, as the circle its chassis fits in.
    struct Footprint: Equatable {
        var centre: SIMD3<Double>
        var radius: Double
    }

    /// How far beside a Mac a cable goes round it.
    private static let roundClearance = 3.0

    /// A cable between two plugs over the floor: straight out of each plug,
    /// down to the floor and across. A plug that faces away from the other
    /// end does not go across from there, which would take the cable under
    /// its own Mac and out of sight: it goes round the side of that Mac
    /// first.
    ///
    /// - Parameters:
    ///   - start: where the cable has left the first plug, and `outStart`
    ///     the way that plug faces.
    ///   - end: the same for the other plug.
    ///   - startMac: the Mac each plug is in, where it is known.
    static func floorRoute(
        from start: SIMD3<Double>, out outStart: SIMD3<Double>, mac startMac: Footprint?,
        to end: SIMD3<Double>, out outEnd: SIMD3<Double>, mac endMac: Footprint?
    ) -> [SIMD3<Double>] {
        func flat(_ vector: SIMD3<Double>) -> SIMD3<Double> {
            let level = SIMD3(vector.x, 0, vector.z)
            let length = simd_length(level)
            return length > 0.001 ? level / length : .zero
        }
        /// The point beside `mac` the cable of a plug that faces away from
        /// `other` goes round by, on the side `other` is on, or else the
        /// side the plug is nearer, or else the side nearer `previous`.
        func turn(
            plug: SIMD3<Double>, out: SIMD3<Double>, other: SIMD3<Double>,
            mac: Footprint?, previous: SIMD3<Double>?
        ) -> SIMD3<Double>? {
            guard let mac else { return nil }
            let outward = flat(out), way = flat(other - plug)
            guard outward != .zero, simd_dot(outward, way) < -0.25 else { return nil }
            let side = simd_cross(SIMD3(0, 1, 0), outward)
            let centre = SIMD3(mac.centre.x, floor, mac.centre.z)
            let reach = mac.radius + roundClearance
            let across = simd_dot(way, side)
            let offset = simd_dot(plug - mac.centre, side)
            let sign: Double
            if abs(across) > 0.3 {
                sign = across < 0 ? -1 : 1
            } else if let previous {
                sign = simd_distance(centre - side * reach, previous)
                    < simd_distance(centre + side * reach, previous) ? -1 : 1
            } else {
                sign = offset < 0 ? -1 : 1
            }
            return centre + side * (sign * reach)
        }
        let first = turn(plug: start, out: outStart, other: end, mac: startMac, previous: nil)
        let last = turn(
            plug: end, out: outEnd, other: start, mac: endMac, previous: first ?? start)

        // Each place the cable goes through and the way it is going there:
        // out of the first plug, back past its Mac, forward past the other
        // Mac, and into the other plug.
        var stops: [(point: SIMD3<Double>, heading: SIMD3<Double>)] = [(start, outStart)]
        if let first { stops.append((first, -flat(outStart))) }
        if let last { stops.append((last, flat(outEnd))) }
        stops.append((end, -outEnd))

        var path: [SIMD3<Double>] = []
        for index in 1..<stops.count {
            let from = stops[index - 1], to = stops[index]
            let whole = stops.count == 2
            let reach = whole
                ? max(7, simd_length(to.point - from.point) * 0.38)
                : max(5, simd_length(to.point - from.point) * 0.5)
            var c1 = from.point + from.heading * reach
            var c2 = to.point - to.heading * reach
            c1.y = floor
            c2.y = floor
            let samples = whole ? 40 : 24
            for step in (index == 1 ? 0 : 1)...samples {
                let t = Double(step) / Double(samples), s = 1 - t
                let point = from.point * (s * s * s) + c1 * (3 * s * s * t)
                    + c2 * (3 * s * t * t) + to.point * (t * t * t)
                path.append(SIMD3(point.x, max(point.y, floor), point.z))
            }
        }
        return path
    }

    private static let ethernetRadius = 0.17
    /// How far along the floor the Ethernet cable is drawn before it ends.
    private static let ethernetRun = 20.0

    /// This Mac's Ethernet cable, while a Mac is reached over it: out of
    /// the Ethernet port, down to the floor and away, thinning to nothing.
    /// It goes to a switch or a router this Mac knows nothing of, so it is
    /// drawn to no Mac.
    private func makeEthernetCable(
        topology: PortsStageTopology, palette: StagePalette, root: Entity
    ) -> Cable? {
        let reached = topology.ethernetMacs
        guard
            !reached.isEmpty, let this = topology.thisMac, let chassis = this.chassis,
            let port = chassis.features.first(where: { $0.kind == .ethernet }),
            let body = macs.first(where: { $0.id == this.id })?.body
        else { return nil }
        let place = body.convert(
            position: StageSceneBuilder.place(
                face: port.face, u: port.u, v: port.v, chassis: chassis),
            to: nil)
        let yaw = StageSceneBuilder.yaw(for: port.face)
        let normal = body.convert(
            direction: SIMD3<Float>(Float(sin(yaw)), 0, Float(cos(yaw))), to: nil)
        let a = SIMD3(Double(place.x), Double(place.y), Double(place.z)) * 100
        let out = simd_normalize(SIMD3(Double(normal.x), Double(normal.y), Double(normal.z)))
        let a1 = a + out * 2.4
        var end = a1 + out * Self.ethernetRun
        end.y = Self.floor
        var bend = a1 + out * 6
        bend.y = Self.floor
        var path = [a + out * 0.1]
        path += (0...32).map { step -> SIMD3<Double> in
            let t = Double(step) / 32, s = 1 - t
            let point = a1 * (s * s * s) + (a1 + out * 5) * (3 * s * s * t)
                + bend * (3 * s * t * t) + end * (t * t * t)
            return SIMD3(point.x, max(point.y, Self.floor), point.z)
        }
        let spine = path.map {
            SIMD3(StageMesh.metres($0.x), StageMesh.metres($0.y), StageMesh.metres($0.z))
        }
        let radius = StageMesh.metres(Self.ethernetRadius)
        guard
            let swept = StageMath.sweep(along: spine, radius: { u in
                // Whole for the first half, then thinning to its end.
                radius * min(1, max(0.02, (1 - u) / 0.5))
            }),
            let mesh = try? StageMesh.tubeMesh(swept, name: "ethernet")
        else { return nil }
        let lit = ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: Self.cableColor)])
        root.addChild(lit)
        // A cable that is not carrying is not drawn: the page has no
        // switch for Ethernet to have turned it off.
        return Cable(
            id: "ethernet", farMacs: reached, isEthernet: true, lit: lit, unlit: Entity())
    }

    /// A cable that carries folders: a mid grey, as a cable is. What it is
    /// doing is said by its brightness and the rings at its ends.
    static let cableColor = NSColor(srgbRed: 0.56, green: 0.56, blue: 0.58, alpha: 1)
    /// The tone a cable is drawn in at the top traffic step. It steps
    /// towards it as traffic grows, and no faster than the rates are read,
    /// once a second: nothing travels along it, so a busy stage draws a
    /// frame a second and not one per display refresh.
    static let trafficColor = NSColor(srgbRed: 0.80, green: 0.95, blue: 1.0, alpha: 1)

    /// A carrying cable's colour at a traffic step.
    static func litColor(step: Int) -> NSColor {
        let share = Double(min(max(step, 0), PortsStageModel.trafficSteps))
            / Double(PortsStageModel.trafficSteps)
        guard share > 0 else { return cableColor }
        guard share < 1 else { return trafficColor }
        return cableColor.blended(withFraction: share, of: trafficColor) ?? trafficColor
    }
    /// A cable to a Mac that is not paired: lighter than a cable that is
    /// off, so the dashes read.
    static let notPairedColor = NSColor(srgbRed: 0.68, green: 0.68, blue: 0.70, alpha: 1)
    /// A cable whose connection is on its way back.
    static let reconnectingColor = NSColor.systemOrange
    /// The dots of a network line.
    static let networkColor = NSColor(srgbRed: 0.68, green: 0.68, blue: 0.70, alpha: 1)
    /// How solid a Mac nothing reaches is drawn.
    static let awayOpacity: Float = 0.28

    // MARK: - Camera

    /// The sphere everything on the stage fits in.
    private func measure() {
        var low = SIMD3<Double>(repeating: .infinity)
        var high = SIMD3<Double>(repeating: -.infinity)
        for mac in macs {
            let half = mac.across / 2
            low = simd_min(low, SIMD3(mac.centre.x - half, 0, mac.centre.z - half))
            high = simd_max(
                high,
                SIMD3(mac.centre.x + half, mac.centre.y + mac.height, mac.centre.z + half))
        }
        guard !macs.isEmpty else { return }
        let centre = (low + high) / 2
        boundsCentre = SIMD3(
            StageMesh.metres(centre.x), StageMesh.metres(centre.y * 0.8),
            StageMesh.metres(centre.z))
        boundsRadius = simd_length(high - low) / 2 * 0.01
        // The camera rests on the side the other Macs are on, which is the
        // side this Mac's cabled receptacles face.
        var away = SIMD3<Double>(0, 0, 0)
        for mac in macs where !mac.isHome { away += SIMD3(mac.centre.x, 0, mac.centre.z) }
        // A rack alone is seen from behind, where its receptacles are.
        restingYaw = (simd_length(away) > 1 ? atan2(away.x, away.z) : .pi)
            - Self.restingOffset
    }

    /// The width the sidebar leaves of the stage.
    private var clearWidth: Double { max(viewport.width - trailingReserve, 1) }

    /// The middle of what the sidebar leaves, from the view's middle.
    private var restingShift: SIMD2<Double> { SIMD2(-trailingReserve / 2, 0) }

    var fitDistance: Double {
        let aspect = viewport.height > 0 ? clearWidth / viewport.height : 1
        let horizontal = StageMath.horizontalFieldOfView(
            vertical: Self.verticalFieldOfView, aspect: aspect)
        let narrow = min(horizontal, Self.verticalFieldOfView)
        return boundsRadius / sin(narrow / 2) * 0.92
    }

    private var dollyRange: (minimum: Double, maximum: Double) {
        (minimum: max(fitDistance * 0.22, 0.12), maximum: fitDistance * 1.7)
    }

    private func clampPitch(_ pitch: Double) -> Double {
        min(max(pitch, Self.minimumPitch), Self.maximumPitch)
    }

    func orbit(deltaX: Double, deltaY: Double) {
        arc = nil
        yaw -= deltaX * 0.008
        pitch = clampPitch(pitch + deltaY * 0.006)
        inputPending = true
        surface?.setNeedsFrames()
    }

    func dolly(by scroll: Double) {
        arc = nil
        radius = StageMath.clamp(radius * (1 + scroll * 0.0015), dollyRange)
        inputPending = true
        surface?.setNeedsFrames()
    }

    /// Moves the stage across the view with the pointer: the pivot is drawn
    /// that much further from the middle, and the stage still turns and
    /// zooms about it there. It stays inside the view.
    func pan(deltaX: Double, deltaY: Double) {
        arc = nil
        shift = clampShift(shift + SIMD2(deltaX, deltaY))
        inputPending = true
        surface?.setNeedsFrames()
    }

    private func clampShift(_ shift: SIMD2<Double>) -> SIMD2<Double> {
        let half = SIMD2(viewport.width / 2, viewport.height / 2)
        return simd_clamp(shift, -half, half)
    }

    func turn(by angle: Double) {
        var turned = pose
        turned.yaw += angle
        animate(to: turned, duration: Self.turnDuration)
    }

    /// The whole stage from the resting angle, or, with a Mac open, that
    /// Mac from its own angle again.
    private func fit(model: PortsStageModel) {
        if let focus = model.focus, let focused = focusPose(focus, topology: model.topology) {
            animate(to: focused, duration: Self.turnDuration)
            return
        }
        animate(
            to: Pose(
                pivot: boundsCentre,
                yaw: yaw + StageMath.shortestAngleDelta(from: yaw, to: restingYaw),
                pitch: Self.restingPitch, radius: fitDistance, shift: restingShift),
            duration: Self.turnDuration)
    }

    /// The window changed size: a stage that was framed stays framed, and a
    /// Mac that is open stays in the middle of what its panel leaves.
    func reframe(previousViewport: CGSize, model: PortsStageModel) {
        guard root != nil, viewport.width > 1, viewport.height > 1 else { return }
        let current = viewport
        viewport = previousViewport
        let previousFit = fitDistance
        viewport = current
        /// A distance that framed the stage frames it again at the new size.
        func reframed(_ distance: Double) -> Double {
            StageMath.clamp(abs(distance - previousFit) < 1e-6 ? fitDistance : distance, dollyRange)
        }
        if var back = home {
            back.radius = reframed(back.radius)
            back.shift = clampShift(back.shift)
            home = back
        }
        if let focus = handledFocus,
           let focused = focusPose(focus, topology: model.topology, keepingSide: true) {
            // Wherever a glide had got to, the open Mac is where it belongs
            // at the new size.
            arc = nil
            pose = focused
        } else {
            radius = reframed(radius)
            shift = clampShift(shift)
        }
        inputPending = true
        surface?.setNeedsFrames()
    }

    /// How long Fit and a turn of the stage take.
    private static let turnDuration = 0.6
    /// How long the camera takes to open a Mac and to come back from one.
    static let glideDuration = 0.4
    /// How far off square to a Mac's cabled face the camera opens it, so
    /// its top and that face are both seen.
    private static let focusOffset = 0.55
    /// How much room round an open Mac the camera leaves, as a share of the
    /// distance that would just fit it.
    private static let focusRoom = 2.1
    /// How far inside the window's edges the other Macs round an open one
    /// are drawn.
    private static let edgeMargin = 12.0

    private func animate(to destination: Pose, duration: Double) {
        let from = pose
        var to = destination
        to.yaw = from.yaw + StageMath.shortestAngleDelta(from: from.yaw, to: destination.yaw)
        to.pitch = clampPitch(to.pitch)
        guard !appearance.reduceMotion, duration > 0 else {
            // Reduce Motion cuts to the place instead of gliding there.
            arc = nil
            pose = to
            inputPending = true
            surface?.setNeedsFrames()
            return
        }
        arc = Arc(from: from, to: to, duration: duration)
        surface?.setNeedsFrames()
    }

    // MARK: - Focus

    /// Where the camera stands to show what `focus` names: its Mac three
    /// quarters on, from above, square to the face its cables are on — or,
    /// for a port, the face the port is on — and in the middle of what a
    /// docked panel leaves of the stage.
    /// - Parameter keepingSide: the Mac is open already and stays open: it is
    ///   seen from the side the camera is on, so a resize or a new layout
    ///   never swings the camera round it.
    private func focusPose(
        _ focus: PortsStageFocus, topology: PortsStageTopology, keepingSide: Bool = false
    ) -> Pose? {
        let macID: PortsStageMac.ID?
        var faceYaw: Double?
        switch focus {
        case .mac(let id):
            macID = id
        case .port(let id):
            macID = topology.mac(of: id)?.id
            if let node = nodes[id] {
                let normal = node.root.convert(direction: SIMD3<Float>(0, 0, 1), to: nil)
                faceYaw = atan2(Double(normal.x), Double(normal.z))
            }
        }
        guard let mac = macs.first(where: { $0.id == macID }) else { return nil }
        let isThisMac = topology.thisMac?.id == mac.id
        if faceYaw == nil {
            // This Mac is seen from the side its cables leave from, which is
            // where the camera rests; another Mac from the face it turns to
            // this Mac.
            faceYaw = isThisMac || mac.facing == nil
                ? restingYaw + Self.restingOffset
                : mac.yaw + StageSceneBuilder.yaw(for: mac.facing ?? .back)
        }
        let face = faceYaw ?? restingYaw
        let left = face - Self.focusOffset, right = face + Self.focusOffset
        let nearer = abs(StageMath.shortestAngleDelta(from: yaw, to: left))
            <= abs(StageMath.shortestAngleDelta(from: yaw, to: right)) ? left : right
        let farther = nearer == left ? right : left

        let reserve = isThisMac && focus == .mac(mac.id) ? 0 : panelReserve
        let clear = max(clearWidth - reserve, 1)
        let horizontal = StageMath.horizontalFieldOfView(
            vertical: Self.verticalFieldOfView,
            aspect: viewport.height > 0 ? clear / viewport.height : 1)
        let narrow = min(horizontal, Self.verticalFieldOfView)
        let sphere = (mac.across * mac.across + mac.height * mac.height).squareRoot() / 2 * 0.01
        let distance = StageMath.clamp(
            sphere / sin(narrow / 2) * Self.focusRoom, dollyRange)
        let centre = SIMD3(
            StageMesh.metres(mac.centre.x), StageMesh.metres(mac.centre.y + mac.height * 0.45),
            StageMesh.metres(mac.centre.z))
        // Each view moves up or down, and then stands back, as far as it
        // must for the other Macs to be drawn inside the window and clear of
        // the sidebar, though no further back than a zoom can go.
        // Of the two three-quarter views, the one that keeps the Mac nearer,
        // or of two alike, the one nearer the camera now.
        let others = macs.filter { $0.id != mac.id }.flatMap(corners(of:))
        let views = (keepingSide ? [nearer] : [nearer, farther]).map { yaw in
            clearing(
                others, keeping: corners(of: mac),
                from: Pose(
                    pivot: centre, yaw: yaw, pitch: Self.restingPitch, radius: distance,
                    shift: SIMD2((reserve - trailingReserve) / 2, 0)),
                limit: dollyRange.maximum)
        }
        return views.count > 1 && views[1].radius < views[0].radius ? views[1] : views[0]
    }

    /// The corners of the box a Mac stands in, in the world: its top's
    /// corners and the floor under them.
    private func corners(of mac: PlacedMac) -> [SIMD3<Float>] {
        let toWorld = mac.body.transformMatrix(relativeTo: nil)
        return mac.crown.flatMap { corner in
            [corner, SIMD3(corner.x, 0, corner.z)].map { point in
                let world = toWorld * SIMD4(point, 1)
                return SIMD3(world.x, world.y, world.z)
            }
        }
    }

    /// The nearest `pose` can stand for every one of `others` in front of
    /// the camera to be drawn inside what the sidebar leaves of the stage,
    /// with a margin and room above for a name: at each distance, from its
    /// own to `limit` at most, it first moves up or down as little as that
    /// takes, as long as `own` stays inside too.
    private func clearing(
        _ others: [SIMD3<Float>], keeping own: [SIMD3<Float>], from pose: Pose, limit: Double
    ) -> Pose {
        let margin = Self.edgeMargin, room = Double(PortsStageMetrics.nameHeight)
        let frame = CGRect(
            x: margin, y: margin + room, width: clearWidth - margin * 2,
            height: viewport.height - margin * 2 - room)
        func drawn(_ points: [SIMD3<Float>], from view: Pose) -> [CGPoint] {
            let (eye, target) = rig(view)
            return points.compactMap {
                StageMath.project(
                    $0, camera: eye, target: target,
                    verticalFieldOfView: Self.verticalFieldOfView, viewport: viewport)
            }
        }
        var view = pose
        while true {
            view.shift = pose.shift
            // A point moves on screen as far as the view's middle does, and
            // further the nearer it is: a few steps settle it.
            for _ in 0..<3 {
                let heights = drawn(others + own, from: view).map(\.y)
                guard let top = heights.min(), let bottom = heights.max() else { break }
                // Any move from `least` to `most` keeps them all inside;
                // none does where they are too tall for this distance.
                let least = frame.minY - top, most = frame.maxY - bottom
                guard least <= most else { break }
                let move = min(max(0, least), most)
                guard abs(move) >= 0.5 else { break }
                view.shift.y += move
            }
            if drawn(others, from: view).allSatisfy(frame.contains) || view.radius >= limit {
                return view
            }
            view.radius = min(view.radius * 1.05, limit)
        }
    }

    /// Turns the camera to what the model has open, and back to where it
    /// was when the model closes it.
    private func follow(model: PortsStageModel) {
        let wanted = model.focus
        guard wanted != handledFocus else { return }
        let previous = handledFocus
        handledFocus = wanted
        if let wanted {
            guard let focused = focusPose(wanted, topology: model.topology) else { return }
            // The way back is to where the camera was before the first
            // Mac opened: another opened from an open one glides on from it.
            if previous == nil { home = arc?.to ?? pose }
            animate(to: focused, duration: Self.glideDuration)
        } else if let home {
            self.home = nil
            animate(to: home, duration: Self.glideDuration)
        }
    }

    /// Where the camera stands for a pose, and what it looks at: the
    /// pivot's place on screen, `shift` points right of and below the
    /// middle, is that of the point it looks at, moved across its view.
    private func rig(_ pose: Pose) -> (eye: SIMD3<Float>, target: SIMD3<Float>) {
        var target = pose.pivot
        if pose.shift != .zero, viewport.height > 0 {
            let along = pose.shift
                * (2 * tan(Self.verticalFieldOfView / 2) / viewport.height * pose.radius)
            let right = SIMD3<Float>(Float(cos(pose.yaw)), 0, Float(-sin(pose.yaw)))
            let up = SIMD3<Float>(
                Float(-sin(pose.yaw) * sin(pose.pitch)), Float(cos(pose.pitch)),
                Float(-cos(pose.yaw) * sin(pose.pitch)))
            target = pose.pivot - right * Float(along.x) + up * Float(along.y)
        }
        let eye = StageMath.orbitPosition(
            target: target, yaw: pose.yaw, pitch: pose.pitch, radius: pose.radius)
        return (eye, target)
    }

    private var target: SIMD3<Float> { rig(pose).target }

    private var eye: SIMD3<Float> { rig(pose).eye }

    private func place() {
        let eye = eye
        camera.look(at: target, from: eye, relativeTo: nil)
        lightRig?.orientation = simd_quatf(angle: Float(yaw), axis: SIMD3(0, 1, 0))
    }

    // MARK: - Picking

    /// The receptacle under a point of the stage view, if there is one.
    func portID(at point: CGPoint) -> PortsStagePort.ID? {
        let eye = eye
        guard
            let direction = StageMath.ray(
                through: point, camera: eye, target: target,
                verticalFieldOfView: Self.verticalFieldOfView, viewport: viewport)
        else { return nil }
        var best: (id: String, distance: Double)?
        for node in nodes.values {
            guard
                let box = node.proxy.components[CollisionComponent.self]?.shapes.first?.bounds
            else { continue }
            let toProxy = node.proxy.transformMatrix(relativeTo: nil).inverse
            let origin = toProxy * SIMD4(eye, 1)
            let heading = toProxy * SIMD4(direction, 0)
            guard
                StageMath.rayHit(
                    origin: SIMD3(origin.x, origin.y, origin.z),
                    direction: SIMD3(heading.x, heading.y, heading.z),
                    boxMin: box.min, boxMax: box.max) != nil
            else { continue }
            // A receptacle on the far side of its chassis is not one the
            // pointer can be on.
            let normal = node.root.convert(direction: SIMD3<Float>(0, 0, 1), to: nil)
            guard simd_dot(normal, direction) < 0 else { continue }
            let projected = StageMath.project(
                node.proxy.position(relativeTo: nil), camera: eye, target: target,
                verticalFieldOfView: Self.verticalFieldOfView, viewport: viewport)
            let distance = projected.map { Double(hypot($0.x - point.x, $0.y - point.y)) }
                ?? .infinity
            if let current = best, current.distance <= distance { continue }
            best = (node.id, distance)
        }
        return best?.id
    }

    /// The Mac under a point of the stage view, if there is one: the
    /// nearest whose box the point's ray goes through.
    func macID(at point: CGPoint) -> PortsStageMac.ID? {
        let eye = eye
        guard
            let direction = StageMath.ray(
                through: point, camera: eye, target: target,
                verticalFieldOfView: Self.verticalFieldOfView, viewport: viewport)
        else { return nil }
        var best: (id: PortsStageMac.ID, distance: Float)?
        for mac in macs {
            // The box its top's corners and the floor under them make, in
            // the Mac's own space.
            let xs = mac.crown.map(\.x), zs = mac.crown.map(\.z)
            guard let lowX = xs.min(), let highX = xs.max(),
                  let lowZ = zs.min(), let highZ = zs.max()
            else { continue }
            let top = mac.crown.map(\.y).max() ?? StageMesh.metres(mac.height)
            let toMac = mac.body.transformMatrix(relativeTo: nil).inverse
            let origin = toMac * SIMD4(eye, 1)
            let heading = toMac * SIMD4(direction, 0)
            guard
                let distance = StageMath.rayHit(
                    origin: SIMD3(origin.x, origin.y, origin.z),
                    direction: SIMD3(heading.x, heading.y, heading.z),
                    boxMin: SIMD3(lowX, 0, lowZ), boxMax: SIMD3(highX, top, highZ))
            else { continue }
            if let current = best, current.distance <= distance { continue }
            best = (mac.id, distance)
        }
        return best?.id
    }

    // MARK: - Frames

    /// Brings the scene up to date for one frame.
    ///
    /// - Returns: whether anything is still moving, so another frame is owed.
    func update(deltaTime: TimeInterval, model: PortsStageModel) -> Bool {
        var moving = false
        inputPending = false

        follow(model: model)
        if model.fitToken != handledFitToken {
            handledFitToken = model.fitToken
            fit(model: model)
        }
        if var current = arc {
            current.elapsed += deltaTime
            let t = min(current.elapsed / current.duration, 1)
            let eased = StageMath.easeInOut(t)
            let from = current.from, to = current.to
            pose = Pose(
                pivot: from.pivot + (to.pivot - from.pivot) * Float(eased),
                yaw: from.yaw + (to.yaw - from.yaw) * eased,
                pitch: from.pitch + (to.pitch - from.pitch) * eased,
                radius: from.radius + (to.radius - from.radius) * eased,
                shift: from.shift + (to.shift - from.shift) * eased)
            arc = t >= 1 ? nil : current
            if arc != nil { moving = true }
        }

        apply(model: model)
        place()
        project(model: model)
        return moving
    }

    /// The rings, plugs and cables for the state the model holds.
    private func apply(model: PortsStageModel) {
        for mac in model.topology.macs {
            if faint[mac.id] != mac.isAway,
               let body = macs.first(where: { $0.id == mac.id })?.body {
                faint[mac.id] = mac.isAway
                if mac.isAway {
                    body.components.set(OpacityComponent(opacity: Self.awayOpacity))
                } else {
                    body.components.remove(OpacityComponent.self)
                }
            }
            for port in mac.ports {
                guard let node = nodes[port.id] else { continue }
                let cabled = port.state != .noCable
                if node.stub.isEnabled != cabled { node.stub.isEnabled = cabled }
                guard node.isThunderbolt else { continue }
                let selected = model.selectedPortID == port.id
                Self.show(node, .ready, port.state == .carrying)
                Self.show(node, .drift, port.state == .off || port.state == .notPaired)
                Self.show(node, .selection, selected)
                Self.show(node, .hover, model.hoveredPortID == port.id && !selected)
            }
        }
        for cable in cables {
            // The busier of the Macs it goes to sets how bright it is.
            let step = cable.farMacs.compactMap { model.traffic[$0] }.max() ?? 0
            if cable.step != step {
                cable.step = step
                cable.lit.model?.materials = [UnlitMaterial(color: Self.litColor(step: step))]
            }
            guard !cable.isEthernet else { continue }
            let style = model.topology.cables.first { $0.id == cable.id }?.style ?? .off
            let carrying = style == .carrying
            let dashed = style == .notPaired || style == .reconnecting
            if cable.lit.isEnabled != carrying { cable.lit.isEnabled = carrying }
            let off = style == .off || (dashed && cable.dashed == nil)
            if cable.unlit.isEnabled != off { cable.unlit.isEnabled = off }
            guard let dashes = cable.dashed else { continue }
            if dashes.isEnabled != dashed { dashes.isEnabled = dashed }
            if dashed, cable.dashedStyle != style {
                cable.dashedStyle = style
                dashes.model?.materials = [UnlitMaterial(
                    color: style == .reconnecting ? Self.reconnectingColor : Self.notPairedColor)]
            }
        }
    }

    private static func show(_ node: StageReceptacleNode, _ role: StageRingRole, _ on: Bool) {
        guard let layer = node.layers[role], layer.isEnabled != on else { return }
        layer.isEnabled = on
        layer.components.set(OpacityComponent(opacity: on ? 1 : 0))
    }

    private func project(model: PortsStageModel) {
        let eye = eye
        func point(_ world: SIMD3<Float>) -> CGPoint? {
            StageMath.project(
                world, camera: eye, target: target,
                verticalFieldOfView: Self.verticalFieldOfView, viewport: viewport
            ).map { CGPoint(x: ($0.x * 2).rounded() / 2, y: ($0.y * 2).rounded() / 2) }
        }
        var receptacles: [PortsStagePort.ID: CGPoint] = [:]
        for id in [model.selectedPortID, model.hoveredPortID].compactMap({ $0 }) {
            guard let node = nodes[id] else { continue }
            if let place = point(node.root.position(relativeTo: nil)) { receptacles[id] = place }
        }
        if projection.receptacles != receptacles { projection.receptacles = receptacles }
        var names: [PortsStageMac.ID: PortsStageProjection.Anchor] = [:]
        for mac in macs {
            // Over the middle of the Mac as it is seen, and above the highest
            // point of it on screen, from whatever angle that is. A Mac with
            // another standing on it has no top to see: its name goes beside
            // it.
            let drop = SIMD3<Float>(0, StageMesh.metres(mac.height), 0)
            let outline = mac.isCovered ? mac.crown + mac.crown.map { $0 - drop } : mac.crown
            let corners = outline.compactMap {
                point(mac.body.convert(position: $0, to: nil))
            }
            guard corners.count == outline.count,
                  let top = corners.map(\.y).min(), let bottom = corners.map(\.y).max(),
                  let left = corners.map(\.x).min(), let right = corners.map(\.x).max()
            else { continue }
            let distance = simd_distance(eye, mac.body.position(relativeTo: nil))
            names[mac.id] = mac.isCovered
                ? .init(
                    point: CGPoint(x: left, y: (top + bottom) / 2), isBeside: true,
                    distance: distance)
                : .init(
                    point: CGPoint(x: (left + right) / 2, y: top), isBeside: false,
                    distance: distance)
        }
        if projection.macs != names { projection.macs = names }
    }

    /// The scene as it stands for a model, with no frame loop: for a picture
    /// rendered off screen.
    func settle(model: PortsStageModel) {
        if let focus = model.focus, let focused = focusPose(focus, topology: model.topology) {
            handledFocus = focus
            pose = focused
        }
        apply(model: model)
        place()
        project(model: model)
    }
}
