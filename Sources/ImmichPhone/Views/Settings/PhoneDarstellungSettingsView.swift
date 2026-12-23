import SwiftUI

/// Unterseite „Darstellung“: Farbschema & App-Icon, Navigation/Raster sowie Wiedergabe/HDR.
struct PhoneDarstellungSettingsView: View {
    @AppStorage(PhoneReiterWahl.startReiterSchluessel, store: AppEnvironment.defaults)
    private var startReiterRohwert: String = PhoneReiter.fotos.rawValue

    @AppStorage(PhoneDateScrollerMetrics.showsDateScrollerKey, store: AppEnvironment.defaults)
    private var showsDateScroller: Bool = true

    @AppStorage(PhoneLivePhotoController.stillDefaultsKey, store: AppEnvironment.defaults)
    private var livePhotosStill: Bool = false

    @AppStorage(HDRImageDecoder.enabledKey, store: AppEnvironment.defaults)
    private var showHDR = true

    private var colorwayStore: PhoneColorwayStore { PhoneColorwayStore.shared }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Colorway")
                        .font(.subheadline.weight(.medium))

                    HStack(spacing: 10) {
                        ForEach(PhoneColorway.allCases) { item in
                            let isSelected = colorwayStore.active == item
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    colorwayStore.select(item)
                                }
                            } label: {
                                VStack(spacing: 6) {
                                    PocketAlbumSymbol(groesse: 44, colorway: item)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 44 * 0.225, style: .continuous)
                                                .strokeBorder(isSelected ? item.accent : Color.clear, lineWidth: 2.5)
                                                .padding(-3)
                                        )
                                    Text(item.displayName)
                                        .font(.caption2.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? .primary : .secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.displayName)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 2)
                    .sensoryFeedback(.selection, trigger: colorwayStore.active)
                }

                Toggle(
                    String(localized: "Match App Icon"),
                    isOn: Binding(
                        get: { colorwayStore.syncAppIcon },
                        set: { colorwayStore.setSyncAppIcon($0) }
                    )
                )
            } header: {
                Text("Colorway & App Icon")
            }

            Section {
                Picker("First Tab", selection: $startReiterRohwert) {
                    Text("Photos").tag(PhoneReiter.fotos.rawValue)
                    Text("Albums").tag(PhoneReiter.alben.rawValue)
                }

                Toggle(
                    String(localized: "Date Scroller"),
                    isOn: $showsDateScroller
                )
            } header: {
                Text("Navigation & Grid")
            }

            Section {
                Toggle(
                    String(localized: "Play Live Photos when swiping"),
                    isOn: Binding(
                        get: { !livePhotosStill },
                        set: { livePhotosStill = !$0 }
                    )
                )

                Toggle(
                    String(localized: "HDR Photos (EDR)"),
                    isOn: $showHDR
                )
            } header: {
                Text("Playback")
            } footer: {
                Text("Plays a brief preview for Live Photos and enables HDR display. For Immich v4 HDR previews (including RAW), set the server preview format to JPEG or JPEG XL instead of WebP.")
                    .font(.caption)
            }
        }
        .navigationTitle("Display")
        .navigationBarTitleDisplayMode(.inline)
    }
}
