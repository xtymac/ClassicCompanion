// 所有 ChatGPT 网页 DOM 选择器与脚本集中于此文件。
// 除下面两段以外，脚本都运行在 WKContentWorld.defaultClient（隔离世界）：与网页共享 DOM，但网页脚本无法读取或篡改这里的变量和函数。
// 例外：readAloudCleanStartUserScript 和 readAloudReleaseMediaKeyUserScript 运行在 WKContentWorld.page（页面世界）。
// 官方页面朗读用的 audio 不在文档里，只能在页面世界里换掉 HTMLMediaElement.prototype 的 play()/pause() 来接住它；
// 网页自己的脚本看得见、也改得了这两段装的包装。它们靠特征认播放器，页面上别的符合特征的 audio 也会被管到：
// 调用 play() 时不在文档里的 audio（普通的 new Audio() 也算）会在播完或页面停止后被静音、下次播放前恢复；来源是 MediaSource
// 地址、还没开始的 audio，play() 会等到能播（最多 8 秒）。改的只是这种 audio 的播放时机、静音、系统暂停让不让页面看到和播放速度，
// 以及用户点控制条时的暂停、继续和前后跳 10 秒、应用自己朗读时让它先停再继续；另在 html 上记一个属性 data-cc-read-aloud
// （playing / paused）给控制条看，网页也看得见。不读正文，不发请求，不往原生发消息（消息桥只在隔离世界注册）。
// 应用调它们装在 window 上的 Symbol.for('cc.…') 函数时只传一个数字或一个固定的词。关掉网页增强时换回原来的函数和 1 倍速，
// 已经管过的 audio 上的监听留到元素被丢弃或页面重新加载（只剩“下次播放时去掉自己加的静音”还起作用）；还在播的那个 audio
// 记在 window[Symbol.for('cc.readAloudLast')] 上，再打开时接回来。注入哪几段、在哪个世界、匹配什么，见 WebRuntime.enhancementScripts。
// 注入的脚本里，把网页正文交给应用的只有 speakBlockUserScript（隔离世界）：只在用户点它加的朗读按钮、或在右键菜单选“从这里朗读”时，
// 把那一块代码或表格、或从那一段到这条回答结束的文字用 readerStart 消息交给应用；应用只放在内存里交给系统语音读（BlockSpeaker），
// 日志只写段数、从第几段、认回答用的选择器和用的语音（不写文字），不存盘、不发到网络。
// 平时（鼠标移动、滚动、每 1.5 秒看一眼最后一条回答）它只看元素和位置来摆按钮，不取文字。
// 另外，读浏览器标识（WebRuntime.init 里的 navigator.userAgent）没指定世界，也在页面世界里运行，只读这一个字符串。
// 网页增强注入的脚本（WebRuntime.enhancementScripts）只在 origin 是 https://chatgpt.com 的页面上做事：每段外面包了一层判断
// （WebRuntime.EnhancementScript.onlyOnChatGPT），标签页里打开的登录页（auth.openai.com、Google、Apple、Microsoft 等）、登录弹窗、
// 别的网站和 chatgpt.com 的子域名上整段不执行：不加监听、不换 prototype、不加样式和按钮、不发消息，这些页面的文字也就到不了应用。
// 这些页面上原生仍会在网页里跑的只有：读浏览器标识（建网页视图时一次，那时还没有页面）；标签页自己的页面加载完成后，
// Esc 脚本和小窗藏按钮样式的就位检查（只看那个函数、那个样式在不在）；应用自己的朗读还在读时这一页换成了
// 别的网站：BlockSpeaker 告诉页面读到哪（__ccReaderState、__ccReaderWord，隔离世界里这里没有）和让路的播放器（页面世界
// Symbol.for('cc.readAloudHold')，只传 'resume' 或 'drop'）；切换窗口大小、模式、标签页时等网页排版和画好（layoutReadyScript、
// paintedScript，只读宽度和帧时间）；右键菜单的“拷贝图像”。
// 这几样都只对标签页自己的网页视图，登录弹窗里不跑。
// 朗读速度（WebRuntime.applyReadAloudRate）只告诉 https://chatgpt.com 的页面；“从这里朗读”只在那里、网页增强开着时加进菜单。
// 调用增强脚本装的函数的那几次（阅读位置 __ccReadingHold、放出输入框 __ccAutoHide、关掉网页增强时的还原函数）在这些页面上
// 找不到函数，什么都不做。加载完成 3 秒后的渲染自检（网页增强开着时；读 readyState、元素总数和 visibilityState）
// 只在地址是 https://chatgpt.com 的页面上做（WebRuntime.runRenderCheck）。
// 适配器的脚本（探测、聚焦输入框、新对话、⌘B、诊断窗口的采集和实验）都先确认是 chatgpt.com 的页面（ChatGPTAdapter.onChatPage）。
// 选择器均为对当前官方网页的假设，必须经 Phase 0 实测确认；认不出时脚本返回“没找到”（例如 conversationShown 的 "none"、
// focusInput 的 input-not-found），原生层就不做相应的事。

enum AdapterScripts {
    /// 等网页按目标宽度画好一帧，放回阅读位置，再画一帧。窗口放大时用户看到的第一帧就该是新排版。
    /// 这里放回的只是路径没变的那份记录（`__ccReadingHold.restore()` 不带编号）；排版期间换过页面的，由原生在排版结束后
    /// 按连续性规则决定放回、请网页确认还是丢弃（ChatTabs 的阅读位置一节）。
    /// 通过 callAsyncJavaScript 运行，width 是调用时传入的 CSS 像素宽度。只读窗口宽度，不碰页面内容。
    /// 返回每一段的毫秒数和可滚动高度，写进诊断日志，用来查动画前的等待花在哪里（用户 2026-11-08）。只有数字。
    static let layoutReadyScript = """
    const t0 = performance.now();
    const frames = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
    await new Promise(done => {
      const check = () => Math.abs(window.innerWidth - width) <= 2 ? done() : requestAnimationFrame(check);
      check();
    });
    const matched = performance.now();
    await frames();
    const laidOut = performance.now();
    window.__ccReadingHold?.restore();
    await frames();
    const end = performance.now();
    const scroll = window.__ccScroll?.();
    return { match: Math.round(matched - t0), layout: Math.round(laidOut - matched), restore: Math.round(end - laidOut),
             height: scroll ? scroll.max : -1 };
    """

    /// 画好下一帧（两次 requestAnimationFrame）就返回。切换标签页时等换上来的网页画好（WebRuntime.awaitPaint(of:_:)）。
    static let paintedScript = """
    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
    return 0;
    """

    /// 共享的选择器定义（每个脚本开头拼接）
    static let selectors = """
    // 每项为候选列表，按优先级排列；不依赖单一选择器。
    // 2026-11-03 实测（未登录页面）：输入框为 textarea#mobile-composer-prompt[name=prompt]，页面无 data-testid。
    // 登录后的 DOM 尚未实测，以下其余候选来自既往结构，须以诊断报告中的“选择器命中”确认。
    const CAND = {
      // 2026-11-24 实测（已登录对话页）：#prompt-textarea 已不存在；底部输入框和“编辑消息”的编辑框是同一种组件，
      // 只有底部输入框的 form 带 data-chatgpt-composer。它排第一，否则编辑时排在前面的编辑框会被当成底部输入框。
      input: ['form[data-chatgpt-composer] [contenteditable="true"]', '#prompt-textarea', 'textarea[name="prompt"]', 'form [contenteditable="true"][role="textbox"]', 'form [contenteditable="true"]', 'form textarea'],
      message: ['[data-message-author-role]'],
      assistant: ['[data-message-author-role="assistant"]'],
      user: ['[data-message-author-role="user"]'],
      streaming: ['[data-testid="stop-button"]', '.result-streaming', 'button[aria-label="Stop streaming"]', 'button[aria-label="Stop generating"]'],
      turn: ['[data-testid^="conversation-turn-"]', 'article', 'section[data-turn]', '[data-turn]'],
      completion: ['[data-testid="copy-turn-action-button"]', '[data-testid="good-response-turn-action-button"]', '[data-testid="bad-response-turn-action-button"]'],
      overlay: ['[role="dialog"]', '[role="alertdialog"]', '[role="menu"]', '[role="listbox"]', '[data-radix-popper-content-wrapper]', '[data-composer-overlay-floating-ui]'],
      loginButton: ['[data-testid="login-button"]'],
      markdown: ['.markdown'],
      // 小窗（窄排版）页头里 ChatGPT 自己的侧栏按钮和新建按钮，小窗里藏起来（见 quickHideUserScript）。
      // 1606 实测：说明是“Show sidebar”，页头有两个看得见的这种元素，不限标签类型。旧写法留作兜底；按用户叫法猜的“Toggle sidebar”没命中，已去掉。
      sidebarToggle: ['[aria-label="Show sidebar" i]', '[data-testid="open-sidebar-button"]', 'button[aria-label="Open sidebar" i]'],
      headerNewChat: ['[data-testid="create-new-chat-button"]', 'a[aria-label="New chat"]', 'button[aria-label="New chat"]'],
    };
    const SEL = Object.fromEntries(Object.entries(CAND).map(([k, v]) => [k, v.join(', ')]));
    const visible = (el) => !!el && (el.offsetWidth > 0 || el.offsetHeight > 0 || el.getClientRects().length > 0);
    // 按优先级取第一个可见元素
    function pick(list) {
      for (const s of list) {
        const el = Array.from(document.querySelectorAll(s)).find(visible);
        if (el) return el;
      }
      return null;
    }
    """

    /// 页面能力探测：返回布尔值、计数、主机名、页头控件的 data-testid 和图标按钮的固定名字（认得的那几个，别的只记 other）。
    /// 不返回任何正文、标题、输入框内容或 aria-label 的原文；带文字的控件只记 T。
    static let probe = selectors + """
    const input = pick(CAND.input);
    const active = document.activeElement;
    // 选择器命中数：仅数量，用于登录后确认适配是否仍有效
    const hits = {};
    for (const [k, list] of Object.entries(CAND)) {
      hits[k] = list.map(s => { try { return document.querySelectorAll(s).length; } catch (e) { return -1; } }).join('/');
    }
    // 小窗藏按钮：样式在不在 / 藏住了几个 / 页面宽度。认不出时看 headerIds：页头看得见的控件的 data-testid，不含文字。
    const hidden = [...document.querySelectorAll(CAND.sidebarToggle.concat(CAND.headerNewChat).join(', '))]
      .filter(el => getComputedStyle(el).display === 'none').length;
    hits.quickHide = (document.getElementById('cc-quick-hide') ? 1 : 0) + '/' + hidden + '/' + innerWidth;
    const header = [...document.querySelectorAll('button, a, [role="button"]')]
      .filter(el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.top >= 0 && r.bottom <= 72; });
    hits.headerIds = header.map(el => (el.getAttribute('data-testid') || '?').replace(/[0-9a-f-]{8,}/gi, '<id>')).join('|') || '-';
    // 页头看得见的图标按钮：认得的写固定的名字（ChatGPT 自己的按钮名，实测见过的那几个），别的有说明的只记 other，
    // 没有说明的记 -；带文字的控件只记 T。说明的原文不出去：这块区域里可能有网页放进来的别的按钮（说明里是标题之类）。
    const KNOWN_ICONS = ['Show sidebar', 'New chat', 'Open conversation options'];
    hits.headerIcons = header.map(el => {
      if (el.innerText.trim()) return 'T';
      const label = (el.getAttribute('aria-label') || '').trim();
      return !label ? '-' : (KNOWN_ICONS.includes(label) ? label : 'other');
    }).join('|') || '-';
    return JSON.stringify({
      hits,
      host: location.hostname,
      inputFound: !!input,
      inputFocused: !!input && (active === input || input.contains(active)),
      messageCount: document.querySelectorAll(SEL.message).length,
      assistantCount: document.querySelectorAll(SEL.assistant).length,
      streaming: !!document.querySelector(SEL.streaming),
      overlayOpen: !!pick(CAND.overlay),
      loginButtonVisible: !!document.querySelector(SEL.loginButton),
    });
    """

    /// 网页里排出了对话内容没有：有没有显示着（有布局盒子、有高度）的一问一答。只返回 "shown" 或 "none"，不读正文。
    /// [data-turn-key] 是 2026-11 登录后的页面实测的（每个最外层的是一问一答，阅读位置也用它）；后两个是以前的结构，留作候选。
    /// 一问一答是虚拟化的（只排视口附近的），但对话打开时视口里总有。只看显示着的：换页面后旧内容可能藏着留在页面里。
    /// 认不出（选择器都失效）时一直是 "none"，等对话内容的遮挡照时限撤，不会一直盖着。
    static let conversationShown = """
    const shown = el => el.getClientRects().length > 0 && el.getBoundingClientRect().height > 0;
    const found = ['[data-turn-key]', '[data-testid^="conversation-turn-"]', '[data-message-author-role]']
      .some(s => Array.from(document.querySelectorAll(s)).some(shown));
    return found ? 'shown' : 'none';
    """

    /// 小窗里藏起 ChatGPT 页头自己的侧栏按钮和新建按钮。用户 1524：小窗里点侧栏会卡住，“小窗里面就不要有这两个按钮了”，
    /// 并破例同意为这两个按钮改网页（2026-11-08）。只加一条样式，不删除、不移动元素；
    /// 只在 ChatGPT 的窄排版（不到 768 CSS 像素，即小窗）生效，完整窗口照常。藏起来的新建按钮仍可被顶部“新建对话”点击。
    /// 可重复注入；关闭网页增强时用 __ccRemoveQuickHide 拿掉。
    static let quickHideUserScript = "(() => {\n" + selectors + """
      const id = 'cc-quick-hide';
      if (!document.getElementById(id)) {
        const style = document.createElement('style');
        style.id = id;
        style.textContent = '@media (max-width: 767.98px) { ' + CAND.sidebarToggle.concat(CAND.headerNewChat).join(', ')
          + ' { display: none !important; } }';
        (document.head || document.documentElement).appendChild(style);
      }
      window.__ccRemoveQuickHide = () => document.getElementById(id)?.remove();
    })();
    """

    /// 用户 2026-12-04：回答里代码块的字比正文小一档，看着费劲。给代码块里的代码定成和正文一样大（1rem），行高跟着放开。
    /// 只是一条普通的后代选择器样式，不用全页 :has()（见编辑框变高那里的说明）；行内代码、代码块的标题栏和按钮不动。
    static let codeFontUserScript = """
    (() => {
      const id = 'cc-code-font';
      // 只在 ChatGPT 主站加；登录页（auth.openai.com）等别的页面保留自己的排版。
      if (location.origin === 'https://chatgpt.com' && !document.getElementById(id)) {
        const style = document.createElement('style');
        style.id = id;
        style.textContent = 'main pre code, main pre .cm-content { font-size: 1rem !important; line-height: 1.5 !important; }';
        (document.head || document.documentElement).appendChild(style);
      }
      window.__ccRemoveCodeFont = () => document.getElementById(id)?.remove();
    })();
    """

    /// 按下官方“朗读”按钮（或菜单项）时告诉应用一声（#11）。朗读从加载到出声之间页面如果变成不可见，
    /// WebKit 会暂停还没出声的播放，网页随即取消朗读并提示 “Unable to read this response aloud”。
    /// 应用收到后在一小段时间里不把“窗口被别的窗口完全挡住”算作不可见（WebRuntime.keepVisibleWhileCovered）。
    /// 认不出按钮时什么都不发，朗读照常。只发类型，不读正文。
    static let readAloudStartUserScript = """
    (() => {
      if (window.__ccReadAloudStart) return;
      window.__ccReadAloudStart = true;
      const RE = /read aloud|朗读|朗讀|読み上げ/i;
      document.addEventListener('pointerdown', (e) => {
        const el = e.target instanceof Element ? e.target.closest('button, [role="menuitem"]') : null;
        if (!el) return;
        const hit = /voice-play/i.test(el.getAttribute('data-testid') || '')
          || RE.test(el.getAttribute('aria-label') || '')
          || (el.getAttribute('role') === 'menuitem' && RE.test((el.textContent || '').slice(0, 40)));
        if (hit) window.webkit.messageHandlers.cc.postMessage({ type: 'readAloudStart' });
      }, true);
    })();
    """

    /// 代码块和表格旁边的朗读按钮（用户 12-04）。官方朗读跳过代码块和表格；这里在鼠标移到回答里的代码块或表格上时，
    /// 在它右边的外面、上下居中显示一个按钮，点一下把这一块的文字交给应用，用系统语音读出来（BlockSpeaker），再点一下停。
    /// 这是应用里唯一把网页正文交给应用的脚本：只在用户点这个按钮或右键菜单“从这里朗读”时交，一块最多 20000 字；应用只放在内存里读完为止，
    /// 不写日志、不存盘、不发到网络。表格读成“表头：内容”一行一句，代码读 code 里的文字。
    /// 只加一个自己的按钮（挂在 html 下，不放进 ChatGPT 的结构里），不改网页内容；输入框和正在编辑的内容里不显示。
    /// 整条回答的朗读（用户 12-04：长朗读找不到读到哪、不能随意跳、表格和代码被跳过）：在回答的一段正文上点右键，
    /// 选“从这里朗读”（应用调 __ccReadFrom），从这里读到这条回答结束。脚本把回答按句子拆开（表格一行一段、代码块一段，都在原位置），
    /// 文字一次交给应用（最多 3000 段），应用一段一段读，读到哪段用 __ccReaderState 告诉页面：页面用 CSS 高亮（不改网页结构）
    /// 标出这一句并跟着滚动，顶部出一条控制条（上一句、暂停、下一句、语速、停止）。
    /// 官方朗读出声时也用这一条：只有语速和暂停 / 继续（见脚本里控制条那一段的说明）。
    /// 回答的范围：往上找 .markdown，找不到再找一轮对话的容器；用户自己的消息、输入框、侧栏不算。
    /// 朗读状态由应用用 __ccReaderState({mode,index,count,paused,rate,handedOver}) 告诉页面。可重复注入；关闭网页增强时用 __ccRemoveSpeakBlock 拿掉。
    static let speakBlockUserScript = """
    (() => {
      if (window.__ccRemoveSpeakBlock) return;
      const MAX = 20000, MAX_SEGMENTS = 3000;
      const TEXT = 'p, li, h1, h2, h3, h4, h5, h6';
      const ROOTS = ['.markdown', '[data-turn-key]', '[data-testid^="conversation-turn-"]', 'article'];
      // 回答里可以直接改的文本块也是可编辑的（contenteditable），所以不按“可编辑”排除，只排除输入框（在 form 里）和编辑框（textarea）。
      const SKIP = '.sr-only, [data-user-message-bubble], form, textarea, nav, aside';
      // 代码块：pre，或者不在 pre 里的代码编辑器。
      const CODE = '.cm-editor';
      const NAME = 'cc-reading';
      const post = (message) => {
        const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cc;
        if (bridge) bridge.postMessage(message);
        return !!bridge;
      };
      const btn = document.createElement('button');
      btn.id = 'cc-speak-block';
      btn.type = 'button';
      // 看得见的圆点外面留一圈透明的边，也算按钮（用户 12-14：按钮有时很难移上去）：能点的范围比看见的大，
      // 也把按钮和这一块之间的空隙盖住。阴影用 filter 画，跟着看得见的圆点，不跟着透明的边。
      const PAD = 8;
      btn.style.cssText = 'position:fixed;z-index:2147483000;display:none;box-sizing:border-box;width:46px;height:46px;border-radius:50%;'
        + 'border:' + PAD + 'px solid transparent;background-clip:padding-box;'
        + 'padding:0;margin:0;cursor:pointer;font:14px/30px system-ui,sans-serif;text-align:center;color:#fff;'
        + 'background-color:rgba(60,60,67,.82);filter:drop-shadow(0 1px 2px rgba(0,0,0,.3));';
      // 高亮的样式：优先用脚本自己建的样式表（不是页面里的元素，页面重画 head 时不会被带走）；不支持时退回 style 元素。
      // 正在读的句子淡淡地标出来，正在读的词标得深一些。
      const WORD = NAME + '-word';
      const RULE = '::highlight(' + NAME + '){background-color:rgba(255,204,0,.2);}'
        + '::highlight(' + WORD + '){background-color:rgba(255,204,0,.9);color:#111;text-shadow:0 0 .6px #111;}';
      let sheet = null, style = null;
      try {
        sheet = new CSSStyleSheet();
        sheet.replaceSync(RULE);
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      } catch (e) {
        sheet = null;
        style = document.createElement('style');
        style.id = 'cc-reader-style';
        style.textContent = RULE;
        (document.head || document.documentElement).appendChild(style);
      }
      const bar = document.createElement('div');
      bar.id = 'cc-reader-bar';
      // 控制条的样式全部直接写在元素上，不依赖样式表。
      bar.style.cssText = 'position:fixed;z-index:2147483000;top:58px;left:50%;transform:translateX(-50%);display:none;align-items:center;'
        + 'gap:2px;padding:4px 8px;border-radius:18px;background:rgba(60,60,67,.92);color:#fff;font:13px/1 system-ui,sans-serif;'
        + 'box-shadow:0 1px 6px rgba(0,0,0,.35);user-select:none;-webkit-user-select:none;transition:opacity .15s;';
      const BAR_BUTTON = 'all:unset;cursor:pointer;min-width:28px;height:26px;padding:0 4px;border-radius:13px;text-align:center;'
        + 'color:#fff;font:13px/26px system-ui,sans-serif;';
      const barButton = (parent, id, glyph, label, action) => {
        const b = document.createElement('button');
        b.type = 'button'; b.dataset.cc = id; b.textContent = glyph; b.setAttribute('aria-label', label);
        b.style.cssText = BAR_BUTTON;
        b.addEventListener('mouseenter', () => { b.style.background = 'rgba(255,255,255,.18)'; });
        b.addEventListener('mouseleave', () => { b.style.background = b.dataset.on ? 'rgba(255,255,255,.28)' : 'none'; });
        b.addEventListener('mousedown', (e) => e.preventDefault());
        b.addEventListener('click', (e) => { e.preventDefault(); e.stopPropagation(); action(); });
        parent.appendChild(b);
        return b;
      };
      // 这一条也管官方朗读（用户 12-07：应用自己的朗读和官方朗读用同一条，不要两个组件）。
      // 应用自己在读（mode 不是 null）：上一句、暂停、下一句、第几句、语速、停止。
      // 没在读、官方朗读在出声或被暂停着（html 的 data-cc-read-aloud，readAloudReleaseMediaKeyUserScript 设的）：
      // 只有语速，鼠标移上去向左多出暂停 / 继续（暂停着一直展开）；官方朗读不能跳句，停止用页面自己的按钮。
      // 语速两边都一样调：在这一条上滚滚轮一格 0.05 倍（往上滚加快，0.5 到 3 倍）；点倍数出一列常用倍数。
      // 两边的语速各记各的（一个是系统语音，一个是音频的播放速度）。
      // 官方朗读：鼠标移上去时还多出后退、前进 10 秒（用户 12-09）；只能在已经收到的那段声音里跳。
      const SEEK_SECONDS = 10;
      const seekIcon = (forward) => {
        const NS = 'http://www.w3.org/2000/svg';
        const make = (name, attrs) => { const el = document.createElementNS(NS, name); for (const k in attrs) el.setAttribute(k, attrs[k]); return el; };
        const svg = make('svg', { viewBox: '0 0 24 24', width: '18', height: '18', fill: 'none', stroke: 'currentColor',
          'stroke-width': '1.7', 'stroke-linecap': 'round', 'stroke-linejoin': 'round', 'aria-hidden': 'true' });
        svg.style.cssText = 'display:block;margin:auto;pointer-events:none;';
        const turn = make('g', forward ? { transform: 'translate(24,0) scale(-1,1)' } : {});
        turn.appendChild(make('path', { d: 'M9 5H12A8 8 0 1 1 4.5 10.2' }));
        turn.appendChild(make('path', { d: 'M12.2 1.9L9 5L12.2 8.1' }));
        svg.appendChild(turn);
        const text = make('text', { x: '12', y: '16', 'text-anchor': 'middle', 'font-size': '7.5', 'font-weight': '700',
          'font-family': 'system-ui,sans-serif', fill: 'currentColor', stroke: 'none' });
        text.textContent = String(SEEK_SECONDS);
        svg.appendChild(text);
        return svg;
      };
      const PRESETS = [0.75, 1, 1.25, 1.5, 1.75, 2, 2.5], RATE_MIN = 0.5, RATE_MAX = 3, RATE_STEP = 0.05;
      const rateText = (r) => String(Math.round(r * 100) / 100) + '\\u00D7';
      const spoken = { label: rateText(1), value: 1 }, aloud = { label: rateText(1), value: 1 };
      let appPaused = false, inside = false, listed = false, travel = 0;
      const aloudState = () => document.documentElement.getAttribute('data-cc-read-aloud');
      const official = () => !mode && aloudState() !== null;
      const prevBtn = barButton(bar, 'prev', '\\u00AB', 'Previous sentence', () => post(official() ? { type: 'readAloudSeek', seconds: -SEEK_SECONDS } : { type: 'readerPrev' }));
      const pauseBtn = barButton(bar, 'pause', '\\u275A\\u275A', 'Pause', () => post({ type: official() ? 'readAloudToggle' : 'readerPause' }));
      pauseBtn.style.cssText = BAR_BUTTON + 'min-width:0;padding:0;width:28px;overflow:hidden;white-space:nowrap;'
        + 'transition:width .18s cubic-bezier(.33,1,.68,1),opacity .18s;';
      const nextBtn = barButton(bar, 'next', '\\u00BB', 'Next sentence', () => post(official() ? { type: 'readAloudSeek', seconds: SEEK_SECONDS } : { type: 'readerNext' }));
      const where = document.createElement('span');
      where.style.cssText = 'padding:0 6px;opacity:.75;font-variant-numeric:tabular-nums;';
      bar.appendChild(where);
      // 倍数按钮和它下面的列表包在一起：鼠标从倍数移到列表上不算离开这一条。
      const rateWrap = document.createElement('span');
      rateWrap.style.cssText = 'position:relative;display:inline-flex;';
      bar.appendChild(rateWrap);
      // 名字里不能有 Read Aloud：readAloudStartUserScript 按那个名字认官方的朗读按钮。
      const rateBtn = barButton(rateWrap, 'rate', rateText(1), 'Playback speed', () => { listed = !listed; drawBar(); });
      rateBtn.style.cssText = BAR_BUTTON + 'min-width:40px;font-variant-numeric:tabular-nums;';
      const list = document.createElement('div');
      list.style.cssText = 'position:absolute;top:100%;left:50%;transform:translateX(-50%);padding:8px 4px 4px;display:none;';
      const listBox = document.createElement('div');
      listBox.style.cssText = 'display:flex;flex-direction:column;padding:4px;border-radius:12px;background:rgba(60,60,67,.96);'
        + 'box-shadow:0 2px 10px rgba(0,0,0,.4);';
      list.appendChild(listBox);
      rateWrap.appendChild(list);
      const setRate = (r) => {
        r = Math.round(Math.min(RATE_MAX, Math.max(RATE_MIN, r)) * 20) / 20;
        const which = official() ? aloud : spoken;
        if (r === which.value) return;
        which.value = r; which.label = rateText(r);   // 先自己显示，应用换好会再告诉一次
        post({ type: which === aloud ? 'readAloudRateSet' : 'readerRateSet', rate: r });
        drawBar();
      };
      const presets = PRESETS.map((r) => {
        const b = barButton(listBox, 'preset', rateText(r), rateText(r), () => { listed = false; setRate(r); drawBar(); });
        b.dataset.rate = String(r);
        b.style.cssText = BAR_BUTTON + 'min-width:52px;padding:0 8px;font-variant-numeric:tabular-nums;';
        return b;
      });
      const stopBtn = barButton(bar, 'stop', '\\u2715', 'Stop', () => post({ type: 'readerStop' }));
      const drawBar = () => {
        const state = mode ? null : aloudState();
        const shown = !!mode || state !== null, own = !!mode;
        if (!shown) { inside = false; listed = false; travel = 0; }
        const paused = own ? appPaused : state === 'paused';
        const open = own || inside || paused || listed;
        const which = own ? spoken : aloud;
        for (const el of [where, stopBtn]) el.style.display = own ? '' : 'none';
        for (const el of [prevBtn, nextBtn]) el.style.display = own || open ? '' : 'none';
        // 官方朗读的后退 / 前进用图标（用户 12-09：换成 icon）：带箭头的圆弧，中间是秒数。只在换状态时重画。
        const face = own ? 'own' : 'seek';
        if (prevBtn.dataset.face !== face) {
            prevBtn.dataset.face = nextBtn.dataset.face = face;
            prevBtn.textContent = own ? '\\u00AB' : '';
            nextBtn.textContent = own ? '\\u00BB' : '';
            if (!own) { prevBtn.appendChild(seekIcon(false)); nextBtn.appendChild(seekIcon(true)); }
        }
        prevBtn.setAttribute('aria-label', own ? 'Previous sentence' : 'Back ' + SEEK_SECONDS + ' seconds');
        nextBtn.setAttribute('aria-label', own ? 'Next sentence' : 'Forward ' + SEEK_SECONDS + ' seconds');
        pauseBtn.textContent = paused ? '\\u25B6' : '\\u275A\\u275A';
        pauseBtn.setAttribute('aria-label', paused ? 'Continue' : 'Pause');
        pauseBtn.style.width = open ? '28px' : '0';
        pauseBtn.style.opacity = open ? '1' : '0';
        pauseBtn.style.pointerEvents = open ? 'auto' : 'none';
        rateBtn.textContent = which.label;
        list.style.display = listed ? 'block' : 'none';
        for (const b of presets) {
          const on = Number(b.dataset.rate) === which.value;
          if (on) b.dataset.on = '1'; else delete b.dataset.on;
          b.style.background = on ? 'rgba(255,255,255,.28)' : 'none';
        }
        // 应用自己在读：居中。官方朗读：右边固定、向左展开，倍数不挪地方，鼠标不会落到刚出来的暂停按钮上。
        bar.style.left = own ? '50%' : 'auto';
        bar.style.right = own ? 'auto' : 'calc(50% - 32px)';
        bar.style.transform = own ? 'translateX(-50%)' : 'none';
        // 平时略淡一些（用户 12-08：0.55 太淡，加回一些）；鼠标移上去或开着倍数列表时完全不透明。
        bar.style.opacity = inside || listed ? '1' : '0.8';
        bar.style.background = inside || listed ? 'rgb(60,60,67)' : 'rgba(60,60,67,.92)';
        bar.style.display = shown ? 'flex' : 'none';
      };
      bar.addEventListener('mouseenter', () => { inside = true; drawBar(); });
      bar.addEventListener('mouseleave', () => { inside = false; listed = false; travel = 0; drawBar(); });
      // 滚轮：攒够 24 像素算一格（触控板一次滚动会来很多小的）；按行算的滚轮一行一格。往上滚加快。
      bar.addEventListener('wheel', (e) => {
        e.preventDefault(); e.stopPropagation();
        travel += e.deltaMode === 1 ? e.deltaY * 24 : e.deltaY;
        const steps = Math.trunc(travel / 24);
        if (!steps) return;
        travel -= steps * 24;
        setRate((official() ? aloud : spoken).value - steps * RATE_STEP);
      }, { passive: false });
      const aloudObserver = new MutationObserver(() => drawBar());
      aloudObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['data-cc-read-aloud'] });

      // mode：应用正在读什么。'block' 是单独一块代码或表格，'reader' 是整条回答，null 是没在读。
      let block = null, kind = null, mode = null, hideTimer = 0, lastWheel = 0;
      // 整条回答拆出来的各段：{ el, range, text }，下标和交给应用的 segments 一一对应。
      let segments = [];
      const draw = () => {
        const stop = mode === 'block';
        btn.textContent = stop ? '\\u25A0' : '\\u25B6';
        btn.setAttribute('aria-label', stop ? 'Stop speaking' : (kind === 'text' ? 'Read from here' : 'Speak this block'));
      };
      const usable = (el) => !!el.closest('main') && !el.closest('form, textarea');
      const isCode = (el) => el.tagName === 'PRE' || el.matches(CODE);
      const rootOf = (el) => {
        for (const sel of ROOTS) { const root = el.closest(sel); if (root) return [root, sel]; }
        return [null, ''];
      };
      const find = (target) => {
        if (!(target instanceof Element)) return [null, null];
        const el = target.closest('pre, table') || target.closest(CODE);
        if (el) return usable(el) ? [el, 'block'] : [null, null];
        const text = target.closest(TEXT);
        if (text && usable(text) && !text.closest(SKIP) && rootOf(text)[0]) return [text, 'text'];
        return [null, null];
      };
      // 鼠标移上去：代码块、表格、回答里的每一段正文都出按钮，都在这一块右边的外面、同一列（用户 12-08：
      // 正文也要，但不要放在文字左边；12-07 嫌碍事的是贴在文字左边的那种）。正文的按钮：从这一段读到回答结束。
      const hoverFind = (target) => find(target);
      let columnCache = null;
      const columnRight = (el) => {
        const root = rootOf(el)[0];
        if (!root) return null;
        if (columnCache && columnCache.root === root && columnCache.ref.isConnected && Date.now() - columnCache.at < 1000) {
          return columnCache.ref.getBoundingClientRect().right;
        }
        for (const ref of root.querySelectorAll('p, h1, h2, h3, h4, h5, h6')) {
          if (ref.closest(SKIP) || ref.closest('table, pre, li, blockquote') || ref.closest(CODE) || !ref.getClientRects().length) continue;
          columnCache = { root, ref, at: Date.now() };
          return ref.getBoundingClientRect().right;
        }
        return null;
      };
      const place = () => {
        const pinned = mode === 'block';
        if (!block || !block.isConnected) {
          if (!pinned) { btn.style.display = 'none'; return; }
          btn.style.left = (innerWidth - 46 - PAD) + 'px'; btn.style.top = (innerHeight - 150 - PAD) + 'px';
          btn.style.display = 'block';
          return;
        }
        const r = block.getBoundingClientRect();
        const visible = r.bottom > 0 && r.top < innerHeight && r.width > 0;
        if (!visible && !pinned) { btn.style.display = 'none'; return; }
        // 这一块比窗口宽（横向滚动）或下沿在窗口外：贴着看得见的那部分的右边、输入框上面。
        // 读单独一块时这一块滚出窗口：停在右下角，还能点停止。
        const size = 24;
        btn.style.width = btn.style.height = (size + PAD * 2) + 'px';
        btn.style.lineHeight = size + 'px';
        btn.style.fontSize = '11px';
        // 所有按钮在同一列：正文那一栏的右边外面。那一栏的右边看这条回答里第一段正文（不在表格、代码里的）；
        // 找不到正文时用这一块自己的右边（比窗口宽、横向滚动时取看得见的那部分）。
        let right = Math.min(r.right, innerWidth - 8);
        const column = columnRight(block);
        if (column !== null) right = Math.min(column, innerWidth - 8);
        else for (let p = block.parentElement, n = 0; p && n < 4; p = p.parentElement, n++) {
          if (getComputedStyle(p).overflowX !== 'visible') right = Math.min(right, p.getBoundingClientRect().right);
        }
        // 用户 12-07：按钮在这一块右边的外面，竖直方向对着这一块看得见的那一段居中（表格很长时跟着留在窗口里）。
        const lo = Math.max(r.top, 70), hi = Math.min(r.bottom, innerHeight - 150);
        let left = Math.max(2, Math.min(right + 6, innerWidth - size - 4));
        let top = Math.max(4, Math.min((lo + hi) / 2 - size / 2, innerHeight - 150));
        if (!visible) { left = innerWidth - 46; top = innerHeight - 150; }
        btn.style.left = (left - PAD) + 'px'; btn.style.top = (top - PAD) + 'px';
        btn.style.display = 'block';
      };
      const cellsOf = (row) => Array.from(row.cells).map(c => (c.innerText || '').replace(/\\s+/g, ' ').trim());
      const rowText = (row, head) => cellsOf(row).map((v, i) => v ? (head && head[i] ? head[i] + ': ' : '') + v : '')
        .filter(Boolean).join(', ');
      const headOf = (table) => {
        const rows = Array.from(table.rows);
        return rows.length > 1 && rows[0].querySelector('th') ? rows[0] : null;
      };
      const codeOf = (pre) => pre.querySelector('code, .cm-content') || pre;
      const textOf = (el) => {
        if (el.tagName === 'TABLE') {
          const head = headOf(el);
          const names = head ? cellsOf(head) : null;
          return Array.from(el.rows).filter(row => row !== head).map(row => rowText(row, names)).filter(Boolean).join('.\\n');
        }
        return (codeOf(el).innerText || '');
      };
      const contents = (el) => { const range = document.createRange(); range.selectNodeContents(el); return range; };
      // 把一个范围里的文字按句子拆开，每句配上它在页面里的范围（高亮用）。不改页面。
      const sentences = (el, range) => {
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        const nodes = [];
        for (let n = walker.nextNode(); n; n = walker.nextNode()) {
          if (!range.intersectsNode(n)) continue;
          const parent = n.parentElement;
          if (parent && parent.closest('button, .sr-only, annotation, style, script')) continue;
          nodes.push(n);
        }
        const full = nodes.map(n => n.data).join('');
        if (!/[\\p{L}\\p{N}]/u.test(full)) return [];
        const point = (offset) => {
          let seen = 0;
          for (const n of nodes) {
            if (offset <= seen + n.data.length) return [n, offset - seen];
            seen += n.data.length;
          }
          const last = nodes[nodes.length - 1];
          return [last, last.data.length];
        };
        const pieces = typeof Intl !== 'undefined' && Intl.Segmenter
          ? Array.from(new Intl.Segmenter(undefined, { granularity: 'sentence' }).segment(full), s => [s.index, s.segment])
          : [[0, full]];
        const out = [];
        for (const [start, piece] of pieces) {
          // 交给应用的文字把连续的空白并成一个空格；map 记下它的每个字符在页面文字里的位置，语音读到哪个词时好标出来。
          const lead = piece.length - piece.trimStart().length, end = piece.trimEnd().length;
          let text = '', gap = false;
          const map = [];
          for (let k = lead; k < end; k++) {
            const ch = piece[k];
            if (/\\s/.test(ch)) { gap = true; continue; }
            if (gap && text) { text += ' '; map.push(start + k - 1); }
            gap = false;
            text += ch; map.push(start + k);
          }
          if (!/[\\p{L}\\p{N}]/u.test(text)) continue;
          const r = document.createRange();
          const [a, ao] = point(start + lead), [b, bo] = point(start + end);
          r.setStart(a, ao); r.setEnd(b, bo);
          const word = (location, length) => {
            if (!(location >= 0 && length > 0 && location < map.length)) return null;
            const w = document.createRange();
            const [c, co] = point(map[location]), [d, dn] = point(map[Math.min(location + length, map.length) - 1] + 1);
            w.setStart(c, co); w.setEnd(d, dn);
            return w;
          };
          out.push({ el, range: r, word, text: text.slice(0, 4000) });
        }
        return out;
      };
      // root 是整条回答，或者单独一块代码、一张表格（点它旁边的按钮：只读这一块，一样有高亮和控制条）。
      const collect = (root) => {
        const out = [];
        const all = Array.from(root.querySelectorAll(TEXT + ', pre, tr, ' + CODE));
        if (isCode(root)) all.unshift(root);
        for (const el of all) {
          if (out.length >= MAX_SEGMENTS) break;
          const tag = el.tagName;
          if (tag !== 'PRE' && el.closest('pre')) continue;
          if (tag !== 'TR' && el.closest('table')) continue;
          if (!isCode(el) && el.closest(CODE)) continue;
          if (el.closest(SKIP) || !el.getClientRects().length) continue;
          if (isCode(el)) {
            const text = (codeOf(el).innerText || '').trim().slice(0, MAX);
            if (text) out.push({ el, range: contents(codeOf(el)), text });
          } else if (tag === 'TR') {
            const table = el.closest('table'), head = table && headOf(table);
            if (el === head) continue;
            const text = rowText(el, head ? cellsOf(head) : null);
            if (text) out.push({ el, range: contents(el), text: text.slice(0, 4000) });
          } else {
            const range = contents(el);
            if (tag === 'LI') {
              // 列表项里再套着段落、子列表、代码、表格：那些各自成段，这里只读它们前面的那几个字。
              const inner = el.querySelector(':scope > p, :scope > ul, :scope > ol, :scope > pre, :scope > table, :scope > div');
              if (inner) range.setEndBefore(inner);
            }
            out.push(...sentences(el, range));
          }
        }
        return out.slice(0, MAX_SEGMENTS);
      };
      const marks = typeof Highlight !== 'undefined' && CSS.highlights ? new Highlight() : null;
      const wordMarks = marks ? new Highlight() : null;
      const unmark = () => { if (marks) { marks.clear(); wordMarks.clear(); CSS.highlights.delete(NAME); CSS.highlights.delete(WORD); } };
      let markedAt = -1, fresh = false, following = false;
      const indexOf = (el) => segments.findIndex(s => s.el.isConnected && (s.el === el || el.contains(s.el)));
      const highlight = (i) => {
        if (!marks) return;
        const range = segments[i] && segments[i].range;
        // 一直用同一个高亮对象，换句子时清空再放新的：直接换一个新对象的话 WebKit 不重画，
        // 读过的句子会一直黄着（用户 12-06 的截图；单独的网页视图里复现过）。
        if (i !== markedAt) wordMarks.clear();
        markedAt = i;
        marks.clear();
        if (!range || !range.startContainer.isConnected) return;
        marks.add(range);
        if (CSS.highlights.get(NAME) !== marks) CSS.highlights.set(NAME, marks);
        // 跟着读到的地方滚动；用户刚自己滚过（4 秒内）就不抢。用户自己点了开始或跳到某一段后的第一句除外：
        // 点回答底下的朗读按钮之前多半刚滚到底，第一句在窗口上面看不见，结果一直不滚过去（用户 12-14）。
        const asked = fresh;
        fresh = false;
        if (!asked && Date.now() - lastWheel < 4000) return;
        const r = range.getBoundingClientRect();
        if (!r.height || (r.top >= 70 && r.bottom <= innerHeight - 140)) return;
        const anchor = range.startContainer.nodeType === 1 ? range.startContainer : range.startContainer.parentElement;
        if (anchor) anchor.scrollIntoView({ block: r.height > innerHeight * 0.6 ? 'start' : 'center', behavior: 'smooth' });
      };
      const state = (s) => {
        mode = s && (s.mode === 'block' || s.mode === 'reader') ? s.mode : null;
        following = !mode && !!(s && s.handedOver);
        if (mode === 'reader' || following) highlight(s.index);
        else unmark();
        // 交给系统控制器时（handedOver）页面不出控制条，只标读到哪一句（用户 12-15）。各段留着：系统控制器没出现、应用退回自己读时还要按它们高亮
        // （审查 2026-12-14：原来这里一并清空，退回以后没有高亮）。读完或停下时应用发来的 handedOver 是 false，那时才清。
        if (mode !== 'reader' && !(s && s.handedOver)) { segments = []; fresh = false; }
        if (s && s.rate) { spoken.label = String(s.rate).slice(0, 8); spoken.value = parseFloat(s.rate) || spoken.value; }
        appPaused = !!(s && s.paused);
        where.textContent = mode && s.count > 1 ? (s.index + 1) + '/' + s.count : '';
        drawBar();
        starting = 0;
        if (!answer || !answer.first.isConnected) answer = lastAnswer();
        draw(); place(); placeAnswer();
      };
      // 应用告诉页面语音读到这一段的哪个词（位置按交给应用的文字算）。表格行、代码块没有逐词的位置，只标整段。
      const wordAt = (i, location, length) => {
        if (!marks || (mode !== 'reader' && !following) || i !== markedAt) return;
        const seg = segments[i], range = seg && seg.word && seg.range.startContainer.isConnected ? seg.word(location, length) : null;
        wordMarks.clear();
        if (!range) return;
        wordMarks.add(range);
        if (CSS.highlights.get(WORD) !== wordMarks) CSS.highlights.set(WORD, wordMarks);
      };
      // 整条回答的朗读按钮（用户 12-08：官方的朗读入口不见了，先用应用自己的朗读顶上）。鼠标在一条回答上时，
      // 按钮出现在这条回答底下那排按钮（复制、分享……）的右边；点一下从头读这条回答，读的时候变成停止。
      // 那排按钮按“复制”的 data-testid 找。只加自己的按钮，不放进那一排里。
      const TURN = '[data-turn-key], [data-testid^="conversation-turn-"], article';
      const CONTROLS = '.turn-action-controls';
      const ansBtn = document.createElement('button');
      ansBtn.id = 'cc-read-answer';
      ansBtn.type = 'button';
      ansBtn.style.cssText = btn.style.cssText + 'border:none;width:24px;height:24px;border-radius:12px;font:11px/24px system-ui,sans-serif;';
      let answer = null, answerTimer = 0, starting = 0;
      // 真实页面上一个 [data-turn-key] 里是一问一答（2026-11 实测），回答没有自己的容器可认；
      // 回答从隐藏的小标题 h4[data-conversation-role="assistant"] 后面开始。鼠标在这一段里才出按钮，从它后面第一段读起。
      // 返回 { turn, first, head }：first 是回答的第一段。认不出小标题时：这一轮里用户消息以外的都算回答。
      let answerCache = null;
      const answerIn = (turn) => {
        if (answerCache && answerCache.turn === turn && answerCache.first.isConnected && Date.now() - answerCache.at < 1000) return answerCache;
        const head = turn.querySelector('h4[data-conversation-role="assistant"]');
        let first = null;
        for (const el of turn.querySelectorAll(TEXT + ', pre, table')) {
          if (el.closest(SKIP) || !el.getClientRects().length) continue;
          if (head && !(head.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
          first = el; break;
        }
        if (first) answerCache = { turn, first, head, at: Date.now() };
        return first ? answerCache : null;
      };
      const answerOf = (target) => {
        if (!(target instanceof Element) || target.closest('[data-user-message-bubble]')) return null;
        let turn = target.closest(TURN) || target.closest('.markdown');
        if (!turn || !usable(turn)) return null;
        for (let up = turn.parentElement && turn.parentElement.closest(TURN); up; up = up.parentElement && up.parentElement.closest(TURN)) turn = up;
        const head = turn.querySelector('h4[data-conversation-role="assistant"]');
        if (head && !(head.compareDocumentPosition(target) & Node.DOCUMENT_POSITION_FOLLOWING)) return null;
        return answerIn(turn);
      };
      // 鼠标不在任何回答上时，按钮留在最后一条回答那里（用户 12-08：读完按钮不见了，没法再读一次；官方那排按钮
      // 在最后一条回答下面也是一直在的）。只认有“回答”小标题的那一轮。
      const lastAnswer = () => {
        const heads = document.querySelectorAll('main h4[data-conversation-role="assistant"]');
        for (let i = heads.length - 1; i >= 0 && i >= heads.length - 3; i--) {
          let turn = heads[i].closest(TURN);
          if (!turn || !heads[i].getClientRects) continue;
          for (let up = turn.parentElement && turn.parentElement.closest(TURN); up; up = up.parentElement && up.parentElement.closest(TURN)) turn = up;
          if (!turn.getClientRects().length) continue;
          const found = answerIn(turn);
          if (found) return found;
        }
        // 没有认出“回答”小标题（刚生成的回答可能还没有，没有验证过）：按最后一排回答的按钮找，它所在的那一轮（没有就是它的上一层）算回答。
        const rows = document.querySelectorAll('main ' + CONTROLS);
        for (let i = rows.length - 1; i >= 0 && i >= rows.length - 3; i--) {
          if (!rows[i].getClientRects().length || rows[i].querySelectorAll('button').length < 3) continue;
          const found = answerIn(rows[i].closest(TURN) || rows[i].parentElement);
          if (found) return found;
        }
        return null;
      };
      const placeAnswer = () => {
        // 点了以后语音要过一会儿才开始、应用才回话：这段时间按钮先显示成停止，不让人觉得没点上。
        const reading = mode === 'reader' || following || Date.now() - starting < 1500;
        ansBtn.textContent = reading ? '\\u25A0' : '\\u25B6';
        ansBtn.setAttribute('aria-label', reading ? 'Stop reading' : 'Read this answer');
        if (!answer || !answer.turn.isConnected || !answer.first.isConnected || mode === 'block') { ansBtn.style.display = 'none'; return; }
        const { turn, first, head } = answer;
        const r = turn.getBoundingClientRect();
        // 这条回答自己的那排按钮（复制、分享……）：先按“复制”的 data-testid 找（小标题后面最后一个）；
        // 找不到（2026-12-08 真实页面上就没找到）就按样子找：回答里不在正文、代码、表格里的小按钮，最靠下的那一行、至少两个。
        const after = (el) => !head || (head.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING);
        let rects = [];
        let copy = null;
        // 先按那一排自己的类名找（2026-12-09 在浏览器里的真实页面上看到的：复制、朗读、分享……都在 .turn-action-controls 里，
        // 它在这一轮的最下面；用户消息也有一排，在“回答”小标题前面）。这一轮里没有时，认紧跟在这一轮下面的那一排。
        let controls = null;
        for (const c of turn.querySelectorAll(CONTROLS)) if (c.getClientRects().length && after(c)) controls = c;
        if (!controls) {
          for (const c of (turn.closest('main') || document).querySelectorAll(CONTROLS)) {
            if (turn.contains(c) || !(turn.compareDocumentPosition(c) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
            const cr = c.getBoundingClientRect();
            if (cr.height && cr.top >= r.bottom - 8 && cr.top <= r.bottom + 56) controls = c;
            break;
          }
        }
        if (controls) {
          for (const b of controls.querySelectorAll('button')) {
            const br = b.getBoundingClientRect();
            if (br.width && br.width <= 64 && br.height <= 44) rects.push(br);
          }
        }
        if (rects.length) {
        } else for (const c of turn.querySelectorAll('[data-testid="copy-turn-action-button"]')) if (c.getClientRects().length && after(c)) copy = c;
        if (rects.length) {
        } else if (copy) {
          let row = copy.parentElement;
          for (let n = 0; n < 3 && row.parentElement && row.querySelectorAll('button').length < 2; n++) row = row.parentElement;
          const c = copy.getBoundingClientRect();
          rects = [c];
          for (const b of row.querySelectorAll('button')) {
            const br = b.getBoundingClientRect();
            if (br.width && Math.abs(br.top - c.top) < 12) rects.push(br);
          }
        } else {
          const small = [];
          // 那一排不一定在这一轮的元素里面（用户 12-09 的截图：按钮压在“复制”上，说明没找到那一排、落到了兜底的位置）：
          // 这一轮里的按钮之外，紧挨在这一轮下沿底下（56 像素以内）、横向在这一轮范围里的小按钮也算。
          const seen = new Set();
          const take = (b, inside) => {
            if (seen.has(b) || b === btn || b === ansBtn || bar.contains(b)) return;
            seen.add(b);
            if (b.closest(TEXT + ', pre, table') || b.closest(CODE) || b.closest(SKIP) || b.closest('form')) return;
            const br = b.getBoundingClientRect();
            if (!br.width || br.width > 64 || br.height > 44) return;
            if (!inside && (br.top < r.bottom - 8 || br.top > r.bottom + 56 || br.left < r.left - 8 || br.right > r.right + 8)) return;
            small.push(br);
          };
          for (const b of turn.querySelectorAll('button')) if (after(b)) take(b, true);
          const main = turn.closest('main');
          if (main) for (const b of main.querySelectorAll('button')) if (!turn.contains(b)) take(b, false);
          if (small.length) {
            const lowest = Math.max(...small.map(x => x.top));
            const row = small.filter(x => Math.abs(x.top - lowest) < 8);
            // 那一排在这一轮的最下面；回答里嵌的图、卡片里也有小按钮，不在最下面的不算（用户 12-08：按钮跑到卡片里去了）。
            if (row.length >= 2 && lowest > r.bottom - 120) rects = row;
          }
        }
        // 找不到那排按钮：不显示（原来放在这一轮下面、和正文左边对齐，结果压在 ChatGPT 自己的按钮上，用户 12-09）。
        if (!rects.length) { ansBtn.style.display = 'none'; return; }
        let left = 0, top = 0;
        {
          // 放在这一排的最右边、同一行（不插进 ChatGPT 自己的那一排里，只是挨着它）。
          left = Math.min(Math.max(...rects.map(x => x.right)) + 6, innerWidth - 30);
          top = rects[0].top + (rects[0].height - 24) / 2;
        }
        // 那排按钮不在窗口里（回答很长）：不显示。原来停在窗口里靠下的地方，结果盖在正文、卡片上面
        // （用户 12-08：按钮跑到外面来了）；这时每一段旁边有鼠标移上去的按钮，朗读中控制条上有停止。
        if (top > innerHeight - 30 || top < 50) { ansBtn.style.display = 'none'; return; }
        ansBtn.style.left = left + 'px'; ansBtn.style.top = top + 'px';
        ansBtn.style.display = 'block';
      };
      ansBtn.addEventListener('mousedown', (e) => e.preventDefault());
      ansBtn.addEventListener('click', (e) => {
        e.preventDefault(); e.stopPropagation();
        if (mode === 'reader' || following || Date.now() - starting < 1500) { starting = 0; post({ type: 'readerStop' }); placeAnswer(); return; }
        if (answer && answer.first.isConnected && mode !== 'block' && start(answer.first, 'text')) { starting = Date.now(); placeAnswer(); }
      });
      let pointerX = -1, pointerY = -1, scrollFrame = 0;
      // 鼠标正朝按钮移过去：路上经过别的段落、表格时按钮先不换过去，不然按钮一边被追一边跳走（用户 12-14：
      // 按钮有时很难移上去）。方向按最近 4 像素以上的一段位移算，和“指向按钮中心”的夹角在 53 度以内算朝着它；
      // 鼠标停下来 250 毫秒，按钮才换到鼠标底下的那一块。
      let aim = { x: -1, y: -1, on: false }, aimTimer = 0;
      const aiming = (x, y) => {
        if (aim.x < 0 || mode === 'block' || !block || btn.style.display === 'none') { aim = { x, y, on: false }; return false; }
        const vx = x - aim.x, vy = y - aim.y, v = Math.hypot(vx, vy);
        if (v < 4) return aim.on;
        const b = btn.getBoundingClientRect();
        const tx = b.left + b.width / 2 - aim.x, ty = b.top + b.height / 2 - aim.y, t = Math.hypot(tx, ty);
        aim = { x, y, on: t > 0 && (vx * tx + vy * ty) / (v * t) >= 0.6 };
        return aim.on;
      };
      const onMove = (e) => {
        const real = e.isTrusted !== false || e.clientX || e.clientY;
        if (real) { pointerX = e.clientX; pointerY = e.clientY; }
        const toward = real ? aiming(e.clientX, e.clientY) : false;
        clearTimeout(aimTimer);
        if (e.target === ansBtn) { clearTimeout(answerTimer); return; }
        const over = answerOf(e.target);
        clearTimeout(answerTimer);
        if (over) { answer = over; placeAnswer(); }
        else answerTimer = setTimeout(() => { answer = lastAnswer(); placeAnswer(); }, 600);
        if (e.target === btn) { clearTimeout(hideTimer); return; }
        const [el, k] = hoverFind(e.target);
        clearTimeout(hideTimer);
        if (el) {
          if (mode !== 'block') {
            if (toward && el !== block && block && block.isConnected) {
              aimTimer = setTimeout(() => { aim.on = false; if (mode !== 'block') { block = el; kind = k; draw(); place(); } }, 250);
              return;
            }
            block = el; kind = k; draw();
          }
          place(); return;
        }
        if (mode !== 'block') hideTimer = setTimeout(() => { block = null; place(); }, 400);
      };
      const onClick = (e) => {
        e.preventDefault(); e.stopPropagation();
        if (mode === 'block') { post({ type: 'speakBlockStop' }); return; }
        if (!block || !block.isConnected) return;
        start(block, kind);
      };
      // 从这一块开始读。返回有没有交给应用。
      const start = (block, kind) => {
        if (mode === 'reader') {
          // 正在读这条回答：点哪一段旁边的按钮就跳到那一段。
          const i = indexOf(block);
          if (i >= 0) { fresh = true; return post({ type: 'readerJump', index: i }); }
        }
        // 代码块、表格：只读这一块（表格一行一段），读完就停。正文：从这一段起读完这条回答。
        const [root, sel] = kind === 'block' ? [block, 'block'] : rootOf(block);
        if (!root) return false;
        let found = [];
        try { found = collect(root); } catch (error) { post({ type: 'readerError' }); return false; }
        if (!found.length) { post({ type: 'readerEmpty' }); return false; }
        segments = found;
        const i = kind === 'block' ? 0 : Math.max(indexOf(block), 0);
        if (!post({ type: 'readerStart', segments: found.map(s => s.text), index: i, root: sel })) { segments = []; return false; }
        fresh = true;
        return true;
      };
      // 右键菜单“从这里朗读”：应用把点的位置（视口坐标）交过来。正文：从这一段读到回答结束；代码块、表格：只读这一块。
      const readFrom = (x, y) => {
        const [el, k] = find(document.elementFromPoint(x, y));
        return !!el && mode !== 'block' && start(el, k);
      };
      // 滚动时鼠标没有动，但鼠标底下换了内容：按鼠标现在的位置重新找一遍，按钮跟着换（用户 12-06：按钮不跟手）。
      const onScroll = () => {
        if (scrollFrame) return;
        scrollFrame = setTimeout(() => {
          scrollFrame = 0;
          if (mode !== 'block' && pointerX >= 0) {
            const under = document.elementFromPoint(pointerX, pointerY);
            if (under !== btn) {
              const [el, k] = hoverFind(under);
              clearTimeout(hideTimer); clearTimeout(aimTimer);
              if (el) { block = el; kind = k; draw(); } else block = null;
            }
          }
          if (!answer || !answer.first.isConnected) answer = lastAnswer();
          place(); placeAnswer();
        }, 30);
      };
      const onWheel = (e) => { if (!bar.contains(e.target)) lastWheel = Date.now(); };
      draw();
      btn.addEventListener('click', onClick);
      btn.addEventListener('mousedown', (e) => e.preventDefault());
      document.addEventListener('mousemove', onMove, true);
      document.addEventListener('scroll', onScroll, true);
      document.addEventListener('wheel', onWheel, { capture: true, passive: true });
      window.addEventListener('resize', onScroll);
      document.documentElement.appendChild(btn);
      document.documentElement.appendChild(ansBtn);
      // 页面刚打开、新回答出来时鼠标可能一直没动：隔一会儿看一眼最后一条回答。
      const answerPoll = setInterval(() => { if (!answer || !answer.first.isConnected) { answer = lastAnswer(); placeAnswer(); } }, 1500);
      document.documentElement.appendChild(bar);
      window.__ccReaderState = state;
      window.__ccReaderWord = wordAt;
      window.__ccReadFrom = readFrom;
      // 应用把官方朗读现在的速度告诉这一条（'1.5×', 1.5）。
      window.__ccReadAloudSpeed = (shown, r) => {
        aloud.label = String(shown).slice(0, 8);
        if (r >= RATE_MIN && r <= RATE_MAX) aloud.value = r;
        drawBar();
      };
      drawBar();
      window.__ccSpeakBlockState = (on) => state({ mode: on ? 'block' : null, index: 0, count: 1 });
      window.__ccRemoveSpeakBlock = () => {
        document.removeEventListener('mousemove', onMove, true);
        document.removeEventListener('scroll', onScroll, true);
        document.removeEventListener('wheel', onWheel, { capture: true });
        window.removeEventListener('resize', onScroll);
        clearTimeout(hideTimer); clearTimeout(aimTimer);
        unmark();
        clearTimeout(answerTimer); clearInterval(answerPoll);
        btn.remove(); bar.remove(); ansBtn.remove();
        if (style) style.remove();
        if (sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter(x => x !== sheet);
        delete window.__ccReaderState;
        delete window.__ccReaderWord;
        delete window.__ccReadFrom;
        delete window.__ccReadAloudSpeed;
        aloudObserver.disconnect();
        clearTimeout(scrollFrame);
        delete window.__ccSpeakBlockState;
        delete window.__ccRemoveSpeakBlock;
      };
    })();
    """

    /// 折叠整条回答（用户 12-21：回答太长，想把一条整个收起来）。鼠标在一条回答上时，回答右边的外面、朗读按钮那一列再往右一格，
    /// 出一个小按钮（跟着停在这条回答看得见的那一段的顶上）；点一下这条回答只留开头三行左右、底下淡出，再点一下展开。
    /// 回答的范围和朗读脚本一样认：最外层的 [data-turn-key] 是一问一答，回答是隐藏的小标题 h4[data-conversation-role="assistant"]
    /// 后面的 .markdown（2026-11 登录后的页面实测）；没有 data-turn-key 的一轮不出按钮。
    /// 折叠只加样式，不改网页结构、不往 ChatGPT 的元素上写东西：一条按那一轮的 data-turn-key 写的规则放在脚本自己的样式表里，
    /// 所以这一轮滚出去被页面拿掉、滚回来重新挂上时还是折叠的。折叠的记录只在这一页的内存里，重新加载就没了。
    /// 正在生成的那条（页面上有停止按钮时的最后一轮）不出按钮。只看元素和位置，不读正文，不往应用发消息。
    /// 可重复注入；关闭网页增强时用 __ccRemoveCollapse 拿掉（开着时重新套用不重装，免得折叠的都展开）。
    static let collapseAnswerUserScript = """
    (() => {
      if (window.__ccRemoveCollapse) return;
      const TURN = '[data-turn-key]';
      const HEAD = 'h4[data-conversation-role="assistant"]';
      const BUSY = '[data-testid="stop-button"], .result-streaming, button[aria-label="Stop streaming"], button[aria-label="Stop generating"]';
      const SIZE = 24, TOP = 70;
      const collapsed = new Set();
      // 规则放在脚本自己建的样式表里（不是页面里的元素，页面重画 head 时不会被带走）；不支持时退回 style 元素。
      let sheet = null, style = null;
      try {
        sheet = new CSSStyleSheet();
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      } catch (e) {
        sheet = null;
        style = document.createElement('style');
        style.id = 'cc-collapse-style';
        (document.head || document.documentElement).appendChild(style);
      }
      const rules = () => {
        const text = [...collapsed].map(key => {
          const k = '[data-turn-key="' + CSS.escape(key) + '"]';
          return k + ' .markdown:not([data-user-message-bubble] .markdown){max-height:5.4em !important;overflow:hidden !important;'
            + '-webkit-mask-image:linear-gradient(to bottom,#000 35%,transparent);mask-image:linear-gradient(to bottom,#000 35%,transparent);}';
        }).join('\\n');
        if (sheet) sheet.replaceSync(text); else style.textContent = text;
      };
      const btn = document.createElement('button');
      btn.id = 'cc-collapse-answer';
      btn.type = 'button';
      btn.style.cssText = 'position:fixed;z-index:2147483000;display:none;width:' + SIZE + 'px;height:' + SIZE + 'px;border-radius:12px;'
        + 'border:none;padding:0;margin:0;cursor:pointer;color:#fff;background:rgba(60,60,67,.82);box-shadow:0 1px 4px rgba(0,0,0,.3);';
      const NS = 'http://www.w3.org/2000/svg';
      const svg = document.createElementNS(NS, 'svg');
      svg.setAttribute('viewBox', '0 0 24 24'); svg.setAttribute('width', '16'); svg.setAttribute('height', '16');
      svg.setAttribute('fill', 'none'); svg.setAttribute('stroke', 'currentColor'); svg.setAttribute('stroke-width', '2.2');
      svg.setAttribute('stroke-linecap', 'round'); svg.setAttribute('stroke-linejoin', 'round'); svg.setAttribute('aria-hidden', 'true');
      svg.style.cssText = 'display:block;margin:auto;pointer-events:none;';
      const chevron = document.createElementNS(NS, 'path');
      svg.appendChild(chevron);
      btn.appendChild(svg);
      // 最外层的那一轮。
      const turnOf = (el) => {
        let turn = el instanceof Element ? el.closest(TURN) : null;
        for (let up = turn && turn.parentElement && turn.parentElement.closest(TURN); up; up = up.parentElement && up.parentElement.closest(TURN)) turn = up;
        return turn && turn.closest('main') ? turn : null;
      };
      // 这一轮里回答的几块 .markdown（小标题后面、不在用户消息里、显示着的）。
      const partsOf = (turn) => {
        const head = turn.querySelector(HEAD);
        return [...turn.querySelectorAll('.markdown')].filter(el => !el.closest('[data-user-message-bubble]') && el.getClientRects().length
          && (!head || (head.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING)));
      };
      // 正在生成：页面上有停止按钮，这一轮是最后一轮。
      const generating = (turn) => {
        if (!document.querySelector(BUSY)) return false;
        const turns = [...document.querySelectorAll('main ' + TURN)].map(turnOf).filter(Boolean);
        return turns.length > 0 && turns[turns.length - 1] === turn;
      };
      let current = null, hideTimer = 0, pointerX = -1, pointerY = -1, scrollFrame = 0;
      const place = () => {
        if (!current || !current.isConnected) { btn.style.display = 'none'; return; }
        const key = current.getAttribute('data-turn-key');
        const parts = partsOf(current);
        if (!key || !parts.length || generating(current)) { btn.style.display = 'none'; return; }
        const first = parts[0].getBoundingClientRect(), last = parts[parts.length - 1].getBoundingClientRect();
        if (last.bottom < TOP + 8 || first.top > innerHeight - 40) { btn.style.display = 'none'; return; }
        const left = Math.max(2, Math.min(first.right + 36, innerWidth - SIZE - 4));
        const top = Math.max(4, Math.min(Math.max(first.top, TOP), last.bottom - SIZE));
        const shut = collapsed.has(key);
        chevron.setAttribute('d', shut ? 'M6 9l6 6 6-6' : 'M6 15l6-6 6 6');
        btn.setAttribute('aria-label', shut ? 'Expand answer' : 'Collapse answer');
        btn.title = shut ? 'Expand answer' : 'Collapse answer';
        btn.style.left = left + 'px'; btn.style.top = top + 'px';
        btn.style.display = 'block';
      };
      // 鼠标在哪一条回答上：在这一轮里、竖直方向在回答那几块的范围里。
      const answerAt = (target, y) => {
        const turn = turnOf(target);
        if (!turn) return null;
        const parts = partsOf(turn);
        if (!parts.length) return null;
        const top = parts[0].getBoundingClientRect().top, bottom = parts[parts.length - 1].getBoundingClientRect().bottom;
        return y >= top - 8 && y <= bottom + 8 ? turn : null;
      };
      const follow = (target, y) => {
        if (target === btn) { clearTimeout(hideTimer); return; }
        const over = answerAt(target, y);
        clearTimeout(hideTimer);
        if (over) { current = over; place(); return; }
        hideTimer = setTimeout(() => { current = null; place(); }, 400);
      };
      const onMove = (e) => {
        pointerX = e.clientX; pointerY = e.clientY;
        follow(e.target, e.clientY);
      };
      const onScroll = () => {
        if (scrollFrame) return;
        scrollFrame = setTimeout(() => {
          scrollFrame = 0;
          if (pointerX >= 0) follow(document.elementFromPoint(pointerX, pointerY), pointerY);
          else place();
        }, 30);
      };
      const scrollerOf = (el) => {
        for (let p = el.parentElement; p && p !== document.documentElement; p = p.parentElement) {
          if (p.scrollHeight > p.clientHeight && /(auto|scroll|overlay)/.test(getComputedStyle(p).overflowY)) return p;
        }
        return document.scrollingElement;
      };
      btn.addEventListener('mousedown', (e) => e.preventDefault());
      btn.addEventListener('click', (e) => {
        e.preventDefault(); e.stopPropagation();
        const turn = current;
        const key = turn && turn.isConnected && turn.getAttribute('data-turn-key');
        if (!key) return;
        if (collapsed.has(key)) collapsed.delete(key); else collapsed.add(key);
        rules();
        // 收起时这条回答的开头已经在窗口上面：滚回来，让收起后的那几行露出来。
        if (collapsed.has(key)) {
          const parts = partsOf(turn);
          const top = parts.length ? parts[0].getBoundingClientRect().top : 0;
          if (parts.length && top < TOP) { const sc = scrollerOf(turn); if (sc) sc.scrollTop += top - TOP - 10; }
        }
        place();
      });
      document.addEventListener('mousemove', onMove, true);
      document.addEventListener('scroll', onScroll, true);
      window.addEventListener('resize', onScroll);
      document.documentElement.appendChild(btn);
      window.__ccRemoveCollapse = () => {
        document.removeEventListener('mousemove', onMove, true);
        document.removeEventListener('scroll', onScroll, true);
        window.removeEventListener('resize', onScroll);
        clearTimeout(hideTimer); clearTimeout(scrollFrame);
        btn.remove();
        if (style) style.remove();
        if (sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter(x => x !== sheet);
        delete window.__ccRemoveCollapse;
      };
    })();
    """

    /// 滚动时收起输入框，阅读空间更大。完整窗口和小窗都收（用户 11-29：小窗也要）。
    /// 标签栏不动（用户 11-29 选的：只收输入框。疑似原因、没有证实：标签栏滑走时网页区域一帧一帧变高，网页跟不上，贴在底部的输入框跟着抖）。
    /// 方向（用户 11-29，这台 Mac 开着自然滚动）：
    /// - 往回翻（内容往下走，看更早的消息）超过 48 像素、不在底部 → 输入框那一条里面的内容滑到窗口下面去（只加样式，不删除元素、不改它在网页里的位置）。
    /// - 往后读（内容往上走，看更新的消息）→ 输入框放出来。
    /// 方向只看用户自己的滚动（滚轮、翻页键），不看页面自己改的滚动位置（长对话往上翻时 ChatGPT 在上面补挂内容、把位置往下挪）。
    /// 输入框另外放出来：滚到离底 32 像素以内、鼠标真的移到窗口底部 90 像素里、在输入框里按键、应用让它放出来。
    /// “真的移”：鼠标位置和上一次不一样、离上一次滚轮 300 毫秒以上（滚动、换尺寸后 WebKit 补发的鼠标移动不算）。
    /// 收起、放出来都告诉应用（composerTuck、composerShow 加原因，只为日志）。对话滚动区域：里面有输入框（form[data-chatgpt-composer]）的那个滚动的元素
    /// （2026-11-28 登录后的页面实测：main 里的一个 div，输入框那一条 absolute bottom-0 在它里面）。侧栏列表这类别的滚动区域、
    /// 在输入框和编辑框里滚都不算。只用位置和方向，不读正文。可重复注入；关闭网页增强时用 __ccRemoveAutoHide 拿掉。
    /// 停着不动也收（用户 12-06：看一段时间就自动收起；5 秒、2 秒都嫌长，改 1 秒）：1 秒没有滚轮、按键、点按、对话滚动（鼠标在底边以外移动不算），就收起（composerTuckIdle）。在底部不收（用户 12-06：输入框没有挡着正文就不用收）。
    /// 这些时候不收：输入框里有字或有图（只看有没有，不取出文字；只有空格也算有字）、在生成回答、开着（看得见的）菜单或对话框、
    /// 页面没有对话滚动区域（新对话）。放出来还是上面那几样。光标在空的输入框里、鼠标停在底边不动，也收（用户 12-06）；鼠标在底边一动就出来。
    static let autoHideUserScript = """
    (() => {
      if (window.__ccAutoHide) return;
      const COMPOSER = 'form[data-chatgpt-composer]';
      const style = document.createElement('style');
      style.id = 'cc-auto-hide';
      // 那一条自己不动，滑的是它里面的内容（transform）：那一条在滚动区域里、却按外面定位，边滚边改它自己的位置
      // （transform、bottom 都试过）在 WebKit 里一帧一帧地跳（用户 11-29：闪几下）；只淡出不闪，但“隐隐约约消失”。
      // 0.18 秒、先快后慢（ease-out cubic）。
      style.textContent = '[data-cc-dock] > * { transition: transform .18s cubic-bezier(.33, 1, .68, 1); } '
        + 'html[data-cc-tucked] [data-cc-dock] > * { transform: translateY(calc(100% + 24px)) !important; } '
        + 'html[data-cc-tucked] [data-cc-dock], html[data-cc-tucked] [data-cc-dock] * { pointer-events: none !important; }';
      (document.head || document.documentElement).appendChild(style);
      let composerOut = false, scroller = null, travel = 0, lastWheel = 0, lastX = -1, lastY = -1;
      const tell = type => { try { window.webkit.messageHandlers.cc.postMessage({ type }); } catch (e) {} };
      // 显示着的那个输入框。2026-12-06 登录后的页面实测：在页面里换过对话后，前面还留着一个藏起来（display:none）的输入框，
      // 不在对话滚动区域里；只取第一个就找不到滚动区域，停着不动永远不收。
      const shownForm = (root = document) => [...root.querySelectorAll(COMPOSER)].find(f => f.getClientRects().length > 0) || null;
      const dockIn = sc => {
        const form = shownForm(sc);
        let dock = form;
        for (let el = form; el && el !== sc; el = el.parentElement) {
          if (/^(sticky|absolute|fixed)$/.test(getComputedStyle(el).position)) dock = el;
        }
        return dock;
      };
      const tuckComposer = (why = '') => {
        if (composerOut) return;
        const dock = scroller && dockIn(scroller);
        if (!dock) return;
        dock.setAttribute('data-cc-dock', '');
        composerOut = true;
        document.documentElement.setAttribute('data-cc-tucked', '');
        tell('composerTuck' + why);
      };
      const showComposer = why => {
        if (!composerOut) return;
        composerOut = false;
        document.documentElement.removeAttribute('data-cc-tucked');
        tell('composerShow' + why);
      };
      const showAll = why => { travel = 0; showComposer(why); };
      // 离底部 200 px 以内都算在底部：那里输入框几乎不挡内容，老收起反而不方便。
      const atBottom = sc => sc.scrollHeight - sc.clientHeight - sc.scrollTop < 200;
      const editable = el => el instanceof Element && !!el.closest('textarea, input, [contenteditable="true"]');
      // 对话滚动区域：t 所在的、里面有输入框的那个滚动的元素。
      const threadOf = t => {
        if (scroller && scroller.isConnected && scroller.contains(t)) return scroller;
        for (let el = t instanceof Element ? t : null; el && el !== document.documentElement; el = el.parentElement) {
          if (el.scrollHeight > el.clientHeight && /(auto|scroll)/.test(getComputedStyle(el).overflowY) && el.querySelector(COMPOSER)) {
            return (scroller = el);
          }
        }
        return null;
      };
      // d > 0：往后读（内容往上走）；d < 0：往回翻（内容往下走）。
      const intend = (sc, d) => {
        if (d * travel < 0) travel = 0;
        travel += d;
        if (travel > 0) showComposer('Down');
        if (travel < -48 && !atBottom(sc)) tuckComposer();
      };
      const wheeled = e => {
        if (e.ctrlKey || editable(e.target) || Math.abs(e.deltaY) <= Math.abs(e.deltaX)) return;
        const sc = threadOf(e.target);
        if (!sc) return;
        lastWheel = performance.now();
        intend(sc, e.deltaY * (e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? sc.clientHeight : 1));
      };
      const KEYS = { PageDown: 1, PageUp: -1, ArrowDown: 0.1, ArrowUp: -0.1, End: 1, Home: -1, ' ': 1 };
      const paged = e => {
        const k = KEYS[e.key];
        if (!k || e.metaKey || e.ctrlKey || e.altKey || editable(document.activeElement)) return;
        const sc = scroller && scroller.isConnected ? scroller : threadOf(shownForm());
        if (sc) intend(sc, (e.key === ' ' && e.shiftKey ? -1 : k) * sc.clientHeight);
      };
      // 对话滚动区域在动（拖滚动条没有滚轮、按键）也算操作：停着不动的计时从最后一次滚动重新开始。
      const scrolled = e => {
        if (!(e.target instanceof Element) || threadOf(e.target) !== e.target) return;
        active();
        if (atBottom(scroller)) showComposer('Bottom');
      };
      // 停着不动 IDLE 毫秒就收（测试里用 __ccAutoHideIdleMs 改短）。到点时不该收就不收，再等下一轮。
      const IDLE = window.__ccAutoHideIdleMs || 1000;
      const BUSY = '[data-testid="stop-button"], .result-streaming, button[aria-label="Stop streaming"], button[aria-label="Stop generating"]';
      // 菜单、对话框只算看得见的：2026-12-06 登录后的页面实测，页面里一直放着 28 个 role=menu、1 个 role=dialog，都没有显示。
      const OVERLAY = '[role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"]';
      const overlayOpen = () => [...document.querySelectorAll(OVERLAY)].some(el => el.getClientRects().length > 0);
      let idleTimer = 0;
      // 输入框里有没有字：只看长度，不取出文字（textarea 看 textLength，可编辑区看有没有非空的文字节点）。只有空格也算有字。
      // 2026-12-06 登录后的页面实测：空的输入框是 <p><br></p>，没有文字节点（提示语不在里面）。
      const hasDraft = form => {
        for (const box of form.querySelectorAll('[contenteditable="true"], textarea')) {
          if (box.tagName === 'TEXTAREA') { if (box.textLength > 0) return true; continue; }
          const walker = document.createTreeWalker(box, NodeFilter.SHOW_TEXT);
          while (walker.nextNode()) if (walker.currentNode.length > 0) return true;
        }
        return false;
      };
      const idleTuck = () => {
        if (composerOut || document.querySelector(BUSY) || overlayOpen()) return;
        const form = shownForm();
        if (!form || form.querySelector('img')) return;
        if (hasDraft(form)) return;
        // 在底部输入框没有挡着正文，不收（用户 12-06）。
        const sc = threadOf(form);
        if (sc && !atBottom(sc)) tuckComposer('Idle');
      };
      const active = () => {
        clearTimeout(idleTimer);
        idleTimer = setTimeout(() => { idleTuck(); active(); }, IDLE);
      };
      const moved = e => {
        const still = e.clientX === lastX && e.clientY === lastY;
        lastX = e.clientX; lastY = e.clientY;
        if (still || performance.now() - lastWheel < 300) return;
        // 鼠标在别处移动不算操作（用户 12-06：鼠标动着也可以收）；在底边移动才放出来、重新计时。
        if (e.clientY > innerHeight - 90) { showComposer('Edge'); active(); }
      };
      const inComposer = el => el instanceof Element && !!el.closest(COMPOSER);
      const typed = () => { if (inComposer(document.activeElement)) showComposer('Typed'); };
      const listeners = [
        [document, 'scroll', scrolled, { capture: true, passive: true }],
        [document, 'wheel', wheeled, { capture: true, passive: true }], [window, 'keydown', paged, true],
        [document, 'mousemove', moved, { passive: true }],
        [window, 'keydown', typed, true],
        [document, 'wheel', active, { capture: true, passive: true }], [window, 'keydown', active, true],
        [window, 'pointerdown', active, true],
      ];
      for (const [t, type, fn, opt] of listeners) t.addEventListener(type, fn, opt);
      active();
      // 应用让它放出来（切回标签页、唤起窗口）也重新计时：不然快到点时放出来，刚露出就又收。
      window.__ccAutoHide = { show: () => { showAll('App'); active(); } };
      window.__ccRemoveAutoHide = () => {
        showAll('App');
        clearTimeout(idleTimer);
        for (const [t, type, fn, opt] of listeners) t.removeEventListener(type, fn, opt);
        style.remove();
        document.querySelectorAll('[data-cc-dock]').forEach(el => el.removeAttribute('data-cc-dock'));
        delete window.__ccAutoHide;
        delete window.__ccRemoveAutoHide;
      };
    })();
    """

    /// 朗读开头不被跳过（#22）。官方页面先调用 play()、音频数据后到；WebKit 这时一有数据就让播放时间走起来，
    /// 而音频输出要约 0.2 秒才真正出声，开头这一段就被跳过。这里让“还没有数据的 play()”等到数据到了（canplay）
    /// 再过 30 毫秒才真正开始：这样 WebKit 先备好输出再走时间，从头出声。只管从头开始、来源是边下边播
    /// （MediaSource）的 audio：为此记下 URL.createObjectURL(MediaSource) 给出的地址。同一条回答再听一遍时页面
    /// 直接播已存好的整段音频，那条路不能拦（拦了页面会立刻取消并提示无法朗读），原样放行。
    /// 8 秒没等到数据就照常开始。期间页面调用 pause() 或换来源：按被打断处理（和原来的 play() 一样拒绝）。
    /// 跑在页面自己的环境里（朗读用的播放器不在文档里，只能在这里接住 play()）。不读正文、地址和音频内容。
    /// window[Symbol.for('cc.readAloudCleanStart')]() 还原。
    static let readAloudCleanStartUserScript = """
    (() => {
      const KEY = Symbol.for('cc.readAloudCleanStart');
      if (window[KEY]) return;
      const proto = HTMLMediaElement.prototype, play = proto.play, pause = proto.pause;
      const held = new WeakMap();
      const create = URL.createObjectURL, revoke = URL.revokeObjectURL;
      const streams = new Set();
      const isStream = (o) => {
        try {
          return (typeof MediaSource === 'function' && o instanceof MediaSource)
            || (typeof ManagedMediaSource === 'function' && o instanceof ManagedMediaSource);
        } catch (e) { return false; }
      };
      URL.createObjectURL = function (o) {
        const url = Reflect.apply(create, this, arguments);
        if (isStream(o)) { if (streams.size > 50) streams.clear(); streams.add(url); }
        return url;
      };
      URL.revokeObjectURL = function (url) {
        streams.delete(url);
        return Reflect.apply(revoke, this, arguments);
      };
      const release = (el, cancelled) => {
        const h = held.get(el);
        if (!h) return;
        held.delete(el);
        clearTimeout(h.timer);
        el.removeEventListener('canplay', h.go);
        el.removeEventListener('emptied', h.drop);
        if (cancelled) h.reject(new DOMException('The play() request was interrupted.', 'AbortError'));
        else Reflect.apply(play, el, []).then(h.resolve, h.reject);
      };
      proto.play = function () {
        let hold = false;
        try {
          hold = this instanceof HTMLAudioElement && this.paused && this.readyState < 3
            && this.currentTime === 0 && streams.has(this.src);
        } catch (e) { hold = false; }
        if (!hold) return Reflect.apply(play, this, arguments);
        const waiting = held.get(this);
        if (waiting) return waiting.promise;
        const h = { go: () => { clearTimeout(h.timer); h.timer = setTimeout(() => release(this, false), 30); }, drop: () => release(this, true) };
        h.promise = new Promise((resolve, reject) => { h.resolve = resolve; h.reject = reject; });
        h.timer = setTimeout(h.go, 8000);
        this.addEventListener('canplay', h.go);
        this.addEventListener('emptied', h.drop);
        held.set(this, h);
        return h.promise;
      };
      proto.pause = function () {
        release(this, true);
        return Reflect.apply(pause, this, arguments);
      };
      window[KEY] = () => {
        proto.play = play; proto.pause = pause;
        URL.createObjectURL = create; URL.revokeObjectURL = revoke;
        delete window[KEY];
      };
    })();
    """

    /// 朗读和键盘播放键。两件事：
    /// 1. 朗读结束后把播放键还给别的应用。WebKit 只要页面里留着一个播过、没静音的 audio，就一直登记为系统的
    ///    “正在播放”应用，播完也不让出；官方页面朗读结束后正好留着它，播放键于是发到本应用而不是之前在播的视频。
    ///    静音的 audio 不算“正在播放”：朗读播完、或页面自己停止（页面调用 pause()）时把它静音，下次播放前恢复。
    /// 2. 用播放键暂停的朗读可以再按一次继续。官方页面把 pause 事件当成“停止”，会清空这个 audio，之后无法继续。
    ///    不是页面自己调用 pause() 引起的暂停（播放键、控制中心）不让页面看到，也不静音：朗读停在原处，本应用仍是
    ///    “正在播放”，再按播放键由系统继续播放。
    /// 3. 给代码块、表格的朗读让路（用户 12-04，见 speakBlockUserScript）：应用调 window[Symbol.for('cc.readAloudHold')]：
    ///    'hold' 把正在播的朗读暂停（和播放键暂停一样，页面看不到）；'resume' 让它从原处继续；'drop' 只忘掉、不继续。
    ///    暂停期间页面自己停止或换了内容：忘掉，'resume' 什么都不做。
    /// 认的是“不在文档里的 audio”：朗读用的播放器是这样，页面里别的 new Audio() 也是这样，一样会被管到。
    /// 文档里的 audio（普通播放器）和 video 一律不碰，它们的 pause 事件照常送达。
    /// 还原以后，已经管过的 audio 上的监听还在：暂停、播完的不再做事，播放的仍会在下次播放时去掉这里加的静音。
    /// 页面调用过几次 pause() 就放行几个 pause 事件（按次数记，不靠 play 事件清除：play() 之后马上 pause() 时，
    /// 先排队的 play 事件会在 pause 事件之前到）。只动自己静音过的 audio，页面自己设的静音不碰。
    /// 跑在页面自己的环境里（朗读用的播放器不在文档里，只能在这里接住 play() 和 pause()）。不读正文、地址和音频内容。
    /// window[Symbol.for('cc.readAloudReleaseMediaKey')]() 还原。
    static let readAloudReleaseMediaKeyUserScript = """
    (() => {
      const KEY = Symbol.for('cc.readAloudReleaseMediaKey');
      if (window[KEY]) return;
      const proto = HTMLMediaElement.prototype, play = proto.play, pause = proto.pause;
      const seen = new WeakSet(), ours = new WeakSet(), byPage = new WeakMap();
      const HOLD = Symbol.for('cc.readAloudHold');
      let on = true, current = null, held = null;
      const mute = (el) => {
        if (el.muted) return;
        ours.add(el);
        el.muted = true;
      };
      const unmute = (el) => {
        if (!ours.has(el)) return;
        ours.delete(el);
        el.muted = false;
      };
      const paused = (e) => {
        const el = e.target;
        if (!on || el.isConnected) return;
        if (el.ended) return;                       // 播完：照常交给页面，ended 里静音
        const n = byPage.get(el) || 0;
        if (n > 0) {                                // 页面自己停止：照常交给页面；这时仍停着才静音
          byPage.set(el, n - 1);
          if (el.paused) mute(el);
          return;
        }
        e.stopImmediatePropagation();               // 播放键等系统暂停：页面不知道，可以继续
      };
      const watch = (el) => {
        if (seen.has(el)) return;
        seen.add(el);
        // 朗读的状态记在 html 的一个属性上：控制条（speakBlockUserScript，在另一个环境里）看它来显示、收起。
        // 登记在 paused 前面：播放键的暂停在那里被拦下，后面的监听收不到。
        // 暂停：页面自己停止的算结束；播放键、小控制条的暂停（页面不知道，还能继续）记成 paused。
        el.addEventListener('playing', (e) => { if (on && !e.target.isConnected) sounding('playing'); }, true);
        el.addEventListener('pause', (e) => {
          if (e.target !== last) return;
          sounding(e.target.ended || (byPage.get(e.target) || 0) > 0 ? null : 'paused');
        }, true);
        for (const name of ['ended', 'emptied']) el.addEventListener(name, (e) => { if (e.target === last) sounding(null); }, true);
        el.addEventListener('pause', paused, true);
        el.addEventListener('ended', (e) => { if (on && !e.target.isConnected) mute(e.target); });
        el.addEventListener('play', (e) => { unmute(e.target); }, true);
        el.addEventListener('emptied', (e) => { byPage.delete(e.target); if (held === e.target) held = null; }, true);
        el.addEventListener('ratechange', (e) => { if (on && rate !== 1 && !e.target.isConnected) applyRate(e.target); }, true);
      };
      const RATE = Symbol.for('cc.readAloudRate');
      const TOGGLE = Symbol.for('cc.readAloudToggle');
      const SEEK = Symbol.for('cc.readAloudSeek');
      const sounding = (state) => {
        try {
          if (state) document.documentElement.setAttribute('data-cc-read-aloud', state);
          else document.documentElement.removeAttribute('data-cc-read-aloud');
        } catch (e) {}
      };
      let rate = 1, last = null;
      const applyRate = (el) => {
        try {
          if (el.defaultPlaybackRate !== rate) el.defaultPlaybackRate = rate;
          if (el.playbackRate !== rate) el.playbackRate = rate;
        } catch (e) {}
      };
      const wrappedPlay = function () {
        try {
          if (on && this instanceof HTMLAudioElement) {
            if (!this.isConnected) { watch(this); current = this; last = this; if (rate !== 1) applyRate(this); }
            unmute(this);
          }
        } catch (e) {}
        return Reflect.apply(play, this, arguments);
      };
      const wrappedPause = function () {
        try {
          if (on && this instanceof HTMLAudioElement && seen.has(this) && !this.isConnected) {
            if (held === this) held = null;         // 让路期间页面自己停止：之后不继续
            if (!this.paused) byPage.set(this, (byPage.get(this) || 0) + 1);
            else if (!this.ended) {                 // 已被播放键暂停，页面这时才停止：现在让出
              mute(this);
              if (this === last) sounding(null);
            }
          }
        } catch (e) {}
        return Reflect.apply(pause, this, arguments);
      };
      proto.play = wrappedPlay;
      proto.pause = wrappedPause;
      window[HOLD] = (what) => {
        if (what === 'hold') {
          if (held) return true;
          if (!on || !current || current.isConnected || current.paused || current.ended) return false;
          held = current;
          Reflect.apply(pause, held, []);
          return true;
        }
        const el = held;
        held = null;
        if (what !== 'resume' || !on || !el || !el.paused || el.ended) return false;
        Reflect.apply(wrappedPlay, el, []).catch(() => {});
        return true;
      };
      // 小控制条的暂停 / 继续：和播放键一样，页面看不到这次暂停，朗读停在原处，可以继续。
      window[TOGGLE] = () => {
        if (!on || !last || last.isConnected || last.ended) return false;
        if (last.paused) Reflect.apply(wrappedPlay, last, []).catch(() => {});
        else Reflect.apply(pause, last, []);
        return true;
      };
      // 小控制条的后退 / 前进几秒：只在已经收到的那段声音里跳（朗读是边收边播的，还没收到的跳不过去）。
      window[SEEK] = (seconds) => {
        if (!on || !last || last.isConnected || last.ended || !Number.isFinite(seconds)) return false;
        const b = last.buffered;
        const lo = b.length ? b.start(0) : 0, hi = b.length ? b.end(b.length - 1) : last.duration;
        if (!Number.isFinite(hi)) return false;
        last.currentTime = Math.min(Math.max(last.currentTime + seconds, lo), Math.max(lo, hi - 0.3));
        return true;
      };
      window[RATE] = (r) => {
        if (!(r >= 0.5 && r <= 3)) return false;
        rate = r;
        if (on && last && !last.isConnected) applyRate(last);
        return true;
      };
      // 脚本被拿掉时正在播的朗读：播放器留个记号，脚本再装上时接回来（关了又开网页增强，这段朗读还在播，
      // 不接回来的话控制条不出现、调过的速度也设不上，要等它下一次 play()）。
      const LAST = Symbol.for('cc.readAloudLast');
      const prior = window[LAST];
      delete window[LAST];
      if (prior instanceof HTMLAudioElement && !prior.isConnected && !prior.ended && !prior.paused) {
        watch(prior);
        current = prior; last = prior;
        sounding('playing');
      }
      window[KEY] = () => {
        on = false;
        if (last && !last.isConnected && !last.ended && !last.paused) window[LAST] = last;
        if (last && rate !== 1) { rate = 1; applyRate(last); }
        last = null;
        delete window[RATE];
        delete window[TOGGLE];
        delete window[SEEK];
        sounding(null);
        held = null;
        delete window[HOLD];
        if (proto.play === wrappedPlay) proto.play = play;
        if (proto.pause === wrappedPause) proto.pause = pause;
        delete window[KEY];
      };
    })();
    """

    /// 聚焦官方输入框。页面有对话框或其他输入控件已获焦点时不抢焦点（例如登录框）。
    /// 官方“新对话”入口：点击后由官方页面在页内切换，不重新加载。
    /// data-testid 和 href 不随界面语言变化，`a[href="/"]` 是结构兜底。只统计命中数，不读文字。
    static let newChat = #"""
    const selectors = ['a[data-testid="create-new-chat-button"]', 'button[data-testid="create-new-chat-button"]',
                       'a[aria-label="New chat"]', 'button[aria-label="New chat"]', 'a[href="/"]'];
    const hits = selectors.map(s => document.querySelectorAll(s).length);
    const control = selectors.map(s => document.querySelector(s)).find(Boolean);
    control?.click();
    return JSON.stringify({ clicked: !!control, hits });
    """#

    /// ⌘B（用户 11-28）：替用户按页面自己的切换侧栏快捷键 ⌘⇧S（收起、展开都是它）。按在网页现在的焦点上，焦点不动。
    static let toggleSidebar = #"""
    const keys = { key: 's', code: 'KeyS', keyCode: 83, which: 83, metaKey: true, shiftKey: true, bubbles: true, cancelable: true, composed: true };
    const target = document.activeElement || document.body;
    target.dispatchEvent(new KeyboardEvent('keydown', keys));
    target.dispatchEvent(new KeyboardEvent('keyup', keys));
    return 'sent';
    """#

    static let focusInput = selectors + """
    const input = pick(CAND.input);
    if (!input) return JSON.stringify({ ok: false, reason: 'input-not-found' });
    if (pick(['[role="dialog"]', '[role="alertdialog"]'])) return JSON.stringify({ ok: false, reason: 'dialog-open' });
    const a = document.activeElement;
    if (a && a !== document.body && a !== input && !input.contains(a) &&
        a.matches('input, textarea, select, [contenteditable="true"], [contenteditable=""]')) {
      return JSON.stringify({ ok: false, reason: 'other-field-focused' });
    }
    if (a === input || input.contains(a)) return JSON.stringify({ ok: true, reason: 'already-focused' });
    input.focus({ preventScroll: true });
    try {
      if (input.tagName === 'TEXTAREA') {
        input.selectionStart = input.selectionEnd = input.value.length;
      } else {
        const r = document.createRange(); r.selectNodeContents(input); r.collapse(false);
        const s = getSelection(); s.removeAllRanges(); s.addRange(r);
      }
    } catch (e) {}
    return JSON.stringify({ ok: true, reason: 'focused' });
    """

    /// 用户脚本：Esc 处理。
    /// - 捕获阶段记录按下时的状态（IME 组合中、网页弹层是否打开），防止网页先关闭弹层后被误判为普通聊天状态。
    /// - 冒泡阶段：仅当非 IME 组合、无弹层、网页未 preventDefault 时，请求原生层隐藏窗口。
    static let escapeUserScript = "(() => {\n" + selectors + """
      // Keep declarations local: reinjection after mode/settings changes must be idempotent.
      window.__ccRemoveEscape?.();
      let captured = null;
      // Phase 0 evidence: structure-only Esc / IME / caret trace. Survives reinjection; no text or field values,
      // only key names Escape/Process and caret categories (start/end/middle/...).
      const log = (window.__ccEscLog ||= []);
      const note = entry => { log.push(entry); if (log.length > 60) log.splice(0, log.length - 60); return entry; };
      const now = () => Math.round(performance.now());
      const MODALS = '[role="dialog"], [role="alertdialog"], [aria-modal="true"]';
      const kind = t => {
        if (!(t instanceof Element)) return 'none';
        const input = pick(CAND.input);
        if (input && (t === input || input.contains(t))) return 'composer';
        const field = t.matches('input, textarea, select, [contenteditable="true"], [contenteditable=""]') || !!t.closest('[contenteditable="true"], [contenteditable=""]');
        return (t.closest(MODALS) ? 'modal-' : '') + (field ? 'field' : t === document.body ? 'body' : 'other');
      };
      // K10: message selectors match nothing on the signed-in page, so find the scroller by structure (largest scrollable area).
      const scroller = () => {
        const mains = document.querySelectorAll('main, [role="main"]');
        let best = null, most = 4;
        for (const root of mains.length ? mains : [document.body]) for (const el of root.querySelectorAll('*')) {
          const extra = el.scrollHeight - el.clientHeight;
          if (extra <= most || el.clientHeight < 80) continue;
          const oy = getComputedStyle(el).overflowY;
          if (oy === 'auto' || oy === 'scroll' || oy === 'overlay') { best = el; most = extra; }
        }
        const se = document.scrollingElement;
        return best || (se && se.scrollHeight > se.clientHeight + 4 ? se : null);
      };
      // Caret position inside the composer. Offsets stay in memory; the trace only ever gets categories.
      const caretInfo = el => {
        if (!el) return { why: 'no-composer' };
        const a = document.activeElement;
        if (!(a === el || el.contains(a))) return { why: 'unfocused' };
        if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') {
          return { at: el.selectionStart, n: el.value.length, collapsed: el.selectionStart === el.selectionEnd };
        }
        const sel = getSelection();
        if (!sel || !sel.rangeCount) return { why: 'none' };
        const r = sel.getRangeAt(0);
        if (!el.contains(r.startContainer)) return { why: 'outside' };
        const pre = document.createRange(); pre.selectNodeContents(el); pre.setEnd(r.startContainer, r.startOffset);
        return { at: pre.toString().length, n: (el.textContent || '').length, collapsed: r.collapsed };
      };
      const caret = el => {
        const i = caretInfo(el);
        if (i.why) return i.why;
        if (!i.n) return 'empty';
        if (!i.collapsed) return 'range';
        return i.at === 0 ? 'start' : i.at >= i.n ? 'end' : 'middle';
      };
      const setCaret = (el, at) => {
        if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') { el.selectionStart = el.selectionEnd = at; return; }
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
        let node = null, left = at;
        while (walker.nextNode()) {
          node = walker.currentNode;
          if (left <= node.length) break;
          left -= node.length;
        }
        if (!node) return;
        const r = document.createRange(); r.setStart(node, Math.min(left, node.length)); r.collapse(true);
        const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
      };
      // Kept on the isolated window: every show reinjects this script, and identity must survive that.
      const composerState = () => {
        const el = pick(CAND.input);
        const same = !!el && window.__ccLastComposer?.deref() === el;
        if (el) window.__ccLastComposer = new WeakRef(el);
        return { same, caret: caret(el), docFocus: document.hasFocus() };
      };
      const site = () => ({
        overlay: !!pick(CAND.overlay), streaming: !!pick(CAND.streaming), modals: [...document.querySelectorAll(MODALS)].filter(visible),
      });
      const isEsc = e => e.key === 'Escape' || e.code === 'Escape';
      const capture = e => {
        if (!isEsc(e)) return;
        const target = kind(e.target);
        if (e.isComposing || e.keyCode === 229) {
          // The input method already used this Esc to cancel composition / candidates. WebKit still reports it as an
          // Escape keydown (key 'Escape', keyCode 229) and pop-up layers close on it (0219: image preview closed).
          // Keep it from the page. The IME state itself is unaffected: it handled the key before this event.
          note({
            t: now(), kind: 'esc', key: e.key === 'Escape' ? 'Escape' : 'other', composing: e.isComposing, k229: e.keyCode === 229, target,
            modals: site().modals.length, action: 'ime-swallowed',
          });
          e.stopImmediatePropagation();
          return;
        }
        const st = site(), sc = scroller();
        const entry = note({
          t: now(), kind: 'esc', key: e.key === 'Escape' ? 'Escape' : e.key === 'Process' ? 'Process' : 'other',
          composing: false, k229: false, target,
          modals: st.modals.length, scroll: sc ? Math.round(sc.scrollTop) : null, action: 'not-bubbled',
        });
        captured = {
          escKey: e.key === 'Escape',
          target,
          overlay: st.overlay,
          streaming: st.streaming,
          fullscreen: !!document.fullscreenElement,
          entry,
        };
        setTimeout(() => {
          entry.after = { scroll: sc?.isConnected ? Math.round(sc.scrollTop) : null, modals: site().modals.length };
        }, 600);
      };
      const bubble = e => {
        if (!isEsc(e) || !captured) return;
        const c = captured; captured = null;
        const done = action => { c.entry.action = action; c.entry.prevented = e.defaultPrevented; };
        if (!c.escKey) return done('ime-key');
        // 0219: the official composer marks every Esc as handled although nothing visible happens. With focus in the
        // composer and no pop-up, menu, list or popover open (site's own visibility) and no answer streaming, treat it
        // as a plain Esc. Any other handled Esc belongs to the page.
        const composerOnly = c.target === 'composer' && !c.overlay && !c.streaming;
        if (e.defaultPrevented && !composerOnly) return done('page-handled');
        if (c.overlay || c.fullscreen) return done('keep-window');
        if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return done('modifier');
        done(e.defaultPrevented ? 'hide-request-composer' : 'hide-request');
        window.webkit.messageHandlers.cc.postMessage({ type: 'escape' });
      };
      const composition = e => {
        window.__ccComposing = e.type === 'compositionstart';
        note({ t: now(), kind: e.type === 'compositionstart' ? 'comp-start' : 'comp-end', target: kind(e.target) });
      };
      // K14: when the WebView resigns first responder while hidden, WebKit can clear the page selection and the editor
      // puts the caret at the start. This is the safety net. It runs after the page shows, so the move can be visible.
      // Only that case is corrected: same element, same length (nothing typed), no composition, caret collapsed at 0.
      // State lives on the isolated window because every show reinjects this script.
      const saveCaret = () => {
        if (window.__ccCaretSaved) return;
        const el = pick(CAND.input), i = caretInfo(el);
        window.__ccCaretSaved = !i.why && i.collapsed && i.at > 0 ? { el: new WeakRef(el), at: i.at, n: i.n } : null;
      };
      const restoreCaret = () => {
        const s = window.__ccCaretSaved;
        window.__ccCaretSaved = null;
        if (!s) return;
        // Later attempts: the editor can push its own selection back shortly after regaining focus.
        for (const delay of [120, 400, 900]) setTimeout(() => {
          const el = s.el.deref();
          if (!el || el !== pick(CAND.input) || window.__ccComposing) return;
          const i = caretInfo(el);
          if (i.why || i.n !== s.n || !i.collapsed || i.at !== 0) return;
          setCaret(el, s.at);
          note({ t: now(), kind: 'caret-restored', delay, caret: caret(el) });
        }, delay);
      };
      // Evidence for when the caret moves: selection changes while hidden and just after becoming visible.
      const selectionMoved = () => {
        if (document.visibilityState === 'visible' && Date.now() > (window.__ccCaretWatch || 0)) return;
        note({ t: now(), kind: 'caret', state: document.visibilityState, caret: caret(pick(CAND.input)), docFocus: document.hasFocus() });
      };
      // Caret evidence around mode switches (K14): composer identity and caret category before and after a resize burst.
      let resizeTimer = 0;
      const resized = () => {
        if (!resizeTimer) note({ t: now(), kind: 'resize-start', w: innerWidth, ...composerState() });
        clearTimeout(resizeTimer);
        resizeTimer = setTimeout(() => {
          resizeTimer = 0;
          const entry = note({ t: now(), kind: 'resize-end', w: innerWidth, ...composerState() });
          setTimeout(() => { entry.later = composerState(); }, 500);
        }, 250);
      };
      const focusMove = e => {
        if (kind(e.target) !== 'composer') return;
        // 诊断（用户 11-28）：输入框失焦时告诉应用焦点去了哪一类，只发类型。
        if (e.type === 'focusout') {
          const to = e.relatedTarget, k = kind(to);
          const type = !to ? 'blurToNone' : k === 'body' ? 'blurToBody' : /field|composer/.test(k) ? 'blurToField' : 'blurToOther';
          try { window.webkit.messageHandlers.cc.postMessage({ type }); } catch (err) {}
        }
        const entry = note({ t: now(), kind: e.type === 'focusin' ? 'c-focus' : 'c-blur', ...composerState() });
        if (e.type === 'focusin') setTimeout(() => { entry.later = composerState(); }, 100);
      };
      // Caret evidence for waking from hidden.
      const visibility = () => {
        const visible = document.visibilityState === 'visible';
        const entry = note({ t: now(), kind: 'visibility', state: document.visibilityState, ...composerState() });
        if (!visible) return saveCaret();
        window.__ccCaretWatch = Date.now() + 1200;
        restoreCaret();
        setTimeout(() => { entry.later = composerState(); }, 500);
      };
      // 用户 2026-11-24：编辑以前发的消息时，编辑框滚到头会带着整页滚走，编辑框就离开视线了。
      // 指针在编辑框的滚动区上时，滚到头的滚轮不再传给外层。没到头的照常由网页自己滚。
      // 只在指针或光标在这类输入框上时监听滚轮（不含底部输入框），平时不影响对话滚动。
      const FIELD = 'textarea, [contenteditable="true"], [contenteditable=""]';
      const isEditField = a => {
        if (!(a instanceof Element) || !a.matches(FIELD)) return false;
        const input = pick(CAND.input);
        return !(input && (a === input || input.contains(a)));
      };
      // 指针可能在输入框上，也可能在它外面那层的留白上。
      const editFieldNear = t => {
        if (!(t instanceof Element)) return null;
        const f = t.closest(FIELD) || t.closest('form')?.querySelector(FIELD);
        return isEditField(f) ? f : null;
      };
      // 滚动条可能在输入框自己身上，也可能在外面包的一层上（2026-11-24 实测是外面一层）。
      const editBox = a => {
        for (let el = a, i = 0; el && i < 6; el = el.parentElement, i++) {
          if (el.scrollHeight - el.clientHeight < 2) continue;
          const oy = getComputedStyle(el).overflowY;
          if (oy === 'auto' || oy === 'scroll' || oy === 'overlay') return el;
        }
        return null;
      };
      // 编辑框的上边（或下边）有多高被页头、底部输入框挡住或在窗口外。从那条边往里找第一个落在编辑框里的点。
      const hiddenEdge = (box, top) => {
        const r = box.getBoundingClientRect();
        const x = r.left + Math.min(24, r.width / 2);
        for (let d = 0; d < r.height; d += 4) {
          const y = top ? r.top + d : r.bottom - 1 - d;
          if (y < 0 || y >= innerHeight) continue;
          const hit = document.elementFromPoint(x, y);
          if (hit && box.contains(hit)) return d;
        }
        return r.height;
      };
      // 用户 2026-11-27：编辑框变高后，滚到编辑框顶，上面一截还压在页头下面，又滚不上去。
      // 所以到头时只有这条边整个露着才拦；还被挡着就让整页接着滚，把它露出来。
      const keepWheel = e => {
        if (e.ctrlKey || !e.deltaY || Math.abs(e.deltaX) > Math.abs(e.deltaY)) return;
        const box = editBox(editFieldNear(e.target));
        if (!box || !box.contains(e.target)) return;
        const up = e.deltaY < 0;
        const atEnd = up ? box.scrollTop <= 0 : box.scrollTop + box.clientHeight >= box.scrollHeight - 1;
        if (atEnd && e.cancelable && hiddenEdge(box, up) <= 1) e.preventDefault();
      };
      const wheelOptions = { capture: true, passive: false };
      const near = { pointer: false, focus: isEditField(document.activeElement) };
      const watchWheel = () => window[near.pointer || near.focus ? 'addEventListener' : 'removeEventListener']('wheel', keepWheel, wheelOptions);
      // 用户 2026-11-27：编辑以前发的消息时编辑框太小。ChatGPT 把编辑框的滚动层（contenteditable 外面那层）限制在窗口高度的 25%，
      // 光标或指针到了某条消息的编辑框上时，只给这一层放到 50%。底部输入框和弹窗里的不动。
      // 不用全页 :has() 样式：0110 用了那条样式后长对话里网页白屏、新标签页也打不开（原因没确认，先避开）。
      const grown = new Map();
      const growTimers = [];
      const reveal = box => {
        if (!box.isConnected) return;
        const hidden = hiddenEdge(box, true);
        if (hidden <= 1 || hidden >= box.getBoundingClientRect().height) return;
        for (let el = box.parentElement; el; el = el.parentElement) {
          if (el.scrollHeight - el.clientHeight < 2) continue;
          const oy = getComputedStyle(el).overflowY;
          if (oy === 'auto' || oy === 'scroll' || oy === 'overlay') { el.scrollTop -= hidden + 8; return; }
        }
        document.scrollingElement?.scrollBy(0, -(hidden + 8));
      };
      const grow = f => {
        const box = f?.parentElement;
        if (!box || grown.has(box) || !box.matches('[role="presentation"]')
          || !box.closest('[data-turn-key] form:not([data-chatgpt-composer])')) return;
        grown.set(box, [box.style.getPropertyValue('max-height'), box.style.getPropertyPriority('max-height')]);
        box.style.setProperty('max-height', '50dvh', 'important');
        // 用户 2026-11-27：变高以后编辑框上半截跑到页头下面，要自己找。变高后（和网页自己滚动之后）把上边露出来。
        growTimers.push([cancelAnimationFrame, requestAnimationFrame(() => reveal(box))], [clearTimeout, setTimeout(() => reveal(box), 300)]);
      };
      // 用户 2026-12-02：底部输入框打长文字时太小。ChatGPT 让它最多长到约 8 行（实测 208 点），再多就在里面滚动；
      // 光标进了底部输入框时把这个上限放到窗口高度的 70%（内容不够时不变高；先是一半，用户 12-02 要再高一点）。只改这一层的 max-height，不碰内容；卸载时还原。
      const growComposer = f => {
        if (!(f instanceof Element) || kind(f) !== 'composer') return;
        const box = f.closest('[role="presentation"]');
        if (!box || grown.has(box) || box.closest('[data-turn-key]')) return;
        // 用户点过网页自己的展开 / 收起按钮：高度交给网页，直到这个按钮消失（文字发出去或删到一屏放得下）。
        // 记在页面上而不是这一层上：网页展开、收起或重新聚焦时可能换掉这一层，换了也不能再放大。
        // 只管当时那个对话的草稿：在页面里换到别的对话后，那边的草稿用户没调过，照常自动变高。
        if (sizedByUser) {
          // 按钮在不在，和按钮那边用同一套识别（审查 PR #61：原来只看 form，没有 form 的备用结构里总当作按钮没了，又放大）。
          if (sizedPath === location.pathname && composerArea()?.querySelector(SIZE_BUTTON)) return;
          sizedByUser = false;
        }
        grown.set(box, [box.style.getPropertyValue('max-height'), box.style.getPropertyPriority('max-height')]);
        box.style.setProperty('max-height', '70dvh', 'important');
      };
      // 用户 2026-12-04：放到 70% 之后，网页自己右上角的展开 / 收起按钮点了没反应（我们的上限盖住了网页的两种状态），
      // 想收小收不回去。2026-12-04 Chrome 实测：底部输入框的 form 里只有这个按钮带 aria-pressed（不看文字，不分语言）；
      // 收起时网页把这一层限制在窗口高度的 25%，展开时不限；文字少到放得下时按钮消失，这一层本身不换。
      // 点了这个按钮就把我们的上限拿掉，网页的展开、收起照常生效；按钮消失后（新的一段文字）再按 70% 自动变高。
      const SIZE_BUTTON = 'button[aria-pressed]';
      // 按下时就交还（不等 click：网页可能在按下时就重画按钮，click 落不到它上面）；click 再来一次也无妨。
      let sizedByUser = false, sizedPath = '';
      // 底部输入框所在的那一块：kind 认的那个输入框所在的表单，没有表单就看它那一层。变高、按钮、滚轮都用这一套识别
      // （审查 2026-12-14：按钮原来只认带 data-chatgpt-composer 的表单，备用结构里变高了却收不回去）。
      const composerArea = () => {
        const input = pick(CAND.input);
        return input && (input.closest('form') || input.closest('[role="presentation"]') || input);
      };
      const composerSizeButton = e => {
        const button = e.target instanceof Element && e.target.closest(SIZE_BUTTON);
        const form = button && composerArea();
        if (!form || !form.contains(button)) return;
        sizedByUser = true;
        sizedPath = location.pathname;
        grown.forEach(([v, p], box) => {
          if (box.isConnected && !form.contains(box)) return;
          grown.delete(box);
          v ? box.style.setProperty('max-height', v, p) : box.style.removeProperty('max-height');
        });
      };
      // 用户 2026-12-09：长草稿一直占着 70% 太大，不打字时缩小。光标离开底部输入框、或在输入框外面滚动（去读对话）时
      // 把上限还给网页（约 8 行，草稿在里面滚动）；光标回来、打字、在输入框里按键或点一下再放到 70%。
      // 缩小时把粘贴后还没跑的再看一次也取消：不然光标还在输入框里，它会把刚缩小的又放大。
      const pasteTimers = [];
      const restComposer = () => {
        pasteTimers.splice(0).forEach(clearTimeout);
        grown.forEach(([v, p], box) => {
          if (box.closest('[data-turn-key]')) return;
          grown.delete(box);
          v ? box.style.setProperty('max-height', v, p) : box.style.removeProperty('max-height');
        });
      };
      // 输入框里面还是外面，和变高用同一套识别。
      const inComposerArea = t => {
        const area = composerArea();
        return !!area && t instanceof Node && area.contains(t);
      };
      const composerWheel = e => {
        if ((grown.size || pasteTimers.length) && !inComposerArea(e.target)) restComposer();
      };
      const composerTouched = e => growComposer(e.target);
      // 网页换掉那一层（单行变多行）时光标还在里面、不会再报 focusin：打字时再看一次。
      // 粘贴是网页自己处理的，不报 input（用户 12-02：粘贴后要再点一下才变高）：粘贴后等它放进去再看两次。
      const composerInput = e => {
        if (e.type !== 'paste') return growComposer(e.target);
        pasteTimers.splice(0).forEach(clearTimeout);
        for (const delay of [60, 400]) pasteTimers.push(setTimeout(() => growComposer(document.activeElement), delay));
      };
      const editFocus = e => {
        near.focus = e.type === 'focusin' && isEditField(e.target);
        if (near.focus) grow(e.target);
        else if (e.type === 'focusin') growComposer(e.target);
        else if (kind(e.target) === 'composer' && !(e.relatedTarget instanceof Element && kind(e.relatedTarget) === 'composer')) restComposer();
        watchWheel();
      };
      const editHover = e => {
        const f = editFieldNear(e.target);
        near.pointer = !!f;
        if (f) grow(f);
        watchWheel();
      };
      watchWheel();
      // 用户 2026-11-24：点“编辑消息”后光标没有进编辑框。原因没查清（Chrome 里网页自己会把光标放进去）。
      // 这里兜底：点了某条消息里的按钮之后，这条消息里出现了新的编辑框、而光标不在里面，就放进去，停在末尾。
      // 只看被点的那条消息（实测按钮和编辑框同在一个 [data-turn-key] 里），别处新出现的表单（弹窗等）不碰。
      // 点完之后用户又按了鼠标或键盘，就听用户的；脚本卸载时一并取消。光标已经在别的输入框里（底部输入框除外）时不动。
      const EDIT_TURN = '[data-turn-key], ' + SEL.turn;
      let editWatch = null;
      const stopEditWatch = () => {
        if (!editWatch) return;
        editWatch.timers.forEach(clearTimeout);
        editWatch = null;
        window.removeEventListener('mousedown', stopEditWatch, true);
        window.removeEventListener('keydown', stopEditWatch, true);
      };
      const focusNewEdit = e => {
        stopEditWatch();
        const turn = e.target instanceof Element && e.target.closest('button, [role="button"]')?.closest(EDIT_TURN);
        if (!turn) return;
        const editFields = () => [...turn.querySelectorAll('form textarea, form [contenteditable="true"]')].filter(f => visible(f) && isEditField(f));
        const before = new Set(editFields());
        const check = delay => {
          const fresh = editFields().find(f => !before.has(f));
          if (!fresh) return;
          stopEditWatch();
          const a = document.activeElement;
          if (a === fresh || fresh.contains(a) || isEditField(a) || a?.matches?.('input, select')) return;
          fresh.focus({ preventScroll: true });
          try {
            if (fresh.tagName === 'TEXTAREA') fresh.selectionStart = fresh.selectionEnd = fresh.value.length;
            else { const r = document.createRange(); r.selectNodeContents(fresh); r.collapse(false); const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); }
          } catch (err) {}
          note({ t: now(), kind: 'edit-focused', delay });
        };
        editWatch = { timers: [120, 350, 800].map(delay => setTimeout(check, delay, delay)) };
        editWatch.timers.push(setTimeout(stopEditWatch, 850));
        window.addEventListener('mousedown', stopEditWatch, true);
        window.addEventListener('keydown', stopEditWatch, true);
      };
      const listeners = [
        [window, 'keydown', capture, true], [window, 'keydown', bubble, false],
        [window, 'focusin', editFocus, true], [window, 'focusout', editFocus, true],
        [window, 'mouseover', editHover, true], [window, 'click', focusNewEdit, true], [window, 'pointerdown', composerSizeButton, true], [window, 'click', composerSizeButton, true],
        [window, 'input', composerInput, true], [window, 'paste', composerInput, true],
        [window, 'keydown', composerTouched, true], [window, 'pointerdown', composerTouched, true],
        [window, 'wheel', composerWheel, { capture: true, passive: true }],
        [window, 'compositionstart', composition, true], [window, 'compositionend', composition, true],
        [window, 'resize', resized, false], [window, 'focusin', focusMove, true], [window, 'focusout', focusMove, true],
        [document, 'visibilitychange', visibility, false], [document, 'selectionchange', selectionMoved, false],
      ];
      for (const [t, type, fn, cap] of listeners) t.addEventListener(type, fn, cap);
      // Probe access: scroll position as numbers only.
      window.__ccScroll = () => {
        const s = scroller();
        return s ? { top: Math.round(s.scrollTop), max: Math.round(s.scrollHeight - s.clientHeight), view: Math.round(s.clientHeight) } : null;
      };
      // 缩放和窗口大小变化都会重新排版：scrollTop 不变时，读到的内容就跳走了。记下视口里的一块内容，排版后放回原来的高度。
      // 只用位置，不读正文。用户自己滚动或按键时立刻放手。
      // 原生每次记下都带一个编号（同一个网页视图里不重复，见 WebRuntime.holdReadingPosition()）：放回、丢弃都按编号，
      // 只动那一次记下的。编号、记下时的路径和那一问一答的标识只留在这个隔离世界里，不返回、不进日志。
      let hold = null;
      // 显示着（有布局盒子）。ChatGPT 换页面后旧内容可能藏着留在页面里（2026-11 实测），连着但不显示；
      // 已经不在页面上的元素也没有布局盒子，所以这一条也管“还连着”。
      const shown = el => el.getClientRects().length > 0;
      const contentAt = (s, box) => {
        for (const fy of [0.25, 0.4, 0.55, 0.1, 0.7]) for (const fx of [0.5, 0.25, 0.75]) {
          const el = document.elementFromPoint(box.left + box.width * fx, box.top + box.height * fy);
          if (el && el !== s && s.contains(el) && el.getBoundingClientRect().height < box.height) return el;
        }
        return null;
      };
      // 记下时视口里的一问一答：最外层的 [data-turn-key]（2026-11 登录后的页面实测，每个是一问一答）。
      // 取最外层：一问一答里面的部分（例如正在生成的回答）会重画，外层留着。
      // 只用来在“新对话页拿到对话地址”时确认还是同一段对话（见 confirmed）。
      const TURN = '[data-turn-key]';
      const turnAt = box => {
        for (const fy of [0.25, 0.4, 0.55, 0.1, 0.7, 0.85]) for (const fx of [0.5, 0.25, 0.75]) {
          let t = document.elementFromPoint(box.left + box.width * fx, box.top + box.height * fy)?.closest(TURN);
          for (let up = t?.parentElement?.closest(TURN); up; up = up.parentElement?.closest(TURN)) t = up;
          if (t) return t;
        }
        return null;
      };
      const releaseHold = () => {
        if (!hold) return;
        hold.timers.forEach(clearTimeout);
        hold = null;
        window.removeEventListener('wheel', releaseHold, { capture: true });
        window.removeEventListener('touchmove', releaseHold, { capture: true });
        window.removeEventListener('keydown', releaseHold, true);
      };
      // 离开这份文档（整页导航；进返回缓存也算）：记下的都不再有用，放手，回来时也不沿用。
      window.addEventListener('pagehide', releaseHold);
      const applyHold = () => {
        if (!hold) return;
        const { s, el, ratio } = hold;
        if (!shown(s) || (el && !shown(el))) return releaseHold();
        if (!el) return s.scrollTo({ top: s.scrollHeight, behavior: 'instant' });
        const box = s.getBoundingClientRect();
        const off = el.getBoundingClientRect().top - box.top - ratio * box.height;
        if (Math.abs(off) >= 1) s.scrollTo({ top: s.scrollTop + off, behavior: 'instant' });
      };
      // 记下的还在原处：同一个路径，滚动区和那块内容都还在页面上、显示着。
      const inPlace = () => !!hold && hold.path === location.pathname && shown(hold.s) && (!hold.el || shown(hold.el));
      // 新对话页拿到对话地址（/ → /c/<id>）时确认还是记下时那段对话：记下时视口里的那一问一答还是同一个元素、
      // 还显示着、还在同一个滚动区里、标识（data-turn-key）没变。
      // 记下时视口里没有一问一答（空的新对话页、或认不出结构）就确认不了。确认不了的都按换了对话处理。
      // 确认了以后记下的那块内容不在了，放回时照样放手（put 返回 none）。
      const confirmed = () => {
        const { s, turn, turnKey } = hold;
        return !!turn && shown(turn) && s.contains(turn) && turn.getAttribute('data-turn-key') === turnKey;
      };
      const put = () => {
        hold.timers.forEach(clearTimeout);
        applyHold();
        if (!hold) return 'none';
        hold.timers = [60, 160, 320, 640, 1000].map(ms => setTimeout(applyHold, ms));
        hold.timers.push(setTimeout(releaseHold, 1100));
        return 'restored';
      };
      // 丢掉编号 token 那一次：别的编号还在用这份记录时只去掉这一个，都没了才放手。
      const drop = token => {
        if (!hold || !hold.owners.has(token)) return false;
        hold.owners.delete(token);
        if (!hold.owners.size) releaseHold();
        return true;
      };
      window.__ccReadingHold = {
        // token：原生给的编号（测试和旧调用可以不给）。连续操作时沿用第一次记下的内容，误差不会累积，这次的编号也记在它上面；
        // 只沿用还在原处的（inPlace）：换过页面、内容已不在的旧记录先放手，不沿用到别的页面上。el 为空表示停在对话底部。
        save(token) {
          if (inPlace()) {
            if (token !== undefined) hold.owners.add(token);
            return true;
          }
          releaseHold();
          const s = scroller();
          if (!s) return false;
          const box = s.getBoundingClientRect();
          const atBottom = s.scrollHeight - s.clientHeight - s.scrollTop < 4;
          const el = atBottom ? null : contentAt(s, box);
          if (!el && !atBottom) return false;
          const turn = turnAt(box);
          hold = {
            s, el, ratio: el ? (el.getBoundingClientRect().top - box.top) / box.height : 0, timers: [],
            path: location.pathname, owners: new Set(token === undefined ? [] : [token]),
            turn, turnKey: turn ? turn.getAttribute('data-turn-key') : null,
          };
          window.addEventListener('wheel', releaseHold, { capture: true, passive: true });
          window.addEventListener('touchmove', releaseHold, { capture: true, passive: true });
          window.addEventListener('keydown', releaseHold, true);
          return true;
        },
        // 网页排版比窗口慢，排版稳定前再放回几次。返回 restored（放回了）、unconfirmed（确认不了，这一次已丢掉）、
        // none（没有这一次记下的，或记下的内容已不在、放手了）。
        // 不带编号（排好版时的 layoutReadyScript）：只在路径没变时放回；路径变了留给原生按连续性规则决定（放回、确认或丢弃）。
        // 带编号：原生已经决定放回，只放回这一次记下的；check 为真时先确认还是同一段对话，确认不了就丢掉这一次。
        restore(token, check) {
          if (token === undefined) return hold && hold.path === location.pathname ? put() : 'none';
          if (!hold || !hold.owners.has(token)) return 'none';
          if (check && !confirmed()) { drop(token); return 'unconfirmed'; }
          return put();
        },
        // 丢掉编号 token 那一次记下的（原生按连续性规则判定它已不属于现在的页面）。更新的记录（别的编号）不动。
        // 返回有没有这一次记下的。
        discard(token) {
          return drop(token);
        },
      };
      window.__ccRemoveEscape = () => {
        for (const [t, type, fn, cap] of listeners) t.removeEventListener(type, fn, cap);
        releaseHold();
        window.removeEventListener('pagehide', releaseHold);
        near.pointer = near.focus = false; watchWheel();
        stopEditWatch();
        grown.forEach(([v, p], box) => v ? box.style.setProperty('max-height', v, p) : box.style.removeProperty('max-height'));
        grown.clear();
        growTimers.splice(0).forEach(([cancel, id]) => cancel(id));
        pasteTimers.splice(0).forEach(clearTimeout);
        delete window.__ccReadingHold;
        clearTimeout(resizeTimer);
        delete window.__ccRemoveEscape;
      };
    })();
    """
    // MARK: - 官方 Read Aloud 证据采集（只读）

    /// UI 词汇分类：只输出分类名，不输出原始标签文本，避免把可能含正文的属性写入报告。
    static let uiVocabulary = """
    const VOCAB = [
      ['read-aloud', /read aloud|朗读|朗讀|読み上げ/i],
      ['speed', /speed|playback rate|速度|倍速|再生速度/i],
      ['pause', /pause|暂停|暫停|一時停止/i],
      ['stop', /stop|停止/i],
      ['play', /\\bplay\\b|播放|再生/i],
      ['more', /more|更多|その他/i],
      ['copy', /copy|复制|複製|コピー/i],
      ['good', /good response|喜欢|良い/i],
      ['bad', /bad response|不喜欢|悪い/i],
      ['share', /share|分享|共有/i],
      ['regenerate', /regenerate|try again|retry|重新生成|重试|再生成/i],
      ['edit', /\\bedit\\b|编辑|編集/i],
      ['branch', /previous response|next response|上一|下一/i],
      ['voice', /voice|语音|音声/i],
      ['login', /^(log in|sign in|sign up|登录|注册|ログイン)$/i],
    ];
    function kw(label) {
      if (!label) return null;
      label = String(label).trim();
      if (!label) return null;
      if (label.length > 40) return 'long-label';
      for (const [k, re] of VOCAB) if (re.test(label)) return k;
      return 'other';
    }
    const safeId = (v) => (v && /^[a-z0-9-]{1,60}$/i.test(v)) ? v : (v ? 'non-identifier' : null);
    function mediaState() {
      return Array.from(document.querySelectorAll('audio, video')).map(m => ({
        tag: m.tagName.toLowerCase(),
        paused: m.paused, ended: m.ended,
        rate: m.playbackRate, defaultRate: m.defaultPlaybackRate,
        ready: m.readyState, muted: m.muted,
        t: Math.round(m.currentTime * 10) / 10,
        dur: Number.isFinite(m.duration) ? Math.round(m.duration * 10) / 10 : (m.duration === Infinity ? 'inf' : null),
        visible: visible(m),
      }));
    }
    """

    /// 采集官方 Read Aloud 相关结构：登录迹象、最新助手回答的操作按钮、可见菜单项、可见朗读相关控件、DOM 媒体元素状态。
    /// 只返回计数、布尔值、data-testid 标识符和 UI 词汇分类；不返回正文、aria-label 原文、链接或媒体地址。
    static let readAloudProbe = selectors + uiVocabulary + """
    const visibleButtons = Array.from(document.querySelectorAll('button, [role="button"]')).filter(visible);
    const loginButtons = visibleButtons.filter(b => kw(b.innerText) === 'login' || kw(b.getAttribute('aria-label')) === 'login').length;
    const historyLinks = document.querySelectorAll('a[href^="/c/"], a[href*="/c/"]').length;

    const assistants = document.querySelectorAll(SEL.assistant);
    const lastAssistant = assistants.length ? assistants[assistants.length - 1] : null;
    let lastTurn = null, turnButtons = [];
    if (lastAssistant) {
      lastTurn = lastAssistant.closest(SEL.turn);
      // 操作按钮可能不在 turn 容器内，向上最多 3 层寻找包含按钮的祖先
      let scope = lastTurn || lastAssistant;
      for (let i = 0; i < 3 && scope && scope.querySelectorAll('button').length === 0; i++) scope = scope.parentElement;
      turnButtons = scope ? Array.from(scope.querySelectorAll('button, [role="button"]')).slice(0, 25).map(b => ({
        testid: safeId(b.getAttribute('data-testid')),
        kw: kw(b.getAttribute('aria-label') || b.getAttribute('title')),
        popup: b.getAttribute('aria-haspopup') || null,
        expanded: b.getAttribute('aria-expanded'),
        pressed: b.getAttribute('aria-pressed'),
        visible: visible(b),
      })) : [];
    }

    const menus = Array.from(document.querySelectorAll('[role="menu"]')).filter(visible).map(menu =>
      Array.from(menu.querySelectorAll('[role="menuitem"], [role="menuitemradio"], [role="menuitemcheckbox"], button'))
        .slice(0, 20).map(it => ({ kw: kw(it.innerText || it.getAttribute('aria-label')), testid: safeId(it.getAttribute('data-testid')) })));

    const readAloudControls = visibleButtons
      .map(b => ({ kw: kw(b.getAttribute('aria-label') || b.getAttribute('title')), testid: safeId(b.getAttribute('data-testid')) }))
      .filter(x => ['read-aloud', 'speed', 'pause', 'stop', 'play'].includes(x.kw) || (x.testid && /voice|read|aloud|speech|audio|play/i.test(x.testid)));

    return JSON.stringify({
      host: location.hostname,
      loginButtons, historyLinks,
      messageCount: document.querySelectorAll(SEL.message).length,
      assistantCount: assistants.length,
      lastAssistantHasTurn: !!lastTurn,
      streaming: !!document.querySelector(SEL.streaming),
      turnButtons, menus, readAloudControls,
      media: mediaState(),
    });
    """

    /// 测量 DOM 媒体元素的实际播放速率：两次采样 currentTime，与墙钟时间比较。只读。
    static let measureMedia = selectors + uiVocabulary + """
    const els = Array.from(document.querySelectorAll('audio, video'));
    const t0 = performance.now();
    const a = els.map(m => m.currentTime);
    await new Promise(r => setTimeout(r, 2000));
    const wall = (performance.now() - t0) / 1000;
    return JSON.stringify({
      wall: Math.round(wall * 100) / 100,
      media: els.map((m, i) => ({
        tag: m.tagName.toLowerCase(), paused: m.paused, rate: m.playbackRate,
        effective: Math.round(((m.currentTime - a[i]) / wall) * 100) / 100,
      })),
    });
    """

    /// 【实验，仅诊断窗口手动触发】对“正在播放且唯一”的 DOM 媒体元素设置标准 playbackRate。
    /// 不读取媒体地址；元素不唯一或不存在时不做任何修改。参数 rate 由原生层校验。
    static let setMediaRate = selectors + uiVocabulary + """
    const playing = Array.from(document.querySelectorAll('audio, video')).filter(m => !m.paused && !m.ended);
    if (playing.length !== 1) return JSON.stringify({ status: playing.length === 0 ? 'no-playing-dom-media' : 'ambiguous', count: playing.length });
    const m = playing[0];
    const before = m.playbackRate;
    m.playbackRate = rate;
    return JSON.stringify({ status: 'set', before, after: m.playbackRate });
    """
}
