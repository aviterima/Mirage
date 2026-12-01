import SwiftUI
import MirageCore

@MainActor
final class InteractionReport: ObservableObject {
    static let shared = InteractionReport()
    @Published private(set) var log = InteractionAudit()
    @Published private(set) var notice: String?
    private let url: URL?
    private let writer = DispatchQueue(label: "com.mirage.interaction-log", qos: .utility)
    private var revision = 0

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
        guard let destination = url else { notice = "Private storage is unavailable."; return false }
        revision += 1
        let version = revision
        log = proposed
        writer.async {
            var file = destination
            do {
                try proposed.data().write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try file.setResourceValues(flags)
                Task { @MainActor in if version == self.revision { self.notice = nil } }
            } catch {
                Task { @MainActor in
                    if version == self.revision { self.notice = "Changes are in memory. Unable to store the log on this iPhone." }
                }
            }
        }
        return true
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
