import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

/// Dark translucent HUD for pan/tilt cameras. Pure value-in / closure-out view.
struct PtzControlOverlay: View {
    let cameraName: String
    let supportsHdZoom: Bool
    /// False while a sleeping battery camera cannot act on PTZ commands.
    var isInteractive: Bool = true
    /// Shown as a "Wake" button on the not-interactive notice when the camera can be woken.
    var onWake: (() -> Void)?
    let isHdZoomActive: Bool
    let digitalZoomScale: CGFloat
    let ptzSpeed: UInt8
    let presetLabels: [String: String]
    let activePresetId: String?
    let isSweeping: Bool
    let feedbackMessage: String?
    let feedbackIsError: Bool
    let highlightedDirection: PtzDirection?
    let virtualPositionText: String?

    let onStep: (PtzDirection) -> Void
    let onStop: () -> Void
    let onPreset: (String) -> Void
    let onSweep360: () -> Void
    let onCalibrate: () -> Void
    let onSpeedChange: (UInt8) -> Void
    let onToggleHdZoom: () -> Void
    let onDigitalZoomChange: (CGFloat) -> Void
    let onResetDigitalZoom: () -> Void

    @State private var showingCalibrateConfirmation = false

    private static let presetIds = ["preset-1", "preset-2", "preset-3", "preset-4"]
    private static let zoomSteps: [CGFloat] = [1, 1.5, 2, 3]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !isInteractive { wakeNotice }
            Group {
                dPad
                    .frame(maxWidth: .infinity)
                speedControl
                presetGrid
                actionRow
                zoomSection
            }
            .disabled(!isInteractive)
            .opacity(isInteractive ? 1 : 0.45)
            if let feedbackMessage {
                feedbackLine(feedbackMessage)
            }
            Divider().overlay(Color.white.opacity(0.12))
            Text("←↑↓→ Pan/Tilt · 1–4 Presets · Space Stop · Esc Wall")
                .font(.system(size: 10, weight: .regular))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(2)
                .accessibilityLabel("Keyboard shortcuts: arrow keys pan and tilt, 1 to 4 presets, space stops, escape returns to the wall")
        }
        .padding(14)
        .frame(width: 280)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.black.opacity(0.72))
                )
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("PTZ controls for \(cameraName)")
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("PTZ · \(cameraName)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if let virtualPositionText {
                Text(virtualPositionText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
    }

    private var wakeNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(Color(red: 0.62, green: 0.70, blue: 1.0))
            Text("Wake camera to use PTZ")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(2)
            Spacer(minLength: 4)
            if let onWake {
                Button("Wake", action: onWake)
                    .buttonStyle(WallControlButtonStyle(prominent: true))
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: D-Pad

    private var dPad: some View {
        let size: CGFloat = 40
        return VStack(spacing: 4) {
            directionButton(.up, symbol: "chevron.up", label: "Tilt up", size: size)
            HStack(spacing: 4) {
                directionButton(.left, symbol: "chevron.left", label: "Pan left", size: size)
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(Color.red.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Stop camera movement (Space)")
                .accessibilityLabel("Stop")
                directionButton(.right, symbol: "chevron.right", label: "Pan right", size: size)
            }
            directionButton(.down, symbol: "chevron.down", label: "Tilt down", size: size)
        }
    }

    private func directionButton(_ direction: PtzDirection, symbol: String, label: String, size: CGFloat) -> some View {
        let isActive = highlightedDirection == direction
        return Button {
            onStep(direction)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(isActive ? Color.black : Color.white)
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isActive ? Color(red: 0.42, green: 0.86, blue: 0.78) : Color.white.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isActive ? Color.white.opacity(0.85) : Color.white.opacity(0.14),
                            lineWidth: isActive ? 1.5 : 0.5
                        )
                )
        }
        .buttonStyle(.plain)
        .help("\(label)")
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: Speed

    private var speedControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel("Speed")
            Picker(
                "Speed",
                selection: Binding(
                    get: { min(max(ptzSpeed, 1), 3) },
                    set: { onSpeedChange($0) }
                )
            ) {
                Text("1 Slow").tag(UInt8(1))
                Text("2 Normal").tag(UInt8(2))
                Text("3 Fast").tag(UInt8(3))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("PTZ movement speed")
            .accessibilityLabel("PTZ speed")
        }
    }

    // MARK: Presets

    private var presetGrid: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionLabel("Presets")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(Array(Self.presetIds.enumerated()), id: \.element) { index, id in
                    let isActive = activePresetId == id
                    let title = presetLabels[id].flatMap { $0.isEmpty ? nil : $0 } ?? "Preset \(index + 1)"
                    Button {
                        onPreset(id)
                    } label: {
                        Text(title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(isActive ? Color.black : Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isActive ? Color(red: 0.42, green: 0.86, blue: 0.78) : Color.white.opacity(0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.white.opacity(isActive ? 0.8 : 0.14), lineWidth: isActive ? 1.5 : 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Go to \(title) (\(index + 1))")
                    .accessibilityLabel("Go to \(title)")
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                }
            }
        }
    }

    // MARK: Actions

    private var actionRow: some View {
        HStack(spacing: 6) {
            Button(action: onSweep360) {
                HStack(spacing: 5) {
                    if isSweeping {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(isSweeping ? "Sweeping…" : "360° Sweep")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSweeping ? Color.orange.opacity(0.45) : Color.white.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .disabled(isSweeping)
            .help("Rotate the camera through a full 360° sweep")
            .accessibilityLabel(isSweeping ? "360 degree sweep in progress" : "360 degree sweep")

            Button {
                showingCalibrateConfirmation = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "scope")
                    Text("Calibrate")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .help("Recalibrate the PTZ motor (asks for confirmation)")
            .accessibilityLabel("Calibrate PTZ")
            .popover(isPresented: $showingCalibrateConfirmation, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Recalibrate PTZ motor?")
                        .font(.headline)
                    Text("The camera will move to its limits to re-learn its range. Presets may shift until it finishes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        // Safe choice is the keyboard default; the destructive action needs a deliberate click.
                        Button("Cancel", role: .cancel) { showingCalibrateConfirmation = false }
                            .keyboardShortcut(.cancelAction)
                            .buttonStyle(.borderedProminent)
                        Button("Recalibrate", role: .destructive) {
                            showingCalibrateConfirmation = false
                            onCalibrate()
                        }
                    }
                }
                .padding(14)
                .frame(width: 260)
            }
        }
    }

    // MARK: Zoom

    private var zoomSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Zoom")
            Button(action: onToggleHdZoom) {
                HStack(spacing: 6) {
                    Image(systemName: isHdZoomActive ? "viewfinder.circle.fill" : "viewfinder.circle")
                    Text("2K P2P Zoom")
                    Spacer(minLength: 4)
                    Text(isHdZoomActive ? "On" : "Off")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHdZoomActive ? Color.black.opacity(0.8) : .white.opacity(0.6))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHdZoomActive ? Color.black : Color.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(isHdZoomActive ? Color(red: 0.42, green: 0.86, blue: 0.78) : Color.white.opacity(0.12))
                )
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                .opacity(supportsHdZoom ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .disabled(!supportsHdZoom)
            .help(supportsHdZoom
                ? "Switch to the 2K peer-to-peer stream for sharper zoom"
                : "This camera does not support 2K P2P zoom")
            .accessibilityLabel("2K P2P zoom, \(isHdZoomActive ? "on" : "off")")

            HStack(spacing: 4) {
                ForEach(Self.zoomSteps, id: \.self) { step in
                    let isCurrent = abs(digitalZoomScale - step) < 0.01
                    Button {
                        onDigitalZoomChange(step)
                    } label: {
                        Text(Self.zoomLabel(step))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(isCurrent ? Color.black : Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isCurrent ? Color(red: 0.42, green: 0.86, blue: 0.78) : Color.white.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Digital zoom \(Self.zoomLabel(step))")
                    .accessibilityLabel("Digital zoom \(Self.zoomLabel(step))")
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
                if digitalZoomScale > 1.0 + 0.01 {
                    Button(action: onResetDigitalZoom) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.orange.opacity(0.45))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Reset digital zoom to 1×")
                    .accessibilityLabel("Reset digital zoom")
                }
            }
        }
    }

    private static func zoomLabel(_ scale: CGFloat) -> String {
        scale == scale.rounded() ? "\(Int(scale))×" : String(format: "%.1f×", Double(scale))
    }

    // MARK: Feedback

    private func feedbackLine(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            Text(message)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(feedbackIsError ? Color(red: 1.0, green: 0.55, blue: 0.45) : Color(red: 0.55, green: 0.92, blue: 0.62))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(feedbackIsError ? "Error: \(message)" : message)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(.white.opacity(0.5))
    }
}
