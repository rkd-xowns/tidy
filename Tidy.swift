// Copyright (c) 2026 nadogaebal. All rights reserved. (LICENSE 참고)
// 메뉴 막대 앱: 램 사용량과 램을 많이 쓰는 앱 보기·끄기, 저장공간의 큰 캐시·파일 찾아 휴지통으로 옮기기.
// 맥에 부담을 안 주려고 창이 열려 있을 때만 계산하고, 저장공간 검사는 버튼을 눌렀을 때만 낮은 우선순위로 함.
import SwiftUI
import AppKit
import ServiceManagement

// 시스템 언어가 한국어면 한국어, 아니면 영어
let isKorean = Locale.preferredLanguages.first?.hasPrefix("ko") ?? false
func L(_ ko: String, _ en: String) -> String { isKorean ? ko : en }

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
func ram(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .memory) }   // 램은 64 GB처럼 이진 단위

// MARK: 램 읽기 (커널 값만 읽어서 비용이 거의 없음)

struct MemInfo { var used: Int64 = 0, total: Int64 = 0, swap: Int64 = 0, pressure: Int32 = 1 }

func memInfo() -> MemInfo {
    var m = MemInfo(total: Int64(ProcessInfo.processInfo.physicalMemory))
    var st = vm_statistics64()
    var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &st) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
    }
    if kr == KERN_SUCCESS {
        // 활성 상태 보기의 "사용된 메모리" = 앱 메모리 + 확보된 메모리 + 압축됨
        let page = Int64(vm_kernel_page_size)
        let app = max(Int64(st.internal_page_count) - Int64(st.purgeable_count), 0)
        m.used = (app + Int64(st.wire_count) + Int64(st.compressor_page_count)) * page
    }
    var sw = xsw_usage(), sz = MemoryLayout<xsw_usage>.size
    if sysctlbyname("vm.swapusage", &sw, &sz, nil, 0) == 0 { m.swap = Int64(sw.xsu_used) }
    var lv: Int32 = 1; sz = MemoryLayout<Int32>.size
    if sysctlbyname("kern.memorystatus_vm_pressure_level", &lv, &sz, nil, 0) == 0 { m.pressure = lv }   // 1 보통, 2 경고, 4 위험
    return m
}

// "/Applications/Chrome.app/Contents/Frameworks/Helper.app/…" → "/Applications/Chrome.app"
func outerApp(_ path: String) -> String? {
    guard let r = path.range(of: ".app/") else { return path.hasSuffix(".app") ? path : nil }
    return String(path[..<r.lowerBound]) + ".app"
}

// 앱 번들 경로별 램(도우미 프로세스까지 합침). 내 계정 프로세스만 읽힘
func memoryByApp() -> [String: Int64] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [:] }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    var out: [String: Int64] = [:]
    var buf = [CChar](repeating: 0, count: 4096)
    for pid in pids.prefix(Int(max(n, 0))) where pid > 0 {
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, let app = outerApp(String(cString: buf)) else { continue }
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        if ok == 0 { out[app, default: 0] += Int64(info.ri_phys_footprint) }
    }
    return out
}

struct AppMem: Identifiable {
    let app: NSRunningApplication, size: Int64, icon: NSImage
    var id: pid_t { app.processIdentifier }
}

// MARK: 저장공간

struct Disk { var free: Int64 = 0, total: Int64 = 0 }

func diskInfo() -> Disk {
    let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
    return Disk(free: v?.volumeAvailableCapacityForImportantUsage ?? 0, total: Int64(v?.volumeTotalCapacity ?? 0))
}

// 폴더면 안의 파일을 모두 더하고, 파일이면 그 크기. 못 읽는 곳은 건너뜀
func sizeOf(_ u: URL) -> Int64 {
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isDirectoryKey]
    guard let v = try? u.resourceValues(forKeys: keys) else { return 0 }
    guard v.isDirectory == true else { return Int64(v.totalFileAllocatedSize ?? 0) }
    var t: Int64 = 0
    let en = FileManager.default.enumerator(at: u, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
    while let f = en?.nextObject() as? URL {
        t += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }
    return t
}

// 깨끄치가 휴지통으로 옮긴 것의 기록(되돌리기용)
struct Trashed: Codable, Identifiable {
    let orig: String, trash: String, size: Int64, date: Date
    var id: String { trash }
}

enum JunkKind { case cache, dev, download }

struct Junk: Identifiable {
    let url: URL, kind: JunkKind, size: Int64
    var on: Bool
    var id: URL { url }
    var name: String { FileManager.default.displayName(atPath: url.path) }
}

// 정해 둔 곳만 봄(디스크 전체를 훑지 않음). 시스템 캐시(com.apple.*)는 건드리지 않음
func scanJunk(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Junk] {
    let fm = FileManager.default
    func kids(_ p: String) -> [URL] {
        (try? fm.contentsOfDirectory(at: home.appending(path: p), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
    }
    var out: [Junk] = []
    for u in kids("Library/Caches") where !u.lastPathComponent.hasPrefix("com.apple.") {
        let s = sizeOf(u); if s >= 20_000_000 { out.append(Junk(url: u, kind: .cache, size: s, on: true)) }
    }
    for p in ["Library/Developer/Xcode/DerivedData", "Library/Developer/CoreSimulator/Caches"] {
        let u = home.appending(path: p)
        if fm.fileExists(atPath: u.path) { let s = sizeOf(u); if s >= 20_000_000 { out.append(Junk(url: u, kind: .dev, size: s, on: true)) } }
    }
    // 다운로드는 내 파일이라 기본으로 체크하지 않음
    for u in kids("Downloads") {
        let s = sizeOf(u); if s >= 100_000_000 { out.append(Junk(url: u, kind: .download, size: s, on: false)) }
    }
    return out.sorted { $0.size > $1.size }
}

// MARK: 앱 상태

@MainActor final class Model: ObservableObject {
    @Published var mem = MemInfo()
    @Published var apps: [AppMem] = []
    @Published var disk = diskInfo()
    @Published var junk: [Junk] = []
    @Published var scanning = false
    @Published var scanned = false
    @Published var status = ""
    @Published var trashed: [Trashed] = (try? JSONDecoder().decode([Trashed].self, from: UserDefaults.standard.data(forKey: "trashed") ?? Data())) ?? []
    private var icons: [pid_t: NSImage] = [:]   // 앱 아이콘은 크고 비싸서 22pt로 한 번만 만들어 둠

    func icon(_ a: NSRunningApplication) -> NSImage {
        if let i = icons[a.processIdentifier] { return i }
        let src = a.icon ?? NSImage()
        let i = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { r in src.draw(in: r); return true }
        icons[a.processIdentifier] = i
        return i
    }

    func refreshMemory() {
        mem = memInfo()
        let byApp = memoryByApp()
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
            .compactMap { a in a.bundleURL.flatMap { byApp[$0.path] }.map { AppMem(app: a, size: $0, icon: icon(a)) } }
            .sorted { $0.size > $1.size }
            .prefix(10).map { $0 }
    }

    func quit(_ a: NSRunningApplication) {
        a.terminate()   // 일반 종료: 저장 안 한 문서가 있으면 그 앱이 물어봄
        Task { try? await Task.sleep(for: .seconds(1)); refreshMemory() }
    }

    func scan() {
        guard !scanning else { return }
        scanning = true; status = ""
        disk = diskInfo()
        Task {
            let found = await Task.detached(priority: .utility) { scanJunk() }.value
            junk = found; scanning = false; scanned = true
        }
    }

    func saveTrashed() { UserDefaults.standard.set(try? JSONEncoder().encode(trashed), forKey: "trashed") }

    // 기록 중 아직 휴지통에 있는 것만 남김(비웠으면 되살릴 수 없음)
    func refreshTrashed() {
        trashed.removeAll { !FileManager.default.fileExists(atPath: $0.trash) }
        saveTrashed()
    }

    func putBack(_ t: Trashed) {
        let from = URL(fileURLWithPath: t.trash), to = URL(fileURLWithPath: t.orig)
        if FileManager.default.fileExists(atPath: t.orig) {
            status = L("원래 자리에 같은 이름이 이미 있어서 못 되돌림.", "Something with the same name is already at the original location."); return
        }
        do {
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: from, to: to)
            trashed.removeAll { $0.id == t.id }; saveTrashed(); disk = diskInfo()
            status = L("되돌림: \(to.lastPathComponent)", "Put back: \(to.lastPathComponent)")
        } catch { status = L("못 되돌림: \(error.localizedDescription)", "Couldn't put back: \(error.localizedDescription)") }
    }

    var picked: [Junk] { junk.filter(\.on) }

    func trashPicked() {
        var freed: Int64 = 0, failed = 0
        for j in picked {
            var res: NSURL?
            do {
                try FileManager.default.trashItem(at: j.url, resultingItemURL: &res); freed += j.size
                if let r = res as URL? { trashed.append(Trashed(orig: j.url.path, trash: r.path, size: j.size, date: Date())) }
            } catch { failed += 1 }
        }
        saveTrashed()
        junk.removeAll { j in j.on && !FileManager.default.fileExists(atPath: j.url.path) }
        disk = diskInfo()
        status = L("휴지통으로 옮김: \(bytes(freed)). 휴지통을 비우면 공간이 생김.", "Moved \(bytes(freed)) to the Trash. Empty the Trash to free the space.")
            + (failed > 0 ? L(" \(failed)개는 못 옮김.", " \(failed) item(s) couldn't be moved.") : "")
    }
}

// MARK: 화면

enum Page: String, CaseIterable, Identifiable {
    case memory, storage, restore, about
    var id: String { rawValue }
    var title: String { self == .memory ? L("램", "Memory") : self == .storage ? L("저장공간", "Storage") : self == .restore ? L("되돌리기", "Restore") : L("정보·문의", "About & Contact") }
    var icon: String { self == .memory ? "memorychip" : self == .storage ? "internaldrive" : self == .restore ? "arrow.uturn.backward.circle" : "info.circle" }
    var blurb: String {
        if self == .restore { return L("깨끄치가 휴지통으로 옮긴 것을 원래 자리로 되돌림. 휴지통을 비운 것은 맥 구조상 앱이 살릴 수 없음.", "Puts back what Tidy moved to the Trash. Items already emptied from the Trash can't be recovered by an app.") }
        if self == .about { return L("버전, 문의, 만든 사람.", "Version, contact, credits.") }
        return self == .memory
            ? L("맥은 남는 램을 캐시로 써서 늘 차 있는 게 정상임. 색이 노랑·빨강이면 램이 모자란 것이니 많이 쓰는 앱을 꺼 보기.",
                "Macs use spare memory as cache, so it's normal for it to look full. If the color turns yellow or red, quit apps that use a lot.")
            : L("큰 캐시와 파일을 찾아 휴지통으로 옮김. 바로 지우지 않아서 휴지통에서 되돌릴 수 있음.",
                "Finds large caches and files and moves them to the Trash. Nothing is deleted right away, so you can put things back.")
    }
}

struct MainView: View {
    @ObservedObject var m: Model
    @State var page: Page? = .memory
    var body: some View {
        HStack(spacing: 0) {
            List(Page.allCases, selection: $page) { p in
                Label(p.title, systemImage: p.icon).padding(.vertical, 3).tag(p)
            }
            .listStyle(.sidebar).frame(width: 170)
            Divider()
            let p = page ?? .memory
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.title).font(.title2.bold())
                    Text(p.blurb).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 20)
                Group {
                    switch p {
                    case .memory: MemoryPage(m: m)
                    case .storage: StoragePage(m: m)
                    case .restore: RestorePage(m: m)
                    case .about: AboutPage()
                    }
                }
                .formStyle(.grouped)
                Text(m.status.isEmpty ? " " : m.status).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 26)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Text("rkd-xowns").font(.caption2).foregroundStyle(.tertiary)
                .padding(.trailing, 12).padding(.bottom, 8).allowsHitTesting(false)
        }
        .frame(width: 720, height: 580)
    }
}

// 위아래로 쓴 양을 보여 주는 막대
struct AboutPage: View {
    var body: some View {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        Form {
            Section {
                LabeledContent(L("앱", "App"), value: L("깨끄치 (Tidy)", "Tidy"))
                LabeledContent(L("버전", "Version"), value: v)
                LabeledContent(L("만든 사람", "Made by"), value: "nadogaebal (rkd-xowns)")
            }
            Section(L("문의·버그 제보", "Contact & bug reports")) {
                Link("support@nadogaebal.com", destination: URL(string: "mailto:support@nadogaebal.com?subject=Tidy%20\(v)")!)
                Link("nadogaebal.com", destination: URL(string: "https://nadogaebal.com")!)
            }
            Section(L("크레딧", "Credits")) {
                Text(L("Swift와 SwiftUI로 만듦. 아이콘은 SF Symbols와 직접 그린 그림을 씀. 외부 라이브러리는 쓰지 않음.",
                       "Built with Swift and SwiftUI. Icon is hand-drawn; menu icons are SF Symbols. No third-party libraries."))
                    .foregroundStyle(.secondary)
                Text("Copyright © 2026 nadogaebal. All rights reserved.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct Meter: View {
    let value: Double, color: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color).frame(width: max(g.size.width * min(max(value, 0), 1), 6))
            }
        }
        .frame(height: 10)
    }
}

struct MemoryPage: View {
    @ObservedObject var m: Model
    var pressure: (String, Color) {
        switch m.mem.pressure {
        case 4: (L("램 부족 (위험)", "Memory pressure: critical"), .red)
        case 2: (L("램이 빠듯함", "Memory pressure: high"), .orange)
        default: (L("여유 있음", "Memory pressure: normal"), .green)
        }
    }
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(ram(m.mem.used)).font(.system(size: 28, weight: .semibold)).monospacedDigit()
                        Text("/ " + ram(m.mem.total)).foregroundStyle(.secondary)
                        Spacer()
                        Label(pressure.0, systemImage: "circle.fill").foregroundStyle(pressure.1).font(.callout)
                    }
                    Meter(value: Double(m.mem.used) / Double(max(m.mem.total, 1)), color: pressure.1)
                    if m.mem.swap > 0 {
                        Text(L("디스크로 넘긴 양(스왑): ", "Swap used: ") + ram(m.mem.swap)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section(L("램을 많이 쓰는 앱", "Apps using the most memory")) {
                if m.apps.isEmpty { Text(L("읽는 중…", "Loading…")).foregroundStyle(.secondary) }
                ForEach(m.apps) { a in
                    HStack(spacing: 10) {
                        Image(nsImage: a.icon).frame(width: 22, height: 22)
                        Text(a.app.localizedName ?? "?").lineLimit(1)
                        Spacer()
                        Text(ram(a.size)).monospacedDigit().foregroundStyle(.secondary)
                        Button(L("끄기", "Quit")) { m.quit(a.app) }
                    }
                }
            }
        }
        // 이 화면이 보일 때만 3초마다 새로 읽음. 창을 닫으면 멈춤
        .task {
            while !Task.isCancelled {
                m.refreshMemory()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

struct RestorePage: View {
    @ObservedObject var m: Model
    var body: some View {
        Form {
            Section {
                if m.trashed.isEmpty { Text(L("되돌릴 항목이 없음", "Nothing to put back")).foregroundStyle(.secondary) }
                ForEach(m.trashed.sorted { $0.date > $1.date }) { t in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text((t.orig as NSString).lastPathComponent).lineLimit(1)
                            Text((t.orig as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                        Text(bytes(t.size)).monospacedDigit().foregroundStyle(.secondary)
                        Button(L("되돌리기", "Put back")) { m.putBack(t) }
                    }
                }
            } header: { Text(L("깨끄치가 옮긴 항목(휴지통에 남은 것)", "Moved by Tidy (still in the Trash)")) }
            Section {
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Time Machine.app")) } label: {
                    Label(L("타임머신 열기", "Open Time Machine"), systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity)
                }.controlSize(.large)
            } footer: {
                Text(L("이미 비운 파일은 타임머신 백업이 있을 때만 거기서 찾을 수 있음.", "Files already emptied can only be found in a Time Machine backup, if you have one."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { m.refreshTrashed() }
    }
}

struct StoragePage: View {
    @ObservedObject var m: Model
    @State var confirm = false
    var label: [JunkKind: String] = [
        .cache: L("앱 캐시", "App cache"), .dev: L("개발 도구", "Developer"), .download: L("다운로드", "Downloads"),
    ]
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(bytes(m.disk.free)).font(.system(size: 28, weight: .semibold)).monospacedDigit()
                        Text(L("남음", "free")).foregroundStyle(.secondary)
                        Spacer()
                        Text(L("전체 ", "of ") + bytes(m.disk.total)).foregroundStyle(.secondary)
                    }
                    Meter(value: 1 - Double(m.disk.free) / Double(max(m.disk.total, 1)), color: .accentColor)
                }
                .padding(.vertical, 4)
            }
            Section {
                if m.scanning {
                    HStack { ProgressView().controlSize(.small); Text(L("찾는 중…", "Scanning…")).foregroundStyle(.secondary) }
                } else if m.scanned && m.junk.isEmpty {
                    Text(L("정리할 만큼 큰 것이 없음", "Nothing large enough to clean up")).foregroundStyle(.secondary)
                }
                ForEach($m.junk) { $j in
                    HStack(spacing: 10) {
                        Toggle("", isOn: $j.on).labelsHidden().toggleStyle(.checkbox)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(j.name).lineLimit(1)
                            Text(label[j.kind] ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(bytes(j.size)).monospacedDigit().foregroundStyle(.secondary)
                        Button { NSWorkspace.shared.activateFileViewerSelecting([j.url]) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.borderless).help(L("파인더에서 보기", "Show in Finder"))
                    }
                }
            } header: {
                Text(L("정리할 수 있는 것", "What can be cleaned"))
            } footer: {
                Text(L("앱 캐시는 지워도 앱이 다시 만듦. 열려 있는 앱의 캐시는 그 앱을 끄고 지우는 게 안전함. 다운로드 파일은 직접 확인하고 체크하기.",
                       "Apps rebuild their caches. Quit an app before removing its cache. Check Downloads items yourself before ticking them."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack(spacing: 12) {
                    Button { m.scan() } label: {
                        Label(m.scanned ? L("다시 찾기", "Scan again") : L("찾기", "Scan"), systemImage: "magnifyingglass").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large).disabled(m.scanning)
                    Button { confirm = true } label: {
                        Label(L("휴지통으로 (\(bytes(m.picked.map(\.size).reduce(0, +))))", "Move to Trash (\(bytes(m.picked.map(\.size).reduce(0, +))))"),
                              systemImage: "trash").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large).buttonStyle(.borderedProminent).disabled(m.picked.isEmpty || m.scanning)
                }
            }
        }
        .onAppear { m.disk = diskInfo() }
        .confirmationDialog(L("체크한 \(m.picked.count)개를 휴지통으로 옮길까요?", "Move \(m.picked.count) item(s) to the Trash?"), isPresented: $confirm) {
            Button(L("휴지통으로 옮기기", "Move to Trash"), role: .destructive) { m.trashPicked() }
        }
    }
}

// MARK: 메뉴 막대

@MainActor final class MenuAction: NSMenuItem {
    var act: () -> Void = {}
    convenience init(_ title: String, on: Bool = false, _ act: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.act = act; target = self; state = on ? .on : .off
    }
    @objc func fire() { act() }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let m = Model()
    var item: NSStatusItem!
    var win: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "Tidy")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        if !UserDefaults.standard.bool(forKey: "launched") {
            UserDefaults.standard.set(true, forKey: "launched")
            openWindow()
        }
    }

    // 메뉴를 열 때만 한 번 계산
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let mem = memInfo(), d = diskInfo()
        let pct = Int(Double(mem.used) / Double(max(mem.total, 1)) * 100)
        let info = NSMenuItem(title: L("램 \(pct)% · 남은 공간 \(bytes(d.free))", "Memory \(pct)% · \(bytes(d.free)) free"), action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        menu.addItem(MenuAction(L("깨끄치 열기…", "Open Tidy…")) { [unowned self] in openWindow() })
        let login = SMAppService.mainApp.status == .enabled
        menu.addItem(MenuAction(L("로그인할 때 열기", "Open at login"), on: login) {
            if login { try? SMAppService.mainApp.unregister() } else { try? SMAppService.mainApp.register() }
        })
        menu.addItem(.separator())
        menu.addItem(MenuAction(L("깨끄치 끝내기", "Quit Tidy")) { NSApp.terminate(nil) })
    }

    func openWindow() {
        if win == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = L("깨끄치", "Tidy")
            w.contentView = NSHostingView(rootView: MainView(m: m))
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            win = w
        }
        NSApp.activate()
        win?.makeKeyAndOrderFront(nil)
    }

    // 창을 닫으면 화면을 버려서 3초마다 읽던 것도 같이 멈춤
    func windowWillClose(_ n: Notification) {
        win?.contentView = nil
        win = nil
    }
}

// MARK: 자체 점검: ./Tidy --selftest

func selfTest() {
    precondition(outerApp("/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Helper.app/Contents/MacOS/Helper") == "/Applications/Google Chrome.app")
    precondition(outerApp("/usr/sbin/cfprefsd") == nil)
    let mi = memInfo()
    precondition(mi.total > 0 && mi.used > 0 && mi.used <= mi.total, "memInfo \(mi)")
    precondition(!memoryByApp().isEmpty)
    let d = diskInfo()
    precondition(d.total > 0 && d.free > 0 && d.free < d.total)
    // 임시 폴더에 1MB 파일 두 개 → 2MB 언저리
    let tmp = FileManager.default.temporaryDirectory.appending(path: "tidy-selftest-\(getpid())")
    try! FileManager.default.createDirectory(at: tmp.appending(path: "sub"), withIntermediateDirectories: true)
    try! Data(count: 1_000_000).write(to: tmp.appending(path: "a"))
    try! Data(count: 1_000_000).write(to: tmp.appending(path: "sub/b"))
    let s = sizeOf(tmp)
    precondition(s >= 2_000_000 && s < 2_200_000, "sizeOf \(s)")
    precondition(sizeOf(tmp.appending(path: "a")) >= 1_000_000)
    // 가짜 홈에서 찾기: 큰 캐시·다운로드는 잡고, 작은 것·com.apple.*는 빼고, 다운로드는 체크 안 함
    let home = tmp.appending(path: "home")
    for (p, n) in [("Library/Caches/big", 25_000_000), ("Library/Caches/small", 1_000), ("Library/Caches/com.apple.x", 25_000_000), ("Downloads", 0)] {
        let dir = home.appending(path: p)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if n > 0 { try! Data(count: n).write(to: dir.appending(path: "f")) }
    }
    try! Data(count: 101_000_000).write(to: home.appending(path: "Downloads/big.dmg"))
    let j = scanJunk(home: home)
    precondition(j.map(\.name).sorted() == ["big", "big.dmg"], "scan \(j.map(\.name))")
    precondition(j.first { $0.kind == .download }?.on == false && j.first { $0.kind == .cache }?.on == true)
    try? FileManager.default.removeItem(at: tmp)
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") { MainActor.assumeIsolated { selfTest() }; exit(0) }

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
}
