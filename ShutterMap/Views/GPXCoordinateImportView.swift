import SwiftUI

/// Keeps the document permission alive while the source sheet is open and
/// while the confirmed import reads it. The original document stays read-only.
final class GPXCoordinateImportRequest: Identifiable {
    let id = UUID()
    let url: URL
    private let accessedSecurityScope: Bool

    init(url: URL) {
        self.url = url
        accessedSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if accessedSecurityScope { url.stopAccessingSecurityScopedResource() }
    }
}

struct GPXCoordinateImportSelection {
    let request: GPXCoordinateImportRequest
    let coordinateSystem: CoordinateReferenceSystem
}

@MainActor
final class GPXCoordinateImportPresentation: ObservableObject {
    @Published var request: GPXCoordinateImportRequest?
    @Published private(set) var isChoosing = false
    private var confirmedSelection: GPXCoordinateImportSelection?

    @discardableResult
    func present(url: URL) -> Bool {
        guard !isChoosing else { return false }
        return present(GPXCoordinateImportRequest(url: url))
    }

    @discardableResult
    func present(_ request: GPXCoordinateImportRequest) -> Bool {
        guard !isChoosing else { return false }
        confirmedSelection = nil
        isChoosing = true
        self.request = request
        return true
    }

    func choose(_ coordinateSystem: CoordinateReferenceSystem) {
        guard let request else { return }
        confirmedSelection = GPXCoordinateImportSelection(
            request: request, coordinateSystem: coordinateSystem
        )
        self.request = nil
    }

    func cancel() {
        confirmedSelection = nil
        request = nil
    }

    func finishDismissal() -> GPXCoordinateImportSelection? {
        let selection = confirmedSelection
        confirmedSelection = nil
        request = nil
        isChoosing = false
        return selection
    }
}

struct GPXCoordinateImportView: View {
    let request: GPXCoordinateImportRequest
    let onImport: (CoordinateReferenceSystem) -> Void
    let onCancel: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var coordinateSystem: CoordinateReferenceSystem = .wgs84

    var body: some View {
        VStack(alignment: .leading, spacing: ShutterMapDesign.trackSectionSpacing) {
            ViewThatFits(in: .vertical) {
                selectionContent.fixedSize(horizontal: false, vertical: true)
                ScrollView { selectionContent }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: 420)

            importActions
        }
        .font(.body)
        .padding(ShutterMapDesign.sheetContentInset)
        .frame(idealWidth: 440, maxWidth: 520)
        .presentationSizing(.fitted)
    }

    private var selectionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("导入 GPX").font(.headline)
                Text(request.url.lastPathComponent)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("文件坐标系").font(.subheadline)
                ForEach(CoordinateReferenceSystem.allCases) { system in
                    Button {
                        coordinateSystem = system
                    } label: {
                        HStack(spacing: 12) {
                            Text(title(for: system))
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: coordinateSystem == system ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(coordinateSystem == system ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(coordinateSystem == system ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.07))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(coordinateSystem == system ? [.isSelected] : [])
                    .accessibilityIdentifier("gpx.coordinateSource.\(system.rawValue)")
                }
            }

            Text("标准 GPX 使用 WGS84。仅在文件来源明确标注时选择 GCJ-02 或 BD-09，不能只按国家选择。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if coordinateSystem != .wgs84 {
                Text("将近似转换为 WGS84 后导入，原文件保持不变。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("gpx.coordinateImport.approximation")
            }
        }
    }

    private var importActions: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stackedImportActions
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Spacer(minLength: 0)
                        cancelButton.fixedSize()
                        importButton.fixedSize()
                    }
                    stackedImportActions
                }
            }
        }
        .controlSize(.large)
    }

    private var stackedImportActions: some View {
        VStack(spacing: 12) {
            cancelButton.frame(maxWidth: .infinity)
            importButton.frame(maxWidth: .infinity)
        }
    }

    private var cancelButton: some View {
        Button("取消", role: .cancel, action: onCancel)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier("gpx.coordinateImport.cancel")
    }

    private var importButton: some View {
        Button("导入") { onImport(coordinateSystem) }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("gpx.coordinateImport.confirm")
    }

    private func title(for system: CoordinateReferenceSystem) -> String {
        switch system {
        case .wgs84: L10n.text("GPS / 标准 GPX")
        case .gcj02: L10n.text("GCJ-02（高德等）")
        case .bd09: L10n.text("BD-09（百度）")
        }
    }
}

private struct GPXCoordinateImportSheet: ViewModifier {
    @ObservedObject var presentation: GPXCoordinateImportPresentation
    let onDismiss: (GPXCoordinateImportSelection?) -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $presentation.request, onDismiss: {
            onDismiss(presentation.finishDismissal())
        }) { request in
            GPXCoordinateImportView(
                request: request,
                onImport: presentation.choose,
                onCancel: presentation.cancel
            )
            .id(request.id)
        }
    }
}

extension View {
    func gpxCoordinateImportSheet(
        presentation: GPXCoordinateImportPresentation,
        onDismiss: @escaping (GPXCoordinateImportSelection?) -> Void
    ) -> some View {
        modifier(GPXCoordinateImportSheet(presentation: presentation, onDismiss: onDismiss))
    }
}
