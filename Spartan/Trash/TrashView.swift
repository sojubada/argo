//
//  TrashView.swift
//  Argo
//

import SwiftUI

private enum TrashConfirmAction {
    case none
    case deleteSingle(TrashEntry)
    case deleteSelected
    case emptyAll
}

struct TrashView: View {
    @Binding var isPresented: Bool
    var onChanged: (() -> Void)? = nil

    @ObservedObject private var manager = TrashManager.shared

    @State private var detailEntry: TrashEntry? = nil
    @State private var multiSelect: Bool = false
    @State private var picked: Set<String> = []
    @State private var statusMessage: String = ""
    @State private var confirmAction: TrashConfirmAction = .none

    // 캐시 정리
    @State private var showCleaner = false
    @State private var scanning = false
    @State private var cleaning = false
    @State private var categories: [CacheCategory] = []
    @State private var pickedCats: Set<String> = []
    @State private var freeBytes: Int64 = ArgoStorage.freeBytes()

    var body: some View {
        VStack(spacing: 16) {
            headerView

            if showCleaner {
                cleanerPanel
            } else if case .none = confirmAction {
                if let entry = detailEntry {
                    detailPanel(for: entry)
                } else {
                    listPanel
                }
            } else {
                confirmationPanel
            }

            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(40)
        .onAppear {
            manager.reload()
            freeBytes = ArgoStorage.freeBytes()
        }
        .onReceive(NotificationCenter.default.publisher(for: .argoStorageChanged)) { _ in
            freeBytes = ArgoStorage.freeBytes()
        }
        .onExitCommand {
            handleExitCommand()
        }
    }

    // MARK: - Header & Toolbar

    private var headerView: some View {
        VStack(spacing: 10) {
            Text("Trash")
                .font(.title2)

            Text("\(manager.entries.count) item(s) · \(formatBytes(manager.totalSize))")
                .font(.caption)
                .foregroundColor(.secondary)

            // 지운 파일은 휴지통에 있는 동안 용량을 차지한다. 비워야 남은 용량이 늘어난다.
            Text(LF("남은 용량 {0} · 휴지통을 비우면 {1} 늘어납니다", formatBytes(freeBytes), formatBytes(manager.totalSize)))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 20) {
                // 새로고침
                Button(action: {
                    manager.reload()
                    statusMessage = "Refreshed."
                }) {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 50, height: 50)
                }

                // 선택모드 토글
                Button(action: {
                    if multiSelect {
                        multiSelect = false
                        picked.removeAll()
                    } else {
                        detailEntry = nil
                        confirmAction = .none
                        multiSelect = true
                    }
                }) {
                    Image(systemName: multiSelect ? "checkmark.circle.fill" : "checkmark.circle")
                        .frame(width: 50, height: 50)
                }
                .disabled(manager.entries.isEmpty)

                // 전체선택
                if multiSelect {
                    Button(action: {
                        if picked.count == manager.entries.count {
                            picked.removeAll()
                        } else {
                            picked = Set(manager.entries.map { $0.id })
                        }
                    }) {
                        Image(systemName: "square.stack")
                            .frame(width: 50, height: 50)
                    }
                }

                // 선택항목 복원
                if multiSelect {
                    Button(action: {
                        restoreSelected()
                    }) {
                        Image(systemName: "arrow.uturn.backward")
                            .frame(width: 50, height: 50)
                    }
                    .disabled(picked.isEmpty)
                }

                // 선택항목 영구삭제
                if multiSelect {
                    Button(action: {
                        confirmAction = .deleteSelected
                    }) {
                        Image(systemName: "trash.slash")
                            .frame(width: 50, height: 50)
                            .foregroundColor(.red)
                    }
                    .disabled(picked.isEmpty)
                }

                // 휴지통 비우기
                Button(action: {
                    confirmAction = .emptyAll
                }) {
                    Image(systemName: "trash")
                        .frame(width: 50, height: 50)
                        .foregroundColor(.red)
                }
                .disabled(manager.entries.isEmpty)

                // 캐시 정리
                Button(action: {
                    openCleaner()
                }) {
                    Image(systemName: "sparkles")
                        .frame(width: 50, height: 50)
                }

                // 닫기
                Button(action: {
                    onChanged?()
                    isPresented = false
                }) {
                    Image(systemName: "xmark")
                        .frame(width: 50, height: 50)
                }
            }
        }
    }

    // MARK: - Cache Cleaner Panel

    private var cleanerPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("불필요한 캐시 정리"))
                .font(.title3)
            Text(L("다시 만들어지는 임시 파일·캐시·로그만 지웁니다. 문서·설정·앱 본체는 건드리지 않습니다."))
                .font(.caption)
                .foregroundColor(.secondary)

            if scanning {
                Spacer()
                Text(L("검색 중…")).font(.headline).foregroundColor(.secondary)
                Spacer()
            } else if categories.isEmpty {
                Spacer()
                Text(L("정리할 항목이 없습니다.")).font(.headline).foregroundColor(.secondary)
                Spacer()
            } else {
                List(categories) { c in
                    Button(action: {
                        if pickedCats.contains(c.id) { pickedCats.remove(c.id) } else { pickedCats.insert(c.id) }
                    }) {
                        HStack(spacing: 16) {
                            Image(systemName: pickedCats.contains(c.id) ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(c.title) · \(formatBytes(c.bytes)) (\(c.paths.count))")
                                    .font(.headline)
                                Text(c.detail)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .disabled(c.paths.isEmpty)
                }
            }

            HStack(spacing: 24) {
                Button(action: { runClean() }) {
                    HStack {
                        Image(systemName: "sparkles")
                        Text(cleaning ? L("정리 중…") : LF("선택한 {0} 정리", formatBytes(selectedCatBytes)))
                    }
                }
                .disabled(cleaning || scanning || pickedCats.isEmpty)

                Button(action: { rescan() }) { Text(L("다시 검색")) }
                    .disabled(cleaning || scanning)

                Button(action: { showCleaner = false }) { Text(L("돌아가기")) }
                    .disabled(cleaning)
            }
        }
        .padding()
    }

    private var selectedCatBytes: Int64 {
        categories.filter { pickedCats.contains($0.id) }.reduce(0) { $0 + $1.bytes }
    }

    private func openCleaner() {
        detailEntry = nil
        multiSelect = false
        picked.removeAll()
        confirmAction = .none
        showCleaner = true
        rescan()
    }

    private func rescan() {
        guard !scanning else { return }
        scanning = true
        let orphans = manager.orphanItemPaths()
        DispatchQueue.global(qos: .userInitiated).async {
            let found = CacheCleaner.scan(trashOrphans: orphans)
            DispatchQueue.main.async {
                categories = found
                pickedCats = Set(found.filter { $0.defaultOn && !$0.paths.isEmpty }.map { $0.id })
                scanning = false
            }
        }
    }

    private func runClean() {
        let chosen = categories.filter { pickedCats.contains($0.id) }
        guard !chosen.isEmpty, !cleaning else { return }
        cleaning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = CacheCleaner.clean(chosen)
            DispatchQueue.main.async {
                cleaning = false
                statusMessage = LF("{0} 정리했습니다 (항목 {1}, 건너뜀 {2}, 실패 {3})",
                                   formatBytes(r.freed), r.removed, r.skipped, r.failed)
                manager.reload()
                freeBytes = ArgoStorage.freeBytes()
                onChanged?()
                rescan()
            }
        }
    }

    // MARK: - List Panel

    private var listPanel: some View {
        Group {
            if manager.entries.isEmpty {
                Spacer()
                Text("Trash is empty.")
                    .font(.headline)
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List(manager.entries) { entry in
                    Button(action: {
                        selectRow(entry)
                    }) {
                        HStack(spacing: 16) {
                            if multiSelect {
                                Image(systemName: picked.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                            }
                            Image(systemName: entry.isDirectory ? "folder" : "doc")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.originalName)
                                    .font(.headline)
                                Text("\(entry.isLegacy ? "Unknown original location" : entry.originalPath) · \(entry.deletedAtDescription) · \(formatBytes(entry.size))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Detail Panel

    private func detailPanel(for entry: TrashEntry) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: entry.isDirectory ? "folder" : "doc")
                    .font(.title2)
                Text(entry.originalName)
                    .font(.title3)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Original Path: \(entry.isLegacy ? "Unknown original location" : entry.originalPath)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Deleted At: \(entry.deletedAtDescription)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Size: \(formatBytes(entry.size))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 24) {
                Button(action: {
                    restoreSingle(entry)
                }) {
                    HStack {
                        Image(systemName: "arrow.uturn.backward")
                        Text("Restore")
                    }
                }
                .disabled(entry.isLegacy)

                Button(action: {
                    confirmAction = .deleteSingle(entry)
                }) {
                    HStack {
                        Image(systemName: "trash.slash")
                        Text("Delete Permanently")
                    }
                    .foregroundColor(.red)
                }

                Button(action: {
                    detailEntry = nil
                }) {
                    Text("Back")
                }
            }

            Spacer()
        }
        .padding()
    }

    // MARK: - Confirmation Panel

    private var confirmationPanel: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundColor(.red)

            Text(confirmationTitle)
                .font(.headline)

            Text(confirmationMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 30) {
                Button(action: {
                    executeConfirmedAction()
                }) {
                    Text("Delete Permanently")
                        .foregroundColor(.red)
                }

                Button(action: {
                    confirmAction = .none
                }) {
                    Text("Cancel")
                }
            }

            Spacer()
        }
        .padding()
    }

    private var confirmationTitle: String {
        switch confirmAction {
        case .none:
            return ""
        case .deleteSingle(let entry):
            return "Delete \"\(entry.originalName)\" permanently?"
        case .deleteSelected:
            return "Delete \(picked.count) selected item(s) permanently?"
        case .emptyAll:
            return "Empty Trash?"
        }
    }

    private var confirmationMessage: String {
        switch confirmAction {
        case .none:
            return ""
        case .deleteSingle:
            return "This item will be permanently deleted and cannot be recovered."
        case .deleteSelected:
            return "The selected items will be permanently deleted and cannot be recovered."
        case .emptyAll:
            return "All \(manager.entries.count) item(s) in Trash will be permanently deleted and cannot be recovered."
        }
    }

    // MARK: - Actions

    private func selectRow(_ entry: TrashEntry) {
        if multiSelect {
            if picked.contains(entry.id) {
                picked.remove(entry.id)
            } else {
                picked.insert(entry.id)
            }
        } else {
            detailEntry = entry
        }
    }

    private func restoreSingle(_ entry: TrashEntry) {
        let result = manager.restore(entry)
        switch result {
        case .restored(let path):
            statusMessage = "Restored: \(path)"
            detailEntry = nil
            onChanged?()
        case .renamed(let path):
            let newName = (path as NSString).lastPathComponent
            statusMessage = "Name conflicted, restored as '\(newName)' (\(path))"
            detailEntry = nil
            onChanged?()
        case .failed(let reason):
            statusMessage = "Restore failed: \(reason)"
        }
    }

    private func restoreSelected() {
        let targets = manager.entries.filter { picked.contains($0.id) }
        guard !targets.isEmpty else { return }

        var restoredCount = 0
        var renamedCount = 0
        var failedCount = 0
        var lastMessage = ""

        for entry in targets {
            if entry.isLegacy {
                failedCount += 1
                continue
            }
            switch manager.restore(entry) {
            case .restored(let path):
                restoredCount += 1
                lastMessage = "Restored: \(path)"
            case .renamed(let path):
                renamedCount += 1
                let newName = (path as NSString).lastPathComponent
                lastMessage = "Name conflicted, restored as '\(newName)'"
            case .failed:
                failedCount += 1
            }
        }

        picked.removeAll()
        multiSelect = false
        onChanged?()

        if targets.count == 1 && !lastMessage.isEmpty {
            statusMessage = lastMessage
        } else {
            statusMessage = "Restored \(restoredCount), renamed \(renamedCount), failed \(failedCount)."
        }
    }

    private func executeConfirmedAction() {
        let current = confirmAction
        confirmAction = .none

        switch current {
        case .none:
            break
        case .deleteSingle(let entry):
            if manager.deleteForever(entry) {
                statusMessage = "Deleted permanently: \(entry.originalName)"
                detailEntry = nil
                onChanged?()
            } else {
                statusMessage = "Failed to delete \(entry.originalName)."
            }
        case .deleteSelected:
            let targets = manager.entries.filter { picked.contains($0.id) }
            var deletedCount = 0
            for entry in targets {
                if manager.deleteForever(entry) {
                    deletedCount += 1
                }
            }
            picked.removeAll()
            multiSelect = false
            statusMessage = "Permanently deleted \(deletedCount) item(s)."
            onChanged?()
        case .emptyAll:
            if manager.emptyAll() {
                detailEntry = nil
                picked.removeAll()
                multiSelect = false
                statusMessage = "Trash emptied."
                onChanged?()
            } else {
                statusMessage = "Some items could not be deleted."
            }
        }
    }

    private func handleExitCommand() {
        if showCleaner {
            if !cleaning { showCleaner = false }
            return
        }
        if case .none = confirmAction {
            if detailEntry != nil {
                detailEntry = nil
            } else if multiSelect {
                multiSelect = false
                picked.removeAll()
            } else {
                onChanged?()
                isPresented = false
            }
        } else {
            confirmAction = .none
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}