import CompanionCore
import WebKit
import XCTest
@testable import ClassicCompanion

/// 回答里的表格自己左右抖（用户 2026-12-15）：网页缩放 110% 时，ChatGPT 按 scrollWidth > clientWidth 换排版的判断停不下来。
/// 测试页的样式照 ChatGPT 的表格写；网页视图不放进窗口，所以不等 ResizeObserver，直接把同一个判断连着做很多遍。
@MainActor
final class TableWidthScriptTests: XCTestCase {
    private static let html = """
    <html><head><style>
    body { margin: 0; font: 16px/26px system-ui } * { box-sizing: border-box }
    #pane { container-type: inline-size; overflow: hidden }
    #col { --thread-content-max-width: 48rem; max-width: 768px; margin: 0 auto }
    [data-wide-block] {
      --panel-max: calc(100cqi - var(--thread-content-max-width) + 72px);
      --container-max: max(100%, calc(50cqi + 50% - 16px - 24px));
      --gutter: calc(var(--container-max) - 100%);
      --panel-gutter: clamp(0px, calc((var(--panel-max) - 100%) / 2), var(--gutter));
      min-width: 100%; position: relative; width: fit-content; max-width: calc(100% + var(--panel-gutter)) }
    [data-wide-block][data-scrollable] { box-sizing: content-box; width: 100%;
      margin-inline: calc(-1 * var(--panel-gutter)); padding-inline: var(--panel-gutter) }
    [data-horizontal-scroll] { overflow-x: auto; display: flex }
    [data-scrollable] > [data-horizontal-scroll] { margin-left: calc(-1 * var(--gutter)); padding-left: var(--gutter) }
    #inner { flex-shrink: 0; width: fit-content; min-width: 100% }
    table { border-collapse: separate; border-spacing: 0; width: fit-content; min-width: 100%; font-size: 14px }
    td { padding: 10px 24px 10px 0; min-width: 128px; max-width: 192px }
    </style></head><body><div id="pane"><div id="col"><div id="w" data-markdown-table data-wide-block><div id="s" data-horizontal-scroll>
    <div id="inner"><table><tr><td>one</td><td>two</td></tr><tr><td>three</td><td>four</td></tr></table></div></div></div></div></div>
    </body></html>
    """

    private func page(origin: String = "https://chatgpt.com/") async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1496, height: 900), configuration: config)
        web.loadHTMLString(Self.html, baseURL: URL(string: origin))
        for _ in 0..<150 {
            if !web.isLoading, try await js(web, "!!document.getElementById('inner')") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        return web
    }

    private func js(_ web: WKWebView, _ script: String) async throws -> Any? {
        try await web.evaluateJavaScript(script, contentWorld: .defaultClient)
    }

    /// 30 种窗格宽度，每种把 ChatGPT 的判断做 12 遍。[一直来回换的宽度有几种, 停在加宽排版的有几种, 表格比正文窄得最多多少]
    private func measure(_ web: WKWebView) async throws -> [Double] {
        try await js(web, """
            (() => {
              const w = document.getElementById('w'), s = document.getElementById('s'), col = document.getElementById('col');
              let flipping = 0, wide = 0, narrower = 0;
              for (let pane = 1000; pane < 1300; pane += 10) {
                document.getElementById('pane').style.width = pane + 'px';
                w.removeAttribute('data-scrollable');
                let flips = 0, on = false;
                for (let i = 0; i < 12; i++) {
                  const next = s.scrollWidth > s.clientWidth;
                  if (next !== on) { on = next; flips++; w.toggleAttribute('data-scrollable', on); }
                }
                if (flips > 2) flipping++; else if (on) wide++;
                if (!on) narrower = Math.max(narrower, col.getBoundingClientRect().width - s.getBoundingClientRect().width);
              }
              return [flipping, wide, narrower];
            })()
            """) as? [Double] ?? []
    }

    /// 没有这条样式时，110% 下认错（来回换，或停在加宽排版）；加上以后，应用的每一档缩放都不换排版，表格最多窄 10px。
    func testTablesThatFitKeepOneLayoutAtEveryZoomLevel() async throws {
        let web = try await page()
        web.pageZoom = 1.1
        let before = try await measure(web)
        XCTAssertEqual(before.count, 3)
        XCTAssertGreaterThan(before[0] + before[1], 0, "测试页要先能重现问题")

        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n0")
        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n0")
        for zoom in PageZoom.levels {
            web.pageZoom = zoom
            let after = try await measure(web)
            XCTAssertEqual(Array(after.prefix(2)), [0, 0], "缩放 \(zoom)")
            XCTAssertLessThanOrEqual(after.last ?? .infinity, 10.01, "缩放 \(zoom)")
        }
        let left = try await js(web, "const n = document.querySelectorAll('#cc-table-width').length; window.__ccRemoveTableWidth(); [n, document.querySelectorAll('#cc-table-width').length]") as? [Int]
        XCTAssertEqual(left, [1, 0], "装两遍只有一份，能拿掉")
    }

    func testTheRuleStaysOffOtherSites() async throws {
        let web = try await page(origin: "https://auth.openai.com/")
        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n0")
        let count = try await js(web, "document.querySelectorAll('#cc-table-width').length") as? Int
        XCTAssertEqual(count, 0)
    }
}
