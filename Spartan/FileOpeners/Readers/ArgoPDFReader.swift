//
//  ArgoPDFReader.swift
//  Argo
//
//  PDF 읽기. 네이티브로 쪽을 다룬다.
//
//  PDFKit 은 tvOS SDK 에 없고, 인쇄 서식기는 바이너리에 있어도 호출하면
//  SIGSEGV 로 죽는다 (Lab ③ 가 확인). 남은 것은 CoreGraphics 인데,
//  PDF 를 읽고 쪽을 그리는 데는 그것으로 충분하다 —
//  CGPDFDocument · CGPDFPage · CGContextDrawPDFPage 전부 쓸 수 있다.
//
//  WebKit 으로 pdf.js 를 돌리던 길은 버린다. 그쪽은 길게 흘러가는 스크롤이라
//  '쪽'이 없어 가로 맞춤·세로 맞춤·쪽 넘기기가 성립하지 않았다.
//

import UIKit
import CoreImage
import SwiftUI
import CoreGraphics

// MARK: - 맞춤 방식

enum PDFFitMode: Int, CaseIterable {
    /// 가로 꽉 참. 쪽이 화면보다 길어지면 위아래로 움직인다. 글 문서에 맞다.
    case fitWidth
    /// 세로 꽉 참. 쪽 하나가 통째로 보인다.
    case fitHeight
    /// 두 쪽을 나란히. 만화·그림책의 펼침면이다.
    ///
    /// 세로 쪽 둘을 옆에 놓으면 가로세로비가 1.4 안팎이 되어 16:9 화면을
    /// 거의 채운다. 세로 꽉 참으로 한 쪽만 보면 화면의 3분의 2가 빈다.
    case twoPage
    /// 두 쪽을 위아래로. PPT 를 PDF 로 바꾼 16:9 문서에 맞다.
    ///
    /// 가로로 둘을 놓으면 32:9 가 되어 16:9 화면에서 위아래가 크게 남는다.
    /// 위아래로 쌓으면 남는 자리가 좌우로 가는데, 슬라이드는 읽는 순서가
    /// 위에서 아래라 그쪽이 눈에 자연스럽다.
    case twoPageStacked

    /// 두 쪽을 함께 보는 방식인가.
    var isSpread: Bool { self == .twoPage || self == .twoPageStacked }

    var label: String {
        switch self {
        case .fitWidth:       return L("가로 꽉 참")
        case .fitHeight:      return L("세로 꽉 참")
        case .twoPage:        return L("두 쪽 좌우")
        case .twoPageStacked: return L("두 쪽 상하")
        }
    }

    var symbol: String {
        switch self {
        case .fitWidth:       return "arrow.left.and.right"
        case .fitHeight:      return "arrow.up.and.down"
        case .twoPage:        return "book"
        case .twoPageStacked: return "rectangle.grid.1x2"
        }
    }

    var next: PDFFitMode {
        switch self {
        case .fitWidth:       return .fitHeight
        case .fitHeight:      return .twoPage
        case .twoPage:        return .twoPageStacked
        case .twoPageStacked: return .fitWidth
        }
    }
}

// MARK: - 리모컨을 받는 캔버스

/// 문서 위에 올려 두는 유일한 포커스 대상.
///
/// 뷰컨트롤러에서 pressesBegan 을 받으면 방향키가 전부 포커스 이동에
/// 먹힌다 — 문서 뷰어에서 한 번 크게 당한 지점이다.
/// 입력은 포커스를 가진 뷰에 먼저 가므로, 포커스를 가진 쪽이 받아야 한다.
///
/// **UIButton 이 아니라 UIView 다.** 전에는 UIButton 이었는데, tvOS 는
/// 포커스를 받은 버튼에 흰색 포커스 판을 깔아 준다. 이 뷰는 화면 전체를
/// 덮으므로 그 판이 **문서를 통째로 가렸다** — PDF 가 흰 화면으로 나오던
/// 원인이다. 쪽은 멀쩡히 그려져 있었고 그 위가 흰색이었다.
/// 포커스가 툴바로 넘어가면 판이 사라져 문서가 드러났는데, 그게
/// "선택 버튼을 누르면 흰 화면이 없어진다"의 정체다.
///
/// 평범한 UIView 는 포커스를 받아도 아무것도 그리지 않는다. 그래서 이쪽이다.
extension UIView {
    /// 더 갈 곳이 없을 때(첫·마지막 쪽, 엑셀 마지막 칸) 살짝 밀렸다 돌아와 끝임을 알린다.
    /// dx·dy 는 내용이 밀리는 방향(-1·0·1). 프레임은 건드리지 않아 배치와 다투지 않는다.
    func argoBounce(dx: CGFloat, dy: CGFloat, distance: CGFloat = 40) {
        guard layer.animation(forKey: "argoBounce") == nil else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation")
        a.values = [CGSize.zero,
                    CGSize(width: dx * distance, height: dy * distance),
                    CGSize(width: -dx * distance * 0.2, height: -dy * distance * 0.2),
                    CGSize.zero].map { NSValue(cgSize: $0) }
        a.keyTimes = [0, 0.35, 0.75, 1]
        a.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                             CAMediaTimingFunction(name: .easeInEaseOut),
                             CAMediaTimingFunction(name: .easeOut)]
        a.duration = 0.38
        layer.add(a, forKey: "argoBounce")
    }
}

@available(tvOS 13.0, *)
final class ArgoFocusCanvas: UIControl {
    /// 방향키·재생 등. true 를 돌려주면 그 입력은 여기서 끝난다.
    var onPress: ((UIPress.PressType) -> Bool)?
    /// 가운데 선택 버튼.
    var onSelect: (() -> Void)?
    /// 버튼을 뗐을 때(방향키 길게 누르기 반복을 멈추는 데 쓴다). 없으면 아무것도 안 한다.
    var onRelease: ((UIPress.PressType) -> Void)?
    /// 키보드 키(UIKey). true 면 select·onPress 보다 먼저 끝낸다. 없으면 전과 같다.
    var onKey: ((UIKey) -> Bool)?
    /// 키보드 키를 뗐을 때(키 되풀이를 멈추는 데 쓴다).
    var onKeyUp: ((UIKey) -> Void)?

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key { onKeyUp?(key) }
            onRelease?(press.type)
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key { onKeyUp?(key) }
            onRelease?(press.type)
        }
        super.pressesCancelled(presses, with: event)
    }

    /// 포커스를 받아야 입력이 온다.
    ///
    /// UIView 로 두었더니 포커스 엔진이 아예 집어 가지 않았다 — 진단 로그에
    /// didUpdateFocus 가 한 줄도 없었다. UIButton 으로 돌리면 포커스는
    /// 받지만 흰 포커스 판이 문서를 덮는다. UIControl 이 그 사이다:
    /// 포커스 대상이면서 기본 외형이 없다.
    override var canBecomeFocused: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            ArgoDiag.log("canvas", "pressesBegan type=\(press.type.rawValue) focused=\(isFocused)")
            if let key = press.key, let handled = onKey?(key), handled { return }
            if press.type == .select {
                onSelect?()
                return
            }
            if let handled = onPress?(press.type), handled { return }
        }
        super.pressesBegan(presses, with: event)
    }
}

// MARK: - 본체

@available(tvOS 13.0, *)
final class ArgoPDFReaderController: UIViewController {

    var documentPath: String = ""
    var onClose: (() -> Void)?

    /// 문서를 여는 순간 위쪽에 잠깐 띄울 한 줄.
    ///
    /// 변환기가 요청대로 못 간 경우에만 들어옵니다 — 넓은 시트를 쪽으로
    /// 나눴다든지. 조용히 다르게 그리면 문서가 깨진 것으로 보입니다.
    var notice: String?

    private var document: CGPDFDocument?
    private var pageCount = 0
    private var currentPage = 1
    /// 지난번에 고른 맞춤으로 연다. 저장만 하고 읽지 않아서 만화책을 열 때마다
    /// 두 쪽을 다시 눌러야 했다.
    private var fitMode: PDFFitMode = {
        let raw = UserDefaults.settings.object(forKey: "pdfFitMode") as? Int
        return PDFFitMode(rawValue: raw ?? 0) ?? .fitWidth
    }()

    /// 가로 맞춤에서 쪽이 화면보다 길 때의 세로 위치 (0 = 맨 위).
    private var scrollOffset: CGFloat = 0
    /// 터치면으로 끌 때 쪽 끝을 넘어 당긴 양(고무줄). 놓으면 0 으로 돌아온다.
    private var overscroll: CGFloat = 0
    private var panStartOffset: CGFloat = 0
    private var panning = false
    private var renderedPageHeight: CGFloat = 0

    private let scrollHost = UIScrollView()
    private let pageImage = UIImageView()
    private var canvas = ArgoFocusCanvas()

    private var toolbarSurface = ArgoSurfaceView.makeSurface()
    private var toolbar = UIStackView()
    /// 야간(다크) 모드. 설정의 '문서 읽기 다크 모드'와 같은 키다.
    private var night = UserDefaults.settings.bool(forKey: "pdfSimple.isNightMode")
    private var nightButton = UIButton()
    private var statusLabel = UILabel()
    private var fitButton: ArgoBarButton!
    private var toolbarVisible = true
    /// 도구 모음이 입력을 받는 상태인가.
    ///
    /// 보이는 것과 포커스를 가지는 것을 나눈다. 열자마자 버튼이 포커스를
    /// 가져가면 화살표가 전부 버튼 사이를 오가고 쪽은 꼼짝도 하지 않는다 —
    /// 쪽 넘김이 안 되던 이유다.
    private var toolbarInteractive = false
    private var hideTimer: Timer?

    private var loadingView: UIView?
    private var pageProblemLabel: UILabel?
    private var noticeLabel: UILabel?

    // MARK: 화면

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ArgoTheme.background()

        scrollHost.backgroundColor = .clear
        scrollHost.translatesAutoresizingMaskIntoConstraints = false
        scrollHost.isScrollEnabled = false     // 움직임은 우리가 직접 준다
        view.addSubview(scrollHost)

        pageImage.contentMode = .scaleAspectFit
        pageImage.backgroundColor = .white     // 종이
        // 이 뷰는 layoutPage() 가 프레임으로 직접 놓는다. false 로 두면
        // 오토레이아웃이 제약 없는 뷰를 0 크기로 되돌려 쪽이 사라진다.
        pageImage.translatesAutoresizingMaskIntoConstraints = true
        scrollHost.addSubview(pageImage)

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.backgroundColor = .clear
        canvas.onSelect = { [weak self] in self?.toggleToolbar() }
        canvas.onPress = { [weak self] type in
            self?.handlePress(type) ?? false
        }
        view.addSubview(canvas)

        buildToolbar()

        NSLayoutConstraint.activate([
            scrollHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollHost.topAnchor.constraint(equalTo: view.topAnchor),
            scrollHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: view.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            toolbarSurface.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            toolbarSurface.bottomAnchor.constraint(equalTo: g.bottomAnchor,
                                                   constant: -ArgoTheme.gutter()),
            toolbar.leadingAnchor.constraint(equalTo: toolbarSurface.leadingAnchor,
                                             constant: ArgoTheme.gutter()),
            toolbar.trailingAnchor.constraint(equalTo: toolbarSurface.trailingAnchor,
                                              constant: -ArgoTheme.gutter()),
            toolbar.topAnchor.constraint(equalTo: toolbarSurface.topAnchor,
                                         constant: ArgoTheme.gutter() * 0.5),
            toolbar.bottomAnchor.constraint(equalTo: toolbarSurface.bottomAnchor,
                                            constant: -ArgoTheme.gutter() * 0.5),
        ])
        view.bringSubviewToFront(toolbarSurface)

        let menu = UITapGestureRecognizer(target: self, action: #selector(menuPressed))
        menu.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        view.addGestureRecognizer(menu)

        // 리모컨 터치면을 쓸어 쪽 안을 부드럽게 스크롤한다. 끝을 넘겨 당기면 다음·앞 쪽.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        view.addGestureRecognizer(pan)

        ArgoDiag.begin("PDF 뷰어: \((documentPath as NSString).lastPathComponent)")
        ArgoDiag.log("load", "bounds=\(view.bounds) safeArea=\(view.safeAreaInsets)")

        openDocument()
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext,
                                 with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        ArgoDiag.log("focus", "\(String(describing: context.previouslyFocusedItem.map { type(of: $0) })) → "
                            + "\(String(describing: context.nextFocusedItem.map { type(of: $0) }))")
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        // 이 줄이 로그에 안 보이면 아무도 우리에게 포커스를 묻지 않은 것이다.
        ArgoDiag.log("focusAsk", "preferredFocusEnvironments interactive=\(toolbarInteractive)")
        if pageProblemLabel?.isHidden == false { return [canvas] }
        return toolbarInteractive ? [toolbar] : [canvas]
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // 미리 그려 둔 쪽부터 놓는다. 지금 보이는 그림은 화면이 쥐고 있다.
        pageCache.removeAllObjects()
        ArgoDiag.log("memory", "메모리 경고 — 그려 둔 쪽 비움")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ArgoDiag.log("appear", "canvas focusable=\(canvas.canBecomeFocused) "
                             + "focused=\(canvas.isFocused) window=\(view.window != nil)")
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
        showNoticeIfAny()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        ArgoDiag.log("layout", "bounds=\(view.bounds)")
        renderCurrentPage()
    }

    // MARK: 문서 열기

    private func openDocument() {
        // 파일 크기도 남깁니다. 변환기가 0바이트를 내놓은 것과 뷰어가
        // 못 읽은 것은 다른 문제인데, 로그만 보면 구분이 안 됐습니다.
        let size = (try? FileManager.default
            .attributesOfItem(atPath: documentPath)[.size] as? Int) ?? nil
        ArgoDiag.log("open", "\((documentPath as NSString).lastPathComponent) "
                           + "\(size.map { "\($0)바이트" } ?? "크기 모름")")

        guard let provider = CGDataProvider(url: URL(fileURLWithPath: documentPath) as CFURL),
              let doc = CGPDFDocument(provider) else {
            showFailure(L("이 PDF 를 열 수 없습니다. 파일이 손상되었거나 암호가 걸려 있습니다."))
            return
        }
        if doc.isEncrypted && !doc.unlockWithPassword("") {
            showFailure(L("암호가 걸린 PDF 입니다."))
            return
        }
        document = doc
        pageCount = doc.numberOfPages
        guard pageCount > 0 else {
            showFailure(L("쪽이 없는 PDF 입니다."))
            return
        }
        currentPage = 1
        renderCurrentPage()
        setToolbar(visible: true, interactive: false, animated: false)
    }

    // MARK: 쪽 그리기

    /// 지금 보여 줄 쪽들. 두 쪽 모드면 펼침면 한 쌍이다.
    ///
    /// 표지는 혼자 선다 — (1), (2,3), (4,5) … 실제 책이 그렇게 펼쳐지고,
    /// 스캔한 만화·그림책은 1쪽이 표지인 경우가 대부분이다.
    private func pagesForCurrentView() -> [Int] { pagesFor(page: currentPage) }

    /// 그 쪽이 든 묶음. 두 쪽 모드면 (1,2) (3,4) … 한 쌍이다.
    private func pagesFor(page: Int, mode: PDFFitMode? = nil) -> [Int] {
        guard (mode ?? fitMode).isSpread else { return [page] }
        // 1-2, 3-4 로 묶는다. 표지를 혼자 두는 방식도 있지만, 그러면 첫 쪽에서
        // 세로 맞춤과 똑같이 보여서 두 쪽으로 바꾼 것이 티가 나지 않는다.
        let left = page % 2 == 1 ? page : page - 1
        let right = left + 1
        return right <= pageCount ? [left, right] : [left]
    }

    // MARK: 쪽 그리기 — 뒷 스레드

    /// 마지막으로 화면에 올린 그림의 조건. 이게 그대로면 다시 그릴 이유가 없다.
    private var lastRenderKey: String = ""

    /// 그림은 전용 뒷 큐 하나에서 그린다. 4K 한 장(수천만 화소)을 앞 스레드에서 그리면
    /// 그동안 리모컨 입력이 멈췄다. 한 장씩만 그리므로 메모리도 겹치지 않는다.
    private let renderQueue = DispatchQueue(label: "argo.pdf.render", qos: .userInitiated)

    /// 그려 둔 쪽. 4K 한 장이 최대 96MB 라서 개수가 아니라 무게로 한도를 둔다.
    private let pageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 120 * 1024 * 1024
        c.countLimit = 3
        return c
    }()

    /// 지금 보여 달라고 한 그림. 앞 스레드가 쓰고 뒷 스레드가 읽는다 — 연타하면 앞 요청은 건너뛴다.
    private final class RenderWanted {
        private let lock = NSLock()
        private var key = ""
        private var stamp = 0
        func set(_ k: String) {
            lock.lock(); defer { lock.unlock() }
            if k != key { key = k; stamp += 1 }
        }
        func snapshot() -> (key: String, stamp: Int) {
            lock.lock(); defer { lock.unlock() }
            return (key, stamp)
        }
    }
    private let wanted = RenderWanted()
    /// 그리는 중인(큐에 들어간) 그림. 앞 스레드 전용 — 레이아웃이 거듭 불려도 같은 일을 또 맡기지 않는다.
    private var inFlight = Set<String>()
    /// 빈 쪽으로 판정된 그림의 설명. 앞 스레드 전용.
    private var blankDetails: [String: String] = [:]
    /// 앞 쪽으로 올라가 '아래쪽부터' 보여 줄 때, 그림이 도착하면 그때 맨 아래로 옮긴다.
    private var pendingLandAtBottom = false

    private struct RenderedPage {
        let image: UIImage
        let cost: Int
        let blankDetail: String?
    }

    private func renderKey(page: Int, available: CGSize, mode: PDFFitMode, night: Bool) -> String {
        "\(available)|\(pagesFor(page: page, mode: mode).first ?? page)|\(mode.rawValue)|\(night)"
    }

    /// 쪽(또는 펼침면)을 화면에 올린다. 이미 그려 둔 것이면 바로, 아니면 뒷 큐에 맡기고
    /// 도착하는 대로 올린다.
    private func renderCurrentPage() {
        guard let doc = document, view.bounds.width > 0 else { return }

        // 포커스가 도구 모음 버튼 사이를 옮길 때마다 레이아웃이 다시 돌고,
        // 그때마다 수천만 화소를 다시 그리고 있었다. 조건이 같으면 건너뛴다.
        let available = view.bounds.size
        let mode = fitMode
        let isNight = night
        let numbers = pagesFor(page: currentPage, mode: mode)
        let key = renderKey(page: currentPage, available: available, mode: mode, night: isNight)
        wanted.set(key)

        if key == lastRenderKey, pageImage.image != nil {
            if pendingLandAtBottom {
                pendingLandAtBottom = false
                scrollOffset = max(0, renderedPageHeight - view.bounds.height)
            }
            layoutPage()
            updateStatus()
            return
        }
        if let hit = pageCache.object(forKey: key as NSString) {
            show(hit, key: key)
            prefetchNext(doc: doc, available: available, mode: mode, isNight: isNight)
            return
        }
        // 그림이 올 때까지 쪽 번호만 먼저 바꿔 둔다 (옛 그림은 그대로 보인다).
        updateStatus()
        guard !inFlight.contains(key) else { return }
        startRender(key: key, numbers: numbers, available: available, mode: mode,
                    isNight: isNight, doc: doc)
    }

    /// 다음 묶음을 미리 그려 둔다. 앞으로 넘기는 일이 대부분이라 다음 하나만 — 메모리 때문이다.
    private func prefetchNext(doc: CGPDFDocument, available: CGSize, mode: PDFFitMode, isNight: Bool) {
        let shown = pagesFor(page: currentPage, mode: mode)
        let next = (shown.last ?? currentPage) + 1
        guard next >= 1, next <= pageCount else { return }
        let key = renderKey(page: next, available: available, mode: mode, night: isNight)
        if key == lastRenderKey || inFlight.contains(key)
            || pageCache.object(forKey: key as NSString) != nil { return }
        startRender(key: key, numbers: pagesFor(page: next, mode: mode), available: available,
                    mode: mode, isNight: isNight, doc: doc)
    }

    private func startRender(key: String, numbers: [Int], available: CGSize, mode: PDFFitMode,
                             isNight: Bool, doc: CGPDFDocument) {
        inFlight.insert(key)
        let stampAtRequest = wanted.snapshot().stamp
        let isWantedNow = wanted.snapshot().key == key
        renderQueue.async { [weak self] in
            guard let self else { return }
            // 차례가 왔을 때 이미 필요 없어졌으면 그리지 않는다. 지금 보려던 그림은
            // 그 키가 그대로일 때만, 미리 그려 두는 그림은 아무 요청도 새로 없을 때만 그린다.
            let now = self.wanted.snapshot()
            let stale = isWantedNow ? now.key != key : now.stamp != stampAtRequest
            if stale {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.inFlight.remove(key)
                    // 그 사이 이 그림(또는 다른 그림)이 필요해졌을 수 있다 — 지금 필요한 것을 다시 맡긴다.
                    // 이미 올렸거나 그리는 중이면 아무 일도 하지 않으므로 되풀이되지 않는다.
                    self.renderCurrentPage()
                }
                return
            }
            let result = self.renderSync(doc: doc, numbers: numbers, available: available,
                                         mode: mode, isNight: isNight)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.inFlight.remove(key)
                guard let result else {
                    if self.wanted.snapshot().key == key {
                        self.showPageProblem(L("이 쪽의 크기를 읽을 수 없습니다."))
                    }
                    return
                }
                self.pageCache.setObject(result.image, forKey: key as NSString, cost: result.cost)
                self.blankDetails[key] = result.blankDetail
                // 그 사이 다른 쪽으로 갔으면 올리지 않고 캐시에만 둔다.
                if self.wanted.snapshot().key == key {
                    self.show(result.image, key: key)
                    self.prefetchNext(doc: doc, available: available, mode: mode, isNight: isNight)
                }
            }
        }
    }

    /// 그려진 그림을 화면에 놓는다.
    private func show(_ image: UIImage, key: String) {
        pageImage.image = image
        pageImage.backgroundColor = night ? ArgoPDFNight.paperColor : .white
        lastRenderKey = key
        renderedPageHeight = image.size.height
        if pendingLandAtBottom {
            // 앞 쪽으로 올라갈 때는 그 쪽의 아래쪽부터 보여 준다 — 읽던 흐름이 끊기지 않게.
            pendingLandAtBottom = false
            scrollOffset = max(0, renderedPageHeight - view.bounds.height)
        }
        layoutPage()
        updateStatus()
        if let detail = blankDetails[key] {
            showPageProblem(L("이 쪽에서 그려진 것이 없습니다.\n")
                            + L("원래 빈 쪽이거나, 이 기기가 그리지 못하는 내용입니다.\n\n")
                            + detail)
        } else {
            hidePageProblem()
        }
    }

    /// 쪽(또는 펼침면)을 화면 크기에 맞춰 그린다. **renderQueue 에서만 부른다.**
    ///
    /// UIGraphicsImageRenderer 로 간다. 뒤집기는 내가 한다 — UIKit 컨텍스트는
    /// 위에서 아래로, PDF 는 아래에서 위로 간다.
    ///
    /// /Rotate 가 걸린 쪽이 있으므로 변환은 getDrawingTransform 에서 받아온다 —
    /// 직접 계산하면 90도 돌아간 스캔 문서가 눕는다.
    private func renderSync(doc: CGPDFDocument, numbers: [Int], available: CGSize,
                            mode: PDFFitMode, isNight: Bool) -> RenderedPage? {
        var pages: [(page: CGPDFPage, box: CGRect, raw: CGRect, boxKind: CGPDFBox, rotation: Int, number: Int)] = []
        for n in numbers {
            guard let page = doc.page(at: n) else { continue }
            // cropBox 가 비어 있는 PDF 가 있다. 그때는 mediaBox 로 물러선다.
            var kind = CGPDFBox.cropBox
            var box = page.getBoxRect(.cropBox)
            if box.width <= 0 || box.height <= 0 {
                kind = .mediaBox
                box = page.getBoxRect(.mediaBox)
            }
            guard box.width > 0, box.height > 0 else { continue }

            let rotation = Int(page.rotationAngle)
            let turned = (rotation / 90) % 2 != 0
            let shown = turned ? CGRect(x: 0, y: 0, width: box.height, height: box.width) : box
            pages.append((page, shown, box, kind, rotation, n))
        }
        guard !pages.isEmpty else { return nil }

        // 쪽들을 같은 높이로 맞춰 옆으로 늘어놓았을 때의 전체 가로세로비.
        // 가로로 늘어놓을 때는 높이를 맞추고 너비를 더한다. 세로로 쌓을 때는
        // 너비를 맞추고 높이를 더하므로 비가 뒤집힌다.
        let stacked = mode == .twoPageStacked
        let aspect: CGFloat = stacked
            ? 1 / pages.reduce(0) { $0 + $1.box.height / $1.box.width }
            : pages.reduce(0) { $0 + $1.box.width / $1.box.height }

        // 점(point) 기준의 최종 크기.
        let size: CGSize
        switch mode {
        case .fitWidth:
            let w = available.width
            size = CGSize(width: w, height: (w / aspect).rounded())
        case .fitHeight:
            let h = available.height
            size = CGSize(width: (h * aspect).rounded(), height: h)
        case .twoPage, .twoPageStacked:
            // 펼침면은 가로·세로 둘 다 넘지 않게 맞춘다.
            let h = min(available.height, available.width / aspect)
            size = CGSize(width: (h * aspect).rounded(), height: h.rounded())
        }
        guard size.width >= 1, size.height >= 1 else { return nil }
        ArgoDiag.log("render", "pages=\(numbers) fit=\(mode.rawValue) available=\(available) "
                             + "aspect=\(String(format: "%.3f", aspect)) size=\(size) "
                             + "renderScale=\(Self.renderScale(for: size))")

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = Self.renderScale(for: size)
        format.opaque = true

        // 쪽마다 놓일 자리와, PDF 좌표 → 화면 좌표 변환을 먼저 정한다.
        // 그리기와 야간 모드(그림 자리 옮기기)가 같은 변환을 써야 한다.
        var placed: [(page: CGPDFPage, slot: CGRect, transform: CGAffineTransform, number: Int)] = []
        var along: CGFloat = 0
        for item in pages {
            let slot: CGRect
            if stacked {
                let hh = (item.box.height / item.box.width) * size.width
                slot = CGRect(x: 0, y: along, width: size.width, height: hh)
                along += hh
            } else {
                let ww = (item.box.width / item.box.height) * size.height
                slot = CGRect(x: along, y: 0, width: ww, height: size.height)
                along += ww
            }
            // 배율은 직접 구한다.
            //
            // getDrawingTransform 은 쪽이 rect 보다 **크면 줄이지만 작으면
            // 키우지 않는다.** 슬라이드 PDF 는 보통 960×540 pt 라서,
            // 1920×1080 에 그리면 원래 크기 그대로 가운데 놓이고 둘레가
            // 흰 종이로 남는다 — '화면에 안 꽉 찬다'의 정체다.
            // 두 쪽 모드에서는 칸이 960×540 이라 우연히 맞아떨어져
            // 그때만 꽉 차 보였다.
            let fit = min(slot.width / item.box.width,
                          slot.height / item.box.height)
            // 이 쪽의 자리로 원점을 옮긴 뒤, 그 안에서 뒤집는다.
            var t = CGAffineTransform(translationX: slot.minX, y: slot.maxY)
                .scaledBy(x: 1, y: -1)
                .translatedBy(x: slot.width / 2, y: slot.height / 2)
                .scaledBy(x: fit, y: fit)
            // /Rotate 가 걸린 쪽은 여기서 돌린다. 가운데를 축으로 돌려야
            // 돌린 뒤에도 칸 가운데에 남는다.
            if item.rotation != 0 {
                t = t.rotated(by: -CGFloat(item.rotation) * .pi / 180)
            }
            // 원본 박스의 가운데를 원점에 맞춘다. cropBox 는 원점이
            // (0,0) 이 아닐 수 있다.
            t = t.translatedBy(x: -item.raw.midX, y: -item.raw.midY)
            placed.append((item.page, slot, t, item.number))
        }

        let day = UIGraphicsImageRenderer(size: size, format: format).image { rc in
            let ctx = rc.cgContext

            // 종이를 먼저 깐다. PDF 는 배경을 그리지 않아 안 깔면 비어 보인다.
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            for p in placed {
                ctx.saveGState()
                ctx.clip(to: p.slot)
                ctx.concatenate(p.transform)
                ctx.drawPDFPage(p.page)
                ctx.restoreGState()
            }
        }

        let finalImage: UIImage
        if isNight {
            let slots = placed.map { p -> ArgoPDFNight.Slot in
                let rects = imageRects(page: p.page, number: p.number)
                    .map { $0.applying(p.transform) }
                return ArgoPDFNight.Slot(frame: p.slot, images: rects)
            }
            finalImage = ArgoPDFNight.render(day: day, slots: slots)
        } else {
            finalImage = day
        }

        var blankDetail: String?
        if Self.isBlank(day) {
            let first = pages[0]
            blankDetail = String(format: L("쪽 %.0f×%.0f · 회전 %d · %@ · 그린 크기 %.0f×%.0f @%.0fx"),
                                 first.box.width, first.box.height, first.rotation,
                                 first.boxKind == .cropBox ? "cropBox" : "mediaBox",
                                 size.width, size.height, format.scale)
        }
        let cost = Int(size.width * format.scale * size.height * format.scale * 4)
        return RenderedPage(image: finalImage, cost: cost, blankDetail: blankDetail)
    }

    /// 몇 배로 그릴지. 4K 화면에서는 두 배로 그려야 글자가 또렷하다.
    ///
    /// 등배로만 그리면 4K 애플TV 에서도 1080p 품질로 보인다. 다만 가로 꽉 참의
    /// 긴 쪽은 두 배로 올리면 한 장이 수천만 화소가 되므로 화소 예산을 둔다 —
    /// 예산을 넘으면 그만큼만 올린다.
    private static func renderScale(for size: CGSize) -> CGFloat {
        let wanted = min(UIScreen.main.nativeScale, 2.0)
        guard wanted > 1 else { return 1 }

        let budget: CGFloat = 24_000_000      // 화소. 32비트면 약 96MB.
        let atWanted = size.width * size.height * wanted * wanted
        guard atWanted > budget else { return wanted }

        let fitted = (budget / (size.width * size.height)).squareRoot()
        return max(1, min(wanted, fitted))
    }

    /// 작게 줄여 어두운 점이 있는지 센다. 사람 눈으로는 못 하는 판정이다.
    private static func isBlank(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }

        let w = 60, h = 60
        var pixels = [UInt8](repeating: 255, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        let inked = pixels.reduce(0) { $1 < 250 ? $0 + 1 : $0 }
        return CGFloat(inked) / CGFloat(w * h) < 0.001
    }

    /// 쪽이 비었을 때 겹쳐 보여 주는 쪽지. 쪽을 넘기면 사라진다.
    /// 변환기가 남긴 알림을 위쪽에 잠깐 띄웁니다. 글은 가리지 않습니다.
    private func showNoticeIfAny() {
        guard let notice, !notice.isEmpty, noticeLabel == nil else { return }
        ArgoDiag.log("notice", notice)

        let label = UILabel()
        label.text = "  " + notice + "  "
        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = ArgoTheme.fontBody()
        label.textColor = ArgoTheme.textPrimary()
        label.backgroundColor = ArgoTheme.surface()
        label.layer.cornerRadius = ArgoTheme.cornerRadius()
        label.layer.masksToBounds = true
        label.alpha = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                       constant: 24),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 1200),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 64),
        ])
        noticeLabel = label
        view.bringSubviewToFront(label)

        UIView.animate(withDuration: 0.25) { label.alpha = 1 }
        // 여섯 초면 읽기에 넉넉하고, 그 뒤로는 길을 막지 않습니다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak label] in
            UIView.animate(withDuration: 0.4,
                           animations: { label?.alpha = 0 },
                           completion: { _ in label?.removeFromSuperview() })
        }
    }

    private func showPageProblem(_ message: String) {
        // 화면에 뜬 것은 로그에도 남겨야 사진과 로그를 맞춰 볼 수 있습니다.
        ArgoDiag.log("pageProblem", "쪽 \(currentPage): "
                                  + message.replacingOccurrences(of: "\n", with: " "))
        if pageProblemLabel == nil {
            let label = UILabel()
            label.numberOfLines = 0
            label.textAlignment = .center
            label.font = ArgoTheme.fontBody()
            label.textColor = ArgoTheme.textPrimary()
            label.backgroundColor = ArgoTheme.surface()
            label.layer.cornerRadius = ArgoTheme.cornerRadius()
            label.layer.masksToBounds = true
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                label.widthAnchor.constraint(equalToConstant: 900),
                label.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
            ])
            pageProblemLabel = label
        }
        pageProblemLabel?.text = message
        pageProblemLabel?.isHidden = false
        if let label = pageProblemLabel { view.bringSubviewToFront(label) }
        view.bringSubviewToFront(toolbarSurface)
    }

    private func hidePageProblem() {
        pageProblemLabel?.isHidden = true
    }

    /// 그린 쪽을 화면에 놓는다. 가로 맞춤에서 쪽이 길면 scrollOffset 만큼 올린다.
    private func layoutPage() {
        let available = view.bounds.size
        let w: CGFloat
        let h: CGFloat
        // 그린 그림의 가로세로비를 그대로 쓴다. 두 쪽이면 펼침면 전체의 비율이다.
        let imageAspect = (pageImage.image?.size.width ?? 1)
                        / max(1, pageImage.image?.size.height ?? 1)
        switch fitMode {
        case .fitWidth:
            w = available.width
            h = renderedPageHeight
        case .fitHeight, .twoPage, .twoPageStacked:
            h = min(available.height, renderedPageHeight)
            w = imageAspect * h
        }

        let maxOffset = max(0, h - available.height)
        scrollOffset = min(max(0, scrollOffset), maxOffset)

        // 쪽이 화면보다 짧으면 가운데로. 두 쪽 펼침면은 32:9 라 16:9 화면에서
        // 위아래가 남을 수밖에 없는데, 위에 붙여 두면 아래만 텅 비어 보인다.
        let y = (h < available.height ? (available.height - h) / 2 : -scrollOffset) + overscroll
        pageImage.frame = CGRect(x: (available.width - w) / 2,
                                 y: y,
                                 width: w, height: h)
        // 끄는 동안은 한 장면마다 불려 로그가 넘친다.
        if panning { return }
        ArgoDiag.log("layoutPage", "available=\(available) image=\(pageImage.image?.size ?? .zero) "
                                 + "renderedH=\(renderedPageHeight) offset=\(scrollOffset) "
                                 + "frame=\(pageImage.frame)")
    }

    private var canScrollWithinPage: Bool {
        renderedPageHeight > view.bounds.height + 1 && fitMode == .fitWidth
    }

    // MARK: 리모컨

    private func handlePress(_ type: UIPress.PressType) -> Bool {
        // 네 방향 모두 여기서 받는다. 도구 모음은 선택 버튼으로만 간다 —
        // 도구 모음이 화면 아래에 있어서, 위쪽을 넘겨 주면 갈 곳이 없어
        // 아무 일도 일어나지 않는다.
        switch type {
        case .leftArrow:
            goToPageOrBounce(previousViewStart(), dx: 1, dy: 0)
            return true
        case .rightArrow:
            goToPageOrBounce(nextViewStart(), dx: -1, dy: 0)
            return true
        case .upArrow:
            // 쪽이 길면 쪽 안에서 올라가고, 맨 위면 앞 쪽으로 넘어간다.
            if canScrollWithinPage && scrollOffset > 0 {
                scrollBy(-view.bounds.height * 0.85)
            } else {
                goToPageOrBounce(previousViewStart(), dx: 0, dy: 1, landAtBottom: true)
            }
            return true
        case .downArrow:
            let maxOffset = max(0, renderedPageHeight - view.bounds.height)
            if canScrollWithinPage && scrollOffset < maxOffset - 1 {
                scrollBy(view.bounds.height * 0.85)
            } else {
                goToPageOrBounce(nextViewStart(), dx: 0, dy: -1)
            }
            return true
        case .playPause:
            cycleFit()
            return true
        default:
            return false
        }
    }

    private func scrollBy(_ delta: CGFloat) {
        scrollOffset += delta
        // 한 번에 뛰지 않고 미끄러지듯 — 어디서 어디로 갔는지 눈으로 따라가게.
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.layoutPage()
        }
        updateStatus()
    }

    /// 갈 쪽이 없으면(첫 쪽에서 앞, 마지막 쪽에서 뒤) 바운스로 끝을 알린다.
    private func goToPageOrBounce(_ page: Int, dx: CGFloat, dy: CGFloat, landAtBottom: Bool = false) {
        if page < 1 || page > pageCount {
            pageImage.argoBounce(dx: dx, dy: dy)
            return
        }
        goToPage(page, landAtBottom: landAtBottom)
    }

    /// 터치면 끌기: 쪽 안 스크롤 + 끝에서는 고무줄처럼 당겨지고, 충분히 당기고 놓으면 다음·앞 쪽.
    @objc private func panned(_ g: UIPanGestureRecognizer) {
        // 도구 모음을 고르는 중이면 포커스 이동에 맡긴다.
        guard canvas.isFocused, pageCount > 0 else { return }
        let t = g.translation(in: view)
        let maxOffset = canScrollWithinPage ? max(0, renderedPageHeight - view.bounds.height) : 0
        switch g.state {
        case .began:
            panning = true
            panStartOffset = scrollOffset
            overscroll = 0
        case .changed:
            // 터치면은 작아서 손가락 움직임을 키운다.
            let raw = panStartOffset - t.y * 2
            if raw < 0 {
                scrollOffset = 0
                overscroll = -raw / 3
            } else if raw > maxOffset {
                scrollOffset = maxOffset
                overscroll = -(raw - maxOffset) / 3
            } else {
                scrollOffset = raw
                overscroll = 0
            }
            layoutPage()
        case .ended, .cancelled, .failed:
            panning = false
            let pull = overscroll
            overscroll = 0
            let threshold = view.bounds.height * 0.12
            // 옆으로 크게 쓸면 쪽 넘김.
            if g.state == .ended, abs(t.x) > view.bounds.width * 0.25, abs(t.x) > abs(t.y) * 1.5 {
                layoutPage()
                goToPageOrBounce(t.x < 0 ? nextViewStart() : previousViewStart(), dx: t.x < 0 ? -1 : 1, dy: 0)
                return
            }
            if g.state == .ended, pull < -threshold {
                if nextViewStart() <= pageCount { layoutPage(); goToPage(nextViewStart()); return }
            } else if g.state == .ended, pull > threshold {
                if previousViewStart() >= 1 { layoutPage(); goToPage(previousViewStart(), landAtBottom: true); return }
            }
            // 놓을 때의 빠르기만큼 조금 더 미끄러진다.
            if g.state == .ended, pull == 0, maxOffset > 0 {
                let v = g.velocity(in: view).y
                scrollOffset = min(max(0, scrollOffset - v * 0.25), maxOffset)
            }
            UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.layoutPage()
            }
            updateStatus()
        default:
            break
        }
    }

    private func goToPage(_ page: Int, landAtBottom: Bool = false) {
        guard page >= 1, page <= pageCount else { return }
        currentPage = page
        scrollOffset = 0
        // 앞 쪽으로 올라갈 때는 그 쪽의 아래쪽부터 보여 준다 — 읽던 흐름이 끊기지 않게.
        // 그림이 뒷 스레드에서 오므로, 도착했을 때 맨 아래로 옮기도록 표시만 해 둔다.
        pendingLandAtBottom = landAtBottom
        renderCurrentPage()
    }

    @objc private func cycleFit() {
        fitMode = fitMode.next
        scrollOffset = 0
        // 두 쪽 묶음은 (1,2) (3,4) … 이다. 짝수 쪽이면 그 묶음의 왼쪽(홀수) 쪽으로 맞춘다.
        // 전에는 홀수 쪽을 한 칸 뒤로 물려서, 3쪽에서 두 쪽 보기로 바꾸면 (1,2) 로 튀었다.
        if fitMode.isSpread, currentPage > 1, currentPage % 2 == 0 {
            currentPage -= 1
        }
        UserDefaults.settings.set(fitMode.rawValue, forKey: "pdfFitMode")
        renderCurrentPage()
        setToolbar(visible: true, interactive: true, animated: true)
    }

    // MARK: 도구 모음

    private func buildToolbar() {
        statusLabel.font = ArgoTheme.fontMonoBody()
        statusLabel.textColor = ArgoTheme.textSecondary()
        statusLabel.text = L("여는 중…")

        let prev = ArgoBarButton.make(title: L("◀ 이전"))
        prev.addTarget(self, action: #selector(prevPage), for: .primaryActionTriggered)
        let next = ArgoBarButton.make(title: L("다음 ▶"))
        next.addTarget(self, action: #selector(nextPage), for: .primaryActionTriggered)

        fitButton = ArgoBarButton.make(title: fitMode.label)
        fitButton.addTarget(self, action: #selector(cycleFit), for: .primaryActionTriggered)

        let first = ArgoBarButton.make(title: L("처음"))
        first.addTarget(self, action: #selector(goFirst), for: .primaryActionTriggered)
        let last = ArgoBarButton.make(title: L("끝"))
        last.addTarget(self, action: #selector(goLast), for: .primaryActionTriggered)

        nightButton = ArgoBarButton.make(title: night ? L("주간") : L("야간"))
        nightButton.addTarget(self, action: #selector(toggleNight), for: .primaryActionTriggered)

        let close = ArgoBarButton.make(title: L("닫기"))
        close.addTarget(self, action: #selector(closeNow), for: .primaryActionTriggered)

        toolbar = UIStackView(arrangedSubviews: [prev, next, statusLabel,
                                                 fitButton, nightButton, first, last, close])
        toolbar.axis = .horizontal
        toolbar.spacing = ArgoTheme.gutter()
        toolbar.alignment = .center
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(toolbarSurface)
        toolbarSurface.addSubview(toolbar)
    }

    /// 야간 모드 켜기·끄기. 설정·다른 뷰어와 같은 키에 저장한다.
    @objc private func toggleNight() {
        night.toggle()
        UserDefaults.settings.set(night, forKey: "pdfSimple.isNightMode")
        UserDefaults.settings.set(night, forKey: "argo.document.darkMode")
        nightButton.setTitle(night ? L("주간") : L("야간"), for: .normal)
        ArgoDiag.log("toolbar-settings", "PDF 야간 \(night ? "켬" : "끔")")
        lastRenderKey = ""
        renderCurrentPage()
    }

    /// 쪽 안의 그림 자리. 쪽마다 한 번만 훑는다 (PDF 좌표).
    private var imageRectCache: [Int: [CGRect]] = [:]

    private func imageRects(page: CGPDFPage, number: Int) -> [CGRect] {
        if let hit = imageRectCache[number] { return hit }
        let rects = ArgoPDFImageScan.imageRects(in: page)
        imageRectCache[number] = rects
        return rects
    }

    @objc private func prevPage() { goToPage(previousViewStart()) }
    @objc private func nextPage() { goToPage(nextViewStart()) }

    /// 다음으로 보여 줄 묶음의 첫 쪽. 두 쪽 모드면 한 번에 두 장씩 간다.
    private func nextViewStart() -> Int {
        guard fitMode.isSpread else { return currentPage + 1 }
        let shown = pagesForCurrentView()
        return (shown.last ?? currentPage) + 1
    }

    private func previousViewStart() -> Int {
        guard fitMode.isSpread else { return currentPage - 1 }
        let first = pagesForCurrentView().first ?? currentPage
        if first <= 1 { return 0 }          // 범위 밖 — goToPage 가 막는다
        if first == 2 { return 1 }          // 표지로
        return first - 2
    }
    @objc private func goFirst()  { goToPage(1) }
    @objc private func goLast()   { goToPage(pageCount) }

    private func updateStatus() {
        let shown = pagesForCurrentView()
        var text: String
        if shown.count > 1, let a = shown.first, let b = shown.last {
            text = "\(a)–\(b) / \(pageCount)"
        } else {
            text = "\(shown.first ?? currentPage) / \(pageCount)"
        }
        if canScrollWithinPage {
            let maxOffset = max(1, renderedPageHeight - view.bounds.height)
            let percent = Int((scrollOffset / maxOffset * 100).rounded())
            text += "  ·  \(min(100, max(0, percent)))%"
        }
        statusLabel.text = text
        fitButton.setTitle(fitMode.label, for: .normal)
    }

    /// 선택 버튼. 도구 모음을 띄우고 포커스를 그쪽으로 넘긴다.
    @objc private func toggleToolbar() {
        setToolbar(visible: true, interactive: !toolbarInteractive, animated: true)
    }

    private func setToolbar(visible: Bool, interactive: Bool, animated: Bool) {
        let wasInteractive = toolbarInteractive
        toolbarVisible = visible
        toolbarInteractive = visible && interactive
        hideTimer?.invalidate()

        // 꺼진 버튼은 포커스를 못 받는다. 이것이 캔버스가 화살표를 받는
        // 유일한 방법이다.
        for sub in toolbar.arrangedSubviews {
            (sub as? UIControl)?.isEnabled = toolbarInteractive
        }
        ArgoDiag.log("toolbar", "visible=\(visible) interactive=\(toolbarInteractive)")

        let apply = {
            // 보이기만 할 때는 옅게 — 지금 눌리지 않는다는 뜻이다.
            let a: CGFloat = visible ? (self.toolbarInteractive ? 1.0 : 0.55) : 0
            self.toolbar.alpha = a
            self.toolbarSurface.alpha = a
        }
        // alpha 0 인 뷰는 포커스 후보에서 빠진다. 그래서 들어갈 때는
        // 투명도를 **먼저** 맞춘 뒤에 포커스를 요청한다. 애니메이션에 맡기면
        // 요청 시점에 도구 모음이 아직 안 보여 엔진이 그냥 지나친다 —
        // 첫 select 가 먹지 않고 두 번 눌러야 했던 이유다.
        if animated && !toolbarInteractive {
            UIView.animate(withDuration: 0.2, animations: apply)
        } else {
            apply()
        }

        // 이미 도구 모음 안에 있는데 또 포커스를 요청하면, 엔진이
        // preferredFocusEnvironments 를 다시 읽어 **첫 버튼**으로 되돌린다.
        // 글자 크기를 누를 때마다 커서가 맨 앞으로 튀던 이유다.
        if toolbarInteractive != wasInteractive {
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
        }

        if visible {
            let wait: TimeInterval = toolbarInteractive ? 12 : 5
            hideTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                self?.setToolbar(visible: false, interactive: false, animated: true)
            }
        }
    }

    @objc private func menuPressed() {
        ArgoDiag.log("gesture", "menu")
        // 한 겹씩 벗긴다. 도구 모음 → 닫기.
        if toolbarInteractive {
            setToolbar(visible: false, interactive: false, animated: true)
        } else {
            closeNow()
        }
    }

    @objc private func closeNow() {
        hideTimer?.invalidate()
        onClose?()
    }

    // MARK: 실패

    private func showFailure(_ message: String) {
        ArgoDiag.log("openFail", message)
        let box = ArgoSurfaceView.makeSurface()

        let head = UILabel()
        head.text = L("PDF 를 열 수 없습니다")
        head.font = ArgoTheme.fontTitle()
        head.textColor = ArgoTheme.textPrimary()
        head.textAlignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false

        let why = UILabel()
        why.text = message
        why.numberOfLines = 0
        why.font = ArgoTheme.fontCaption()
        why.textColor = ArgoTheme.textSecondary()
        why.textAlignment = .center
        why.translatesAutoresizingMaskIntoConstraints = false

        let back = ArgoBarButton.make(title: L("파일 목록으로"))
        back.isPrimary = true
        back.addTarget(self, action: #selector(closeNow), for: .primaryActionTriggered)

        for v in [head, why, back] { box.addSubview(v) }
        let pad = ArgoTheme.screenMargin() * 0.7
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: box.topAnchor, constant: pad),
            head.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: pad),
            head.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -pad),

            why.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 20),
            why.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: pad),
            why.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -pad),

            back.topAnchor.constraint(equalTo: why.bottomAnchor, constant: 32),
            back.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            back.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -pad),

            box.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            box.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            box.widthAnchor.constraint(equalToConstant: 900),
        ])
        loadingView = box
        view.addSubview(box)
        view.bringSubviewToFront(box)
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }
}

// MARK: - SwiftUI 껍데기

@available(tvOS 13.0, *)
struct ArgoPDFReaderView: UIViewControllerRepresentable {
    let filePath: String
    let fileName: String
    @Binding var isPresented: Bool

    func makeUIViewController(context: Context) -> ArgoPDFReaderController {
        let vc = ArgoPDFReaderController()
        vc.documentPath = filePath.hasSuffix("/") ? filePath + fileName : filePath
        vc.onClose = { isPresented = false }
        return vc
    }

    func updateUIViewController(_ vc: ArgoPDFReaderController, context: Context) {}
}
