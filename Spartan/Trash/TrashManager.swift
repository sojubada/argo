//
//  TrashManager.swift
//  Argo
//

import Foundation
import Combine

struct TrashEntry: Codable, Identifiable, Hashable {
    let id: String
    let originalPath: String
    let originalName: String
    let deletedAt: Date
    let isDirectory: Bool
    let size: Int64

    var storedPath: String {
        if originalPath.isEmpty {
            return "\(TrashManager.trashRootPath)/\(originalName)"
        }
        return "\(TrashManager.itemsRootPath)/\(id)/\(originalName)"
    }

    var isLegacy: Bool {
        return originalPath.isEmpty
    }

    var deletedAtDescription: String {
        let formatter = DateFormatter()
        let format = UserDefaults.settings.string(forKey: "dateFormat") ?? "MM-dd-yyyy HH:mm"
        formatter.dateFormat = format.isEmpty ? "MM-dd-yyyy HH:mm" : format
        return formatter.string(from: deletedAt)
    }
}

enum TrashRestoreResult {
    case restored(String)
    case renamed(String)
    case failed(String)
}

private struct TrashIndexFile: Codable {
    var version: Int = 1
    var entries: [TrashEntry]
}

final class TrashManager: ObservableObject {
    static let shared = TrashManager()

    static let trashRootPath = "/private/var/mobile/Media/.Trash"
    static let indexFilePath = "/private/var/mobile/Media/.Trash/argo-trash-index.json"
    static let itemsRootPath = "/private/var/mobile/Media/.Trash/items"

    @Published private(set) var entries: [TrashEntry] = []

    var totalSize: Int64 {
        return entries.reduce(0) { $0 + $1.size }
    }

    private init() {
        ensureDirectories()
        reload()
    }

    // MARK: - Symlink Inspection Helper (S6)

    private func isSymbolicLink(atPath path: String) -> Bool {
        guard let attrs = try? fileManager.attributesOfItem(atPath: path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    /// 디렉터리 삭제 전 내부의 심볼릭 링크만 먼저 끊어내어 재귀 삭제가 링크 대상을 따라가는 것을 원천 차단

    // MARK: - Dual File Operations (FileGuard + FileManager First + RootHelperActs Fallback)

    private func robustMkdir(_ path: String) {
        let norm = normalizePath(path)
        guard !norm.isEmpty else { return }
        if fileManager.fileExists(atPath: norm) { return }
        guard case .success = FileGuard.authorize(action: "mkdir", paths: [norm]) else { return }

        do {
            try fileManager.createDirectory(atPath: norm, withIntermediateDirectories: true, attributes: nil)
        } catch {
            RootHelperActs.mkdir(norm)
        }
    }

    private func robustRemove(_ path: String) {
        let norm = normalizePath(path)
        guard !norm.isEmpty else { return }
        guard fileManager.fileExists(atPath: norm) || isSymbolicLink(atPath: norm) else { return }
        guard case .success = FileGuard.authorize(action: "rm", paths: [norm]) else { return }

        // 폴더 내부 심볼릭 링크를 미리 끊는 방어가 여기 있었다. 지웠다.
        // removeItem 은 아래로 훑으며 링크를 '끊고' 따라가지 않는다. 막을 위험이
        // 없었고, 대신 아래 removeItem 이 실패하면 폴더는 남은 채 안의 링크만
        // 영구히 사라졌다 — robustMove 가 목적지를 비우려 이 함수를 부르므로,
        // 옮기기가 실패하면 건드릴 생각도 없던 폴더의 링크만 날아갔다.
        do {
            try fileManager.removeItem(atPath: norm)
        } catch {
            RootHelperActs.rm(norm)
        }
        if fileManager.fileExists(atPath: norm) {
            RootHelperActs.rm(norm)
        }
    }

    /// outer 가 inner 와 같거나 그 위쪽 폴더인가.
    static func contains(_ outer: String, _ inner: String) -> Bool {
        let o = outer.hasSuffix("/") ? String(outer.dropLast()) : outer
        let i = inner.hasSuffix("/") ? String(inner.dropLast()) : inner
        return i == o || i.hasPrefix(o + "/")
    }

    private func robustMove(from src: String, to dst: String) -> Bool {
        let normSrc = normalizePath(src)
        let normDst = normalizePath(dst)
        guard !normSrc.isEmpty, !normDst.isEmpty else { return false }
        guard fileManager.fileExists(atPath: normSrc) || isSymbolicLink(atPath: normSrc) else { return false }
        guard case .success = FileGuard.authorize(action: "mv", paths: [normSrc, normDst]) else {
            return false
        }
        // 목적지가 원본 안쪽이면 이동·복사 후 삭제 모두 위험하다.
        if Self.contains(normSrc.hasPrefix("/var/") ? "/private" + normSrc : normSrc,
                         normDst.hasPrefix("/var/") ? "/private" + normDst : normDst) { return false }

        if fileManager.fileExists(atPath: normDst) || isSymbolicLink(atPath: normDst) {
            robustRemove(normDst)
        }

        // 1차 시도: FileManager 직접 이동
        do {
            try fileManager.moveItem(atPath: normSrc, toPath: normDst)
            if fileManager.fileExists(atPath: normDst) || isSymbolicLink(atPath: normDst) {
                return true
            }
        } catch {
            // 2차 시도: RootHelperActs.mv
            RootHelperActs.mv(normSrc, normDst)
            if fileManager.fileExists(atPath: normDst) || isSymbolicLink(atPath: normDst) {
                return true
            }
        }

        // 3차 시도: 복사 후 원본 삭제 (단, 심볼릭 링크가 아닐 때만).
        //
        // 원본은 '사본이 끝까지 다 만들어졌을 때만' 지운다. 전에는 복사가 중간에
        // 실패해도 목적지가 '있기만 하면' 원본을 지워서, 읽지 못한 하위 항목이 있던
        // 폴더는 일부만 휴지통에 남고 나머지가 사라졌다.
        if !isSymbolicLink(atPath: normSrc) {
            var copied = false
            do {
                try fileManager.copyItem(atPath: normSrc, toPath: normDst)
                copied = true
            } catch {
                let ns = error as NSError
                ArgoDiag.log("trash", "warn copy-fallback failed domain=\(ns.domain) code=\(ns.code) msg=\(ns.localizedDescription)")
            }
            if copied && PaneTransfer.isCompleteCopy(source: normSrc, copy: normDst) {
                robustRemove(normSrc)
                return !fileManager.fileExists(atPath: normSrc)
            }
            ArgoDiag.log("trash", "error copy-fallback incomplete copied=\(copied ? 1 : 0) — 원본 유지")
            robustRemove(normDst)
            return false
        }

        return fileManager.fileExists(atPath: normDst)
    }

    private func ensureDirectories() {
        robustMkdir(Self.trashRootPath)
        robustMkdir(Self.itemsRootPath)
    }

    /// 색인을 읽지 못했으면 true. 이때는 잔여물 판정을 하지 않는다(지우면 복구 불가).
    private var indexUnreadable = false

    /// 색인에 없고 1분 넘게 놓인 items/<id> 폴더. 목록에 안 나오면서 용량만 차지하는 것.
    func orphanItemPaths() -> [String] {
        let indexed = loadIndexedEntries()
        guard !indexUnreadable else { return [] }
        // /var 와 /private/var 가 섞여도 같은 항목으로 보게 양쪽을 같은 방식으로 줄인다.
        // 어긋나면 색인에 있는 정상 항목을 잔여물로 잘못 지운다.
        let known = Set(indexed.map { ($0.storedPath as NSString).standardizingPath })
        guard let ids = try? fileManager.contentsOfDirectory(atPath: Self.itemsRootPath) else { return [] }
        var out: [String] = []
        for id in ids {
            let dir = (Self.itemsRootPath as NSString).appendingPathComponent(id)
            let normDir = (dir as NSString).standardizingPath
            if known.contains(where: { $0 == normDir || $0.hasPrefix(normDir + "/") }) { continue }
            if let a = try? fileManager.attributesOfItem(atPath: dir),
               let m = a[.modificationDate] as? Date, Date().timeIntervalSince(m) < 60 { continue }
            out.append(dir)
        }
        return out
    }

    func reload() {
        ensureDirectories()
        let indexed = loadIndexedEntries()
        let legacy = scanLegacyEntries()
        let combined = indexed + legacy
        entries = combined.sorted { $0.deletedAt > $1.deletedAt }
        ArgoStorage.notifyChanged()
    }

    private func loadIndexedEntries() -> [TrashEntry] {
        guard fileManager.fileExists(atPath: Self.indexFilePath) else {
            indexUnreadable = false
            return []
        }
        // 색인이 있는데 못 읽었으면(일시적 읽기 오류 등) '모른다' 로 둔다. 빈 목록으로 보면
        // 잔여물 판정이 휴지통 전체를 지울 대상으로 잡는다.
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Self.indexFilePath)) else {
            indexUnreadable = true
            ArgoDiag.log("trash", "error index read failed exists=1")
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if (try? decoder.decode(TrashIndexFile.self, from: data)) == nil,
           let bakData = try? Data(contentsOf: URL(fileURLWithPath: Self.indexFilePath + ".bak")),
           let bak = try? decoder.decode(TrashIndexFile.self, from: bakData) {
            ArgoDiag.log("trash", "warn index decode failed — .bak 사용 entries=\(bak.entries.count)")
            indexUnreadable = false
            return bak.entries.filter { fileManager.fileExists(atPath: $0.storedPath) || isSymbolicLink(atPath: $0.storedPath) }
        }
        guard let indexFile = try? decoder.decode(TrashIndexFile.self, from: data) else {
            // 읽지 못한 색인을 다음 저장이 덮어쓰면 items 안의 항목이 목록에서 사라져
            // 용량만 차지한다. 덮어쓰기 전에 한 번 따로 보관한다.
            indexUnreadable = true
            let bak = Self.trashRootPath + "/argo-trash-index.corrupt.json"
            if !fileManager.fileExists(atPath: bak) {
                try? data.write(to: URL(fileURLWithPath: bak))
            }
            ArgoDiag.log("trash", "error index decode failed bytes=\(data.count) backup=\(bak)")
            return []
        }
        indexUnreadable = false
        return indexFile.entries.filter { fileManager.fileExists(atPath: $0.storedPath) || isSymbolicLink(atPath: $0.storedPath) }
    }

    private func saveIndexedEntries(_ list: [TrashEntry]) {
        let nonLegacy = list.filter { !$0.isLegacy }
        let indexFile = TrashIndexFile(version: 1, entries: nonLegacy)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(indexFile) else { return }

        do {
            // 원자적으로 쓴다. 쓰는 도중 앱이 꺼지면 색인이 깨져 안의 항목이 전부
            // '출처 불명' 이 됐다(휴지통 잔여물 167개·19.8GB 의 유력한 원인).
            if fileManager.fileExists(atPath: Self.indexFilePath) {
                try? fileManager.removeItem(atPath: Self.indexFilePath + ".bak")
                try? fileManager.copyItem(atPath: Self.indexFilePath, toPath: Self.indexFilePath + ".bak")
            }
            try data.write(to: URL(fileURLWithPath: Self.indexFilePath), options: .atomic)
            return
        } catch {
            let sandboxTemp = (NSTemporaryDirectory() as NSString).appendingPathComponent("argo-trash-index.tmp")
            defer { try? fileManager.removeItem(atPath: sandboxTemp) }
            if let _ = try? data.write(to: URL(fileURLWithPath: sandboxTemp)) {
                robustRemove(Self.indexFilePath)
                _ = robustMove(from: sandboxTemp, to: Self.indexFilePath)
                if fileManager.fileExists(atPath: Self.indexFilePath) {
                    return
                }
            }
            if let _ = try? data.write(to: URL(fileURLWithPath: tempPath)) {
                robustRemove(Self.indexFilePath)
                RootHelperActs.mvtemp(Self.indexFilePath)
            }
        }
    }

    private func scanLegacyEntries() -> [TrashEntry] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: Self.trashRootPath) else {
            return []
        }
        var result: [TrashEntry] = []
        for name in names {
            if name.hasPrefix("argo-trash-index") || name == "items" || name == "." || name == ".." {
                continue
            }
            let fullPath = "\(Self.trashRootPath)/\(name)"
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }
            let isSym = isSymbolicLink(atPath: fullPath)
            let effectiveIsDir = isSym ? false : isDir.boolValue
            let attrs = try? fileManager.attributesOfItem(atPath: fullPath)
            let modDate = (attrs?[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
            let itemSize = computeSize(atPath: fullPath, isDirectory: effectiveIsDir)
            let entry = TrashEntry(
                id: "legacy-\(name)",
                originalPath: "",
                originalName: name,
                deletedAt: modDate,
                isDirectory: effectiveIsDir,
                size: itemSize
            )
            result.append(entry)
        }
        return result
    }

    @discardableResult
    func moveToTrash(path: String) -> Bool {
        let normalized = normalizePath(path)
        guard !normalized.isEmpty else { return false }

        if normalized == Self.trashRootPath || normalized.hasPrefix(Self.trashRootPath + "/") {
            return false
        }
        // 휴지통이 들어 있는 폴더(/var/mobile/Media 등)는 폴더째 옮길 수 없다(자기 안으로 들어감).
        // 예전에는 이동이 실패한 뒤 '복사 후 원본 삭제'가 내용을 지워 버렸다.
        // 이제는 폴더는 두고 안의 항목을 하나씩 휴지통으로 보낸다(휴지통 폴더만 뺀다).
        let priv = normalized.hasPrefix("/private/") ? normalized : (normalized.hasPrefix("/var/") ? "/private" + normalized : normalized)
        if priv == "/private/var/mobile" || priv == "/private/var" {
            ArgoDiag.log("trash", "거부: 시스템 폴더 \(normalized)")
            return false
        }
        if Self.contains(priv, Self.trashRootPath) {
            let children = (try? fileManager.contentsOfDirectory(atPath: normalized)) ?? []
            var moved = 0, failed = 0
            for name in children {
                let child = (normalized as NSString).appendingPathComponent(name)
                let childPriv = (priv as NSString).appendingPathComponent(name)
                if Self.contains(childPriv, Self.trashRootPath) {
                    // 휴지통 폴더 자신이거나 휴지통을 품은 하위 폴더 — 그 안을 다시 나눠 보낸다.
                    if childPriv == Self.trashRootPath || Self.contains(Self.trashRootPath, childPriv) { continue }
                    if moveToTrash(path: child) { moved += 1 } else { failed += 1 }
                    continue
                }
                if moveToTrash(path: child) { moved += 1 } else { failed += 1 }
            }
            ArgoDiag.log("trash", "휴지통을 품은 폴더 \(normalized): 안의 항목 \(moved)개 이동, \(failed)개 실패")
            return moved > 0 && failed == 0
        }

        // S5: 휴지통 이동 전 FileGuard 승인 검사 (금지 구역 및 안전 모드 차단 + UI 알림)
        guard case .success = FileGuard.authorize(action: "trash", paths: [normalized]) else {
            return false
        }

        let isSym = isSymbolicLink(atPath: normalized)
        var isDir: ObjCBool = false
        guard isSym || fileManager.fileExists(atPath: normalized, isDirectory: &isDir) else {
            return false
        }
        let effectiveIsDir = isSym ? false : isDir.boolValue

        ensureDirectories()

        let uuid = UUID().uuidString
        let originalName = (normalized as NSString).lastPathComponent
        guard !originalName.isEmpty, originalName != "/" else { return false }

        let itemSize = computeSize(atPath: normalized, isDirectory: effectiveIsDir)
        let uuidDir = "\(Self.itemsRootPath)/\(uuid)"
        let destPath = "\(uuidDir)/\(originalName)"

        robustMkdir(uuidDir)

        guard robustMove(from: normalized, to: destPath) else {
            robustRemove(uuidDir)
            return false
        }

        var currentIndexed = loadIndexedEntries()
        let newEntry = TrashEntry(
            id: uuid,
            originalPath: normalized,
            originalName: originalName,
            deletedAt: Date(),
            isDirectory: effectiveIsDir,
            size: itemSize
        )
        currentIndexed.append(newEntry)
        saveIndexedEntries(currentIndexed)
        OperationLog.record(action: "TRASH", path: normalized, destination: destPath)
        reload()
        return true
    }

    func moveToTrash(paths: [String]) -> (moved: Int, failed: Int) {
        var movedCount = 0
        var failedCount = 0
        for p in paths {
            if moveToTrash(path: p) {
                movedCount += 1
            } else {
                failedCount += 1
            }
        }
        return (movedCount, failedCount)
    }

    func restore(_ entry: TrashEntry) -> TrashRestoreResult {
        if entry.isLegacy || entry.originalPath.isEmpty {
            return .failed(L("원래 위치를 알 수 없습니다."))
        }

        let sourcePath = entry.storedPath
        guard fileManager.fileExists(atPath: sourcePath) || isSymbolicLink(atPath: sourcePath) else {
            var currentIndexed = loadIndexedEntries()
            currentIndexed.removeAll { $0.id == entry.id }
            saveIndexedEntries(currentIndexed)
            reload()
            return .failed(L("휴지통에 해당 항목이 없습니다."))
        }

        let targetOriginal = normalizePath(entry.originalPath)

        switch FileGuard.authorize(action: "restore", paths: [targetOriginal]) {
        case .failure(let err):
            return .failed(err.localizedDescription)
        case .success:
            break
        }

        let parentDir = (targetOriginal as NSString).deletingLastPathComponent
        ensureDirectoryRecursive(parentDir)

        var finalPath = targetOriginal
        var didRename = false

        if fileManager.fileExists(atPath: finalPath) || isSymbolicLink(atPath: finalPath) {
            finalPath = makeNonConflictingPath(for: targetOriginal, isDirectory: entry.isDirectory)
            didRename = true
        }

        guard robustMove(from: sourcePath, to: finalPath) else {
            return .failed(LF("복원 이동 실패: {0}", finalPath))
        }

        let uuidDir = "\(Self.itemsRootPath)/\(entry.id)"
        robustRemove(uuidDir)

        var currentIndexed = loadIndexedEntries()
        currentIndexed.removeAll { $0.id == entry.id }
        saveIndexedEntries(currentIndexed)
        OperationLog.record(action: "RESTORE", path: sourcePath, destination: finalPath)
        reload()

        if didRename {
            return .renamed(finalPath)
        } else {
            return .restored(finalPath)
        }
    }

    func deleteForever(_ entry: TrashEntry) -> Bool {
        if entry.isLegacy {
            let target = entry.storedPath
            robustRemove(target)
            let ok = !fileManager.fileExists(atPath: target) && !isSymbolicLink(atPath: target)
            if ok {
                OperationLog.record(action: "DELETE_FOREVER", path: target)
            }
            reload()
            return ok
        } else {
            let uuidDir = "\(Self.itemsRootPath)/\(entry.id)"
            robustRemove(uuidDir)
            let ok = !fileManager.fileExists(atPath: uuidDir)
            var currentIndexed = loadIndexedEntries()
            currentIndexed.removeAll { $0.id == entry.id }
            saveIndexedEntries(currentIndexed)
            if ok {
                OperationLog.record(action: "DELETE_FOREVER", path: entry.originalPath)
            }
            reload()
            return ok
        }
    }

    @discardableResult
    func deletePathDirectly(_ path: String) -> Bool {
        let norm = normalizePath(path)
        guard !norm.isEmpty else { return false }
        guard case .success = FileGuard.authorize(action: "delete", paths: [norm]) else {
            return false
        }
        robustRemove(norm)
        let ok = !fileManager.fileExists(atPath: norm) && !isSymbolicLink(atPath: norm)
        if ok {
            OperationLog.record(action: "DELETE", path: norm)
        }
        return ok
    }

    func emptyAll() -> Bool {
        robustRemove(Self.trashRootPath)
        robustMkdir(Self.trashRootPath)
        robustMkdir(Self.itemsRootPath)
        saveIndexedEntries([])
        OperationLog.record(action: "EMPTY_TRASH", path: Self.trashRootPath)
        reload()
        return entries.isEmpty
    }

    // MARK: - Helpers

    private func normalizePath(_ path: String) -> String {
        var result = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private func ensureDirectoryRecursive(_ dirPath: String) {
        let normalized = normalizePath(dirPath)
        guard !normalized.isEmpty, normalized != "/" else { return }
        if fileManager.fileExists(atPath: normalized) { return }

        let components = normalized.split(separator: "/").map(String.init)
        var current = ""
        for comp in components {
            current += "/" + comp
            if !fileManager.fileExists(atPath: current) {
                robustMkdir(current)
            }
        }
    }

    private func makeNonConflictingPath(for originalPath: String, isDirectory: Bool) -> String {
        let nsPath = originalPath as NSString
        let parent = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent

        let baseName: String
        let ext: String

        if isDirectory {
            baseName = fileName
            ext = ""
        } else {
            let nsFile = fileName as NSString
            ext = nsFile.pathExtension
            baseName = ext.isEmpty ? fileName : nsFile.deletingPathExtension
        }

        var counter = 1
        while true {
            let candidateName: String
            if ext.isEmpty {
                candidateName = "\(baseName) (\(counter))"
            } else {
                candidateName = "\(baseName) (\(counter)).\(ext)"
            }
            let candidatePath = (parent as NSString).appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidatePath) && !isSymbolicLink(atPath: candidatePath) {
                return candidatePath
            }
            counter += 1
        }
    }

    private func computeSize(atPath path: String, isDirectory: Bool) -> Int64 {
        if isSymbolicLink(atPath: path) {
            return 0
        }
        if !isDirectory {
            let attrs = try? fileManager.attributesOfItem(atPath: path)
            if let num = attrs?[.size] as? NSNumber {
                return num.int64Value
            }
            if let s = attrs?[.size] as? Int64 {
                return s
            }
            return 0
        }

        var total: Int64 = 0
        let rootURL = URL(fileURLWithPath: path)
        // S6: 용량 계산 시에도 심볼릭 링크를 따라가지 않도록 처리
        if let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]) {
                    if vals.isSymbolicLink == true {
                        enumerator.skipDescendants()
                        continue
                    }
                    if vals.isRegularFile == true, let s = vals.fileSize {
                        total += Int64(s)
                    }
                }
            }
        }
        return total
    }
}