import SwiftUI

struct RegionDataView: View {
    @State private var cities: [RegionLocalCity] = []
    @State private var isChecking = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                if cities.isEmpty {
                    Text("暂无城市数据")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(cities, id: \.id) { city in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(displayName(city))
                            Text("\(sizeText(city.totalBytes)) · \(dateText(city.updated))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for offset in offsets { RegionCatalog.shared.remove(id: cities[offset].id) }
                        reload()
                        RegionAssets.shared.reset()
                        NotificationCenter.default.post(name: .regionDataChanged, object: nil)
                    }
                }
            }
            Section {
                Button {
                    check()
                } label: {
                    HStack {
                        Text("检查更新")
                        Spacer()
                        if isChecking { ProgressView() }
                    }
                }
                .disabled(isChecking)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let message { Text(message) }
                    Text("地铁、隧道与路口数据 © OpenStreetMap 贡献者")
                }
            }
        }
        .navigationTitle("城市数据")
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .regionDataChanged)) { _ in reload() }
    }

    private func reload() {
        cities = RegionCatalog.shared.snapshot().cities.values.sorted { $0.id < $1.id }
    }

    private func displayName(_ city: RegionLocalCity) -> String {
        Locale.current.language.languageCode?.identifier == "zh" ? city.name : city.nameEn
    }

    private func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func dateText(_ time: TimeInterval) -> String {
        Date(timeIntervalSince1970: time).formatted(date: .abbreviated, time: .omitted)
    }

    private func check() {
        isChecking = true
        message = nil
        let location = LocationService.shared.location?.coordinate
        RegionDataService.shared.checkForUpdates(latitude: location?.latitude, longitude: location?.longitude) { ok in
            DispatchQueue.main.async {
                isChecking = false
                message = ok ? String(localized: "已是最新") : String(localized: "无法连接，稍后再试")
                reload()
            }
        }
    }
}
