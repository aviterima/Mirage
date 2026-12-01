import SwiftUI
import MirageCore

@MainActor
final class InteractionReport: ObservableObject {
    static let shared = InteractionReport()
    @Published private(set) var log = InteractionAudit()
    @Published private(set) var notice: String?
    private let url: URL?

    private init() {
        url = try? PrivateFiles.directory().appendingPathComponent("interactions.json")
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            log = try InteractionAudit.restore(from: file.read(upToCount: 131_073) ?? Data())
        } catch { notice = "The stored log could not be opened. Clear it to start a new log." }
    }

    func enable(_ yes: Bool) {
        var updated = log
        updated.setEnabled(yes)
        write(updated)
    }
    func clear() {
        var updated = log
        updated.clear()
        write(updated)
    }
    @discardableResult
    func event(_ category: ActivityCategory, _ result: ActivityResult) -> UUID? {
        guard log.enabled else { return nil }
        var updated = log
        let marker = updated.record(category, result)
        return write(updated) ? marker : nil
    }

    @discardableResult
    private func write(_ proposed: InteractionAudit) -> Bool {
        guard var url else { notice = "Private storage is unavailable."; return false }
        do {
            try proposed.data().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            log = proposed
            notice = nil
            return true
        } catch { notice = "Unable to store the interaction log."; return false }
    }
}

struct InteractionReportView: View {
    @ObservedObject private var report = InteractionReport.shared
    @State private var exporting = false
    @State private var document: BackupDocument?
    @State private var confirmClear = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Toggle("Record interactions", isOn: Binding(get: { report.log.enabled }, set: { report.enable($0) }))
                Text("Keep up to 300 actions on this iPhone to diagnose a problem. The report includes action categories, timestamps and problem markers.").font(.footnote)
            }
            Section {
                Button("Mark a problem") {
                    if let id = report.event(.marker, .mark) { message = "Marked " + String(id.uuidString.prefix(8)) }
                }.disabled(!report.log.enabled)
                LabeledContent("Recorded actions", value: String(report.log.events.count))
                Button("Export report…") {
                    do { document = try BackupDocument(data: report.log.data()); exporting = true }
                    catch { message = "Unable to prepare the report." }
                }.disabled(report.log.events.isEmpty)
                Button("Clear report", role: .destructive) { confirmClear = true }.disabled(report.log.events.isEmpty && report.notice == nil)
                if let text = report.notice ?? message { Text(text).font(.footnote) }
            }
        }.navigationTitle("Interaction log")
        .confirmationDialog("Clear recorded interactions?", isPresented: $confirmClear) {
            Button("Clear report", role: .destructive) { report.clear(); message = nil }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "mirage-interactions") { result in
            if case .failure = result { message = "Report export did not finish." }
        }
    }
}
