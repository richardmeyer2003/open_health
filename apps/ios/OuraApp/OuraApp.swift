import SwiftUI
import UniformTypeIdentifiers

// The SwiftUI screens for OuraApp. Data types live in Models.swift, the model/FFI
// orchestration in Core.swift, the reusable charts/cells in Components.swift, and the
// full-page sleep/activity reports in Reports.swift.
// SIBLING CLIENT: the web dashboard (dashboard/web/app.js) renders the SAME summary
// JSON — a user-facing change here usually belongs there too (docs/clients-web-and-ios.md).

// Sleep and Activity are reports for the same day. History opens the same detail.
struct TodayCard: View {
    let s: Summary
    let day: String
    let onSleep: () -> Void
    let onActivity: () -> Void

    var body: some View {
        MetricGrid {
            if let night = s.night(forDay: day) {
                let asleep = night.stagingComplete ? Sleep.metrics(night.analysisStages, inBedS: night.durationS)?.asleepMin : nil
                let hours = asleep.map { $0 / 60 } ?? night.in_bed_h
                let value = hours.map { $0.formatted(.number.precision(.fractionLength(1))) }
                let title = asleep == nil ? "Sleep · Time in bed" : "Sleep · Time asleep"
                let detail = asleep == nil ? "Time in bed" : "Time asleep"
                summaryTile(title: "Sleep", icon: "moon.stars.fill", tint: Obs.sleep,
                            label: title, value: value, unit: "h", detail: detail, action: onSleep) {
                    if let stages = night.hypnogram, night.hasHypnogram {
                        Hypnogram(stages: stages, height: 24).accessibilityHidden(true)
                    }
                }
            }
            let stats = s.activity_daily[day]
            let steps = MetricReading.count(stats?.steps)
            let energy = MetricReading.count(stats?.active_kcal)
            let movement = s.activity_profile[day] ?? []
            summaryTile(title: "Activity", icon: "figure.walk", tint: Obs.activity,
                        label: "Activity · Steps", value: steps, unit: "steps",
                        detail: energy.map { "\($0) active kcal" }, action: onActivity) {
                if movement.count > 1 {
                    MovementRidge(profile: movement, color: Obs.activity).accessibilityHidden(true)
                }
            }
        }
    }

    private func summaryTile<Chart: View>(title: String, icon: String, tint: Color, label: String,
                                          value: String?, unit: String, detail: String?, action: @escaping () -> Void,
                                          @ViewBuilder chart: () -> Chart) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                MetricCardHeader(title: title, icon: icon, tint: tint)
                MetricReading(value: value, unit: unit)
                if let detail { Text(detail).font(.footnote).foregroundStyle(Obs.ink2) }
                chart()
            }
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
            .obsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue([MetricReading.spoken(value, unit: unit), detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens the day report")
    }
}

struct AllDaysView: View {
    let s: Summary
    @Environment(\.dayAnalysis) private var analysis
    @Environment(\.dismiss) private var dismiss

    /// Keep the summary's day order and group adjacent days by month.
    private func groups(_ days: [String]) -> [(title: String, days: [String])] {
        var out: [(title: String, days: [String])] = []
        for day in days {
            let title = ReportDate.month(day) ?? "Unknown date"
            if out.last?.title == title { out[out.count - 1].days.append(day) }
            else { out.append((title, [day])) }
        }
        return out
    }

    var body: some View {
        let s = analysis?.summary ?? s
        NavigationStack {
            List {
                ForEach(groups(s.days), id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.days, id: \.self) { day in
                            NavigationLink {
                                DayReportView(s: s, day: day, tab: .sleep)
                            } label: {
                                let timeInBed = s.night(forDay: day)?.in_bed_h
                                let steps = MetricReading.count(s.activity_daily[day]?.steps)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ReportDate.label(day)).font(.headline)
                                    if let timeInBed {
                                        Label("\(timeInBed.formatted(.number.precision(.fractionLength(1)))) hours in bed",
                                              systemImage: "moon").font(.subheadline).foregroundStyle(Obs.ink2)
                                    }
                                    if let steps {
                                        Label("\(steps) steps", systemImage: "figure.walk")
                                            .font(.subheadline).foregroundStyle(Obs.ink2)
                                    }
                                }
                                .padding(.vertical, 4)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("All Days")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// Pair + sync from a real ring: paste the auth key (exported on the desktop), connect
// over BLE, drain history into the writable DB. BLE only works on a physical device.
struct SyncView: View {
    @ObservedObject var ring: RingSync
    let onSynced: (SyncReport) -> Void
    let onReset: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var key = Keychain.loadKey() ?? ""
    @ObservedObject private var diag = RingDiag.shared
    @ObservedObject private var store = DiagStore.shared
    @State private var diagnosticFile: URL?
    @State private var showKey = false
    @State private var clockReport: String?
    @State private var confirmReset = false
    @State private var confirmWipeRing = false
    @State private var showRestorePicker = false
    @State private var restoreNote: String?
    @FocusState private var keyFocused: Bool

    /// Validate the chosen file before it replaces anything: a truncated download or
    /// the wrong file entirely must not destroy a working database.
    private func restore(from result: Result<[URL], Error>) -> String {
        guard case .success(let urls) = result, let picked = urls.first else { return "Restore cancelled." }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-candidate.db")
        do {
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.copyItem(at: picked, to: staging)
        } catch { return "Could not read that file: \(error.localizedDescription)" }

        do {
            let verdict = try databaseIntegrity(dbPath: staging.path)
            guard verdict.lowercased().contains("ok") else {
                return "That file is not a healthy database (\(verdict)). Nothing changed."
            }
        } catch { return "That file is not an Open Oura backup. Nothing changed." }

        do {
            try DB.resetWritableStore()
            try FileManager.default.copyItem(at: staging, to: DB.url)
            try? FileManager.default.removeItem(at: staging)
        } catch { return "Restore failed midway: \(error.localizedDescription)" }
        return "Restored. The next sync continues from where the backup left off."
    }

    private var validKey: Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count == 32 && trimmed.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    connection
                    if !ring.busy { pairingKey }
                } header: {
                    Text("Connection")
                }
                if ring.connectionIssue == nil {
                    Section {
                        DisclosureGroup("Connection tips") { preparation }
                    }
                }
                support
                Section { BuildStamp() }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Your Ring")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Obs.ink)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { keyFocused = false }
                }
            }
            .alert("Reset local sync data?", isPresented: $confirmReset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset local data", role: .destructive) {
                    Task { if await ring.resetLocalDatabase() { onReset() } }
                }
            } message: {
                Text("This removes the synced data on this iPhone. Your next sync will download the history still available on your ring.")
            }
            .alert("Factory-reset \(ring.knownSerial ?? "the ring")?", isPresented: $confirmWipeRing) {
                Button("Cancel", role: .cancel) {}
                Button("Erase the ring", role: .destructive) {
                    let serial = ring.knownSerial ?? ""
                    let current = key
                    Task {
                        if await ring.factoryReset(keyHex: current, confirmSerial: serial) {
                            key = ""
                            showKey = false
                        }
                    }
                }
            } message: {
                Text("Erases the ring's pairing key, its Bluetooth bonds, any events it hasn't sent yet, and your stored body profile. Sync first if you want those events. This cannot be undone — but the ring stays yours: pair it again right here afterwards.")
            }
        }
        .tint(Obs.accent)
        // Sync belongs to RingSync and continues when this panel is dismissed.
        .sheet(isPresented: Binding(get: { diagnosticFile != nil }, set: { if !$0 { diagnosticFile = nil } })) {
            if let diagnosticFile { DiagnosticsShare(url: diagnosticFile) }
        }
        .fileImporter(isPresented: $showRestorePicker,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            restoreNote = restore(from: result)
            if restoreNote?.hasPrefix("Restored") == true { onReset() }
        }
        .presentationDragIndicator(.visible)
    }

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 12) {
            setupRow(icon: "bolt", title: "Put the ring on its charger, next to this iPhone", detail: nil)
            setupRow(icon: "antenna.radiowaves.left.and.right", title: "Free the Bluetooth link",
                     detail: "Turn Bluetooth off on other phones running the Oura app.")
        }
    }

    private func setupRow(icon: String, title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Obs.muted)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Obs.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var pairingKey: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    if showKey { TextField("Paste your pairing key", text: $key) }
                    else { SecureField("Paste your pairing key", text: $key) }
                }
                .font(.system(.subheadline, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($keyFocused)
                .accessibilityLabel("Pairing key")
                .disabled(ring.busy)
                Button { showKey.toggle() } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showKey ? "Hide pairing key" : "Show pairing key")
            }
            .foregroundStyle(Obs.ink)
            if !key.isEmpty && !validKey {
                Text("Use all 32 characters: numbers 0–9 and letters A–F.")
                    .font(.footnote)
                    .foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            pairReset
        }
    }

    /// Adopt a factory-reset ring without a computer: mint the key on this iPhone.
    private var pairReset: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                keyFocused = false
                Task { if let minted = await ring.pair() { key = minted } }
            } label: {
                (Text("No key? ").foregroundStyle(Obs.ink2)
                 + Text("Pair a factory-reset ring").foregroundStyle(Obs.ink).underline())
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .disabled(ring.busy)
            Text("Write the new key down: it cannot be read back from the ring.")
                .font(.footnote)
                .foregroundStyle(Obs.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var syncStatus: some View {
        if ring.busy || !ring.status.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                if ring.busy {
                    ProgressView().tint(Obs.ink).frame(width: 24, height: 24)
                } else {
                    Image(systemName: ring.lastReport != nil ? "checkmark.circle" : "info.circle")
                        .font(.title3)
                        .foregroundStyle(ring.lastReport != nil ? Obs.good : Obs.ink2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(ring.busy ? "Sync in progress" : (ring.connectionIssue ?? (ring.lastReport != nil ? "Your ring is up to date" : "Sync status")))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Obs.ink)
                    Text(ring.status)
                        .font(.subheadline).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    if ring.busy {
                        Text("Keep the app open. If the connection drops, sync resumes automatically.")
                            .font(.footnote).foregroundStyle(Obs.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 16) {
            syncStatus
            if ring.busy {
                Button { ring.pause() } label: {
                    Label("Pause sync", systemImage: "pause")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .glassButton()
            } else {
                Button {
                    keyFocused = false
                    Task {
                        if let report = await ring.run(keyHex: key) { onSynced(report) }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("Connect & sync")
                        Image(systemName: "arrow.right")
                    }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 38)
                }
                .glassButton(prominent: true)
                .disabled(!validKey)
                Text("Your first sync may take a few minutes.")
                    .font(.footnote).foregroundStyle(Obs.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var support: some View {
        Section("Help & Diagnostics") {
            Button {
                Task { if let url = await ring.exportRawDatabase() { diagnosticFile = url } }
            } label: {
                SupportRowLabel(icon: "arrow.down.doc", title: "Export data",
                                detail: ring.exportStatus ?? "One file with every synced event")
            }
            .disabled(ring.busy || ring.exportStatus != nil)

            Button { showRestorePicker = true } label: {
                SupportRowLabel(icon: "arrow.up.doc", title: "Restore from a backup",
                                detail: restoreNote ?? "Replaces what this iPhone holds")
            }
            .disabled(ring.busy)

            NavigationLink { ResearchExportView() } label: {
                SupportRowLabel(icon: "tablecells", title: "Research export",
                                detail: "Heartbeats and movement as CSV")
            }
            NavigationLink { RawDataView() } label: {
                SupportRowLabel(icon: "waveform.path.ecg", title: "Raw data & charts",
                                detail: "Every event the ring sent")
            }
            NavigationLink {
                TechnicalReportsView(clockReport: $clockReport,
                                     checkDisabled: ring.busy,
                                     onCheck: { Task { await ring.checkDatabase() } },
                                     onShare: {
                                         Task {
                                             let url = await Task.detached { DiagStore.shared.exportFile() }.value
                                             if let url { diagnosticFile = url }
                                         }
                                     })
            } label: {
                SupportRowLabel(icon: "doc.text.magnifyingglass", title: "Technical reports",
                                detail: technicalSummary)
            }
        }
        Section("Reset") {
            Button(role: .destructive) { confirmReset = true } label: {
                Label("Reset local sync data", systemImage: "trash")
            }
            .disabled(ring.busy)
            Button(role: .destructive) { confirmWipeRing = true } label: {
                Label("Factory-reset the ring", systemImage: "exclamationmark.triangle")
            }
            .disabled(ring.busy || ring.knownSerial == nil || !validKey)
        }
    }

    private var technicalSummary: String {
        var parts: [String] = []
        if !store.incidents.isEmpty { parts.append("\(store.incidents.count) incidents") }
        if !store.sessions.isEmpty { parts.append("\(store.sessions.count) sessions") }
        if diag.totalLines > 0 { parts.append("\(diag.totalLines) log lines") }
        return parts.isEmpty ? "Ring clock, incidents and the live log" : parts.joined(separator: " · ")
    }
}

private struct SupportRowLabel: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body).foregroundStyle(Obs.ink)
                Text(detail).font(.footnote).foregroundStyle(Obs.ink2)
            }
            .padding(.vertical, 4)
        } icon: {
            Image(systemName: icon).foregroundStyle(Obs.accent).accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TechnicalReportsView: View {
    @Binding var clockReport: String?
    var checkDisabled: Bool = false
    var onCheck: () -> Void = {}
    var onShare: () -> Void = {}
    @ObservedObject private var diag = RingDiag.shared
    @ObservedObject private var store = DiagStore.shared
    @State private var copied: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) {
                    Button { onShare() } label: {
                        Label("Share report", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Obs.rule))
                    }
                    Button { onCheck() } label: {
                        Label("Check data", systemImage: "externaldrive")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Obs.rule))
                    }
                    .disabled(checkDisabled)
                }
                .buttonStyle(.plain).foregroundStyle(Obs.ink)
                section("Activity widget", copy: ActivityWidgetStore.diagnosticReport) {
                    Text(ActivityWidgetStore.diagnosticReport)
                        .font(.caption.monospaced()).foregroundStyle(Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                section("Ring clock", copy: clockReport) {
                    Text(clockReport ?? "No summary rendered yet.")
                        .font(.caption.monospaced()).foregroundStyle(clockReport == nil ? Obs.muted : Obs.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                section("Incidents · \(store.incidents.count)", copy: nil) {
                    if store.incidents.isEmpty {
                        Text("No incidents recorded.").font(.caption).foregroundStyle(Obs.muted)
                    }
                    ForEach(store.incidents.prefix(8)) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(item.title).font(.caption.weight(.medium)).foregroundStyle(Obs.ink)
                                Spacer()
                                Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.caption2).foregroundStyle(Obs.muted)
                            }
                            Text(item.preview).font(.caption.monospaced()).foregroundStyle(Obs.ink2)
                                .lineLimit(5).frame(maxWidth: .infinity, alignment: .leading)
                            copyButton("incident-\(item.id)", text: item.body)
                        }
                        .padding(10)
                        .background(Obs.paper.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if !store.sessions.isEmpty {
                    section("Previous sessions · \(store.sessions.count)", copy: nil) {
                        ForEach(store.sessions.prefix(4)) { item in
                            HStack {
                                Text(item.title).font(Obs.mono(11)).foregroundStyle(Obs.ink2)
                                Spacer()
                                copyButton("session-\(item.id)", text: item.body)
                            }
                        }
                    }
                }
                section("Current session · \(diag.totalLines) lines", copy: nil) {
                    HStack {
                        Spacer()
                        Button(copied == "summary" ? "Copied" : "Copy summary") {
                            Task {
                                let text = await Task.detached { DiagStore.shared.exportSummary() }.value
                                UIPasteboard.general.string = text
                                flash("summary")
                            }
                        }
                        .font(.caption.weight(.medium)).foregroundStyle(Obs.ink).frame(minHeight: 32)
                    }
                    if diag.totalLines > 0 {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(diag.tail.enumerated()), id: \.offset) { _, line in
                                    Text(line).font(Obs.mono(9)).foregroundStyle(Obs.ink2)
                                        .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(8)
                        }
                        .defaultScrollAnchor(.bottom)
                        .frame(maxHeight: 260)
                        .background(Obs.paper.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        Text("Nothing logged yet.").font(.caption).foregroundStyle(Obs.muted)
                    }
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Obs.canvas)
        .navigationTitle("Technical Reports")
        .navigationBarTitleDisplayMode(.inline)
        .task { if clockReport == nil { clockReport = await Task.detached { ClockReport.text() }.value } }
    }

    private func section<Content: View>(_ title: String, copy: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title.uppercased()).font(Obs.mono(10, .medium)).foregroundStyle(Obs.muted).tracking(0.8)
                Spacer()
                if let copy { copyButton(title, text: copy) }
            }
            content()
        }
        .padding(14)
        .background(Obs.rule.opacity(0.3), in: RoundedRectangle(cornerRadius: 16))
    }

    private func copyButton(_ id: String, text: String) -> some View {
        Button(copied == id ? "Copied" : "Copy") {
            UIPasteboard.general.string = text
            flash(id)
        }
        .font(.caption.weight(.medium)).foregroundStyle(Obs.ink).frame(minHeight: 32)
    }

    private func flash(_ id: String) {
        copied = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == id { copied = nil } }
    }
}

/// Human-readable rendering of the shared brain's `clock` block (per-boot ring clock
/// anchors), from the last rendered summary. Shown in Technical reports and appended
/// to the shared diagnostic report so a misdated night can be diagnosed remotely.
enum ClockReport {
    static func text() -> String? {
        guard let clock = SummaryCache.load()?.clock else { return nil }
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm"; fmt.timeZone = .current
        let day = { (unix: Int64?) -> String in unix.map { fmt.string(from: Date(timeIntervalSince1970: Double($0))) } ?? "–" }
        var lines: [String] = []
        for (i, e) in clock.epochs.enumerated() {
            let sources = (e.anchor_sources ?? []).joined(separator: ",")
            lines.append("boot \(i + 1): ds \(e.min_ds ?? 0)…\(e.max_ds ?? 0) (\(e.span_h ?? 0)h) synced \(day(e.capture_min))…\(day(e.capture_max)) anchors=\(e.anchors ?? 0)\(sources.isEmpty ? "" : " [\(sources)]") latest=\(day(e.latest_anchor_unix))")
        }
        for n in clock.undated_nights {
            lines.append("undated night: ds \(n.start_ds ?? 0)…\(n.end_ds ?? 0) \(n.in_bed_h ?? 0)h captured \(day(n.captured_unix)) (\(n.source ?? "?"))")
        }
        lines.append(contentsOf: clock.warnings.map { "warning: \($0)" })
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

struct DiagnosticsShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The top-bar sync affordance doubles as a live status light and the entry point
/// to diagnostics. Motion stays quiet: one slow continuous turn only while BLE is
/// active.
private struct SyncIndicatorButton: View {
    @ObservedObject var ring: RingSync
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation = 0.0

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(ring.busy ? Obs.accent : (ring.wasRecentlySynced ? Obs.good : Obs.ink2))
                .rotationEffect(.degrees(rotation))
        }
        .accessibilityLabel(ring.busy ? "Ring sync in progress" : "Ring sync and diagnostics")
        .accessibilityHint("Opens sync status, logs, and manual controls")
        .onAppear(perform: updateAnimation)
        .onChange(of: ring.busy) { _, _ in updateAnimation() }
        .onChange(of: reduceMotion) { _, _ in updateAnimation() }
    }

    private func updateAnimation() {
        if ring.busy && !reduceMotion {
            rotation = 0
            withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                rotation = 360
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) { rotation = 0 }
        }
    }
}

// ── root ─────────────────────────────────────────────────────────────────────
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var s: Summary? = SummaryCache.load()
    @State private var report: ReportSel?
    /// QA hooks for `simctl launch … -openSync` / `-openDay YYYY-MM-DD [activity]`, so
    /// a screen can be captured without driving the UI. Ignored in normal launches.
    private func applyLaunchArguments() {
        let args = CommandLine.arguments
        if args.contains("-openSync") { showSync = true }
        if args.contains("-openAllDays") { showAllDays = true }
        if let index = args.firstIndex(of: "-openDay"), index + 1 < args.count {
            report = ReportSel(day: args[index + 1], sleep: !args.contains("activity"))
        }
    }
    @State private var showAllDays = false
    @State private var showSync = false
    @State private var showProfile = false
    @State private var showSleepDebt = false
    @State private var vital: VitalKind?
    @State private var pendingActivityDay: String?
    @State private var loadGeneration = 0
    @State private var isRefreshingSummary = false
    @State private var automaticSyncRequested = false
    @State private var reloadPending = false
    @StateObject private var ring = RingSync.shared
    @StateObject private var modelProgress = ModelProgress()
    private func relAge(_ diff: Double) -> String {
        let a = abs((diff * 10).rounded() / 10)
        if diff < -0.05 { return "\(a) yr younger" }
        if diff > 0.05 { return "\(a) yr older" }
        return "in line"
    }
    private func localDay(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    private func latestLabel(date: String?, time: String? = nil) -> String? {
        let parts = [date.map { ReportDate.label($0) }, time].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func openPendingActivityReport() {
        guard let day = pendingActivityDay, let s, s.error == nil else { return }
        pendingActivityDay = nil
        guard s.days.contains(day) else { return }
        report = ReportSel(day: day, sleep: false)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let s { content(s) }
                else {
                    ProgressView("Loading your data…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Obs.canvas)
                }
            }
            .navigationTitle("Open Oura")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    SyncIndicatorButton(ring: ring) { showSync = true }
                    Button { showProfile = true } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .accessibilityIdentifier("overview-settings")
                }
            }
            .navigationDestination(item: $report) { sel in
                if let s { DayReportView(s: s, day: sel.day, tab: sel.sleep ? .sleep : .activity) }
            }
        }
        .onOpenURL { url in
            guard url.scheme == "openoura", url.host == "activity" else { return }
            pendingActivityDay = url.lastPathComponent
            openPendingActivityReport()
        }
        .onChange(of: s?.days) { _, _ in openPendingActivityReport() }
        .sheet(isPresented: $showAllDays) { if let s { AllDaysView(s: s) } }
        .onAppear(perform: applyLaunchArguments)
        .sheet(isPresented: $showSync) {
            SyncView(ring: ring, onSynced: refreshAfterSync, onReset: resetAndReload)
        }
        .sheet(isPresented: $showProfile) { ProfileSettingsView(profile: s?.profile, onSaved: refreshDerivedData) }
        .sheet(isPresented: $showSleepDebt) { if let debt = s?.sleepDebt { SleepDebtDetail(debt: debt) } }
        .sheet(item: $vital) { kind in if let s { VitalTrendView(s: s, kind: kind) } }
        #if TORCH
        .environment(\.dayAnalysis, DayAnalysisContext(summary: s,
            isBusy: isRefreshingSummary || ring.busy, refresh: refreshDayAnalysis))
        #endif
        .onAppear {
            // A cached summary makes launch immediate; this forced load replaces it
            // with SQLite + model output without blanking the existing Today card.
            SummaryCache.refreshWidget()
            requestAutomaticSync()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            requestAutomaticSync()
        }
        .onChange(of: ring.lastShortcutSyncAt) { _, _ in
            if WorkCoordinator.shared.available { load(force: true, clearCurrent: false) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                SummaryCache.refreshWidget()
                requestAutomaticSync()
            } else if phase == .background {
                WorkCoordinator.shared.invalidateAnalysis()
            }
        }
    }

    // re-read the DB after a sync brought in new events
    private func reload() {
        load(force: true, clearCurrent: true)
    }

    private func resetAndReload() {
        SummaryCache.clear()
        #if TORCH
        ModelCacheStore.clearAll()
        #endif
        reload()
    }

    /// Profile changes affect CVA and activity inference, but do not invalidate the
    /// summary already on screen. Keep the last complete result visible until every
    /// derived model has finished, avoiding a transient sleep-debt regression.
    private func refreshDerivedData() {
        load(force: true, clearCurrent: false)
    }

    /// New ring events invalidate every derived view. In particular this reruns AAD
    /// after the database transaction has completed, so newly accumulated movement
    /// cannot leave yesterday's activity sessions cached on screen.
    private func refreshAfterSync(_ report: SyncReport) {
        load(force: true, clearCurrent: false)
    }

    private func requestAutomaticSync() {
        #if DEBUG && targetEnvironment(simulator)
        guard !CommandLine.arguments.contains("-uiReview") else { return }
        #endif
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard !automaticSyncRequested else { return }
        automaticSyncRequested = true
        Task {
            defer { automaticSyncRequested = false }
            _ = await ring.syncAutomaticallyIfNeeded()
            if WorkCoordinator.shared.available { load(force: true, clearCurrent: false) }
        }
    }

    #if TORCH
    @MainActor private func refreshDayAnalysis(_ request: DayAnalysisRequest) async -> String? {
        guard !isRefreshingSummary, !ring.busy, let previous = s else {
            return "Wait for sync and analysis to finish, then try again."
        }
        guard WorkCoordinator.shared.available else { return "Keep the app open to refresh analysis." }
        let run = WorkCoordinator.shared.newAnalysis()
        loadGeneration += 1
        let generation = loadGeneration
        isRefreshingSummary = true
        defer {
            if reloadPending {
                reloadPending = false
                load(force: true, clearCurrent: false)
            }
        }
        modelProgress.begin(generation)
        let progress = modelProgress.sink(generation)
        await WorkGate.shared.acquire()
        guard !run.isCancelled, WorkCoordinator.shared.available else {
            await WorkGate.shared.release()
            WorkCoordinator.shared.finishAnalysis(run)
            if generation == loadGeneration { isRefreshingSummary = false }
            return "Refresh paused. Keep the app open and try again."
        }
        IdleTimerLock.acquire("models")
        dlog("models", "refresh start day=\(request.day) kind=\(request.kind.rawValue) run=\(run.id)")
        let result: (summary: Summary, error: String?) = await withCheckedContinuation { completion in
            DispatchQueue.global(qos: .userInitiated).async {
                completion.resume(returning: run.perform {
                    Core.refreshAnalysis(previous, request: request, progress: progress)
                })
            }
        }
        let canPublish = generation == loadGeneration && !run.isCancelled && WorkCoordinator.shared.available
        if canPublish && result.error == nil {
            s = result.summary
            SummaryCache.save(result.summary, syncedAt: ring.lastSuccessfulSyncAt)
            HealthExport.shared.push(result.summary)
        }
        if generation == loadGeneration {
            isRefreshingSummary = false
            modelProgress.report(generation, nil)
        }
        IdleTimerLock.release("models")
        WorkCoordinator.shared.finishAnalysis(run)
        await WorkGate.shared.release()
        dlog("models", "refresh end day=\(request.day) kind=\(request.kind.rawValue) cancelled=\(run.isCancelled)")
        return canPublish ? result.error : "Refresh paused. Keep the app open and try again."
    }
    #endif

    private func load(force: Bool = false, clearCurrent: Bool = false) {
        guard force || s == nil else { return }
        // Lifecycle notifications and sync completion can request the same load.
        // Queue one refresh instead of repeatedly cancelling its predecessor.
        guard !isRefreshingSummary else { reloadPending = true; return }
        let run = WorkCoordinator.shared.newAnalysis()
        loadGeneration += 1
        let generation = loadGeneration
        let previous = clearCurrent ? nil : s
        if clearCurrent { s = nil }
        isRefreshingSummary = true
        modelProgress.begin(generation)
        let progress = modelProgress.sink(generation)
        Task {
            defer {
                if reloadPending {
                    reloadPending = false
                    load(force: true, clearCurrent: false)
                }
            }
            modelProgress.report(generation, "Waiting for ring data")
            dlog("models", "waiting for work gate run=\(run.id)")
            await WorkGate.shared.acquire()
            guard !run.isCancelled, WorkCoordinator.shared.available else {
                await WorkGate.shared.release()
                WorkCoordinator.shared.finishAnalysis(run)
                if generation == loadGeneration { isRefreshingSummary = false; modelProgress.report(generation, "Analysis paused") }
                return
            }
            modelProgress.report(generation, "Reading ring data")
            IdleTimerLock.acquire("models")
            dlog("models", "start run=\(run.id)")
            let started = ProcessInfo.processInfo.systemUptime
            let full: Summary = await withCheckedContinuation { completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    let summary = run.perform {
                        let base = Core.base()
                        #if TORCH
                        return base.error == nil && !run.isCancelled
                            ? Core.withModels(base, previous: previous, progress: progress) : base
                        #else
                        return base
                        #endif
                    }
                    completion.resume(returning: summary)
                }
            }
            if generation == loadGeneration {
                if !run.isCancelled, WorkCoordinator.shared.available {
                    if full.error == nil {
                        s = full
                        SummaryCache.save(full, syncedAt: ring.lastSuccessfulSyncAt)
                        HealthExport.shared.push(full)
                    } else if s == nil { s = full }
                    modelProgress.report(generation, full.error == nil ? nil : "Couldn’t refresh data.")
                } else { modelProgress.report(generation, "Analysis paused") }
                isRefreshingSummary = false
            }
            dlog("models", "end run=\(run.id) cancelled=\(run.isCancelled) duration=\(Int(ProcessInfo.processInfo.systemUptime - started))s")
            IdleTimerLock.release("models")
            WorkCoordinator.shared.finishAnalysis(run)
            await WorkGate.shared.release()
        }
    }

    private func content(_ s: Summary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                syncSummary(s.device)
                if let error = s.error {
                    ContentUnavailableView {
                        Label("No ring data", systemImage: "waveform.path")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Open Ring Sync") { showSync = true }.buttonStyle(.bordered)
                    }
                } else {
                    if let day = s.days.first {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(day == localDay() ? "Today" : ReportDate.label(day))
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                            TodayCard(s: s, day: day,
                                      onSleep: { report = ReportSel(day: day, sleep: true) },
                                      onActivity: { report = ReportSel(day: day, sleep: false) })
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Rule("Latest Readings")
                        overviewVitals(s)
                    }

                    if !s.days.isEmpty {
                        Button { showAllDays = true } label: {
                            MetricCardHeader(title: "All Days", icon: "calendar", tint: Obs.accent)
                                .frame(maxWidth: .infinity, minHeight: 20)
                                .obsCard()
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    overviewInsights(s)

                    if let warnings = s.clock?.warnings, !warnings.isEmpty {
                        overviewNotes("Ring Clock", messages: warnings)
                    }
                    if !s.modelErrors.isEmpty {
                        overviewNotes("On-device Analysis", messages: s.modelErrors)
                    }
                    ringDetails(s)
                }
            }
            .frame(maxWidth: 640)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .background(Obs.canvas)
        .accessibilityIdentifier("overview-scroll")
    }

    private func syncSummary(_ device: Device?) -> some View {
        let lastSync = ring.lastSuccessfulSyncAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
            ?? latestLabel(date: device?.synced, time: device?.synced_hm)
        return Button { showSync = true } label: {
            HStack(alignment: .top, spacing: 10) {
                if ring.busy || isRefreshingSummary {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                } else {
                    Image(systemName: lastSync == nil ? "arrow.triangle.2.circlepath" : "clock")
                        .font(.subheadline)
                        .foregroundStyle(Obs.accent)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if ring.busy {
                        Text("Syncing ring").font(.subheadline.weight(.semibold))
                    } else if isRefreshingSummary {
                        Text(modelProgress.label ?? "Analyzing saved data").font(.subheadline.weight(.semibold))
                    }
                    Text(lastSync.map { "Last synced \($0)" } ?? "No recorded sync yet")
                        .font(.subheadline)
                        .foregroundStyle(Obs.ink2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Obs.ink2).accessibilityHidden(true)
            }
            .padding(.vertical, 7)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens ring connection and sync controls")
    }

    private func overviewVitals(_ s: Summary) -> some View {
        let latestTemp = s.nights.first { $0.skin_temp != nil }
        let latestOxygen = s.nights.first { $0.spo2_mean != nil }
        let latestHR = s.vitals.hr
        return MetricGrid {
            VitalCell(tag: "Nightly HRV", icon: "waveform.path.ecg", accent: Obs.accent,
                      value: MetricReading.count(s.vitals.hrv.latest), unit: "ms",
                      delta: s.vitals.hrv.delta_pct, series: s.vitals.hrv.series,
                      baseline: s.vitals.hrv.baseline,
                      detail: latestLabel(date: VitalKind.hrv.series(in: s).last?.date),
                      action: { vital = .hrv })
            VitalCell(tag: "Heart Rate", icon: "heart.fill", accent: Obs.pulse,
                      value: MetricReading.count(latestHR?.latest ?? s.vitals.rhr.latest), unit: "bpm",
                      series: s.vitals.rhr.series, baseline: s.vitals.rhr.baseline, deltaGoodWhenPositive: false,
                      detail: latestHR?.latest != nil
                        ? latestLabel(date: latestHR?.date, time: latestHR?.hm)
                        : [s.vitals.rhr.latest == nil ? nil : "Nightly minimum", latestLabel(date: VitalKind.heartRate.series(in: s).last?.date)]
                            .compactMap { $0 }.joined(separator: " · "),
                      action: { vital = .heartRate })
            VitalCell(tag: "Skin Temperature", icon: "thermometer.medium", accent: Obs.bad,
                      value: latestTemp?.skin_temp.map { ImperialUnits.fahrenheit($0).formatted(.number.precision(.fractionLength(1))) },
                      unit: VitalKind.temp.unit,
                      series: Array(s.nights.compactMap(\.skin_temp).prefix(14).reversed()).map(ImperialUnits.fahrenheit),
                      detail: latestLabel(date: latestTemp.flatMap { s.wakeYmd($0) }),
                      action: { vital = .temp })
            VitalCell(tag: "Blood Oxygen", icon: "drop", accent: Obs.sleep,
                      value: MetricReading.count(latestOxygen?.spo2_mean), unit: "%",
                      series: Array(s.nights.compactMap(\.spo2_mean).prefix(14).reversed()),
                      detail: latestLabel(date: latestOxygen.flatMap { s.wakeYmd($0) }),
                      action: { vital = .oxygen })
        }
    }

    @ViewBuilder private func overviewInsights(_ s: Summary) -> some View {
        if let digest = s.digest {
            VStack(alignment: .leading, spacing: 8) {
                Rule("Insights")
                Text(digest).font(.body).foregroundStyle(Obs.ink2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .obsCard()
        }
        if let debt = s.sleepDebt {
            SleepDebtCard(debt: debt) { showSleepDebt = true }
        }
        if let radar = s.symptomRadar, radar.available {
            IllnessCard(illness: radar)
        }
        if s.cardio?.vascular_age != nil || s.fitness?.vo2max != nil {
            VStack(alignment: .leading, spacing: 12) {
                Rule("Cardiovascular")
                if let cv = s.cardio, let va = cv.vascular_age {
                    ObsStat(label: "Vascular age", value: String(format: "%.1f yr", va))
                    if let ca = cv.chronological_age { ObsStat(label: "Compared with your age", value: relAge(va - ca)) }
                    if let pwv = cv.pwv_ms {
                        ObsStat(label: "Pulse-wave velocity", value: String(format: "%.2f ft/s", ImperialUnits.feet(pwv)))
                    }
                    if let seg = cv.segments { ObsStat(label: "Segments analyzed", value: "\(seg)") }
                }
                if let vo = s.fitness?.vo2max {
                    ObsStat(label: "VO₂max estimate", value: String(format: "%.1f ml/kg/min", vo))
                }
            }
            .obsCard()
        }
    }

    private func overviewNotes(_ title: String, messages: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Rule(title)
            ForEach(messages, id: \.self) { Text($0).font(.footnote).foregroundStyle(Obs.ink2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .obsCard()
    }

    private func ringDetails(_ s: Summary) -> some View {
        DisclosureGroup("Ring Details") {
            VStack(spacing: 12) {
                ObsStat(label: "Serial", value: s.device?.serial ?? "Unavailable")
                ObsStat(label: "Firmware", value: s.device?.firmware ?? "Unavailable")
                ObsStat(label: "Battery", value: s.device?.battery_pct.map { "\($0)%" } ?? "Unavailable",
                        accent: (s.device?.battery_pct ?? 100) < 20 ? Obs.bad : Obs.ink)
                if let recorded = s.device?.battery_recorded {
                    ObsStat(label: "Battery reading", value: latestLabel(date: recorded, time: s.device?.battery_recorded_hm) ?? recorded)
                }
                if let raw = s.device?.raw_events ?? s.device?.total_events {
                    ObsStat(label: "Events", value: s.device?.decoded_events.map { "\(raw) raw · \($0) decoded" } ?? "\(raw)")
                }
                BuildStamp(prefix: s.device?.days_of_data.map { span in
                    let observed = s.device?.observed_days.map { " (\($0) observed)" } ?? ""
                    return "\(String(format: "%.0f", span)) days\(observed) · \(s.device?.nights ?? s.nights.count) nights"
                })
            }
            .padding(.top, 12)
        }
        .obsCard()
    }

}

/// Which build is actually on this phone. A sideloaded app has no App Store version
/// to compare against, and a failed install looks exactly like a successful one — so
/// show the version, when this binary was signed, and when its free-account
/// certificate stops launching (7 days).
struct BuildStamp: View {
    var prefix: String? = nil
    private static let signedAt: Date? = {
        guard let path = Bundle.main.executableURL?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }()

    private static let stampFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d HH:mm"
        return f
    }()

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    private var line: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var out = "Open Oura \(short) (\(build)) · \(coreVersion())"
        if let prefix { out = prefix + " · " + out }
        if let signed = Self.signedAt {
            out += " · built \(Self.stampFormat.string(from: signed))"
            if let expiry = Calendar.current.date(byAdding: .day, value: 7, to: signed) {
                let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
                out += days < 0
                    ? " · signing expired"
                    : " · signing good to \(Self.dayFormat.string(from: expiry))"
            }
        }
        return out
    }

    var body: some View {
        Text(line)
            .font(Obs.mono(10))
            .foregroundStyle(Obs.muted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 6)
            .textSelection(.enabled)
    }
}

@main
struct OuraApp: App {
    init() { DiagStore.shared.bootstrap() }
    var body: some Scene { WindowGroup { RootView().tint(Obs.accent) } }
}
