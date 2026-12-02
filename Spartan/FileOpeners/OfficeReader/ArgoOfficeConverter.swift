//
//  ArgoOfficeConverter.swift
//  Argo
//
//  오피스 문서를 기기 안에서 PDF 로 바꿉니다.
//
//  WebKit 안에서 JS 로 그리던 길과 완전히 다릅니다. 변환이 끝나면 남는 것은
//  PDF 하나뿐이고, 그건 이미 잘 도는 CoreGraphics 뷰어가 맡습니다 —
//  쪽 넘김도 두 쪽 보기도 맞춤도 공짜로 따라옵니다.
//

import UIKit

@available(tvOS 13.0, *)
enum ArgoOfficeConverter {

    enum Failure: Error {
        case unreadable
        case conversionFailed(Int32)
    }

    /// 변환기에 맡길 확장자.
    ///
    /// pptx 도 들어왔습니다 — 슬라이드 제목이 사라지던 것은 레이아웃이
    /// 마스터의 위치를 덮어쓰던 문제였고, 벤더링한 사본에서 고쳤습니다.
    ///
    /// xlsx 도 들어왔습니다. 빼 두었던 이유는 넓은 시트를 엑셀 인쇄하듯
    /// 열 묶음별로 쪼개서 화면으로 따라 읽을 수가 없었기 때문인데, 이제는
    /// 쪽을 시트 폭에 맞춰 늘리고 행만 넘깁니다.
    ///
    /// .doc 도 들어왔습니다. 옛 워드 바이너리를 읽어 docx 모양으로 옮긴 뒤
    /// 같은 길로 그립니다.
    ///
    /// 발표 문서는 새 렌더러(SVG 경로)가 그립니다. .ppt 도 같은 렌더러가 읽습니다.
    static let handled: Set<String> = ["docx", "doc", "pptx", "pptm", "ppsx", "ppt", "pps", "xlsx", "xlsm", "xls", "hwp", "hwpx"]

    /// 변환 결과: PDF 경로와, 사용자에게 알릴 한 줄(없으면 nil).
    ///
    /// 알림은 레이아웃이 요청대로 못 간 경우에만 채워집니다 — 넓은 시트를 쪽으로
    /// 나눴다든지. 조용히 다르게 그리면 문서가 깨진 것으로 보입니다.
    /// 전역 변수 대신 결과로 돌려줘서, 변환이 겹쳐도 알림이 엇갈리지 않습니다.
    struct Converted {
        let pdfPath: String
        let notice: String?
    }

    /// 변환해 둔 PDF 를 이만큼까지만 남긴다 (개수·용량). 넘으면 오래된 것부터 지운다.
    private static let maxCachedPDFCount = 20
    private static let maxCachedPDFBytes: Int64 = 400 * 1024 * 1024

    private static func readUserNotice() -> String? {
        var scratch = [UInt8](repeating: 0, count: 1024)
        let n = scratch.withUnsafeMutableBufferPointer { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return argoconv_last_user_notice(base, raw.count)
        }
        guard n > 0, let text = String(bytes: scratch[0..<n], encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    static func handles(_ path: String) -> Bool {
        handled.contains((path as NSString).pathExtension.lowercased())
    }

    // MARK: 폰트

    /// 예전 입구. 이제 글꼴은 문서마다 ArgoFontLibrary.prepare 가 고른다.
    /// 폰트 폴더만 미리 만들어 둔다.
    static func registerFonts() {
        ArgoFontLibrary.ensureFolder()
    }

    // MARK: 변환

    /// 문서를 PDF 로 바꾸고 그 파일 경로와 알림을 돌려줍니다.
    ///
    /// 바이트로 주고받습니다. tvOS 의 std 는 파일 메타데이터 쪽이 아직
    /// 비어 있어서, 읽고 쓰는 일은 이쪽에서 합니다.
    ///
    /// 같은 문서(경로·크기·수정 시각이 같고 글꼴 폴더도 그대로)를 다시 열면 전에 만든
    /// PDF 를 그대로 씁니다 — 변환과 글꼴 준비를 통째로 건너뜁니다.
    static func convert(at path: String) throws -> Converted {
        registerFonts()

        let dest = cachedPDFPath(for: path)
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: dest)[.size] as? NSNumber)?.int64Value, size > 0 {
            // 쓴 순서(오래된 것부터 지우는 기준)를 갱신한다.
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dest)
            let notice = (try? String(contentsOfFile: noticePath(for: dest), encoding: .utf8))
                .flatMap { $0.isEmpty ? nil : $0 }
            ArgoDiag.log("convert", "\((path as NSString).lastPathComponent) 전에 변환한 PDF 재사용 (\(size)바이트)")
            return Converted(pdfPath: dest, notice: notice)
        }

        guard let input = FileManager.default.contents(atPath: path) else {
            throw Failure.unreadable
        }

        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let started = Date()

        // 한글 문서는 다른 길로 갑니다. hwpers 가 쪽마다 SVG 로 그리고
        // 그걸 PDF 로 옮깁니다 — 끝에 나오는 것은 똑같이 PDF 하나입니다.
        let isHangul = ["hwp", "hwpx"].contains((path as NSString).pathExtension.lowercased())

        // 이 문서가 쓰는 글꼴을 폰트 폴더에서 찾아 넣는다. 없으면 닮은 것으로.
        let swaps = ArgoFontLibrary.prepare(for: input, consumer: isHangul ? .hangul : .office)

        let code = input.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return ARGOCONV_BAD_ARGS }
            return isHangul
                ? argoconv_hwp_to_pdf(base, input.count, &out, &outLen)
                : argoconv_to_pdf(base, input.count, &out, &outLen)
        }

        guard code == ARGOCONV_OK, let buffer = out, outLen > 0 else {
            // 왜 실패했는지 꺼내 둡니다. 패닉이면 패닉 메시지, 아니면
            // 변환기가 남긴 한 줄입니다 — 파일을 못 읽은 것인지 읽고도
            // 못 그린 것인지 로그만으로 갈려야 합니다.
            var scratch = [UInt8](repeating: 0, count: 1024)
            let n = scratch.withUnsafeMutableBufferPointer { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return code == ARGOCONV_PANICKED
                    ? argoconv_last_error(base, raw.count)
                    : argoconv_last_note(base, raw.count)
            }
            let why = n > 0
                ? " — " + (String(bytes: scratch[0..<n], encoding: .utf8) ?? "")
                : ""
            ArgoDiag.log("convert", "실패 code=\(code) \((path as NSString).lastPathComponent)\(why)")
            throw Failure.conversionFailed(code)
        }
        defer { argoconv_free(buffer, outLen) }

        // 바꿔 넣은 글꼴이 있으면 알린다. 조용히 바꾸면 문서가 원래 그렇게 생긴 줄 안다.
        var notices: [String] = []
        if let n = readUserNotice() { notices.append(n) }
        if !swaps.isEmpty {
            let shown = swaps.prefix(3).joined(separator: ", ") + (swaps.count > 3 ? LF(" 외 {0}개", swaps.count - 3) : "")
            notices.append(LF("없는 글꼴을 비슷한 글꼴로 그렸습니다: {0}", shown))
        }
        let notice = notices.isEmpty ? nil : notices.joined(separator: "  ·  ")

        let pdf = Data(bytes: buffer, count: outLen)
        try pdf.write(to: URL(fileURLWithPath: dest), options: .atomic)
        // 알림은 PDF 옆에 적어 둔다 — 다시 열 때도 같은 알림이 뜨게.
        if let notice {
            try? notice.write(toFile: noticePath(for: dest), atomically: true, encoding: .utf8)
        } else {
            try? fm.removeItem(atPath: noticePath(for: dest))
        }
        pruneCachedPDFs(keeping: dest)

        // 변환기가 무엇을 봤는지도 같이 적습니다. 표가 안 보일 때 못 읽은
        // 것인지 못 그린 것인지 이 한 줄로 갈립니다.
        var scratch = [UInt8](repeating: 0, count: 512)
        let noted = scratch.withUnsafeMutableBufferPointer { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return argoconv_last_note(base, raw.count)
        }
        let note = noted > 0 ? " — " + (String(bytes: scratch[0..<noted], encoding: .utf8) ?? "") : ""

        ArgoDiag.log("convert", "\((path as NSString).lastPathComponent) "
                               + LF("{0} → {1}바이트, ", input.count, outLen)
                               + String(format: L("%.2f초"), Date().timeIntervalSince(started))
                               + note)
        return Converted(pdfPath: dest, notice: notice)
    }

    // MARK: 변환 결과 보관

    private static func noticePath(for pdfPath: String) -> String {
        (pdfPath as NSString).deletingPathExtension + ".notice"
    }

    /// 경로·크기·수정 시각·글꼴 폴더 상태·앱 빌드를 합친 FNV-1a 64비트 해시로 파일 이름을 만든다.
    /// 이름만 쓰면 다른 폴더의 같은 이름 파일(또는 report.docx / report.xlsx)이 서로 덮어썼다.
    /// 글꼴 폴더나 앱 빌드가 바뀌면 같은 문서도 다르게 그려질 수 있으므로 키에 넣는다.
    private static func cachedPDFPath(for path: String) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let key = "\(path)|\(size)|\(Int64(mtime))|\(ArgoFontLibrary.stateStamp())|\(build)"

        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hex = String(format: "%016llx", hash)
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("argo-\(hex).pdf")
    }

    /// 임시 폴더에 쌓인 변환 PDF 를 개수·용량 한도 안으로 줄인다. 방금 만든 것은 지우지 않는다.
    private static func pruneCachedPDFs(keeping current: String) {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles) else { return }

        struct Item { let url: URL; let date: Date; let size: Int64 }
        var items: [Item] = urls
            .filter { $0.lastPathComponent.hasPrefix("argo-") && $0.pathExtension == "pdf" }
            .map { url in
                let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                return Item(url: url, date: v?.contentModificationDate ?? .distantPast, size: Int64(v?.fileSize ?? 0))
            }
            .sorted { $0.date > $1.date }       // 새것이 앞

        var total = items.reduce(Int64(0)) { $0 + $1.size }
        while items.count > 1, items.count > maxCachedPDFCount || total > maxCachedPDFBytes {
            guard let old = items.last, old.url.path != current else { break }
            items.removeLast()
            total -= old.size
            try? fm.removeItem(at: old.url)
            try? fm.removeItem(atPath: noticePath(for: old.url.path))
        }
    }
}
