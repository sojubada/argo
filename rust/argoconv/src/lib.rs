//! 오피스 문서를 PDF 로 바꾸는 C 창구.
//!
//! 파일을 건드리지 않는다. 바이트를 받아 바이트를 돌려준다 —
//! tvOS 의 std 는 Tier 3 라 파일 메타데이터 쪽이 아직 비어 있고,
//! 그 빈 곳을 아예 지나가지 않기 위해서다. 읽고 쓰는 일은 Swift 가 한다.

// 엑셀 셀 뷰어의 C 함수(as_*)를 이 정적 라이브러리에 함께 싣는다.
pub use argosheet;
pub mod fonts;
pub mod hwp;
pub mod slides;

use std::panic;
use std::sync::Mutex;

pub const ARGOCONV_PANICKED: c_int = -3;

/// 마지막 패닉 메시지. 무엇이 왜 죽었는지 로그로 꺼내 보기 위한 것이다.
static LAST_PANIC: Mutex<String> = Mutex::new(String::new());

/// 패닉을 잡아 오류 코드로 바꾼다.
///
/// 변환기는 남이 만든 파서를 두 개 품고 있고, 그것들은 낯선 바이너리를
/// 읽는다. 어딘가에서 범위를 벗어나는 것은 시간문제다. 그때 앱이 죽는
/// 대신 코드를 돌려주면, Swift 가 조용히 기존 뷰어로 되돌아간다.
fn guard<F: FnOnce() -> c_int + panic::UnwindSafe>(work: F) -> c_int {
    ensure_panic_hook();
    panic::catch_unwind(work).unwrap_or(ARGOCONV_PANICKED)
}

static PANIC_HOOK_ONCE: std::sync::Once = std::sync::Once::new();

/// 패닉 훅은 프로세스 전체에 하나뿐이다. 변환할 때마다 갈아 끼우면 동시에 도는 변환끼리
/// 서로의 훅을 덮거나 되돌려 놓을 수 있어, 처음 한 번만 단다. 메시지는 기록만 하고(락을
/// 기다리지 않는다 — 패닉 도중에 막히면 안 된다), 원래 훅도 이어서 부른다.
fn ensure_panic_hook() {
    PANIC_HOOK_ONCE.call_once(|| {
        let previous = panic::take_hook();
        panic::set_hook(Box::new(move |info| {
            if let Ok(mut slot) = LAST_PANIC.try_lock() {
                *slot = info.to_string();
            }
            previous(info);
        }));
    });
}

/// UTF-8 글자 경계를 지켜 버퍼에 복사한다. 바이트로 자르면 한글(3바이트)이 끝에서 잘려
/// Swift 의 UTF-8 해석이 통째로 실패해 메시지가 사라졌다.
///
/// # Safety
/// `buffer`/`cap` 은 쓸 수 있는 버퍼여야 한다.
unsafe fn copy_utf8_to_buffer(text: &str, buffer: *mut u8, cap: usize) -> usize {
    if buffer.is_null() || cap == 0 || text.is_empty() {
        return 0;
    }
    let mut n = text.len().min(cap);
    while n > 0 && !text.is_char_boundary(n) {
        n -= 1;
    }
    if n > 0 {
        std::ptr::copy_nonoverlapping(text.as_ptr(), buffer, n);
    }
    n
}

/// 마지막 패닉 메시지를 버퍼에 담는다. 담은 바이트 수를 돌려준다.
///
/// # Safety
/// `buffer`/`cap` 은 쓸 수 있는 버퍼여야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_last_error(buffer: *mut u8, cap: usize) -> usize {
    let Ok(message) = LAST_PANIC.lock() else {
        return 0;
    };
    copy_utf8_to_buffer(&message, buffer, cap)
}

use std::os::raw::{c_char, c_int};
use std::slice;

/// 변환기가 무엇을 봤는지 한 줄. 기기 로그로 넘겨 눈으로 확인한다.
pub(crate) static LAST_NOTE: Mutex<String> = Mutex::new(String::new());

/// 사용자에게 보여 줄 알림. 로그용 note 와 달리 화면에 뜬다.
///
/// 레이아웃이 요청대로 못 간 경우에만 채운다 — 조용히 다르게 그리면
/// 문서가 깨진 것으로 보인다.
pub(crate) static LAST_USER_NOTICE: Mutex<String> = Mutex::new(String::new());

/// 사용자에게 보여 줄 알림을 버퍼에 담는다. 없으면 0.
///
/// # Safety
/// `buffer`/`cap` 은 쓸 수 있는 버퍼여야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_last_user_notice(buffer: *mut u8, cap: usize) -> usize {
    let Ok(line) = LAST_USER_NOTICE.lock() else {
        return 0;
    };
    copy_utf8_to_buffer(&line, buffer, cap)
}

pub(crate) fn note(line: String) {
    if let Ok(mut slot) = LAST_NOTE.lock() {
        *slot = line;
    }
}

/// 지금까지 적힌 줄을 꺼낸다(비어 있으면 None).
pub(crate) fn take_note_text() -> Option<String> {
    let mut slot = LAST_NOTE.lock().ok()?;
    let line = std::mem::take(&mut *slot);
    (!line.is_empty()).then_some(line)
}

/// 앞 단계가 남긴 줄을 지금 줄 앞에 붙인다.
pub(crate) fn prepend_note(earlier: &str) {
    if let Ok(mut slot) = LAST_NOTE.lock() {
        *slot = if slot.is_empty() { earlier.to_owned() } else { format!("{earlier} / {}", *slot) };
    }
}

/// 변환을 시작할 때 지난 줄을 지운다. 안 그러면 실패했을 때 앞 문서가
/// 남긴 줄이 이 문서의 것인 양 로그에 찍힌다.
pub(crate) fn clear_note() {
    note(String::new());
    if let Ok(mut slot) = LAST_USER_NOTICE.lock() {
        slot.clear();
    }
}

/// 마지막 변환이 남긴 한 줄을 버퍼에 담는다.
///
/// # Safety
/// `buffer`/`cap` 은 쓸 수 있는 버퍼여야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_last_note(buffer: *mut u8, cap: usize) -> usize {
    let Ok(line) = LAST_NOTE.lock() else {
        return 0;
    };
    copy_utf8_to_buffer(&line, buffer, cap)
}

/// 0 성공. 음수는 실패 이유.
pub const ARGOCONV_OK: c_int = 0;
pub const ARGOCONV_BAD_ARGS: c_int = -1;
pub const ARGOCONV_CONVERT_FAILED: c_int = -2;

/// 한글 폰트를 등록한다.
///
/// tvOS 에는 fontconfig 가 없고 minipdf 의 시스템 폰트 탐색도 돌지 않는다.
/// 대신 Swift 가 /System/Library/Fonts/AppleSDGothicNeo.ttc 를 읽어
/// 이리로 넘긴다. 사용자가 폰트 폴더에 넣은 것도 같은 길로 들어온다.
///
/// # Safety
/// `name` 은 NUL 로 끝나는 문자열, `data`/`len` 은 유효한 버퍼여야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_register_font(
    name: *const c_char,
    data: *const u8,
    len: usize,
) -> c_int {
    if name.is_null() || data.is_null() || len == 0 {
        return ARGOCONV_BAD_ARGS;
    }
    let Ok(name) = std::ffi::CStr::from_ptr(name).to_str() else {
        return ARGOCONV_BAD_ARGS;
    };
    let bytes = slice::from_raw_parts(data, len).to_vec();
    // SVG 쪽(한글 문서)에도 같은 폰트가 필요합니다.
    if let Ok(mut fonts) = hwp::SVG_FONTS.lock() {
        // 같은 파일을 여러 이름(굵게·별칭)으로 넣으므로 한 번만 담는다.
        if !fonts.iter().any(|f| f.len() == bytes.len() && f[..f.len().min(4096)] == bytes[..bytes.len().min(4096)]) {
            fonts.push(std::sync::Arc::new(bytes.clone()));
        }
    }
    minipdf::register_font(name.to_owned(), bytes);
    ARGOCONV_OK
}

/// 이미 넣은 글꼴(target)을 다른 이름(name)으로도 쓰게 한다. 글꼴 바이트를 다시
/// 넘기지 않아도 된다 — 문서가 쓰는 이름 수십 개가 같은 파일로 갈 때 이름마다 10MB 를
/// 복사하던 것이 문서 열기를 몇 초씩 늦췄다. target 이 없으면 ARGOCONV_BAD_ARGS.
///
/// # Safety
/// 두 인자 모두 NUL 로 끝나는 UTF-8 문자열이어야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_register_font_alias(name: *const c_char, target: *const c_char) -> c_int {
    if name.is_null() || target.is_null() {
        return ARGOCONV_BAD_ARGS;
    }
    let (Ok(name), Ok(target)) = (std::ffi::CStr::from_ptr(name).to_str(), std::ffi::CStr::from_ptr(target).to_str()) else {
        return ARGOCONV_BAD_ARGS;
    };
    if minipdf::register_font_alias(name.to_owned(), target) { ARGOCONV_OK } else { ARGOCONV_BAD_ARGS }
}

/// docx · xlsx · pptx 를 PDF 로 바꾼다.
///
/// 성공하면 `out` 에 버퍼를, `out_len` 에 길이를 넣는다.
/// 그 버퍼는 반드시 `argoconv_free` 로 돌려줘야 한다.
///
/// # Safety
/// `input`/`len` 은 유효한 버퍼, `out`/`out_len` 은 쓸 수 있는 포인터여야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_to_pdf(
    input: *const u8,
    len: usize,
    out: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    if input.is_null() || len == 0 || out.is_null() || out_len.is_null() {
        return ARGOCONV_BAD_ARGS;
    }
    *out = std::ptr::null_mut();
    *out_len = 0;

    clear_note();
    let bytes = slice::from_raw_parts(input, len);
    let (out_ptr, out_size) = (out, out_len);
    // 발표 문서는 새 렌더러(SVG 경로)로 먼저 그린다. 실패하면 예전 변환기로.
    // 끄려면 Cargo.toml 의 default 에서 "slides" 를 빼고 짓는다 (예전 변환기만 쓴다).
    ensure_panic_hook();
    #[cfg(feature = "slides")]
    if slides::is_presentation_zip(bytes) || slides::ppt::is_ppt(bytes) {
        let attempt = panic::catch_unwind(panic::AssertUnwindSafe(|| {
            if slides::ppt::is_ppt(bytes) {
                slides::ppt::convert(bytes)
            } else {
                slides::convert(bytes)
            }
        }));
        match attempt {
            Ok(Ok(pdf)) => {
                let mut boxed = pdf.into_boxed_slice();
                *out_size = boxed.len();
                *out_ptr = boxed.as_mut_ptr();
                std::mem::forget(boxed);
                return ARGOCONV_OK;
            }
            Ok(Err(reason)) => note(format!("슬라이드 렌더러 실패, 예전 변환기로: {reason}")),
            Err(_) => note("슬라이드 렌더러가 멈췄다, 예전 변환기로".to_owned()),
        }
    }
    guard(move || {
        // 시트는 한 쪽에 통째로 넣는다. 인쇄가 아니라 화면이므로 열이
        // 여러 쪽으로 쪼개지면 따라 읽을 수가 없다.
        let options = minipdf::ConversionOptions {
            fit_sheet_width: true,
            ..Default::default()
        };
        let Ok(pdf) = minipdf::convert_bytes_to_pdf_with_options(bytes, &options) else {
            return ARGOCONV_CONVERT_FAILED;
        };
        // 변환기가 사용자에게 알릴 일을 남겼으면 그대로 넘긴다.
        let notices = minipdf::conversion_notices();
        if !notices.is_empty() {
            if let Ok(mut slot) = LAST_USER_NOTICE.lock() {
                *slot = notices.join(" ");
            }
        }
        // 변환기가 무엇을 보고 그렸는지도 같이 남긴다. 기기에서 뭔가
        // 안 보일 때 읽기에서 빠졌는지 그리기에서 빠졌는지 갈린다.
        let stats = minipdf::conversion_stats();
        note(format!(
            "office {} 바이트 PDF{}{}",
            pdf.len(),
            if stats.is_empty() {
                String::new()
            } else {
                format!(" — {}", stats.join(" · "))
            },
            if notices.is_empty() {
                String::new()
            } else {
                format!(" — 알림: {}", notices.join(" "))
            }
        ));
        let mut boxed = pdf.into_boxed_slice();
        *out_size = boxed.len();
        *out_ptr = boxed.as_mut_ptr();
        std::mem::forget(boxed);
        ARGOCONV_OK
    })
}

/// `argoconv_to_pdf` 가 준 버퍼를 돌려준다.
///
/// # Safety
/// `argoconv_to_pdf` 가 준 포인터와 길이를 그대로 넘겨야 한다.
#[no_mangle]
pub unsafe extern "C" fn argoconv_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() || len == 0 {
        return;
    }
    drop(Box::from_raw(slice::from_raw_parts_mut(ptr, len)));
}
