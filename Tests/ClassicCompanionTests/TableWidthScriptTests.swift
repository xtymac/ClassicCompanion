import CompanionCore
import WebKit
import XCTest
@testable import ClassicCompanion

/// 回答里的表格自己左右抖（用户 2026-12-15）：ChatGPT 按 scrollWidth > clientWidth 换排版，缩放不是 100% 时停不下来。
/// 测试页的样式照 ChatGPT 的表格规则写（变量名、calc(-1 * …) 的写法都一样，问题就出在这种写法上）。
/// 网页视图不放进窗口，所以不等 ResizeObserver，直接把同一个判断连着做很多遍。
@MainActor
final class TableWidthScriptTests: XCTestCase {
    private static let html = """
    <html><head><style>
    body { margin: 0; font: 16px/26px system-ui } * { box-sizing: border-box }
    #pane { container-type: inline-size; overflow: clip }
    #col { max-width: 768px; margin: 0 auto }
    [data-wide-block] {
      --panel-max: calc(100cqi - 48rem + 72px);
      --container-max: max(100%, calc(50cqi + 50% - 16px - 24px));
      --markdown-table-gutter: calc(var(--container-max) - 100%);
      --markdown-table-panel-gutter: clamp(0px, calc((var(--panel-max) - 100%) / 2), var(--markdown-table-gutter));
      min-width: 100%; position: relative; width: fit-content; max-width: calc(100% + var(--markdown-table-panel-gutter)) }
    [data-wide-block][data-scrollable] { box-sizing: content-box; width: 100%;
      margin-inline: calc(-1 * var(--markdown-table-panel-gutter)); padding-inline: var(--markdown-table-panel-gutter) }
    [data-horizontal-scroll] { overflow-x: auto; display: flex }
    [data-scrollable] > [data-horizontal-scroll] { margin-inline: inherit;
      margin-left: calc(-1 * var(--markdown-table-gutter)); padding-left: var(--markdown-table-gutter) }
    #inner { flex-shrink: 0; width: fit-content; min-width: 100% }
    table { border-collapse: separate; border-spacing: 0; width: fit-content; min-width: 100%; font-size: 14px }
    td { padding: 10px 24px 10px 0; max-width: 192px }
    </style></head><body><div id="pane"><div id="col"><div id="w" data-markdown-table data-wide-block><div id="s" data-horizontal-scroll>
    <div id="inner"><table></table></div></div></div></div></div></body></html>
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

    /// 一种表格（几列、每列至少多宽）在一种缩放下：30 种窗格宽度，各从没加宽和加宽两种状态开始，把 ChatGPT 的判断做 12 遍。
    private struct Result: Equatable {
        /// 一直来回换的次数；放得下却停在加宽排版的次数（从加宽开始的，离临界 8px 以内不算）；放不下却没有换成加宽（看不到右边）的次数。
        var flipping = 0, wronglyWide = 0, cutOff = 0
        /// 没加宽时，表格和它该有的宽度最多差多少。
        var widthError = 0.0
    }

    private func measure(_ web: WKWebView, columns: Int, minWidth: Double) async throws -> Result {
        let values = try await js(web, """
            (() => {
              const $ = (id) => document.getElementById(id), w = $('w'), s = $('s'), inner = $('inner'), col = $('col');
              document.querySelector('table').innerHTML = '<tr>' + '<td style="min-width: \(minWidth)px">x</td>'.repeat(\(columns)) + '</tr>';
              const need = \(Double(columns) * minWidth);
              let flipping = 0, wronglyWide = 0, cutOff = 0, widthError = 0;
              for (let i = 0; i < 30; i++) {
                $('pane').style.width = (560 + i * 31.3) + 'px';
                for (const start of [false, true]) {
                  let on = start, flips = 0;
                  w.toggleAttribute('data-scrollable', on);
                  for (let n = 0; n < 12; n++) {
                    const next = s.scrollWidth > s.clientWidth;
                    if (next !== on) { on = next; flips++; w.toggleAttribute('data-scrollable', on); }
                  }
                  const text = col.getBoundingClientRect().width;
                  if (flips > 2) flipping++;
                  else if (on) { if (need <= text - (start ? 8 : 0)) wronglyWide++; }
                  else {
                    if (need > w.getBoundingClientRect().width + 2) cutOff++;
                    widthError = Math.max(widthError, Math.abs(inner.getBoundingClientRect().width - Math.max(text, need)));
                  }
                }
              }
              return [flipping, wronglyWide, cutOff, widthError];
            })()
            """) as? [Double] ?? []
        guard values.count == 4 else { XCTFail("没有量到"); return Result() }
        return Result(flipping: Int(values[0]), wronglyWide: Int(values[1]), cutOff: Int(values[2]), widthError: values[3])
    }

    /// 两列（放得下很多）、六列每列 128（正好是正文宽度 768，PR #63 审查提出的）、临界附近的几种、比窗格还宽的。
    private static let shapes: [(columns: Int, minWidth: Double)] = [
        (2, 128), (4, 150), (6, 127), (6, 128), (6, 128.5), (6, 129), (6, 130), (6, 132), (6, 140), (6, 150), (7, 128), (8, 180),
    ]

    /// 测试页要先能重现两个原因：110% 的取整（两列的表格就会），和放大时偏大的负外边距（宽表格在 200% 会）。
    func testThePageShowsTheFaultWithoutTheRule() async throws {
        let web = try await page()
        web.pageZoom = 1.1
        let small = try await measure(web, columns: 2, minWidth: 128)
        XCTAssertGreaterThan(small.flipping + small.wronglyWide, 0)
        web.pageZoom = 2
        var flipping = 0
        for shape in Self.shapes { flipping += try await measure(web, columns: shape.columns, minWidth: shape.minWidth).flipping }
        XCTAssertGreaterThan(flipping, 0)
    }

    /// 加上以后：每一档缩放、每一种表格都不来回换，放得下的不加宽、宽度不变，放不下的能横向滚动。
    func testEveryTableSettlesAtEveryZoomLevel() async throws {
        let web = try await page()
        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n0")
        for zoom in PageZoom.levels {
            web.pageZoom = zoom
            for shape in Self.shapes {
                let result = try await measure(web, columns: shape.columns, minWidth: shape.minWidth)
                let name = "缩放 \(zoom)，\(shape.columns) 列，每列 \(shape.minWidth)"
                XCTAssertEqual(result.flipping, 0, name)
                XCTAssertEqual(result.wronglyWide, 0, name)
                XCTAssertEqual(result.cutOff, 0, name)
                XCTAssertLessThan(result.widthError, 2, name)
            }
        }
    }

    func testInstallingTwiceAddsOneRuleAndItCanBeRemoved() async throws {
        let web = try await page()
        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n" + AdapterScripts.tableWidthUserScript + "\n0")
        let count = "document.querySelectorAll('#cc-table-width').length"
        let installed = try await js(web, count) as? Int
        XCTAssertEqual(installed, 1)
        let left = try await js(web, "window.__ccRemoveTableWidth(); " + count) as? Int
        XCTAssertEqual(left, 0)
    }

    func testTheRuleStaysOffOtherSites() async throws {
        let web = try await page(origin: "https://auth.openai.com/")
        _ = try await js(web, AdapterScripts.tableWidthUserScript + "\n0")
        let count = try await js(web, "document.querySelectorAll('#cc-table-width').length") as? Int
        XCTAssertEqual(count, 0)
    }
}
