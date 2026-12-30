import SwiftUI
import MapKit
import Darwin

@_silgen_name("jbroot")
func jbroot(_ path: UnsafePointer<CChar>) -> UnsafePointer<CChar>

@main
struct GeoShimCompanionApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct SavedPlace: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var address: String
    var latitude: Double
    var longitude: Double
}

@MainActor
class LocationSearchViewModel: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var query: String = "" {
        didSet {
            if query.trimmingCharacters(in: .whitespaces).isEmpty { results = [] }
            else { completer.queryFragment = query }
        }
    }
    @Published var results: [MKLocalSearchCompletion] = []
    @Published var savedPlaces: [SavedPlace] = []
    @Published var statusText: String = "Ready"
    @Published var isSpoofing: Bool = false
    @Published var activeCoordinate: String = "None"
    @Published var pendingSavePlace: SavedPlace?
    @Published var customSaveName: String = ""

    private let completer = MKLocalSearchCompleter()
    private let storageKey = "GeoShimSavedPlaces_v1"

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
        loadSavedPlaces()
        refreshStatus()
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        Task { @MainActor in self.results = completer.results }
    }
    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {}

    func selectSearchResult(_ completion: MKLocalSearchCompletion, saveAfter: Bool) {
        let request = MKLocalSearch.Request(completion: completion)
        MKLocalSearch(request: request).start { response, _ in
            guard let item = response?.mapItems.first else { return }
            let coord = item.placemark.coordinate
            let title = completion.title
            let subtitle = completion.subtitle.isEmpty ? title : "\(title), \(completion.subtitle)"
            Task { @MainActor in
                if saveAfter {
                    self.customSaveName = title
                    self.pendingSavePlace = SavedPlace(name: title, address: subtitle, latitude: coord.latitude, longitude: coord.longitude)
                } else {
                    self.spoof(lat: coord.latitude, lon: coord.longitude, label: title)
                    self.query = ""
                    self.results = []
                }
            }
        }
    }

    func confirmSavePending() {
        guard var place = pendingSavePlace else { return }
        let trimmed = customSaveName.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { place.name = trimmed }
        savedPlaces.insert(place, at: 0)
        persistSavedPlaces()
        pendingSavePlace = nil
        query = ""
        results = []
    }

    func deleteSaved(at offsets: IndexSet) {
        savedPlaces.remove(atOffsets: offsets)
        persistSavedPlaces()
    }

    func spoof(lat: Double, lon: Double, label: String) {
        let latStr = String(format: "%.6f", lat)
        let lonStr = String(format: "%.6f", lon)
        runGeoShim(args: ["start", "-x", latStr, "-y", lonStr])
        isSpoofing = true
        activeCoordinate = "\(label) (\(latStr), \(lonStr))"
        statusText = "Spoofing active"
    }

    func stopSpoofing() {
        runGeoShim(args: ["stop"])
        isSpoofing = false
        activeCoordinate = "None"
        statusText = "Stopped (Real GPS)"
    }

    func refreshStatus() {
        let output = runGeoShim(args: ["status"])
        if output.lowercased().contains("active") || output.lowercased().contains("true") {
            isSpoofing = true
            statusText = "Spoofing active"
        }
    }

    @discardableResult
    private func runGeoShim(args: [String]) -> String {
        let binPath = String(cString: jbroot("/usr/bin/geoshim"))
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(binPath)]
        for arg in args { argv.append(strdup(arg)) }
        argv.append(nil)
        defer { for ptr in argv where ptr != nil { free(ptr) } }

        var pipefd: [Int32] = [0, 0]
        pipe(&pipefd)
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, pipefd[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, pipefd[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, pipefd[0])

        var pid: pid_t = 0
        let status = posix_spawn(&pid, binPath, &fileActions, nil, &argv, environ)
        close(pipefd[1])

        var output = ""
        if status == 0 {
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = read(pipefd[0], &buffer, buffer.count)
                if count <= 0 { break }
                output += String(decoding: buffer[0..<count], as: UTF8.self)
            }
            var exitStatus: Int32 = 0
            waitpid(pid, &exitStatus, 0)
        }
        close(pipefd[0])
        posix_spawn_file_actions_destroy(&fileActions)
        return output
    }

    private func persistSavedPlaces() {
        if let data = try? JSONEncoder().encode(savedPlaces) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func loadSavedPlaces() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([SavedPlace].self, from: data) {
            savedPlaces = decoded
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = LocationSearchViewModel()

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle().fill(vm.isSpoofing ? Color.green : Color.gray).frame(width: 10, height: 10)
                                Text(vm.statusText).font(.headline)
                            }
                            Text(vm.activeCoordinate).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if vm.isSpoofing {
                            Button("Stop") { vm.stopSpoofing() }.buttonStyle(.borderedProminent).tint(.red)
                        }
                    }.padding(.vertical, 4)
                }

                Section(header: Text("Search Address or Place")) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("Enter address, city, or landmark...", text: $vm.query).autocorrectionDisabled()
                        if !vm.query.isEmpty {
                            Button { vm.query = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                            }
                        }
                    }
                    ForEach(vm.results, id: \.self) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.body)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle).font(.caption).foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            Button { vm.selectSearchResult(item, saveAfter: true) } label: {
                                Image(systemName: "bookmark.fill").foregroundColor(.orange)
                            }.buttonStyle(.borderless).padding(.horizontal, 6)
                            Button("Go") { vm.selectSearchResult(item, saveAfter: false) }.buttonStyle(.borderedProminent)
                        }
                    }
                }

                Section(header: Text("Saved Locations")) {
                    if vm.savedPlaces.isEmpty {
                        Text("Search an address above and tap the bookmark icon to save it here.")
                            .font(.subheadline).foregroundColor(.secondary)
                    } else {
                        ForEach(vm.savedPlaces) { place in
                            Button { vm.spoof(lat: place.latitude, lon: place.longitude, label: place.name) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(place.name).font(.headline).foregroundColor(.primary)
                                        Text(place.address).font(.caption).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "location.fill").foregroundColor(.blue)
                                }
                            }
                        }.onDelete(perform: vm.deleteSaved)
                    }
                }
            }
            .navigationTitle("GeoShim")
            .alert("Save Location", isPresented: Binding(get: { vm.pendingSavePlace != nil }, set: { if !$0 { vm.pendingSavePlace = nil } })) {
                TextField("Label (e.g. Home, Work)", text: $vm.customSaveName)
                Button("Save") { vm.confirmSavePending() }
                Button("Cancel", role: .cancel) { vm.pendingSavePlace = nil }
            } message: {
                Text("Give this location a nickname for quick access.")
            }
        }
    }
}
