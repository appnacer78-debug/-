import SwiftUI
import UIKit
import UserNotifications
import AVFoundation
import AlarmKit
import PhotosUI
import ActivityKit
import UniformTypeIdentifiers
import CryptoKit
import Security

// MARK: - Model
struct ScheduleItem: Identifiable, Codable {
    var id = UUID()
    var title: String = ""
    var time: Date = Date()
    var weekdays: Set<Int> = [1,2,3,4,5,6,7] // 1 = อาทิตย์ ... 7 = เสาร์
    var enabled = true
    var soundFile: String? = nil
    var soundName: String? = nil
    var onceDate: Date? = nil
}

// MARK: - Sound import (mp3 / วิดีโอ -> .caf ไม่เกิน 30 วินาที ใน Library/Sounds)
enum SoundImporter {
    static func importSound(from url: URL, label: String? = nil) async throws -> (file: String, name: String) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }

        let asset = AVURLAsset(url: url)
        let dur = try await asset.load(.duration).seconds
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        guard let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "snd", code: 1)
        }
        ex.outputURL = tmp
        ex.outputFileType = .m4a
        ex.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: min(30, dur), preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            ex.exportAsynchronously { c.resume() }
        }
        guard ex.status == .completed else { throw ex.error ?? NSError(domain: "snd", code: 2) }

        let dir = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Sounds")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "snd-\(UUID().uuidString.prefix(8)).caf"
        let dst = dir.appendingPathComponent(name)

        let src = try AVAudioFile(forReading: tmp)
        let out = try AVAudioFile(forWriting: dst, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: src.processingFormat.sampleRate,
            AVNumberOfChannelsKey: src.processingFormat.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false])
        let buf = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: 4096)!
        while src.framePosition < src.length {
            try src.read(into: buf)
            try out.write(from: buf)
        }
        try? FileManager.default.removeItem(at: tmp)
        return (name, label ?? url.deletingPathExtension().lastPathComponent)
    }

    static func fileURL(_ name: String) -> URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sounds/\(name)")
    }
}

// MARK: - File picker (UIKit, เปิดได้ชัวร์กว่า fileImporter)
final class PickerCoordinator: NSObject, UIDocumentPickerDelegate {
    let onPick: (URL) -> Void
    init(_ f: @escaping (URL) -> Void) { onPick = f }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let u = urls.first { onPick(u) }
    }
}

@MainActor
enum DocPicker {
    private static var holder: PickerCoordinator?

    static func present(types: [UTType] = [.audio, .mp3], _ onPick: @escaping (URL) -> Void) {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        let co = PickerCoordinator(onPick)
        holder = co
        vc.delegate = co
        vc.allowsMultipleSelection = false
        top()?.present(vc, animated: true)
    }

    static func share(_ url: URL) {
        guard let vc = top() else { return }
        let av = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        av.popoverPresentationController?.sourceView = vc.view
        av.popoverPresentationController?.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 0, height: 0)
        av.popoverPresentationController?.permittedArrowDirections = []
        vc.present(av, animated: true)
    }

    private static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var vc = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }
}

// MARK: - เลือกเสียง: วิดีโอจากอัลบั้ม หรือ ไฟล์ mp3
struct VideoFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { video in
            SentTransferredFile(video.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return VideoFile(url: dst)
        }
    }
}

struct SoundPickerRows: View {
    @Binding var file: String?
    @Binding var name: String?
    var placeholder: String = "เสียงเริ่มต้น"
    @State private var busy = false
    @State private var error: String?
    @State private var photo: PhotosPickerItem?
    @State private var player: AVAudioPlayer?

    private func run(_ job: @escaping () async throws -> (file: String, name: String)) {
        busy = true; error = nil
        Task {
            do { let r = try await job(); file = r.file; name = r.name }
            catch { self.error = "แปลงไฟล์ไม่สำเร็จ (วิดีโอต้องมีเสียง): \(error.localizedDescription)" }
            busy = false
        }
    }

    var body: some View {
        Text(name ?? placeholder).foregroundStyle(gold)
        PhotosPicker(selection: $photo, matching: .videos) {
            Label(busy ? "กำลังแปลงไฟล์..." : "เสียงจากวิดีโอ (เลือกจากอัลบั้ม)", systemImage: "video.fill")
        }
        .disabled(busy)
        .onChange(of: photo) { _ in
            guard let p = photo else { return }
            run {
                guard let v = try await p.loadTransferable(type: VideoFile.self) else { throw NSError(domain: "snd", code: 3) }
                return try await SoundImporter.importSound(from: v.url, label: "เสียงจากวิดีโอ")
            }
            photo = nil
        }
        Button {
            DocPicker.present { url in run { try await SoundImporter.importSound(from: url) } }
        } label: {
            Label("ไฟล์ mp3 / ไฟล์เสียง", systemImage: "music.note")
        }
        .disabled(busy)
        if let f = file {
            Button("ลองฟังเสียง") { player = try? AVAudioPlayer(contentsOf: SoundImporter.fileURL(f)); player?.play() }
            Button("กลับไปใช้เสียงเริ่มต้น", role: .destructive) { file = nil; name = nil }
        }
        if let e = error { Text(e).foregroundStyle(.red).font(.caption) }
    }
}

// MARK: - Schedule models
struct Period: Identifiable, Codable {
    var id = UUID()
    var start: Date
    var end: Date
}
struct Cell: Codable {
    var title = ""
    var note = ""
    var color = 0
    var notify = true
    var soundFile: String? = nil
    var soundName: String? = nil
}
struct TableSet: Identifiable, Codable {
    var id = UUID()
    var name: String
    var periods: [Period]
    var cells: [String: Cell]
}
struct ServerInfo: Codable {
    var name = "The Sunday SMP"
    var ip = "thesundaysmpss2.mcsv.me"
    var discord = "https://discord.gg/GYm3SqgdKR"
    var note = ""
}
struct Saved: Codable {
    var items: [ScheduleItem]
    var periods: [Period]
    var cells: [String: Cell]
    var ttNotify: Bool
    var lead: Int
    var ttSoundFile: String?
    var ttSoundName: String?
    var useAlarmKit: Bool? = nil
    var muted: Bool? = nil
    var tables: [TableSet]? = nil
    var currentTable: UUID? = nil
    var server: ServerInfo? = nil
}
struct OldSaved: Decodable { var items: [ScheduleItem] }
struct SharePack: Codable {
    var periods: [Period]
    var cells: [String: Cell]
    var server: ServerInfo? = nil
}
struct SMPAlarmMeta: AlarmMetadata {}
struct Entry {
    var key: String; var title: String; var body: String
    var hour: Int; var minute: Int; var weekdays: [Int]; var sound: String?
    var fixedDate: Date? = nil
}
struct NextUp { var title: String; var date: Date }
let weekdayMap: [Int: Locale.Weekday] = [1: .sunday, 2: .monday, 3: .tuesday, 4: .wednesday, 5: .thursday, 6: .friday, 7: .saturday]

func hm(_ h: Int, _ m: Int) -> Date { Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date() }
func fmt(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d) }

// MARK: - Store + Notifications
final class NotifDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
    // ปุ่ม "เลื่อน 10 นาที" (โหมดแจ้งเตือนแบบแบนเนอร์)
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard r.actionIdentifier == "snooze" else { return }
        let src = r.notification.request.content
        let content = UNMutableNotificationContent()
        content.title = src.title
        content.body = src.body
        content.sound = src.sound
        content.categoryIdentifier = "SMP_ALARM"
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false))
        try? await c.add(req)
    }
}

// MARK: - เข้ารหัสข้อมูลในเครื่อง (Keychain + AES-GCM)
enum AppKeychain {
    private static let service = "com.sundaysmp.schedule.datakey"
    private static let account = "default"

    static func getOrCreateKey() -> SymmetricKey {
        if let data = load() { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        save(data)
        return key
    }

    private static func load() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private static func save(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attrs as CFDictionary, nil)
    }
}

enum AppCrypto {
    static func encrypt(_ data: Data) -> Data? {
        let key = AppKeychain.getOrCreateKey()
        guard let sealed = try? AES.GCM.seal(data, using: key) else { return nil }
        return sealed.combined
    }
    static func decrypt(_ data: Data) -> Data? {
        let key = AppKeychain.getOrCreateKey()
        guard let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var items: [ScheduleItem] = [] { didSet { save() } }
    @Published var periods: [Period] = Store.defaultPeriods() { didSet { save() } }
    @Published var cells: [String: Cell] = [:] { didSet { save() } }
    @Published var ttNotify = true { didSet { save() } }
    @Published var lead = 5 { didSet { save() } }
    @Published var ttSoundFile: String? = nil { didSet { save() } }
    @Published var ttSoundName: String? = nil { didSet { save() } }
    @Published var useAlarmKit = true { didSet { save() } }
    @Published var muted = false { didSet { save() } }
    @Published var server = ServerInfo() { didSet { save() } }
    @Published var tables: [TableSet] = []
    @Published var currentTable = UUID()
    @Published var alarmAuthorized = false
    @Published var authStatus: UNAuthorizationStatus = .notDetermined
    private var akTask: Task<Void, Never>?
    private var loading = false
    private let key = "sunday.v3"
    private let delegate = NotifDelegate()

    static func defaultPeriods() -> [Period] {
        [Period(start: hm(10, 0), end: hm(12, 0)), Period(start: hm(13, 0), end: hm(15, 0)),
         Period(start: hm(16, 0), end: hm(18, 0)), Period(start: hm(19, 0), end: hm(21, 0))]
    }
    func cellKey(_ d: Int, _ p: Period) -> String { "\(d)-\(p.id.uuidString)" }
    var currentTableName: String { tables.first(where: { $0.id == currentTable })?.name ?? "ตารางหลัก" }

    init() {
        let nc = UNUserNotificationCenter.current()
        nc.delegate = delegate
        let snooze = UNNotificationAction(identifier: "snooze", title: "เลื่อน 10 นาที", options: [])
        nc.setNotificationCategories([UNNotificationCategory(identifier: "SMP_ALARM", actions: [snooze],
                                                              intentIdentifiers: [], options: [])])
        let ud = UserDefaults.standard
        if let enc = ud.data(forKey: key), let d = AppCrypto.decrypt(enc), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            apply(s)
        } else if let d = ud.data(forKey: key), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            // ข้อมูลเก่าที่ยังไม่ได้เข้ารหัส (จากเวอร์ชันก่อนหน้า) — ใช้ได้ครั้งนี้ แล้วจะถูกเข้ารหัสใหม่ตอนบันทึกครั้งถัดไป
            apply(s)
        } else if let d = ud.data(forKey: "sunday.v2"), let o = try? JSONDecoder().decode(OldSaved.self, from: d) {
            items = o.items
        } else if let d = ud.data(forKey: "sunday.items"), let v = try? JSONDecoder().decode([ScheduleItem].self, from: d) {
            items = v
        }
        if tables.isEmpty {
            let t = TableSet(name: "ตารางหลัก", periods: periods, cells: cells)
            tables = [t]; currentTable = t.id
        }
        requestAuth()
        requestAlarmAuth()
    }

    private func apply(_ s: Saved) {
        let prev = loading
        loading = true
        defer { loading = prev }
        items = s.items; ttNotify = s.ttNotify; lead = s.lead
        ttSoundFile = s.ttSoundFile; ttSoundName = s.ttSoundName
        useAlarmKit = s.useAlarmKit ?? true
        muted = s.muted ?? false
        server = s.server ?? ServerInfo()
        if let ts = s.tables, !ts.isEmpty {
            tables = ts
            let cur = s.currentTable.flatMap { id in ts.contains(where: { $0.id == id }) ? id : nil } ?? ts[0].id
            currentTable = cur
            if let t = ts.first(where: { $0.id == cur }) { periods = t.periods; cells = t.cells }
        } else {
            periods = s.periods; cells = s.cells
            let t = TableSet(name: "ตารางหลัก", periods: s.periods, cells: s.cells)
            tables = [t]; currentTable = t.id
        }
    }

    func requestAlarmAuth() {
        Task {
            let st = try? await AlarmManager.shared.requestAuthorization()
            self.alarmAuthorized = (st == .authorized)
            self.reschedule()
        }
    }
    func requestAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            Task { @MainActor in self.refreshAuth(); self.reschedule() }
        }
    }
    func refreshAuth() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            Task { @MainActor in
                self.authStatus = s.authorizationStatus
                self.alarmAuthorized = (AlarmManager.shared.authorizationState == .authorized)
            }
        }
    }

    private func makeSaved() -> Saved {
        if let i = tables.firstIndex(where: { $0.id == currentTable }) {
            tables[i].periods = periods; tables[i].cells = cells
        }
        return Saved(items: items, periods: periods, cells: cells, ttNotify: ttNotify, lead: lead,
                     ttSoundFile: ttSoundFile, ttSoundName: ttSoundName, useAlarmKit: useAlarmKit,
                     muted: muted, tables: tables, currentTable: currentTable, server: server)
    }

    private func save() {
        guard !loading else { return }
        if let d = try? JSONEncoder().encode(makeSaved()), let enc = AppCrypto.encrypt(d) { UserDefaults.standard.set(enc, forKey: key) }
        reschedule()
    }

    // MARK: หลายตาราง
    func switchTo(_ id: UUID) {
        guard id != currentTable, let t = tables.first(where: { $0.id == id }) else { return }
        loading = true
        currentTable = id; periods = t.periods; cells = t.cells
        loading = false
        save()
    }
    func addTable(_ name: String) {
        let t = TableSet(name: name, periods: Store.defaultPeriods(), cells: [:])
        tables.append(t)
        switchTo(t.id)
    }
    func renameCurrentTable(_ name: String) {
        if let i = tables.firstIndex(where: { $0.id == currentTable }) { tables[i].name = name }
        save()
    }
    func deleteCurrentTable() {
        guard tables.count > 1 else { return }
        tables.removeAll { $0.id == currentTable }
        let t = tables[0]
        loading = true
        currentTable = t.id; periods = t.periods; cells = t.cells
        loading = false
        save()
    }

    // MARK: คัดลอก/ล้างทั้งวัน
    func copyDay(_ from: Int, to: Int) {
        var c = cells
        for p in periods {
            c[cellKey(to, p)] = cells[cellKey(from, p)]
        }
        cells = c
    }
    func clearDay(_ d: Int) {
        var c = cells
        for p in periods { c[cellKey(d, p)] = nil }
        cells = c
    }

    // MARK: กิจกรรมถัดไป
    private func nextDate(weekday: Int, from t: Date) -> Date? {
        let c = Calendar.current.dateComponents([.hour, .minute], from: t)
        var dc = DateComponents()
        dc.weekday = weekday; dc.hour = c.hour; dc.minute = c.minute; dc.second = 0
        return Calendar.current.nextDate(after: Date(), matching: dc, matchingPolicy: .nextTime)
    }

    func nextUp() -> NextUp? {
        let now = Date()
        var best: NextUp? = nil
        func consider(_ title: String, _ date: Date?) {
            guard let date = date, date > now else { return }
            if best == nil || date < best!.date { best = NextUp(title: title, date: date) }
        }
        for item in items where item.enabled {
            let title = item.title.isEmpty ? "แจ้งเตือน" : item.title
            if let od = item.onceDate { consider(title, od) }
            else { for wd in item.weekdays { consider(title, nextDate(weekday: wd, from: item.time)) } }
        }
        for d in 0..<7 {
            for p in periods {
                if let cell = cells[cellKey(d, p)], !cell.title.isEmpty {
                    consider(cell.title, nextDate(weekday: d + 1, from: p.start))
                }
            }
        }
        return best
    }

    // MARK: โค้ดแชร์ตาราง
    func exportCode() -> String {
        let pack = SharePack(periods: periods, cells: cells, server: server)
        guard let json = try? JSONEncoder().encode(pack),
              let z = try? (json as NSData).compressed(using: .zlib) as Data else { return "" }
        return "SMP1-" + z.base64EncodedString()
    }

    func importCode(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("SMP1-"),
              let z = Data(base64Encoded: String(t.dropFirst(5)), options: .ignoreUnknownCharacters),
              let json = try? (z as NSData).decompressed(using: .zlib) as Data,
              let pack = try? JSONDecoder().decode(SharePack.self, from: json),
              !pack.periods.isEmpty else { return false }
        loading = true
        periods = pack.periods
        cells = pack.cells
        if let sv = pack.server { server = sv }
        loading = false
        save()
        return true
    }

    // MARK: สำรอง/กู้คืนเป็นไฟล์
    func backupURL() -> URL? {
        guard let d = try? JSONEncoder().encode(makeSaved()) else { return nil }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("SundaySMP-backup.json")
        do { try d.write(to: u) } catch { return nil }
        return u
    }

    func restore(from url: URL) -> Bool {
        guard let d = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(Saved.self, from: d) else { return false }
        apply(s)
        save()
        return true
    }

    // MARK: ตั้งเวลาเตือน
    private func sound(_ f: String?) -> UNNotificationSound {
        if let f = f { return UNNotificationSound(named: UNNotificationSoundName(f)) }
        return .default
    }

    private func entries() -> [Entry] {
        if muted { return [] }
        var out: [Entry] = []
        let now = Date()
        for item in items where item.enabled {
            let title = item.title.isEmpty ? "The Sunday SMP" : item.title
            if let od = item.onceDate {
                guard od > now else { continue }
                let c = Calendar.current.dateComponents([.hour, .minute], from: od)
                out.append(Entry(key: "a-\(item.id)", title: title, body: "ถึงเวลาแล้ว \(fmt(od))",
                                 hour: c.hour ?? 0, minute: c.minute ?? 0, weekdays: [], sound: item.soundFile, fixedDate: od))
            } else {
                let c = Calendar.current.dateComponents([.hour, .minute], from: item.time)
                out.append(Entry(key: "a-\(item.id)", title: title, body: "ถึงเวลาแล้ว \(fmt(item.time))",
                                 hour: c.hour ?? 0, minute: c.minute ?? 0,
                                 weekdays: item.weekdays.sorted(), sound: item.soundFile))
            }
        }
        guard ttNotify else { return out }
        for d in 0..<7 {
            for p in periods {
                guard let cell = cells[cellKey(d, p)], !cell.title.isEmpty, cell.notify else { continue }
                let fire = Calendar.current.date(byAdding: .minute, value: -lead, to: p.start) ?? p.start
                let c = Calendar.current.dateComponents([.hour, .minute], from: fire)
                let sc = Calendar.current.dateComponents([.hour, .minute], from: p.start)
                var wd = d + 1
                if lead > 0 && (c.hour ?? 0) * 60 + (c.minute ?? 0) > (sc.hour ?? 0) * 60 + (sc.minute ?? 0) {
                    wd = wd == 1 ? 7 : wd - 1
                }
                out.append(Entry(key: "t-\(d)-\(p.id.uuidString)", title: cell.title,
                                 body: "\(fmt(p.start))–\(fmt(p.end))" + (cell.note.isEmpty ? "" : "  \(cell.note)"),
                                 hour: c.hour ?? 0, minute: c.minute ?? 0, weekdays: [wd],
                                 sound: cell.soundFile ?? ttSoundFile))
            }
        }
        return out
    }

    func reschedule() {
        let c = UNUserNotificationCenter.current()
        c.removeAllPendingNotificationRequests()
        let es = entries()
        if useAlarmKit && alarmAuthorized { runAlarmKit(es); return }
        runAlarmKit([])
        for e in es {
            let content = UNMutableNotificationContent()
            content.title = e.title
            content.body = e.body
            content.sound = sound(e.sound)
            content.categoryIdentifier = "SMP_ALARM"
            if let fd = e.fixedDate {
                let dc = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fd)
                c.add(UNNotificationRequest(identifier: "\(e.key)-once", content: content,
                      trigger: UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)))
                continue
            }
            let days: [Int?] = e.weekdays.count >= 7 ? [nil] : e.weekdays.map { Optional($0) }
            for wd in days {
                var dc = DateComponents(hour: e.hour, minute: e.minute)
                if let wd = wd { dc.weekday = wd }
                c.add(UNNotificationRequest(identifier: "\(e.key)-\(wd ?? 0)", content: content,
                      trigger: UNCalendarNotificationTrigger(dateMatching: dc, repeats: true)))
            }
        }
    }

    // เตือนเต็มหน้าจอแบบนาฬิกาปลุก (AlarmKit)
    private func runAlarmKit(_ es: [Entry], clear: Bool = true) {
        let prev = akTask
        akTask = Task { @MainActor in
            await prev?.value
            await self.scheduleAlarmKit(es, clear: clear)
        }
    }

    private func scheduleAlarmKit(_ es: [Entry], clear: Bool) async {
        let mgr = AlarmManager.shared
        if clear, let existing = try? mgr.alarms {
            for a in existing { try? mgr.cancel(id: a.id) }
        }
        for e in es {
            let schedule: Alarm.Schedule
            if let fd = e.fixedDate {
                schedule = Alarm.Schedule.fixed(fd)
            } else {
                let wk = e.weekdays.compactMap { weekdayMap[$0] }
                let rep: Alarm.Schedule.Relative.Recurrence = wk.isEmpty ? .never : .weekly(wk)
                schedule = Alarm.Schedule.relative(Alarm.Schedule.Relative(
                    time: .init(hour: e.hour, minute: e.minute), repeats: rep))
            }
            let stop = AlarmButton(text: "หยุด", textColor: .black, systemImageName: "stop.circle")
            let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: e.title), stopButton: stop)
            let attrs = AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                                        metadata: SMPAlarmMeta(), tintColor: gold)
            let snd: AlertConfiguration.AlertSound = e.sound.map { .named($0) } ?? .default
            let cfg = AlarmManager.AlarmConfiguration<SMPAlarmMeta>.alarm(schedule: schedule, attributes: attrs, sound: snd)
            _ = try? await mgr.schedule(id: UUID(), configuration: cfg)
        }
    }

    func sendTest() {
        if useAlarmKit && alarmAuthorized {
            let c = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(90))
            let e = Entry(key: "test", title: "ทดสอบนาฬิกาปลุก", body: "", hour: c.hour ?? 0,
                          minute: c.minute ?? 0, weekdays: [], sound: ttSoundFile)
            runAlarmKit([e], clear: false)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "The Sunday SMP"
        content.body = "ทดสอบแจ้งเตือน"
        content.sound = sound(ttSoundFile)
        content.categoryIdentifier = "SMP_ALARM"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "test", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }
}


// MARK: - Theme (Warm Obsidian & Burnished Brass)
enum Theme {
    // Surfaces — warm obsidian layers instead of flat void black
    static let canvas       = Color(red: 0.055, green: 0.051, blue: 0.047)   // #0E0D0C
    static let canvasDeep   = Color(red: 0.039, green: 0.035, blue: 0.031)   // #0A0908
    static let surface      = Color(red: 0.098, green: 0.090, blue: 0.082)   // #191715
    static let surfaceHigh  = Color(red: 0.133, green: 0.122, blue: 0.110)   // #221F1C
    static let surfaceInset = Color(red: 0.075, green: 0.071, blue: 0.063)   // #131210

    // Hairlines — crisp subtle edges instead of heavy glowing strokes
    static let hairline       = Color.white.opacity(0.075)
    static let hairlineStrong = Color.white.opacity(0.14)
    static let topHighlight   = Color.white.opacity(0.09)

    // Accents — restrained champagne / antique brass
    static let brass       = Color(red: 0.898, green: 0.761, blue: 0.459)    // #E5C275
    static let brassBright = Color(red: 0.961, green: 0.886, blue: 0.706)    // #F5E2B4
    static let brassDeep   = Color(red: 0.690, green: 0.525, blue: 0.220)    // #B08638
    static let brassTint   = Color(red: 0.898, green: 0.761, blue: 0.459).opacity(0.14)

    // Text hierarchy
    static let textPrimary   = Color(red: 0.957, green: 0.941, blue: 0.910)  // #F4F0E8
    static let textSecondary = Color(red: 0.659, green: 0.631, blue: 0.588)  // #A8A196
    static let textTertiary  = Color(red: 0.439, green: 0.416, blue: 0.384)  // #706A62

    // Status
    static let danger  = Color(red: 0.878, green: 0.424, blue: 0.376)        // #E06C60
    static let warning = Color(red: 0.910, green: 0.651, blue: 0.310)        // #E8A64F
    static let success = Color(red: 0.494, green: 0.745, blue: 0.580)        // #7EBE94

    static let brassGrad = LinearGradient(
        colors: [brassBright, brass, brassDeep],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    static let brassButtonGrad = LinearGradient(
        colors: [Color(red: 0.933, green: 0.816, blue: 0.549), brass],
        startPoint: .top, endPoint: .bottom
    )
}

// Keep top-level aliases so existing Store / SoundPickerRows compile untouched
let gold = Theme.brass
let goldGrad = Theme.brassGrad

// Curated muted editorial palette (8 colors matching saved index 0...7)
let palette: [Color] = [
    Color(red: 0.898, green: 0.761, blue: 0.459), // Champagne Brass
    Color(red: 0.855, green: 0.506, blue: 0.420), // Terracotta
    Color(red: 0.494, green: 0.745, blue: 0.580), // Sage
    Color(red: 0.459, green: 0.651, blue: 0.820), // Slate Blue
    Color(red: 0.690, green: 0.580, blue: 0.820), // Dusty Lavender
    Color(red: 0.882, green: 0.678, blue: 0.388), // Ochre Amber
    Color(red: 0.420, green: 0.710, blue: 0.690), // Seafoam Teal
    Color(red: 0.560, green: 0.545, blue: 0.520)  // Warm Graphite
]

let paletteNames: [String] = [
    "ทองแชมเปญ", "อิฐดินเผา", "เขียวเสจ", "ฟ้าหม่น",
    "ม่วงลาเวนเดอร์", "อำพัน", "เขียวน้ำทะเล", "เทาอุ่น"
]

enum Haptics {
    static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}

struct BGView: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Theme.canvas, Theme.canvasDeep],
                startPoint: .top, endPoint: .bottom
            )
            // Soft warm ambient light at top — restrained so content leads
            RadialGradient(
                colors: [Theme.brass.opacity(0.085), .clear],
                center: UnitPoint(x: 0.5, y: -0.08),
                startRadius: 20, endRadius: 420
            )
        }
    }
}
let bg = BGView()

struct HairlineCardModifier: ViewModifier {
    var cornerRadius: CGFloat
    var fill: Color
    var border: Color
    var padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(border, lineWidth: 1)
            )
            .overlay(
                // Subtle top-edge specular highlight like machined anodized metal
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Theme.topHighlight, .clear, .clear],
                            startPoint: .top, endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
    }
}

extension View {
    func obsidianCard(_ r: CGFloat = 18, fill: Color = Theme.surface, border: Color = Theme.hairline, padding: CGFloat = 16) -> some View {
        modifier(HairlineCardModifier(cornerRadius: r, fill: fill, border: border, padding: padding))
    }
    func goldCard(_ r: CGFloat = 18) -> some View {
        obsidianCard(r, fill: Theme.surface, border: Theme.brass.opacity(0.28), padding: 14)
    }
    func glassRows() -> some View {
        self.listRowBackground(Theme.surface)
            .listRowSeparatorTint(Theme.hairline)
    }
}

struct SettingsIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct PrimaryBrassButtonStyle: ButtonStyle {
    var fullWidth: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(red: 0.08, green: 0.06, blue: 0.03))
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Theme.brassButtonGrad,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .opacity(configuration.isPressed ? 0.84 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

struct SecondaryGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Theme.surfaceHigh, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.hairlineStrong, lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

// MARK: - App
@main
struct SundaySMPScheduleApp: App {
    @StateObject private var store = Store()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(Theme.brass)
        }
        .onChange(of: phase) { _ in
            if phase == .active { store.refreshAuth() }
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            TimetableView().tabItem { Label("ตาราง", systemImage: "calendar") }
            AlarmsView().tabItem { Label("แจ้งเตือน", systemImage: "alarm") }
            ServerView().tabItem { Label("เซิร์ฟเวอร์", systemImage: "server.rack") }
            SettingsView().tabItem { Label("ตั้งค่า", systemImage: "gearshape") }
        }
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarBackground(Theme.canvasDeep.opacity(0.96), for: .tabBar)
    }
}

// MARK: - Timetable (ตาราง)
struct CellRef: Identifiable { let day: Int; let slot: UUID; var id: String { "\(day)-\(slot.uuidString)" } }
struct SlotRef: Identifiable { let id: UUID }

struct NextUpCard: View {
    @EnvironmentObject var store: Store
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            if let n = store.nextUp() {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.brassTint)
                            .frame(width: 44, height: 44)
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Theme.brass)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("กิจกรรมถัดไป")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                        Text(n.title)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(n.date, format: .dateTime.weekday(.wide).hour().minute())
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("อีก")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Theme.textTertiary)
                        Text(n.date, style: .relative)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.brass)
                            .monospacedDigit()
                            .multilineTextAlignment(.trailing)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.brassTint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .obsidianCard(18, fill: Theme.surface, border: Theme.brass.opacity(0.22), padding: 14)
                .padding(.horizontal, 16)
            }
        }
    }
}

struct TimetableView: View {
    @EnvironmentObject var store: Store
    @State private var edit: CellRef?
    @State private var slotEdit: SlotRef?
    @State private var showNameAlert = false
    @State private var nameMode = 0
    @State private var nameText = ""
    private let days = ["อา.", "จ.", "อ.", "พ.", "พฤ.", "ศ.", "ส."]
    private let fullDays = ["อาทิตย์", "จันทร์", "อังคาร", "พุธ", "พฤหัส", "ศุกร์", "เสาร์"]
    private var today: Int { Calendar.current.component(.weekday, from: Date()) - 1 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    heroStrip
                    NextUpCard()
                    if store.muted {
                        HStack(spacing: 10) {
                            Image(systemName: "bell.slash.fill")
                                .foregroundStyle(Theme.warning)
                            Text("ปิดการแจ้งเตือนทั้งหมดอยู่ แตะรูประฆังมุมขวาบนเพื่อเปิด")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.warning)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Theme.warning.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.warning.opacity(0.25), lineWidth: 1))
                        .padding(.horizontal, 16)
                    }

                    if store.periods.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "calendar.badge.plus")
                                .font(.system(size: 36))
                                .foregroundStyle(Theme.textTertiary)
                            Text("ยังไม่มีช่วงเวลาในตาราง")
                                .font(.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                            Button {
                                Haptics.tap()
                                store.periods = Store.defaultPeriods()
                            } label: {
                                Label("เพิ่มช่วงเวลาเริ่มต้น", systemImage: "plus")
                            }
                            .buttonStyle(PrimaryBrassButtonStyle())
                        }
                        .frame(maxWidth: .infinity)
                        .obsidianCard(18, padding: 28)
                        .padding(.horizontal, 16)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                grid
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 4)
                            }
                            HStack(spacing: 14) {
                                hintItem("แตะช่อง", "ใส่กิจกรรม")
                                hintItem("แตะเวลา", "แก้ช่วง")
                                hintItem("แตะวัน", "คัดลอก/ล้าง")
                            }
                            .padding(.horizontal, 18)
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
            .background(bg.ignoresSafeArea())
            .navigationTitle("The Sunday SMP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { tableMenu }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Haptics.tap()
                        store.muted.toggle()
                    } label: {
                        Image(systemName: store.muted ? "bell.slash.fill" : "bell")
                            .foregroundStyle(store.muted ? Theme.warning : Theme.textPrimary)
                    }
                    Button {
                        Haptics.tap()
                        store.periods.append(Period(start: hm(21, 0), end: hm(22, 0)))
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.brass)
                    }
                }
            }
            .sheet(item: $edit) { r in CellEditor(ref: r) }
            .sheet(item: $slotEdit) { r in SlotEditor(id: r.id) }
            .alert(nameMode == 0 ? "ตารางใหม่" : "เปลี่ยนชื่อตาราง", isPresented: $showNameAlert) {
                TextField("ชื่อตาราง", text: $nameText)
                Button("ตกลง") {
                    let n = nameText.trimmingCharacters(in: .whitespaces)
                    guard !n.isEmpty else { return }
                    if nameMode == 0 { store.addTable(n) } else { store.renameCurrentTable(n) }
                }
                Button("ยกเลิก", role: .cancel) {}
            }
        }
    }

    private var heroStrip: some View {
        HStack(spacing: 14) {
            Image("cover")
                .resizable()
                .scaledToFit()
                .frame(height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(store.currentTableName)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("วันนี้ · วัน\(fullDays[today])")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.brass)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func hintItem(_ key: String, _ desc: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(desc)
                .font(.caption2)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    private var tableMenu: some View {
        Menu {
            ForEach(store.tables) { t in
                Button {
                    Haptics.tap()
                    store.switchTo(t.id)
                } label: {
                    if t.id == store.currentTable { Label(t.name, systemImage: "checkmark") } else { Text(t.name) }
                }
            }
            Divider()
            Button { nameMode = 0; nameText = ""; showNameAlert = true } label: {
                Label("เพิ่มตารางใหม่", systemImage: "plus")
            }
            Button { nameMode = 1; nameText = store.currentTableName; showNameAlert = true } label: {
                Label("เปลี่ยนชื่อตารางนี้", systemImage: "pencil")
            }
            Button(role: .destructive) { store.deleteCurrentTable() } label: {
                Label("ลบตารางนี้", systemImage: "trash")
            }
            .disabled(store.tables.count <= 1)
        } label: {
            HStack(spacing: 5) {
                Text(store.currentTableName)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Theme.surfaceHigh, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        }
    }

    private var grid: some View {
        VStack(spacing: 7) {
            // Header row
            HStack(spacing: 7) {
                Text("วัน")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 66, height: 46)
                    .background(Theme.surfaceInset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                ForEach(store.periods) { p in
                    Button {
                        Haptics.tap()
                        slotEdit = SlotRef(id: p.id)
                    } label: {
                        VStack(spacing: 2) {
                            Text(fmt(p.start))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                                .monospacedDigit()
                            Text("– \(fmt(p.end))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Theme.textTertiary)
                                .monospacedDigit()
                        }
                        .frame(width: 108, height: 46)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            // Day rows
            ForEach(0..<7, id: \.self) { d in
                HStack(spacing: 7) {
                    Menu {
                        ForEach(0..<7, id: \.self) { t in
                            if t != d {
                                Button("คัดลอกวัน\(fullDays[d])ไปวัน\(fullDays[t])") { store.copyDay(d, to: t) }
                            }
                        }
                        Divider()
                        Button("ล้างทั้งวัน", role: .destructive) { store.clearDay(d) }
                    } label: { dayLabel(d) }
                    ForEach(store.periods) { p in cellView(d, p) }
                }
            }
        }
    }

    private func dayLabel(_ d: Int) -> some View {
        let isToday = (d == today)
        return VStack(spacing: 3) {
            Text(days[d])
                .font(.subheadline.weight(isToday ? .bold : .semibold))
                .foregroundStyle(isToday ? Color(red: 0.08, green: 0.06, blue: 0.03) : Theme.textPrimary)
            if isToday {
                Text("วันนี้")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color(red: 0.08, green: 0.06, blue: 0.03).opacity(0.75))
            } else {
                Image(systemName: "ellipsis")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .frame(width: 66, height: 76)
        .background(
            isToday ? AnyShapeStyle(Theme.brassButtonGrad) : AnyShapeStyle(Theme.surface),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isToday ? Color.clear : Theme.hairline, lineWidth: 1)
        )
    }

    private func cellView(_ d: Int, _ p: Period) -> some View {
        let c = store.cells[store.cellKey(d, p)] ?? Cell()
        let tint = palette[min(max(c.color, 0), palette.count - 1)]
        let isToday = (d == today)
        let isEmpty = c.title.isEmpty

        return Button {
            Haptics.tap()
            edit = CellRef(day: d, slot: p.id)
        } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isEmpty ? Theme.surfaceInset : tint.opacity(0.13))

                if !isEmpty {
                    // Clean architectural left accent stripe instead of loud gradients
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(tint)
                        .frame(width: 3.5)
                        .padding(.vertical, 10)
                        .padding(.leading, 6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    if isEmpty {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textTertiary.opacity(0.45))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text(c.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                        if !c.note.isEmpty {
                            Text(c.note)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 5) {
                            if !c.notify {
                                Image(systemName: "bell.slash.fill")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            if c.soundFile != nil {
                                Image(systemName: "music.note")
                                    .foregroundStyle(tint)
                            }
                        }
                        .font(.system(size: 9))
                    }
                }
                .padding(.leading, isEmpty ? 0 : 15)
                .padding(.trailing, isEmpty ? 0 : 8)
                .padding(.vertical, isEmpty ? 0 : 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isEmpty ? .center : .topLeading)
            }
            .frame(width: 108, height: 76)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isToday
                            ? (isEmpty ? Theme.brass.opacity(0.32) : tint.opacity(0.65))
                            : (isEmpty ? Theme.hairline.opacity(0.65) : tint.opacity(0.28)),
                        lineWidth: isToday && !isEmpty ? 1.25 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

struct CellEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let ref: CellRef
    @State private var c = Cell()
    private var key: String { "\(ref.day)-\(ref.slot.uuidString)" }

    var body: some View {
        NavigationStack {
            Form {
                Section("รายละเอียด") {
                    TextField("ชื่อกิจกรรม", text: $c.title)
                    TextField("บันทึกเพิ่มเติม", text: $c.note)
                }.glassRows()
                Section("แถบสี") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                        ForEach(0..<palette.count, id: \.self) { i in
                            let active = (c.color == i)
                            Button {
                                Haptics.tap()
                                c.color = i
                            } label: {
                                VStack(spacing: 4) {
                                    Circle()
                                        .fill(palette[i])
                                        .frame(width: 30, height: 30)
                                        .overlay(
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 12, weight: .bold))
                                                .foregroundStyle(Color.black.opacity(0.8))
                                                .opacity(active ? 1 : 0)
                                        )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(Theme.textPrimary, lineWidth: active ? 2 : 0)
                                                .padding(-3)
                                        )
                                    Text(paletteNames[i])
                                        .font(.system(size: 10, weight: active ? .semibold : .regular))
                                        .foregroundStyle(active ? Theme.textPrimary : Theme.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }.glassRows()
                Section {
                    Toggle("แจ้งเตือนกิจกรรมนี้", isOn: $c.notify).tint(Theme.brass)
                }.glassRows()
                Section("เสียงเฉพาะกิจกรรมนี้") {
                    SoundPickerRows(file: $c.soundFile, name: $c.soundName, placeholder: "ใช้เสียงของตาราง")
                }.glassRows()
                Section {
                    Button("ล้างช่องนี้", role: .destructive) {
                        Haptics.notify(.warning)
                        store.cells[key] = nil
                        dismiss()
                    }
                }.glassRows()
            }
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("แก้ไขช่อง")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("ยกเลิก") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("บันทึก") {
                        Haptics.notify(.success)
                        store.cells[key] = c.title.isEmpty ? nil : c
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { c = store.cells[key] ?? Cell() }
        }
    }
}

struct SlotEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let id: UUID

    var body: some View {
        NavigationStack {
            Form {
                if let i = store.periods.firstIndex(where: { $0.id == id }) {
                    Section("กำหนดเวลา") {
                        DatePicker("เริ่ม", selection: $store.periods[i].start, displayedComponents: .hourAndMinute)
                        DatePicker("สิ้นสุด", selection: $store.periods[i].end, displayedComponents: .hourAndMinute)
                    }.glassRows()
                    Section {
                        Button("ลบช่วงเวลานี้", role: .destructive) {
                            Haptics.notify(.warning)
                            store.periods.remove(at: i)
                            dismiss()
                        }
                    }.glassRows()
                }
            }
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("ช่วงเวลา")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("เสร็จ") { dismiss() }.fontWeight(.semibold) } }
        }
    }
}

// MARK: - Alarms (สไตล์แอปนาฬิกา)
struct AlarmsView: View {
    @EnvironmentObject var store: Store
    @State private var editing: ScheduleItem?

    private func daysText(_ s: Set<Int>) -> String {
        if s.count >= 7 { return "ทุกวัน" }
        let n = ["อา", "จ", "อ", "พ", "พฤ", "ศ", "ส"]
        return s.sorted().map { n[$0 - 1] }.joined(separator: " ")
    }

    private func subtitle(_ item: ScheduleItem) -> String {
        let name = item.title.isEmpty ? "แจ้งเตือน" : item.title
        if let od = item.onceDate {
            return "\(name) · \(od.formatted(date: .abbreviated, time: .omitted)) (ครั้งเดียว)"
        }
        return "\(name) · \(daysText(item.weekdays))"
    }

    private var enabledCount: Int {
        store.items.filter { $0.enabled }.count
    }

    var body: some View {
        NavigationStack {
            List {
                if !store.items.isEmpty {
                    HStack {
                        Text("เปิดใช้งานอยู่ \(enabledCount) จาก \(store.items.count) รายการ")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textTertiary)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                }

                ForEach($store.items) { $item in
                    let expired = (item.onceDate ?? .distantFuture) < Date()
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(fmt(item.time))
                                .font(.system(size: 46, weight: .light))
                                .tracking(-1.2)
                                .monospacedDigit()
                                .foregroundStyle(item.enabled ? Theme.textPrimary : Theme.textTertiary)
                            Text(subtitle(item))
                                .font(.subheadline)
                                .foregroundStyle(item.enabled ? Theme.textSecondary : Theme.textTertiary)
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                if expired {
                                    Label("หมดเวลาแล้ว", systemImage: "exclamationmark.circle.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.danger)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Theme.danger.opacity(0.14), in: Capsule())
                                }
                                if let n = item.soundName {
                                    Label(n, systemImage: "music.note")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(item.enabled ? Theme.brass : Theme.textTertiary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(
                                            (item.enabled ? Theme.brassTint : Theme.surfaceHigh),
                                            in: Capsule()
                                        )
                                        .lineLimit(1)
                                }
                            }
                            .padding(.top, 2)
                        }
                        Spacer()
                        Toggle("", isOn: $item.enabled)
                            .labelsHidden()
                            .tint(Theme.brass)
                    }
                    .obsidianCard(
                        18,
                        fill: item.enabled ? Theme.surface : Theme.surfaceInset,
                        border: item.enabled ? Theme.hairlineStrong : Theme.hairline,
                        padding: 16
                    )
                    .animation(.easeOut(duration: 0.2), value: item.enabled)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.tap()
                        editing = item
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                }
                .onDelete { store.items.remove(atOffsets: $0) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("แจ้งเตือน")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Haptics.tap()
                        editing = ScheduleItem()
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                            .foregroundStyle(Theme.brass)
                    }
                }
            }
            .overlay {
                if store.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "alarm")
                            .font(.system(size: 38, weight: .light))
                            .foregroundStyle(Theme.textTertiary)
                        Text("ยังไม่มีการแจ้งเตือน")
                            .font(.headline)
                            .foregroundStyle(Theme.textSecondary)
                        Text("แตะ + มุมขวาบนเพื่อตั้งเวลาใหม่")
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            .sheet(item: $editing) { item in
                EditView(item: item) { saved in
                    if let i = store.items.firstIndex(where: { $0.id == saved.id }) { store.items[i] = saved }
                    else { store.items.append(saved) }
                }
            }
        }
    }
}

struct EditView: View {
    @State var item: ScheduleItem
    var onSave: (ScheduleItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var once = false
    @State private var onceDate = Date().addingTimeInterval(3600)
    private let days = ["อา", "จ", "อ", "พ", "พฤ", "ศ", "ส"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("ประเภท", selection: $once) {
                        Text("ซ้ำทุกสัปดาห์").tag(false)
                        Text("ครั้งเดียว (ระบุวันที่)").tag(true)
                    }
                    .pickerStyle(.segmented)
                }.glassRows()
                if once {
                    Section("วันและเวลา") {
                        DatePicker("เตือนเมื่อ", selection: $onceDate, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    }.glassRows()
                } else {
                    Section {
                        DatePicker("เวลา", selection: $item.time, displayedComponents: .hourAndMinute)
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                    }.glassRows()
                }
                Section("ชื่อ") { TextField("เช่น เปิดเซิร์ฟ / กิจกรรม", text: $item.title) }.glassRows()
                if !once {
                    Section("ทำซ้ำ") {
                        HStack(spacing: 6) {
                            ForEach(1...7, id: \.self) { d in
                                let on = item.weekdays.contains(d)
                                Text(days[d - 1])
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(
                                        on ? AnyShapeStyle(Theme.brassButtonGrad) : AnyShapeStyle(Theme.surfaceHigh),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .foregroundStyle(on ? Color(red: 0.08, green: 0.06, blue: 0.03) : Theme.textSecondary)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(on ? Color.clear : Theme.hairline, lineWidth: 1)
                                    )
                                    .onTapGesture {
                                        Haptics.tap()
                                        if on { item.weekdays.remove(d) } else { item.weekdays.insert(d) }
                                    }
                            }
                        }
                        .padding(.vertical, 2)
                    }.glassRows()
                }
                Section("เสียง (สูงสุด 30 วินาที)") {
                    SoundPickerRows(file: $item.soundFile, name: $item.soundName)
                }.glassRows()
            }
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("แก้ไขแจ้งเตือน")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("ยกเลิก") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("บันทึก") {
                        Haptics.notify(.success)
                        if once {
                            item.onceDate = onceDate; item.time = onceDate; item.weekdays = []
                        } else {
                            item.onceDate = nil
                            if item.weekdays.isEmpty { item.weekdays = Set(1...7) }
                        }
                        onSave(item); dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let d = item.onceDate { once = true; onceDate = d }
            }
        }
    }
}

// MARK: - Server (ข้อมูลเซิร์ฟเวอร์)
struct ServerView: View {
    @EnvironmentObject var store: Store
    @State private var editing = false
    @State private var copied = false

    private var discordURL: URL? {
        var s = store.server.discord.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        return URL(string: s)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Editorial hero header
                    VStack(spacing: 12) {
                        Image("cover")
                            .resizable()
                            .scaledToFit()
                            .frame(height: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 1)
                            )
                        Text(store.server.name)
                            .font(.title.weight(.bold))
                            .tracking(-0.3)
                            .foregroundStyle(Theme.textPrimary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)

                    // IP card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            SettingsIcon(systemName: "server.rack", tint: Theme.brass)
                            Text("ที่อยู่เซิร์ฟเวอร์ (IP)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        HStack(spacing: 10) {
                            Text(store.server.ip.isEmpty ? "ยังไม่ได้ใส่ IP" : store.server.ip)
                                .font(.body.monospaced().weight(.semibold))
                                .foregroundStyle(store.server.ip.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = store.server.ip
                                Haptics.notify(.success)
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { copied = true }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    withAnimation { copied = false }
                                }
                            } label: {
                                Label(copied ? "คัดลอกแล้ว" : "คัดลอก", systemImage: copied ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(PrimaryBrassButtonStyle())
                            .disabled(store.server.ip.isEmpty)
                            .opacity(store.server.ip.isEmpty ? 0.45 : 1)
                        }
                        .padding(12)
                        .background(Theme.surfaceInset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .obsidianCard(18)

                    // Discord card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            SettingsIcon(systemName: "bubble.left.and.bubble.right.fill", tint: Color(red: 0.459, green: 0.651, blue: 0.820))
                            Text("Discord")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        if let u = discordURL {
                            Link(destination: u) {
                                Label("เปิดลิงก์ Discord", systemImage: "arrow.up.right")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(PrimaryBrassButtonStyle(fullWidth: true))
                            Text(store.server.discord)
                                .font(.caption)
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                        } else {
                            Text("ยังไม่ได้ใส่ลิงก์ Discord")
                                .font(.subheadline)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .obsidianCard(18)

                    if !store.server.note.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                SettingsIcon(systemName: "note.text", tint: Theme.textSecondary)
                                Text("หมายเหตุ")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            Text(store.server.note)
                                .font(.subheadline)
                                .foregroundStyle(Theme.textPrimary)
                                .lineSpacing(4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .obsidianCard(18)
                    }
                }
                .padding(16)
            }
            .background(bg.ignoresSafeArea())
            .navigationTitle("เซิร์ฟเวอร์")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("แก้ไข") {
                    Haptics.tap()
                    editing = true
                }
                .foregroundStyle(Theme.brass)
            }
            .sheet(isPresented: $editing) { ServerEditor() }
        }
    }
}

struct ServerEditor: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var s = ServerInfo()

    var body: some View {
        NavigationStack {
            Form {
                Section("ชื่อเซิร์ฟเวอร์") { TextField("The Sunday SMP", text: $s.name) }.glassRows()
                Section("ที่อยู่เซิร์ฟเวอร์ (IP)") {
                    HStack {
                        Text(s.ip.isEmpty ? "ยังไม่ได้ตั้งค่า" : s.ip).foregroundStyle(gold)
                        Spacer()
                        Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    }
                    Text("IP เซิร์ฟถูกล็อกไว้ แก้ไขในแอปไม่ได้").font(.caption).foregroundStyle(.secondary)
                }.glassRows()
                Section("ลิงก์ Discord") {
                    HStack {
                        Text(s.discord.isEmpty ? "ยังไม่ได้ตั้งค่า" : s.discord).foregroundStyle(gold).lineLimit(1)
                        Spacer()
                        Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    }
                    Text("ลิงก์ Discord ถูกล็อกไว้ แก้ไขในแอปไม่ได้").font(.caption).foregroundStyle(.secondary)
                }.glassRows()
                Section("หมายเหตุ") {
                    TextField("เช่น เวอร์ชัน กติกา", text: $s.note, axis: .vertical).lineLimit(1...5)
                }.glassRows()
            }
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("แก้ไขข้อมูลเซิร์ฟ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("ยกเลิก") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("บันทึก") {
                        Haptics.notify(.success)
                        s.ip = store.server.ip        // IP ถูกล็อก ไม่ให้แก้จากหน้านี้
                        s.discord = store.server.discord   // ลิงก์ Discord ถูกล็อก ไม่ให้แก้จากหน้านี้
                        store.server = s
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { s = store.server }
        }
    }
}

// MARK: - Settings
private let obfKey: [UInt8] = [90, 60, 145, 126, 34, 212, 11, 111]
private let obfDiscord: [UInt8] = [50, 72, 229, 14, 81, 238, 36, 64, 62, 85, 226, 29, 77, 166, 111, 65, 61, 91, 190, 57, 123, 185, 56, 60, 43, 91, 245, 53, 112]
private func deobf(_ bytes: [UInt8], _ key: [UInt8]) -> String {
    let out = bytes.enumerated().map { i, b in b ^ key[i % key.count] }
    return String(decoding: out, as: UTF8.self)
}
var devDiscordURL: String { deobf(obfDiscord, obfKey) }

struct SettingsView: View {
    @EnvironmentObject var store: Store
    @State private var pasted = ""
    @State private var copied = false
    @State private var confirmImport = false
    @State private var msg: String?

    var body: some View {
        NavigationStack {
            Form {
                if store.authStatus == .denied {
                    Section {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "exclamationmark.triangle.fill", tint: Theme.warning)
                            Text("แอปยังไม่ได้รับอนุญาตให้แจ้งเตือน")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                        Button("เปิดการตั้งค่าแจ้งเตือน") {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                        .foregroundStyle(Theme.brass)
                    }.glassRows()
                } else if store.authStatus == .notDetermined {
                    Section {
                        Button {
                            store.requestAuth()
                        } label: {
                            HStack(spacing: 10) {
                                SettingsIcon(systemName: "bell.badge.fill", tint: Theme.brass)
                                Text("อนุญาตการแจ้งเตือน")
                                    .foregroundStyle(Theme.textPrimary)
                            }
                        }
                    }.glassRows()
                }

                Section {
                    Toggle(isOn: $store.muted) {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: store.muted ? "bell.slash.fill" : "bell.fill", tint: store.muted ? Theme.warning : Theme.brass)
                            Text("ปิดการแจ้งเตือนทั้งหมด")
                        }
                    }
                    .tint(Theme.brass)
                } header: {
                    Text("การแจ้งเตือน")
                } footer: {
                    Text("เปิดสวิตช์นี้เพื่อหยุดเตือนทุกอย่างชั่วคราว ปิดเมื่อไหร่ก็กลับมาเตือนตามเดิม")
                }.glassRows()

                Section {
                    Toggle(isOn: $store.useAlarmKit) {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "alarm.fill", tint: Theme.brass)
                            Text("เตือนเต็มหน้าจอแบบนาฬิกาปลุก")
                        }
                    }
                    .tint(Theme.brass)
                    if store.useAlarmKit && !store.alarmAuthorized {
                        Text("ยังไม่ได้รับอนุญาต: ไปที่ตั้งค่า > แอปนี้ แล้วเปิดสิทธิ์ ปลุกและตัวจับเวลา")
                            .font(.caption)
                            .foregroundStyle(Theme.warning)
                        Button("ขออนุญาตอีกครั้ง") { store.requestAlarmAuth() }
                    }
                } header: {
                    Text("รูปแบบการเตือน")
                } footer: {
                    Text("ถึงเวลาแล้วหน้าจอจะเด้งเต็มจอแบบนาฬิกาปลุก ดังต่อเนื่องจนกว่าจะกดหยุด ถ้าปิดสวิตช์นี้ จะเป็นแจ้งเตือนแบบแบนเนอร์ที่มีปุ่มเลื่อน 10 นาที")
                }.glassRows()

                Section("แจ้งเตือนตาราง") {
                    Toggle(isOn: $store.ttNotify) {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "calendar", tint: Theme.success)
                            Text("เตือนตามกิจกรรมในตาราง")
                        }
                    }
                    .tint(Theme.brass)
                    Picker("เตือนล่วงหน้า", selection: $store.lead) {
                        ForEach([0, 5, 10, 15, 30], id: \.self) { Text($0 == 0 ? "ตรงเวลา" : "\($0) นาที").tag($0) }
                    }
                }.glassRows()

                Section("เสียงแจ้งเตือนของตาราง (สูงสุด 30 วินาที)") {
                    SoundPickerRows(file: $store.ttSoundFile, name: $store.ttSoundName)
                    Button {
                        Haptics.tap()
                        store.sendTest()
                    } label: {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "waveform", tint: Theme.brass)
                            Text(store.useAlarmKit ? "ทดสอบนาฬิกาปลุก (รอประมาณ 1–2 นาที)" : "ทดสอบแจ้งเตือน (รอ 5 วินาที)")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                }.glassRows()

                Section {
                    Button {
                        UIPasteboard.general.string = store.exportCode()
                        Haptics.notify(.success)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                    } label: {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: copied ? "checkmark" : "doc.on.doc", tint: copied ? Theme.success : Theme.brass)
                            Text(copied ? "คัดลอกแล้ว" : "คัดลอกโค้ดตารางของฉัน")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                    ShareLink(item: store.exportCode()) {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "square.and.arrow.up", tint: Color(red: 0.459, green: 0.651, blue: 0.820))
                            Text("ส่งโค้ดให้เพื่อน")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                    TextField("วางโค้ดตารางที่นี่", text: $pasted, axis: .vertical).lineLimit(1...4)
                    Button { pasted = UIPasteboard.general.string ?? pasted } label: {
                        Label("วางโค้ดจากคลิปบอร์ด", systemImage: "doc.on.clipboard")
                    }
                    Button { confirmImport = true } label: {
                        Label("นำเข้าตารางจากโค้ด", systemImage: "square.and.arrow.down")
                    }.disabled(pasted.isEmpty)
                } header: {
                    Text("แชร์ตารางด้วยโค้ด")
                } footer: {
                    Text("โค้ดมีตารางที่ใช้อยู่ ช่วงเวลา และข้อมูลเซิร์ฟ (ไม่รวมเสียง)")
                }.glassRows()

                Section {
                    Button {
                        if let u = store.backupURL() { DocPicker.share(u) } else { msg = "สร้างไฟล์สำรองไม่สำเร็จ" }
                    } label: {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "externaldrive.badge.plus", tint: Theme.success)
                            Text("สำรองข้อมูลทั้งหมดเป็นไฟล์")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                    Button {
                        DocPicker.present(types: [.json]) { url in
                            msg = store.restore(from: url) ? "กู้คืนข้อมูลสำเร็จ" : "ไฟล์สำรองไม่ถูกต้อง"
                        }
                    } label: {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "arrow.counterclockwise", tint: Theme.warning)
                            Text("กู้คืนจากไฟล์สำรอง")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                } header: {
                    Text("สำรอง / กู้คืนข้อมูล")
                } footer: {
                    Text("ไฟล์สำรองเก็บทุกตาราง แจ้งเตือน และข้อมูลเซิร์ฟ (ไม่รวมไฟล์เสียง) เลือก บันทึกไปที่ไฟล์ เพื่อเก็บไว้ในแอป Files")
                }.glassRows()

                Section("ช่วงเวลาในตาราง") {
                    ForEach($store.periods) { $p in
                        HStack {
                            DatePicker("", selection: $p.start, displayedComponents: .hourAndMinute).labelsHidden()
                            Text("ถึง").foregroundStyle(Theme.textTertiary)
                            DatePicker("", selection: $p.end, displayedComponents: .hourAndMinute).labelsHidden()
                        }
                    }
                    .onDelete { store.periods.remove(atOffsets: $0) }
                    Button {
                        Haptics.tap()
                        store.periods.append(Period(start: hm(21, 0), end: hm(22, 0)))
                    } label: {
                        Label("เพิ่มช่วงเวลา", systemImage: "plus")
                    }
                }.glassRows()

                Section {
                    Link(destination: URL(string: devDiscordURL)!) {
                        HStack(spacing: 10) {
                            SettingsIcon(systemName: "bubble.left.and.bubble.right.fill", tint: Color(red: 0.459, green: 0.651, blue: 0.820))
                            Text("ติดต่อผู้พัฒนา (Discord)")
                                .foregroundStyle(Theme.textPrimary)
                        }
                    }
                } header: {
                    Text("ติดต่อผู้พัฒนา")
                } footer: {
                    Text("พบปัญหา อยากได้ฟีเจอร์ใหม่ หรือมีข้อเสนอแนะ แจ้งได้ที่ Discord")
                }.glassRows()
            }
            .scrollContentBackground(.hidden)
            .background(bg.ignoresSafeArea())
            .navigationTitle("ตั้งค่า")
            .alert("แทนที่ตารางปัจจุบัน?", isPresented: $confirmImport) {
                Button("นำเข้า", role: .destructive) {
                    if store.importCode(pasted) { pasted = ""; msg = "นำเข้าตารางสำเร็จ" } else { msg = "โค้ดไม่ถูกต้อง" }
                }
                Button("ยกเลิก", role: .cancel) {}
            } message: { Text("ตารางและช่วงเวลาเดิมจะถูกแทนที่ด้วยโค้ดนี้") }
            .alert(msg ?? "", isPresented: Binding(get: { msg != nil }, set: { if !$0 { msg = nil } })) {
                Button("ตกลง") {}
            }
        }
    }
}