//
//  PortsPageView.swift
//
//  The window's page: the stage, where other Macs are opened by pointing
//  at them, and floating over its trailing edge the sidebar, which holds
//  this Mac's work. It takes plain values and the views the window draws
//  from its store, so it draws the same from the live store and from a
//  sample.
//

import SwiftUI

struct PortsPageView<Sidebar: View, MacPanel: View>: View {
    let model: PortsStageModel
    let readColor: Color
    let writeColor: Color
    /// Turns a port of this Mac on or off for folders.
    let setAllowed: (PortsStagePort.ID, Bool) -> Void
    /// The stage is dimmed while the service cannot say what is true.
    var isDimmed = false
    /// This Mac was opened from the keyboard on the stage: its work is the
    /// sidebar's.
    let focusSidebar: () -> Void
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let macPanel: (PortsStageMac) -> MacPanel

    static var sidebarWidth: CGFloat { PortsStageMetrics.sidebarWidth }

    var body: some View {
        PortsStageView(
            model: model, readColor: readColor,
            writeColor: writeColor, setAllowed: setAllowed,
            focusSidebar: focusSidebar, macPanel: macPanel,
            trailingReserve: PortsStageMetrics.sidebarReserve)
            .overlay {
                if isDimmed {
                    Rectangle().fill(.background.opacity(0.55))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            // The stage goes on under the sidebar, which floats on glass
            // like the panels, so a Mac that strays under it still shows.
            .overlay(alignment: .trailing) {
                let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                sidebar()
                    .frame(width: Self.sidebarWidth)
                    .frame(maxHeight: .infinity)
                    .clipShape(shape)
                    .portsGlass(in: shape)
                    .padding(PortsStageMetrics.panelInset)
            }
            .background(.background)
        .accessibilityIdentifier("ports-page")
    }
}

/// One of this Mac's ports in the sidebar: its name and what is on it,
/// which open its panel on the stage, and its switch. The two are two
/// controls, so VoiceOver's press on the row never turns the port off.
struct PortsListRow: View {
    let port: PortsStagePort
    let mac: PortsStageMac
    let setAllowed: (Bool) -> Void
    /// Opens the port's panel on the stage.
    let open: () -> Void

    var body: some View {
        HStack {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(port.name)
                    Text(PortsCopy.status(port: port, mac: mac))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityHint("Shows the port on the stage.")
            Spacer(minLength: 8)
            if mac.isThisMac, port.receptacle != nil {
                Toggle("Use \(port.name) for RotorFS", isOn: Binding(
                    get: { port.isAllowed }, set: { setAllowed($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

/// Another Mac in the sidebar's Other Macs list: its name, the line the
/// label over it on the stage says, and its rate. A row opens the same
/// panel as a click on the Mac: the list is the way to every Mac that
/// never needs the stage.
struct PortsOtherMacRow: View {
    let mac: PortsStageMac
    let rate: PortsRateText?
    let readColor: Color
    let writeColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(mac.name)
                .foregroundStyle(mac.isAway ? .secondary : .primary)
            if let status = mac.status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let rate {
                PortsRateLine(rate: rate, readColor: readColor, writeColor: writeColor)
                    .font(.caption.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}
