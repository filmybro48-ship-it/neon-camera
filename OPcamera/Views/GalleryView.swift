import SwiftUI

public struct GalleryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedManifest: AGCaptureManifestV4? = nil

    private let columns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4)
    ]

    public init() {}

    public var body: some View {
        NavigationStack {
            Group {
                if appState.vaultManifests.isEmpty {
                    ContentUnavailableView(
                        "OPcamera Vault Empty",
                        systemImage: "camera.aperture",
                        description: Text("Captured Process Zero RAW, HDR+, Night Sight, and Portrait photos are stored non-destructively here.")
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(appState.vaultManifests) { manifest in
                                Button {
                                    selectedManifest = manifest
                                } label: {
                                    VaultThumbCell(manifest: manifest, vault: appState.vaultEngine)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(4)
                    }
                }
            }
            .navigationTitle("OPcamera Vault (\(appState.vaultManifests.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .fullScreenCover(item: $selectedManifest) { manifest in
                PhotoEditorView(manifest: manifest)
                    .environmentObject(appState)
            }
        }
    }
}

private struct VaultThumbCell: View {
    let manifest: AGCaptureManifestV4
    let vault: AGPhotoLibraryEngine

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let data = vault.loadThumbnailData(for: manifest), let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(height: 132)
                    .clipped()
            } else {
                Rectangle()
                    .fill(Color.gray.opacity(0.25))
                    .frame(height: 132)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }

            Text(manifest.modeBadgeLabel)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.75))
                .foregroundStyle(.yellow)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
