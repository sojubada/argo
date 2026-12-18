//
//  CacheCleaner.swift
//  Argo
//
//  휴지통 창의 '캐시 정리' 가 쓰는 검색·정리 엔진.
//
//  iOS 의 캐시 정리 앱(iCleaner·CacheClearer 류)이 하는 일을 tvOS 에 맞게 줄였다.
//   - 지우는 것은 '다시 만들어지는 것' 뿐이다: 임시 폴더(tmp), 캐시 폴더(Library/Caches), 로그.
//   - Documents·Library/Preferences·앱 본체·Keychain 은 이름만 닿아도 건드리지 않는다.
//     (iCleaner 가 다른 앱 자료를 지워 그 앱을 망가뜨린 사례가 있어 허용 목록 방식으로 했다.)
//   - 폴더 자체는 남기고 안의 항목만 지운다. 심볼릭 링크는 따라가지 않고 링크만 지운다.
//   - 항목마다 FileGuard 를 거친다. 막힌 것은 건너뛰고 '건너뜀' 으로 센다.
//   - 네트워크·외부 전송 없음. 기록은 기기 안의 ArgoDiag/OperationLog 뿐이다.
//

import Foundation
import SwiftUI

extension Notification.Name {
    /// 휴지통·캐시 정리 뒤 남은 용량 표시를 다시 읽게 하는 신호.
    static let argoStorageChanged = Notification.Name("ArgoStorageChangedNotification")
}

/// 기기 저장소의 남은 용량. 사용자 자료가 놓이는 데이터 볼륨(/private/var)을 먼저 본다.
/// ('/' 는 읽기 전용 시스템 볼륨이라 지워도 숫자가 안 변하는 기기가 있다.)
enum ArgoStorage {
    static func freeBytes() -> Int64 {
        let fm = FileManager.default
        for p in ["/private/var", "/var/mobile", "/"] {
            if let a = try? fm.attributesOfFileSystem(forPath: p),
               let n = a[.systemFreeSize] as? NSNumber, n.int64Value > 0 {
                return n.int64Value
            }
        }
        return 0
    }

    static func text(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func notifyChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .argoStorageChanged, object: nil)
        }
    }
}

/// 상단 막대의 남은 용량. 스스로 다시 읽는다(5초 간격 + 정리 직후).
struct FreeSpaceBadgeView: View {
    @State private var free: Int64 = ArgoStorage.freeBytes()
    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "internaldrive")
            Text(ArgoStorage.text(free))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .font(.system(size: 22, weight: .medium))
        .foregroundColor(Theme.textSecondary)
        .frame(width: 184, alignment: .trailing)
        .padding(.trailing, 8)
        .accessibilityLabel(NSLocalizedString("FREE_SPACE", comment: "E") + ArgoStorage.text(free))
        .onReceive(timer) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .argoStorageChanged)) { _ in refresh() }
    }

    private func refresh() {
        let v = ArgoStorage.freeBytes()
        if v != free { free = v }
    }
}

struct CacheCategory: Identifiable {
    let id: String
    let title: String
    let detail: String
    var paths: [String]
    var bytes: Int64
    let defaultOn: Bool
}

struct CacheCleanResult {
    var freed: Int64 = 0
    var removed = 0
    var skipped = 0
    var failed = 0
}

enum CacheCleaner {
    private static let appDataRoot = "/private/var/mobile/Containers/Data/Application"
    private static let crashRoot   = "/private/var/mobile/Library/Logs/CrashReporter"
    private static let logsRoot    = "/private/var/mobile/Library/Logs"
    private static let fm = FileManager.default

    // MARK: - 검색

    /// 디스크를 읽기만 한다. 백그라운드에서 부를 것.
    static func scan(trashOrphans: [String]) -> [CacheCategory] {
        var out: [CacheCategory] = []
        let t0 = Date()

        // 1. Argo 임시 파일 — 문서 변환 PDF, 원격 임시 보관, 휴지통 색인 임시본
        let tmp = NSTemporaryDirectory()
        var argoTmp: [String] = []
        if let names = try? fm.contentsOfDirectory(atPath: tmp) {
            for n in names where n.hasPrefix("argo-") || n == "ArgoRemote" {
                argoTmp.append((tmp as NSString).appendingPathComponent(n))
            }
        }
        out.append(make("argo-tmp", L("Argo 임시 파일"),
                        L("문서를 PDF 로 바꾼 사본, 원격에서 받은 임시 파일. 다시 열면 새로 만들어집니다."),
                        argoTmp, on: true))

        // 2. Argo 기록(로그)
        var logs: [String] = []
        for p in argoLogPaths() where fm.fileExists(atPath: p) && !logs.contains(p) { logs.append(p) }
        out.append(make("argo-log", L("Argo 기록(로그)"),
                        L("진단 기록과 작업 기록. 문제를 보고할 때 필요하면 지우기 전에 확인하세요."),
                        logs, on: true))

        // 3. 휴지통 출처 불명 항목 — 색인에 없어 목록에 안 보이면서 공간을 차지하는 것
        out.append(make("trash-orphans", L("휴지통 잔여물"),
                        L("목록에 나오지 않지만 휴지통 폴더에 남아 공간을 차지하는 항목."),
                        trashOrphans, on: true))

        // 4. 다른 앱의 임시 폴더, 5. 다른 앱의 캐시 폴더
        var appTmp: [String] = []
        var appCache: [String] = []
        var appCount = 0
        if let uuids = try? fm.contentsOfDirectory(atPath: appDataRoot) {
            for u in uuids {
                let base = (appDataRoot as NSString).appendingPathComponent(u)
                if isSwitchEmulatorContainer(base) { continue }
                var any = false
                for (sub, isTmp) in [("tmp", true), ("Library/Caches", false)] {
                    let dir = (base as NSString).appendingPathComponent(sub)
                    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                    for n in names {
                        let p = (dir as NSString).appendingPathComponent(n)
                        if isTmp { appTmp.append(p) } else { appCache.append(p) }
                        any = true
                    }
                }
                if any { appCount += 1 }
            }
        }
        out.append(make("app-tmp", L("다른 앱의 임시 파일"),
                        L("앱 컨테이너의 tmp 안 항목. 앱이 필요하면 다시 만듭니다."),
                        appTmp, on: false))
        out.append(make("app-cache", L("다른 앱의 캐시"),
                        LF("{0}개 앱의 Library/Caches 안 항목. 로그인·설정·문서는 지우지 않습니다. 앱을 다시 열면 첫 로딩이 느릴 수 있습니다.", appCount),
                        appCache, on: false))

        // 6. 시스템 로그·충돌 보고서
        var sys: [String] = []
        for dir in [crashRoot] {
            if let names = try? fm.contentsOfDirectory(atPath: dir) {
                for n in names { sys.append((dir as NSString).appendingPathComponent(n)) }
            }
        }
        if let names = try? fm.contentsOfDirectory(atPath: logsRoot) {
            for n in names where n != "CrashReporter" {
                let p = (logsRoot as NSString).appendingPathComponent(n)
                if let sub = try? fm.contentsOfDirectory(atPath: p) {
                    for s in sub { sys.append((p as NSString).appendingPathComponent(s)) }
                }
            }
        }
        out.append(make("sys-log", L("시스템 로그·충돌 보고서"),
                        L("/var/mobile/Library/Logs 아래 기록. 기기 동작에는 영향이 없습니다."),
                        sys, on: false))

        ArgoDiag.log("cache", "scan done \(out.map { "\($0.id)=\($0.paths.count)/\($0.bytes)" }.joined(separator: " ")) tmp=\(tmp) \(Int(Date().timeIntervalSince(t0) * 1000))ms")
        return out
    }

    private static func make(_ id: String, _ title: String, _ detail: String,
                             _ paths: [String], on: Bool) -> CacheCategory {
        var total: Int64 = 0
        for p in paths { total += size(of: p) }
        return CacheCategory(id: id, title: title, detail: detail, paths: paths, bytes: total, defaultOn: on)
    }

    /// 심볼릭 링크는 따라가지 않고, 링크 자체의 크기만 센다.
    static func size(of path: String) -> Int64 {
        guard let a = try? fm.attributesOfItem(atPath: path) else { return 0 }
        let type = a[.type] as? FileAttributeType
        if type == .typeRegular { return (a[.size] as? Int64) ?? 0 }
        guard type == .typeDirectory,
              let e = fm.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        while let rel = e.nextObject() as? String {
            let p = (path as NSString).appendingPathComponent(rel)
            if let b = try? fm.attributesOfItem(atPath: p),
               (b[.type] as? FileAttributeType) == .typeRegular {
                total += (b[.size] as? Int64) ?? 0
            }
        }
        return total
    }

    // MARK: - 보호(예외) — 닌텐도 스위치 에뮬레이터 자료

    /// 롬·키·펌웨어는 되살릴 수 없는 사용자 자료다. 에뮬레이터 앱 컨테이너는 통째로 빼고,
    /// 어느 분류에서든 이런 파일이 안에 든 항목은 지우지 않는다.
    private static let protectedExt: Set<String> = ["nsp", "xci", "nsz", "xcz", "nca", "nro", "keys"]
    private static let protectedNames: Set<String> = ["prod.keys", "title.keys", "console.keys"]

    static func isSwitchEmulatorContainer(_ base: String) -> Bool {
        let meta = (base as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        if let d = NSDictionary(contentsOfFile: meta),
           let id = (d["MCMMetadataIdentifier"] as? String)?.lowercased() {
            if id.contains("melonx") || id.contains("ryujinx") || id.contains("stossy") { return true }
        }
        for sub in ["Documents", "Library", "Library/Application Support"] {
            let dir = (base as NSString).appendingPathComponent(sub)
            if let names = try? fm.contentsOfDirectory(atPath: dir),
               names.contains(where: { let l = $0.lowercased(); return l.contains("ryujinx") || l.contains("melonx") }) {
                return true
            }
        }
        return false
    }

    /// 항목 안(또는 항목 자체)에 롬·키·펌웨어로 보이는 파일이 있으면 true.
    static func containsProtected(_ path: String) -> Bool {
        func hit(_ name: String) -> Bool {
            let l = name.lowercased()
            return protectedNames.contains(l) || protectedExt.contains((l as NSString).pathExtension)
                || l.contains("ryujinx") || l.contains("melonx")
        }
        if hit((path as NSString).lastPathComponent) { return true }
        guard let e = fm.enumerator(atPath: path) else { return false }
        while let rel = e.nextObject() as? String {
            if hit((rel as NSString).lastPathComponent) { return true }
        }
        return false
    }

    // MARK: - 정리

    /// 고른 분류의 항목을 지운다. 백그라운드에서 부를 것.
    static func clean(_ cats: [CacheCategory]) -> CacheCleanResult {
        var r = CacheCleanResult()
        let before = ArgoStorage.freeBytes()
        let trace = String(UUID().uuidString.prefix(8))
        ArgoDiag.log("cache", "[\(trace)] clean start cats=\(cats.map { $0.id }.joined(separator: ","))")

        for c in cats {
            var cr = CacheCleanResult()
            for p in c.paths {
                guard isAllowed(p, category: c.id) else {
                    cr.skipped += 1
                    ArgoDiag.log("cache", "[\(trace)] warn not-allowed \(p)")
                    continue
                }
                if c.id != "argo-log", c.id != "argo-tmp", containsProtected(p) {
                    cr.skipped += 1
                    ArgoDiag.log("cache", "[\(trace)] warn protected-switch-data \(p)")
                    continue
                }
                if case .failure(let err) = FileGuard.authorize(action: "cachepurge", paths: [p], notifyOnBlock: false) {
                    cr.skipped += 1
                    if cr.skipped <= 3 { ArgoDiag.log("cache", "[\(trace)] warn guard-blocked \(p) \(err)") }
                    continue
                }
                let s = size(of: p)
                if c.id == "argo-log", p == ArgoDiag.logPath {
                    ArgoDiag.clear()
                    cr.removed += 1; cr.freed += s
                    continue
                }
                do {
                    try fm.removeItem(atPath: p)
                    cr.removed += 1; cr.freed += s
                } catch {
                    let ns = error as NSError
                    cr.failed += 1
                    ArgoDiag.log("cache", "[\(trace)] error remove \(p) domain=\(ns.domain) code=\(ns.code) msg=\(ns.localizedDescription)")
                }
            }
            OperationLog.record(action: "cachepurge[\(c.id)] removed=\(cr.removed) skipped=\(cr.skipped) failed=\(cr.failed) bytes=\(cr.freed)", path: "-")
            ArgoDiag.log("cache", "[\(trace)] cat=\(c.id) removed=\(cr.removed) skipped=\(cr.skipped) failed=\(cr.failed) bytes=\(cr.freed)")
            r.freed += cr.freed; r.removed += cr.removed; r.skipped += cr.skipped; r.failed += cr.failed
        }
        let after = ArgoStorage.freeBytes()
        ArgoDiag.log("cache", "[\(trace)] clean done freed=\(r.freed) free \(before)->\(after)")
        ArgoStorage.notifyChanged()
        return r
    }

    /// 분류별 허용 위치. 목록이 어떻게 만들어졌든 여기를 못 넘으면 지우지 않는다.
    /// Argo 가 직접 쓰는 로그 파일들. 검색과 허용 검사가 같은 목록을 쓴다.
    private static func argoLogPaths() -> [String] {
        let docsLog = ((NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? "") as NSString)
            .appendingPathComponent(OperationLog.fileName)
        return [ArgoDiag.logPath, OperationLog.logPath, docsLog]
    }

    /// `standardizingPath` 는 `/private/var` 를 `/var` 로 줄여 버린다. 허용 위치(상수)도
    /// 같은 방식으로 줄여 비교해야 한다 — 비교를 어긋나게 해서 전부 '건너뜀' 이 된 적이 있다.
    private static func norm(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    private static func isAllowed(_ path: String, category: String) -> Bool {
        let p = norm(path)
        if p.contains("/../") || p.hasSuffix("/..") { return false }
        let items = norm(TrashManager.itemsRootPath), apps = norm(appDataRoot), logs = norm(logsRoot)
        // 앱 컨테이너 안에서의 위치. [UUID, tmp, 이름] 또는 [UUID, Library, Caches, 이름] 만 허용한다.
        // contains("/tmp/") 로 보면 Documents/tmp/… 같은 사용자 자료도 통과했다.
        let rel: [Substring] = p.hasPrefix(apps + "/") ? p.dropFirst(apps.count + 1).split(separator: "/") : []
        switch category {
        case "argo-tmp":
            // 임시 폴더 바로 아래의 Argo 이름만. 이름만 보면 기기 어디의 argo-*.zip 도 통과했다.
            let n = (p as NSString).lastPathComponent
            return (p as NSString).deletingLastPathComponent == norm(NSTemporaryDirectory())
                && (n.hasPrefix("argo-") || n == "ArgoRemote")
        case "argo-log":
            // Argo 가 쓰는 로그 파일 그 자체만. 이름이 .log 인 아무 파일이 아니다.
            return argoLogPaths().map(norm).contains(p)
        case "trash-orphans":
            return p.hasPrefix(items + "/")
        case "app-tmp":
            return rel.count == 3 && rel[1] == "tmp"
        case "app-cache":
            return rel.count == 4 && rel[1] == "Library" && rel[2] == "Caches"
        case "sys-log":
            return p.hasPrefix(logs + "/")
        default:
            return false
        }
    }
}
