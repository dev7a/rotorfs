//
//  MacModelCatalogue.swift
//
//  The chassis the stage draws for a Mac's model code, and the receptacle
//  the scene builder is handed. The model table and the port faces are in
//  Service/RotorFSThunderboltPorts.swift, which the Agent reads too.
//

import Foundation

extension MacModelCatalogue {
    /// The chassis for a model code, or nil for a Mac the catalogue cannot
    /// draw.
    static func chassis(forModelCode code: String?) -> Chassis? {
        guard let code, let archetype = archetypes[code] else { return nil }
        return ReceptacleCatalogue.chassis(for: archetype)
    }
}

/// One receptacle handed to the scene builder: which hole it is.
struct StagePort: Identifiable, Equatable, Sendable {
    /// Unique on the whole stage: the Mac's id and the receptacle's.
    let id: String
    var face: PortFace
}
