//
//  StageChassisGeometry.swift
//
//  What the stage needs on top of `Chassis`, and nothing more. Copied from
//  RDMALink, whose UX specification the section marks (§) in these files
//  refer to; that document is not in this repository.
//
//  The catalogue itself — proportions, hole positions, hole sizes, the
//  position names — is in `App/Ports/Catalogue`. Everything here is view
//  policy: how tall the machine reads, what the camera looks at, how big an
//  invisible click target has to be. None of it is a fact about a Mac.
//

import CoreGraphics
import Foundation

extension Chassis {
    /// A notebook is the chassis that has a lid; nothing else needs a shape
    /// enum, and one would only be a second way to ask the same question.
    var isNotebook: Bool { lid != nil }

    /// Everything drawn but never ringed, lit or selected.
    var scenery: [ChassisFeature] { features.filter { !$0.kind.isReceptacle } }

    /// True where a receptacle stands on its short edge — the desktops.
    ///
    /// Read off the receptacles rather than stored, because it is per-feature
    /// in the catalogue and the camera only ever needs the machine's answer.
    var hasVerticalReceptacles: Bool { receptacles.first?.isVertical ?? true }

    /// How tall the machine reads: the body, or the standing lid on a notebook.
    var visibleHeight: Double {
        guard let lid else { return height }
        return height + lid.depth * sin(lid.openAngle * .pi / 180)
    }

    /// The point the camera looks at, in centimetres above the ground plane.
    var focus: Double {
        isNotebook ? visibleHeight * 0.40 : height * 0.48
    }

    /// The footprint's circumcircle: the machine's silhouette from any yaw.
    var footprintAcross: Double { (width * width + depth * depth).squareRoot() }

    /// How far an open lid leans back past the hinge, in centimetres; 0 on a
    /// chassis with no lid, or a lid that does not open past upright.
    var lidLean: Double {
        guard let lid else { return 0 }
        return max(0, -cos(lid.openAngle * .pi / 180)) * lid.depth
    }

    // MARK: §S8's ghost drawn as a chosen model

    /// UX_SPEC §S8: "the face a cable usually goes into — the back of a Mac
    /// Studio or a Mac mini, the left side of a MacBook Pro". Read off the
    /// catalogue rather than listed per archetype: it is the first face in
    /// §4.7's order that carries a Thunderbolt receptacle, which is exactly
    /// those three.
    var usualCableFace: PortFace? {
        faces.first { face in features(on: face).contains { $0.kind == .thunderbolt } }
    }

    /// §S8: the far port on a ghost drawn as this chassis — "that model's
    /// Thunderbolt port nearest this Mac on the face a cable usually goes
    /// into". The ghost settles on the trailing side with that face turned the
    /// way this Mac's port faces, so the side nearest this Mac is the viewer's
    /// left as they look at the face: the Thunderbolt receptacle with the
    /// smallest `u` there. `Back, far left` on a Mac Studio, `Back, left` on a
    /// Mac mini, `Left side, rear` on a MacBook Pro.
    var ghostPort: ChassisFeature? {
        guard let face = usualCableFace else { return nil }
        return features(on: face).filter { $0.kind == .thunderbolt }.min { $0.u < $1.u }
    }
}

extension ChassisFeature {
    /// UX_SPEC §8.4: the invisible collider around a receptacle, in
    /// centimetres.
    ///
    /// The floor is what decides it. A Mac Studio's back row is 0.985 cm
    /// apart, and a proxy kept inside that gap reads 17.7 pt across at the
    /// resting distance — under §8.4's 24 × 24 pt at the pose the app opens
    /// in. So the proxy is allowed past the pitch, neighbouring proxies
    /// overlap, and ``PortsStageScene/portID(at:)`` resolves the overlap by
    /// taking the nearest projected centre to the pointer. That makes the
    /// real target the cell around each receptacle, which is never narrower
    /// than the pitch and has no dead band in it.
    var colliderSize: CGSize { Self.colliderSize(of: kind, vertical: isVertical) }

    /// 1.6 cm is what holds §8.4's floor at the resting pose on every desktop
    /// chassis in the catalogue, in every stage RDMALink's window can
    /// produce — its 58 / 42 split and 460 pt minimum stage — without pulling
    /// the camera in off the fit distance at all. The padded opening is used
    /// wherever it is already larger.
    static let minimumCollider = 1.6

    static func colliderSize(of kind: FeatureKind, vertical: Bool) -> CGSize {
        let opening = vertical ? kind.opening.rotated : kind.opening
        return CGSize(
            width: max(opening.width + 0.55, minimumCollider),
            height: max(opening.height + 0.70, minimumCollider)
        )
    }
}
