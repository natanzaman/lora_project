import MapKit
import MeshKit
import SwiftUI

/// Crew members and my own dot on a map, with a "Where are you?" button per member.
struct MapTab: View {
    let model: AppModel
    @State private var position: MapCameraPosition = .automatic
    @State private var pingNotes: [UInt32: String] = [:]
    @State private var fitted = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Map(position: $position) {
                    ForEach(model.members) { member in
                        Annotation(member.name, coordinate: coordinate(member.lat, member.lng)) {
                            MemberPin(member: member)
                        }
                    }
                    if let me = model.myLocation {
                        Annotation("Me", coordinate: coordinate(me.lat, me.lng)) {
                            MyDot()
                        }
                    }
                }
                .frame(height: 300)
                .overlay(alignment: .topTrailing) {
                    Button {
                        fit()
                    } label: {
                        Image(systemName: "scope")
                            .padding(10)
                            .background(.regularMaterial, in: Circle())
                    }
                    .padding(8)
                    .accessibilityLabel("Show everyone on the map")
                }
                List {
                    sourceSection
                    membersSection
                }
            }
            .navigationTitle("Map")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if !fitted { fit() } }
            .onChange(of: model.members.count) { _, _ in if !fitted { fit() } }
            .onChange(of: model.myLocation == nil) { _, _ in if !fitted { fit() } }
            .refreshesAges(model)
        }
    }

    // MARK: Sections

    private var preferenceBinding: Binding<LocationPreference> {
        Binding(
            get: { model.locationPreference },
            set: { value in Task { await model.setLocationPreference(value) } })
    }

    @ViewBuilder private var sourceSection: some View {
        Section {
            if let me = model.myLocation {
                Label("My position: from the \(me.source), \(me.ageText)", systemImage: "location.fill")
                    .font(.footnote)
            } else {
                Label(
                    MapPositionText.noFix(nodePaired: model.pairedNodeName != nil, phoneDenied: model.locationDenied,
                    nodeGpsOff: model.gps == .off),
                    systemImage: "location.slash")
                    .font(.footnote)
            }
            // The node's GPS state; one tap opens the node card on the Crew tab (P3-18).
            if let line = model.gps.mapLine {
                Button {
                    model.nodeCardRequested = true
                } label: {
                    HStack {
                        Label(line, systemImage: model.gps.isWarning ? "exclamationmark.triangle.fill" : "dot.radiowaves.left.and.right")
                        Spacer()
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .font(.footnote)
                    .foregroundStyle(model.gps.isWarning ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
            }
            Picker("My position from", selection: preferenceBinding) {
                Text("Node").tag(LocationPreference.node)
                Text("Phone").tag(LocationPreference.phone)
            }
            .pickerStyle(.segmented)
            Text("Source in use: \(model.locationSource)").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// By name, not recency: the model sorts by newest, which would reorder rows on every position
    /// update and move a button from under the finger. The map pins keep the model's order.
    private var listedMembers: [MemberInfo] {
        model.members.sorted { a, b in
            let order = a.name.localizedCaseInsensitiveCompare(b.name)
            return order == .orderedSame ? a.nodeNum < b.nodeNum : order == .orderedAscending
        }
    }

    @ViewBuilder private var membersSection: some View {
        Section("Crew") {
            if model.members.isEmpty {
                Text("No crew members heard yet. Their positions appear here when their nodes are in range.")
                    .foregroundStyle(.secondary)
            }
            ForEach(listedMembers) { member in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(member.name).font(.headline)
                            Text(detail(member)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Where are you?") { ask(member) }
                            .buttonStyle(.bordered)
                            .disabled(member.ping != .available)
                    }
                    if let reason = disabledReason(member) {
                        Text(reason).font(.caption)
                    }
                    if let note = pingNotes[member.id] {
                        Text(note).font(.caption)
                    }
                }
                .opacity(member.isStale ? 0.6 : 1)
                .accessibilityElement(children: .contain)
            }
        }
    }

    // MARK: Helpers

    private func detail(_ member: MemberInfo) -> String {
        var parts = [member.ageText]
        if member.isStale { parts.append("old position") }
        if let hops = member.hopsAway { parts.append("\(hops) hop\(hops == 1 ? "" : "s") away") }
        return parts.joined(separator: ", ")
    }

    private func disabledReason(_ member: MemberInfo) -> String? {
        switch member.ping {
        case .available: nil
        case .waitSeconds(let s): "Wait \(s) s before asking again"
        case .unavailable(let reason): reason
        }
    }

    private func ask(_ member: MemberInfo) {
        Task {
            switch await model.ping(member) {
            case .asked: pingNotes[member.id] = "Asked. The answer arrives as a new position."
            case .wait(let s): pingNotes[member.id] = "Wait \(s) s before asking again"
            case .refused(let explanation): pingNotes[member.id] = "\(explanation.title). \(explanation.detail)"
            }
        }
    }

    private func coordinate(_ lat: Double, _ lng: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    /// Frames everyone with a position; with nobody it leaves the map where it is.
    private func fit() {
        var points = model.members.map { coordinate($0.lat, $0.lng) }
        if let me = model.myLocation { points.append(coordinate(me.lat, me.lng)) }
        guard !points.isEmpty else { return }
        fitted = true
        let lats = points.map(\.latitude)
        let lngs = points.map(\.longitude)
        let center = CLLocationCoordinate2D(
            latitude: (lats.min()! + lats.max()!) / 2, longitude: (lngs.min()! + lngs.max()!) / 2)
        let span = MKCoordinateSpan(
            latitudeDelta: max((lats.max()! - lats.min()!) * 1.6, 0.004),
            longitudeDelta: max((lngs.max()! - lngs.min()!) * 1.6, 0.004))
        position = .region(MKCoordinateRegion(center: center, span: span))
    }
}

private struct MemberPin: View {
    let member: MemberInfo

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: member.isStale ? "person.crop.circle.badge.clock" : "person.crop.circle.fill")
                .font(.title2)
                .foregroundStyle(member.isStale ? Color.secondary : Color.green)
            Text("\(member.shortName ?? member.name) \(member.ageText)")
                .font(.caption2)
                .padding(.horizontal, 4)
                .background(.regularMaterial, in: Capsule())
        }
        .opacity(member.isStale ? 0.55 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(member.name), \(member.ageText)\(member.isStale ? ", old position" : "")")
    }
}

private struct MyDot: View {
    var body: some View {
        Circle()
            .fill(Color.blue)
            .frame(width: 16, height: 16)
            .overlay(Circle().stroke(Color.white, lineWidth: 3))
            .shadow(radius: 2)
            .accessibilityLabel("My position")
    }
}

#Preview("Map") { MapTab(model: .preview()) }
#Preview("Map empty") {
    let model = AppModel.preview()
    model.members = []
    model.myLocation = nil
    return MapTab(model: model)
}
