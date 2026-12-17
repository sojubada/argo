//
//  FilePaneView.swift
//  Argo
//
//  목록을 그리는 뷰. FilePaneModel 하나만 받는다.
//  전역 상태를 참조하면 두 번 못 쓰기 때문이다.
//
//  파일을 여는 일은 하지 않는다. onOpen으로 ContentView에 돌려주고,
//  거기서 기존 defaultAction이 39개 시트를 그대로 띄운다.
//

import SwiftUI

/// 파일 종류 번호 → 아이콘. 원래 ContentView의 639줄 switch가 하던 일이다.
/// tvOS 13/14 분기로 같은 switch가 두 번 들어 있었다.
enum FileGlyph {
    static func symbol(for fileType: Double, name: String) -> String {
        switch Int(fileType) {
        case 0:  return name.hasSuffix("/") ? "folder" : "folder.fill"
        case 1:  return "waveform.circle"
        case 2:  return "video"
        case 3:  return "photo"
        case 4:  return "doc.text"
        case 6:  return "rectangle.compress.vertical"
        case 7:  return "terminal"
        case 8:  return "link"
        case 9:  return "archivebox"
        case 10: return "tray.full"
        case 11: return "textformat"
        case 12: return "photo.fill"
        case 13: return "externaldrive"
        case 14: return "safari"
        case 15: return "doc.richtext"
        case 16: return "doc.text.magnifyingglass"
        default: return "doc"
        }
    }
}

/// 길게 눌렀을 때 쓸 동작들. 뷰는 무엇을 하는지 모르고 부르기만 한다.
@available(tvOS 13.0, *)
struct PaneRowMenu {
    let copy: (Int) -> Void
    let cut: (Int) -> Void
    let paste: () -> Void
    let canPaste: () -> Bool
    let pasteLabel: () -> String
    let hasOtherPane: () -> Bool
    let sendToOtherPane: (Int, Bool) -> Void
    let rename: (Int) -> Void
    let info: (Int) -> Void
    let delete: (Int) -> Void
    let more: (Int) -> Void
    /// AirDrop 으로 보낼 수 있는 항목인가 (쓸 수 있는 기기이고, 폴더가 아닐 것).
    let canAirDrop: (Int) -> Bool
    let airDrop: (Int) -> Void
}

@available(tvOS 13.0, *)
struct FilePaneView: View {
    @ObservedObject var model: FilePaneModel

    /// 이 칸이 활성 칸인지. 테두리로 표시한다.
    let isActive: Bool

    /// 항목을 눌렀을 때. 인덱스는 model.masterFiles 기준이다.
    let onOpen: (Int) -> Void
    /// ".." 을 눌렀을 때.
    let onGoUp: () -> Void
    /// 이 칸에 포커스가 들어왔을 때. 활성 칸을 바꾸는 데 쓴다.
    let onFocus: () -> Void

    /// 길게 눌러 뜨는 메뉴의 동작들. ContentView 가 실제 일을 한다.
    /// 전에는 '자세히' 하나뿐이어서 시트를 한 번 더 거쳐야 했다 —
    /// 길게 누른 뜻이 '이 파일로 무언가 하겠다'인데 한 단계가 더 있었다.
    let menu: PaneRowMenu?

    /// 포커스가 올라간 줄. 스페이스로 고를 대상을 알아야 해서 받아 둔다.
    /// 포커스 엔진이 옮겨 줄 때마다 model 로 옮겨 적는다.
    @FocusState private var focusedRow: Int?

    /// 좌우 방향 입력. ContentView 가 단일·분할 창 규칙(G)에 따라 포커스를 옮긴다.
    /// 목록은 한 열이라 모든 줄이 좌우 끝이다.
    var onHorizontal: ((MoveCommandDirection) -> Void)? = nil

    init(model: FilePaneModel,
         isActive: Bool,
         onOpen: @escaping (Int) -> Void,
         onGoUp: @escaping () -> Void,
         onFocus: @escaping () -> Void,
         menu: PaneRowMenu? = nil,
         onHorizontal: ((MoveCommandDirection) -> Void)? = nil) {
        self.onHorizontal = onHorizontal
        self.model = model
        self.isActive = isActive
        self.onOpen = onOpen
        self.onGoUp = onGoUp
        self.onFocus = onFocus
        self.menu = menu
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            list
        }
        // 포커스가 옮겨 갈 때마다 칸에 적어 둔다. 스페이스를 받은 쪽은
        // 이 값을 보고 어느 줄을 고를지 정한다.
        // 다른 곳에서 이 칸으로 포커스를 보내 달라고 하면 첫 줄로.
        .onChange(of: model.focusToken) { _ in
            if !model.masterFiles.isEmpty {
                focusedRow = model.lastFocusedIndex ?? 0
            }
        }
        .onChange(of: focusedRow) { row in
            model.focusedIndex = row
            if let row, model.masterFiles.indices.contains(row) {
                model.lastFocusedPath = model.masterFiles[row].fullPath
            }
            // 포커스가 들어온 칸이 곧 명령을 받을 칸이다. 두 칸을 쓸 때
            // 커서만 옮기고 스페이스를 누르면 반대 칸이 골라지던 것을 막는다.
            if row != nil { onFocus() }
        }
        .argoSurface()
        .overlay(
            // 활성 칸 표시. 두 칸이면 어느 쪽이 명령을 받는지 보여야 한다.
            RoundedRectangle(cornerRadius: Theme.corner)
                .stroke(isActive ? Theme.accent : Color.clear, lineWidth: 3)
        )
        // 칸을 하나의 포커스 구역으로 묶는다. 구역 안에서 더 갈 곳이 없으면
        // 포커스가 구역 밖으로 나가며, 좌우 끝에서는 툴바(위쪽 구역)로 빠진다.
        // tvOS 15부터 있는 수정자이고 배포 대상이 16이라 쓸 수 있다.
        //
        // 1픽셀 투명 뷰로 포커스를 '받아서' 돌려보내는 방식은 쓰지 않는다.
        // SwiftUI에는 포커스를 보낼 수단이 없어, 받은 뒤 갇힐 수 있다 —
        // 파일 탐색기에서 포커스가 갇히면 앱을 끄는 수밖에 없다.
        .onMoveCommand { dir in
            if dir == .left || dir == .right { onHorizontal?(dir) }
        }
        .focusSection()
    }

    // MARK: - 머리

    private var header: some View {
        VStack(spacing: 4) {
            pathRow
            if let reason = model.readError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(reason).font(.caption)
                    Spacer()
                }
                .foregroundColor(.orange)
                .padding(.horizontal, 12)
            }
            if !model.filter.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                    Text(model.filter)
                        .font(.caption)
                    Spacer()
                }
                .foregroundColor(Theme.accent)
                .padding(.horizontal, 12)
            }
        }
    }

    private var pathRow: some View {
        HStack(spacing: 12) {
            if let symbol = model.currentDirRisk.badgeSymbol {
                Image(systemName: symbol)
                    .foregroundColor(model.currentDirRisk.badgeColor)
            }
            // 긴 경로는 앞을 줄입니다 — 끝쪽(지금 폴더)이 중요합니다.
            Text(model.directory)
                .font(.caption)
                .foregroundColor(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer()
            // 지금 몇 번째인지 / 전체. 포커스가 칸을 떠나 있으면 마지막으로 있던 자리를 보인다.
            Text(positionText)
                .font(.caption)
                .monospacedDigit()
                .foregroundColor(Theme.textSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// "12 / 340". 위치를 모르면(아직 목록에 들어오지 않음) 전체 수만.
    private var positionText: String {
        let total = model.masterFiles.count
        if let row = focusedRow ?? model.lastFocusedIndex, row >= 0, row < total {
            return "\(row + 1) / \(total)"
        }
        return "\(total)"
    }

    // MARK: - 목록

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                Button(action: onGoUp) {
                    HStack {
                        Image(systemName: "arrowshape.turn.up.left")
                        Text("..")
                    }
                }
                // ".." 도 포커스 값(-1)을 갖게 한다. 그래야 ".." 를 눌러 올라갔을 때
                // '포커스가 이 칸 안에 있다' 를 알고 방금 나온 폴더로 커서를 옮길 수 있다.
                .focused($focusedRow, equals: -1)
                .id(-1)

                ForEach(model.masterFiles.indices, id: \.self) { index in
                    row(index)
                        .id(index)
                }
            }
            .onChange(of: model.restoreToken) { _ in
                let target = model.lastFocusedIndex ?? 0
                guard !model.masterFiles.isEmpty else { return }
                proxy.scrollTo(target, anchor: .center)
                // 포커스가 이 칸 안에 있을 때만 옮긴다. 스크롤이 줄을 만든 다음에 옮겨야 붙는다.
                if focusedRow != nil {
                    DispatchQueue.main.async { focusedRow = target }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ index: Int) -> some View {
        // 행당 포커스 버튼은 하나다. tvOS 포커스 규칙이고, 깨뜨리면 목록을 못 쓴다.
        // #available은 컴파일 시점 검사라 .if 수정자로는 분기할 수 없어 통째로 두 벌이다.
        if #available(tvOS 14.0, *) {
            Button(action: {
                onFocus()
                onOpen(index)
            }) {
                rowContent(index)
            }
            .focused($focusedRow, equals: index)
            .contextMenu {
                // 동작을 바로 담는다. 여기서 한 번 더 시트를 거치면
                // 길게 누른 의미가 없다.
                if let menu = menu {
                    Button(action: { onFocus(); menu.copy(index) }) {
                        Text(L("복사"))
                    }
                    Button(action: { onFocus(); menu.cut(index) }) {
                        Text(L("잘라내기"))
                    }
                    if menu.canPaste() {
                        Button(action: { onFocus(); menu.paste() }) {
                            Text(menu.pasteLabel())
                        }
                    }
                    if menu.hasOtherPane() {
                        Button(action: { onFocus(); menu.sendToOtherPane(index, false) }) {
                            Text(L("반대 칸으로 복사"))
                        }
                        Button(action: { onFocus(); menu.sendToOtherPane(index, true) }) {
                            Text(L("반대 칸으로 이동"))
                        }
                    }
                    if menu.canAirDrop(index) {
                        Button(action: { onFocus(); menu.airDrop(index) }) {
                            Text(L("AirDrop 으로 보내기"))
                        }
                    }
                    Button(action: { onFocus(); menu.rename(index) }) {
                        Text(L("이름 바꾸기"))
                    }
                    Button(action: { onFocus(); menu.info(index) }) {
                        Text(L("정보"))
                    }
                    Button(action: { onFocus(); menu.delete(index) }) {
                        Text(L("삭제"))
                    }
                    Button(action: { onFocus(); menu.more(index) }) {
                        Text(L("더보기…"))
                    }
                }
                // tvOS 컨텍스트 메뉴는 버튼을 눌러야 닫힌다. 다른 방법이 없다.
                Button(L("닫기"), action: { })
            }
        } else {
            Button(action: {
                onFocus()
                onOpen(index)
            }) {
                rowContent(index)
            }
            .focused($focusedRow, equals: index)
        }
    }

    @ViewBuilder
    private func rowContent(_ index: Int) -> some View {
        let file = model.masterFiles[index]
        HStack {
            if file.isLoadingFile {
                ProgressView()
            } else {
                if model.multiSelect {
                    Image(systemName: file.isSelected ? "checkmark.circle" : "circle")
                        .transition(.opacity)
                }

                // 위험도 배지. 부모 폴더가 안전하면 상속해 디스크를 덜 친다.
                let isSym = file.fileType == 8
                let itemRisk = PathSafety.fastRisk(parentRisk: model.currentDirRisk,
                                                   fullPath: file.fullPath,
                                                   isSymlink: isSym)
                if let symbol = itemRisk.badgeSymbol {
                    Image(systemName: symbol)
                        .foregroundColor(itemRisk.badgeColor)
                }

                Image(systemName: FileGlyph.symbol(for: file.fileType, name: file.name))

                // 심볼릭 링크는 이름 끝의 표시 문자를 떼고 보여준다.
                // 색을 못 박지 않는다. tvOS 는 포커스된 줄의 바탕을 흰색으로
                // 바꾸면서 글자색을 같이 뒤집는데, 여기서 흰색을 지정하면
                // 포커스된 줄의 파일명이 흰 바탕에 흰 글자가 되어 사라진다.
                if let label = ContainerNames.label(for: file.fullPath) {
                    // 앱 컨테이너(UUID 폴더): 앱 이름을 크게, 폴더 이름은 아래에 작게.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label.name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("\(label.identifier) · \(file.name.trimmingCharacters(in: CharacterSet(charactersIn: "/")))")
                            .font(.caption2)
                            .opacity(0.65)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text(file.fileType == 8 ? removeLastChar(file.name) : file.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }
}
