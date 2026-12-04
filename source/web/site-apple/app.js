/* ============================================================
   FocusIn — Apple-style product site
   Vanilla JS. No dependencies.
   ============================================================ */

(() => {
  'use strict';

  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));
  const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)');
  const finePointer = window.matchMedia('(pointer: fine)');
  const clamp = (n, min, max) => Math.min(max, Math.max(min, n));
  const random = (min, max) => Math.floor(Math.random() * (max - min + 1)) + min;
  const prefersReduced = () => reduceMotion.matches;

  /* ------------------------------------------------------------------
     Trilingual Localization Dictionary (en, zh-Hant, zh-Hans)
     Captured before dynamic UI mutations so English defaults stay pure.
  ------------------------------------------------------------------ */
  const DICT = {
    "zh-Hant": {
      "nav.langLabel": "語言：",
      "nav.demo": "即時示範",
      "nav.features": "功能",
      "nav.focus": "專注鎖定",
      "nav.pricing": "定價",
      "nav.faq": "常見問題",
      "nav.download": "下載",
      "nav.cta": "下載",
      "nav.github": "前往 GitHub ↗",
      "hero.announce": "FocusIn 1.5.12 · 穩定版與 Alpha 聲音廣播版同步推出",
      "hero.title": "一個畫面，<br><span class=\"text-gradient\">送達每一部 Mac。</span>",
      "hero.sub": "FocusIn 把你的 Mac 變成即時課堂廣播工作室。在同一 Wi-Fi 下將屏幕即時串流到每一部學生機，鎖定屏幕並下發指令 —— 零硬件、零帳號、零雲端。",
      "hero.dl": "下載 Mac 版",
      "hero.demo": "體驗即時示範",
      "hero.note": "免費 · macOS 14 或以上 · 原生支援 Apple 晶片",
      "demo.eyebrow": "即時示範",
      "demo.h2": "整個課室。<br><span class=\"text-gradient\">一鍵掌控。</span>",
      "demo.sub": "這是一個可操作的 FocusIn 教師端模擬環境。點擊開始廣播、切換畫質、開啟聲音或鎖定屏幕 —— 全部即時響應，無需安裝。",
      "demo.online": "在線",
      "demo.all": "全部學生",
      "demo.bonjour": "Bonjour 自動發現已啟動",
      "demo.quality": "畫質",
      "demo.latency": "延遲",
      "demo.bitrate": "碼率",
      "demo.previewTitle": "屏幕預覽",
      "demo.lessonLabel": "今日課程",
      "demo.lessonTitle": "水循環",
      "demo.lessonSub": "蒸發 · 凝結 · 降水",
      "demo.start": "開始廣播",
      "demo.stop": "停止廣播",
      "demo.lock": "鎖定屏幕",
      "demo.unlock": "解鎖屏幕",
      "demo.audio": "聲音",
      "demo.connected": "已連線",
      "demo.connectedSub": "台區域網內的 Mac",
      "demo.avgLatency": "平均延遲",
      "demo.streamHead": "串流狀態",
      "demo.res": "解析度",
      "demo.trans": "傳輸",
      "demo.net": "網路",
      "demo.local": "本地區域網",
      "demo.students": "學生端",
      "demo.clickHint": "點擊任何屏幕以加入或移出廣播",
      "demo.activity": "即時紀錄",
      "demo.reset": "重設示範",
      "demo.caption": "即時模擬運作，非錄製影片。每個控制元件均可實際操作。",
      "demo.statusReady": "就緒",
      "demo.statusLive": "廣播中",
      "demo.statusLocked": "已鎖定",
      "demo.statusLiveLocked": "廣播中 · 已鎖定",
      "demo.previewBadge": "預覽",
      "demo.liveBadge": "直播",
      "demo.tileReady": "就緒",
      "demo.tileLive": "直播",
      "demo.tileLocked": "已鎖定",
      "demo.tileOff": "未選",
      "demo.selectedFmt": "已選 {n} 台",
      "demo.hintEmpty": "請先選擇至少一部 Mac",
      "demo.hintReadyFmt": "準備廣播至 {n} 部 Mac",
      "demo.hintLiveFmt": "正在廣播至 {n} 部 Mac",
      "demo.hintLockedFmt": "已鎖定 {n} 部屏幕",
      "demo.hintLiveLockedFmt": "正在廣播至 {n} 部 Mac · 已鎖定 {n} 部屏幕",
      "price.eyebrow": "定價",
      "price.title": "簡單定價，沒有驚喜。",
      "price.sub": "在本頁即時取得 License Key，於 App 輸入即可解鎖 Pro。附送 7 天免費試用。",
      "price.freeName": "免費版",
      "price.freeDesc": "廣播所需的一切",
      "price.freePer": "· 永久免費",
      "price.popular": "熱門",
      "price.freeBtn": "免費下載",
      "price.f1": "即時屏幕廣播（高清）",
      "price.f2": "一對多串流（支援多達 50 台）",
      "price.f3": "專注鎖定與遠端指令",
      "price.f4": "檔案清理（DELETE 確認保護）",
      "price.f5": "一鍵自動更新與 Homebrew",
      "price.proName": "Pro",
      "price.proDesc": "解鎖全部功能",
      "price.monthly": "/ 月",
      "price.trial": "7 天免費試用 · 隨時取消",
      "price.p1": "包含免費版全部功能",
      "price.p2": "穩定輕量化原生核心",
      "price.p3": "新功能優先體驗",
      "price.p4": "優先技術支援",
      "price.p5": "每月 License Key，離線驗證解鎖",
      "price.proBtn": "取得 Pro",
      "price.schoolName": "學校",
      "price.schoolDesc": "全校部署方案",
      "price.custom": "自訂",
      "price.schoolPer": "批量定價 · 聯絡我們",
      "price.s1": "包含 Pro 全部功能",
      "price.s2": "不限教師人數",
      "price.s3": "多課室部署支援",
      "price.s4": "專屬部署與技術支援",
      "price.schoolBtn": "聯絡我們",
      "price.note": "Pro 每月 US$12.99，附 7 天免費試用。付款渠道即將上線；目前可於本頁即時生成測試 License Key。",
      "key.title": "取得你的 Pro License Key",
      "key.sub": "輸入管理員 Key 與電郵，即時生成 License Key。貼到 App 即可解鎖 Pro。",
      "key.emailPlaceholder": "you@example.com",
      "key.adminPlaceholder": "管理員 Key（開發者）",
      "key.m1": "1 個月",
      "key.m3": "3 個月",
      "key.m6": "6 個月",
      "key.m12": "12 個月",
      "key.genBtn": "生成 License Key",
      "key.err": "請輸入有效電郵地址。",
      "key.errAdmin": "需要管理員 Key 才能生成。",
      "key.errServer": "生成失敗，請稍後再試。",
      "key.resultLabel": "你的 License Key",
      "key.copy": "複製",
      "key.copied": "已複製！",
      "dl.eyebrow": "下載",
      "dl.title": "隨時就緒，立即開課。",
      "dl.sub": "兩個輕巧 App，串起整個課室。選擇「穩定版」享受純畫面廣播，或選擇「Alpha 版」啟用 48 kHz 系統聲音與 1→2 兩級中繼廣播。",
      "dl.channelStable": "穩定版 · 純畫面",
      "dl.channelAlpha": "Alpha 版 · 聲音 + 1→2 中繼",
      "dl.descStable": "課室首選 · 高清螢幕廣播、專注鎖屏與遠端管理指令",
      "dl.descAlpha": "SoundCast v2 48 kHz 音訊 + 1→2 兩級中繼分發（主通道鎖定 ≥1080p，次通道智慧降規 720p）",
      "dl.forTeachers": "教師端",
      "dl.teacherDesc": "課室主控台。自動探索學生機、即時廣播畫面與聲音，並從單一視窗下發指令。",
      "dl.tf1": "即時螢幕廣播與多段畫質切換",
      "dl.tf2": "全螢幕專注鎖定與遠端控制指令",
      "dl.tf3": "Bonjour 零設定自動發現",
      "dl.tf3Alpha": "48 kHz SoundCast v2 聲音 + 1→2 雙流中繼",
      "dl.forStudents": "學生端",
      "dl.studentDesc": "課室接收端。自動全螢幕呈現廣播內容、執行遠端指令並維持課堂專注。",
      "dl.sf1": "全螢幕硬體解碼廣播接收",
      "dl.sf2": "Kiosk 專注鎖屏與 ⌘⇧U 緊急解鎖",
      "dl.sf3": "支援開機自動啟動",
      "dl.sf3Alpha": "48 kHz 音畫同步 + 支援 --relay 中繼分發模式",
      "dl.teacherBtnStable": "下載教師端（穩定版）",
      "dl.teacherBtnAlpha": "下載教師端（Alpha 聲音版）",
      "dl.studentBtnStable": "下載學生端（穩定版）",
      "dl.studentBtnAlpha": "下載學生端（Alpha 聲音版）",
      "dl.metaStable": "v1.5.14 · 穩定版 · Apple 晶片 · macOS 14+",
      "dl.metaAlpha": "v1.5.14-alpha · 含聲音 + 1→2 中繼 · Apple 晶片 · macOS 14+",
      "dl.historyTitle": "歷史版本與下載紀錄",
      "dl.historySub": "瀏覽並下載所有 Alpha、Stable、Delta 與 Beta 歷史發行版本。",
      "dl.filterAll": "全部",
      "dl.teacherDmg": "教師端 DMG",
      "dl.studentDmg": "學生端 DMG",
      "dl.releaseNotes": "版本說明",
      "dl.altAudioPrefix": "需要同步廣播系統聲音？",
      "dl.altTeacherAlpha": "下載教師端 Alpha 版 (DMG) →",
      "dl.altStudentAlpha": "下載學生端 Alpha 版 (DMG) →",
      "dl.altVideoPrefix": "只需要純畫面廣播？",
      "dl.altTeacherStable": "下載教師端穩定版 (DMG) →",
      "dl.altStudentStable": "下載學生端穩定版 (DMG) →",
      "dl.copy": "複製",
      "dl.copied": "已複製！",
      "dl.note1Title": "首次開啟",
      "dl.note1Body": "macOS 首次啟動可能詢問安全性確認：對 App 按右鍵 →「打開」，並允許所需權限即可。",
      "dl.note2Title": "系統權限",
      "dl.note2Body": "教師端需授權「螢幕與系統音訊錄製」；學生端需授權「輔助使用」以支援鎖屏與攔截快捷鍵。",
      "dl.note3Title": "其他連結",
      "dl.allReleases": "所有版本",
      "dl.archiveTitle": "所有歷史版本",
      "dl.archiveSub": "完整版本清單。原始碼 ZIP 一律可下載；仍有保留安裝檔的版本可直接下載 DMG。",
      "dl.archiveRowHint": "原始碼可從 GitHub 對應 tag 下載；DMG 僅保留部分版本。",
      "dl.sourceZip": "原始碼 ZIP",
      "dl.sourceOnly": "僅原始碼",
      "dl.viewAllTags": "查看所有 tag ↗",
      "footer.ctaTitle": "一個畫面，送達每一部 Mac。",
      "footer.ctaBtn": "下載 FocusIn"
    },
    "zh-Hans": {
      "nav.langLabel": "语言：",
      "nav.demo": "在线演示",
      "nav.features": "功能",
      "nav.focus": "专注锁定",
      "nav.pricing": "定价",
      "nav.faq": "常见问题",
      "nav.download": "下载",
      "nav.cta": "下载",
      "nav.github": "访问 GitHub ↗",
      "hero.announce": "FocusIn 1.5.12 · 稳定版与 Alpha 音频广播版同步发布",
      "hero.title": "一个屏幕，<br><span class=\"text-gradient\">广播到每台 Mac。</span>",
      "hero.sub": "FocusIn 将你的 Mac 变成实时课堂广播工作室。在局域网内将屏幕瞬间广播给所有学生机，一键锁定全屏并下发指令 —— 无需外接硬件、无需账号、无需云端。",
      "hero.dl": "下载 Mac 版",
      "hero.demo": "体验在线演示",
      "hero.note": "免费 · macOS 14 或更高 · 原生支持 Apple 芯片",
      "demo.eyebrow": "在线演示",
      "demo.h2": "整个教室。<br><span class=\"text-gradient\">触手可及。</span>",
      "demo.sub": "这是一个真实的 FocusIn 教师端模拟环境。点击开始广播、切换画质、开启音频或锁定屏幕 —— 一切即时响应，无需安装。",
      "demo.online": "在线",
      "demo.all": "全部学生",
      "demo.bonjour": "Bonjour 自动发现已就绪",
      "demo.quality": "画质",
      "demo.latency": "延迟",
      "demo.bitrate": "码率",
      "demo.previewTitle": "屏幕预览",
      "demo.lessonLabel": "今日课程",
      "demo.lessonTitle": "水循环",
      "demo.lessonSub": "蒸发 · 凝结 · 降水",
      "demo.start": "开始广播",
      "demo.stop": "停止广播",
      "demo.lock": "锁定屏幕",
      "demo.unlock": "解锁屏幕",
      "demo.audio": "音频",
      "demo.connected": "已连接",
      "demo.connectedSub": "台局域网内的 Mac",
      "demo.avgLatency": "平均延迟",
      "demo.streamHead": "串流状态",
      "demo.res": "分辨率",
      "demo.trans": "传输",
      "demo.net": "网络",
      "demo.local": "本地局域网",
      "demo.students": "学生端",
      "demo.clickHint": "点击任意屏幕以加入或移出广播",
      "demo.activity": "动态日志",
      "demo.reset": "重置演示",
      "demo.caption": "真实交互模拟，非录屏视频。所有控件均可实时操作。",
      "demo.statusReady": "就绪",
      "demo.statusLive": "广播中",
      "demo.statusLocked": "已锁定",
      "demo.statusLiveLocked": "广播中 · 已锁定",
      "demo.previewBadge": "预览",
      "demo.liveBadge": "直播",
      "demo.tileReady": "就绪",
      "demo.tileLive": "直播",
      "demo.tileLocked": "已锁定",
      "demo.tileOff": "未选",
      "demo.selectedFmt": "已选 {n} 台",
      "demo.hintEmpty": "请先选择至少一台 Mac",
      "demo.hintReadyFmt": "准备广播至 {n} 台 Mac",
      "demo.hintLiveFmt": "正在广播至 {n} 台 Mac",
      "demo.hintLockedFmt": "已锁定 {n} 台屏幕",
      "demo.hintLiveLockedFmt": "正在广播至 {n} 台 Mac · 已锁定 {n} 台屏幕",
      "price.eyebrow": "定价",
      "price.title": "简单定价，没有意外。",
      "price.sub": "在本页即时获取 License Key，在 App 中输入即可解锁 Pro。附赠 7 天免费试用。",
      "price.freeName": "免费版",
      "price.freeDesc": "广播所需的一切",
      "price.freePer": "· 永久免费",
      "price.popular": "热门",
      "price.freeBtn": "免费下载",
      "price.f1": "实时屏幕广播（高清）",
      "price.f2": "一对多串流（支持多达 50 台）",
      "price.f3": "专注锁定与远程指令",
      "price.f4": "文件清理（DELETE 确认保护）",
      "price.f5": "一键自动更新与 Homebrew",
      "price.proName": "Pro",
      "price.proDesc": "解锁全部功能",
      "price.monthly": "/ 月",
      "price.trial": "7 天免费试用 · 随时取消",
      "price.p1": "包含免费版全部功能",
      "price.p2": "稳定轻量化原生核心",
      "price.p3": "新功能优先体验",
      "price.p4": "优先技术支持",
      "price.p5": "每月 License Key，离线验证解锁",
      "price.proBtn": "获取 Pro",
      "price.schoolName": "学校",
      "price.schoolDesc": "全校部署方案",
      "price.custom": "自定义",
      "price.schoolPer": "批量定价 · 联系我们",
      "price.s1": "包含 Pro 全部功能",
      "price.s2": "不限教师人数",
      "price.s3": "多教室部署支持",
      "price.s4": "专属部署与技术支持",
      "price.schoolBtn": "联系我们",
      "price.note": "Pro 每月 US$12.99，附 7 天免费试用。支付渠道即将上线；目前可在本页即时生成测试 License Key。",
      "key.title": "获取你的 Pro License Key",
      "key.sub": "输入管理员 Key 与邮箱，即时生成 License Key。粘贴到 App 即可解锁 Pro。",
      "key.emailPlaceholder": "you@example.com",
      "key.adminPlaceholder": "管理员 Key（开发者）",
      "key.m1": "1 个月",
      "key.m3": "3 个月",
      "key.m6": "6 个月",
      "key.m12": "12 个月",
      "key.genBtn": "生成 License Key",
      "key.err": "请输入有效邮箱地址。",
      "key.errAdmin": "需要管理员 Key 才能生成。",
      "key.errServer": "生成失败，请稍后重试。",
      "key.resultLabel": "你的 License Key",
      "key.copy": "复制",
      "key.copied": "已复制！",
      "dl.eyebrow": "下载",
      "dl.title": "随时就绪，即刻开课。",
      "dl.sub": "两个轻巧 App，连接整间教室。选择「稳定版」体验纯净视频广播，或选择「Alpha 版」开启 48 kHz 系统音频与 1→2 两级中继广播。",
      "dl.channelStable": "稳定版 · 纯画面",
      "dl.channelAlpha": "Alpha 版 · 音频 + 1→2 中继",
      "dl.descStable": "课堂首选 · 高清屏幕广播、专注锁屏与远程控制指令",
      "dl.descAlpha": "SoundCast v2 48 kHz 音频 + 1→2 两级中继分发（主通道锁定 ≥1080p，次通道智能降规 720p）",
      "dl.forTeachers": "教师端",
      "dl.teacherDesc": "课堂主控台。自动发现学生机、实时广播画面与声音，并从单一窗口下发指令。",
      "dl.tf1": "实时屏幕广播与多档画质切换",
      "dl.tf2": "全屏专注锁定与远程控制指令",
      "dl.tf3": "Bonjour 零配置自动发现",
      "dl.tf3Alpha": "48 kHz SoundCast v2 音频 + 1→2 双流中继",
      "dl.forStudents": "学生端",
      "dl.studentDesc": "课堂接收端。自动全屏呈现广播内容、执行远程指令并保持课堂专注。",
      "dl.sf1": "全屏硬件解码广播接收",
      "dl.sf2": "Kiosk 专注锁屏与 ⌘⇧U 紧急解锁",
      "dl.sf3": "支持开机自动启动",
      "dl.sf3Alpha": "48 kHz 音画同步 + 支持 --relay 中继分发模式",
      "dl.teacherBtnStable": "下载教师端（稳定版）",
      "dl.teacherBtnAlpha": "下载教师端（Alpha 音频版）",
      "dl.studentBtnStable": "下载学生端（稳定版）",
      "dl.studentBtnAlpha": "下载学生端（Alpha 音频版）",
      "dl.metaStable": "v1.5.14 · 稳定版 · Apple 芯片 · macOS 14+",
      "dl.metaAlpha": "v1.5.14-alpha · 含音频 + 1→2 中继 · Apple 芯片 · macOS 14+",
      "dl.historyTitle": "历史版本与下载记录",
      "dl.historySub": "浏览并下载所有 Alpha、Stable、Delta 与 Beta 历史发行版本。",
      "dl.filterAll": "全部",
      "dl.teacherDmg": "教师端 DMG",
      "dl.studentDmg": "学生端 DMG",
      "dl.releaseNotes": "版本说明",
      "dl.altAudioPrefix": "需要同步广播系统声音？",
      "dl.altTeacherAlpha": "下载教师端 Alpha 版 (DMG) →",
      "dl.altStudentAlpha": "下载学生端 Alpha 版 (DMG) →",
      "dl.altVideoPrefix": "只需要纯画面广播？",
      "dl.altTeacherStable": "下载教师端稳定版 (DMG) →",
      "dl.altStudentStable": "下载学生端稳定版 (DMG) →",
      "dl.copy": "复制",
      "dl.copied": "已复制！",
      "dl.note1Title": "首次启动",
      "dl.note1Body": "macOS 首次打开可能提示安全性确认：右键点击 App →「打开」，并允许所需权限即可。",
      "dl.note2Title": "系统权限",
      "dl.note2Body": "教师端需授权「录屏与系统录音」；学生端需授权「辅助功能」以支持锁屏与快捷键拦截。",
      "dl.note3Title": "更多链接",
      "dl.allReleases": "所有版本",
      "dl.archiveTitle": "所有历史版本",
      "dl.archiveSub": "完整版本清单。源代码 ZIP 一律可下载；仍保留安装包的版本可直接下载 DMG。",
      "dl.archiveRowHint": "源代码可从 GitHub 对应 tag 下载；DMG 仅保留部分版本。",
      "dl.sourceZip": "源代码 ZIP",
      "dl.sourceOnly": "仅源代码",
      "dl.viewAllTags": "查看所有 tag ↗",
      "footer.ctaTitle": "一个屏幕，广播到每台 Mac。",
      "footer.ctaBtn": "下载 FocusIn"
    }
  };

  const defaultStrings = {
    "demo.start": "Start broadcast",
    "demo.stop": "Stop broadcast",
    "demo.lock": "Lock screens",
    "demo.unlock": "Unlock screens",
    "demo.statusReady": "Ready",
    "demo.statusLive": "Broadcasting",
    "demo.statusLocked": "Locked",
    "demo.statusLiveLocked": "Broadcasting · Locked",
    "demo.previewBadge": "Preview",
    "demo.liveBadge": "LIVE",
    "demo.tileReady": "Ready",
    "demo.tileLive": "Live",
    "demo.tileLocked": "Locked",
    "demo.tileOff": "Off",
    "demo.selectedFmt": "{n} selected",
    "demo.hintEmpty": "Select a Mac to begin",
    "demo.hintReadyFmt": "Ready to broadcast to {macs}",
    "demo.hintLiveFmt": "Broadcasting to {macs}",
    "demo.hintLockedFmt": "{screens} locked",
    "demo.hintLiveLockedFmt": "Broadcasting to {macs} · {screens} locked",
    "key.err": "Please enter a valid email address.",
    "key.errAdmin": "Admin key is required to generate a license.",
    "key.errServer": "Failed to generate key. Please try again later.",
    "key.copied": "Copied!",
    "dl.descStable": "Recommended for classrooms · Video broadcast, Focus Lock & remote commands",
    "dl.descAlpha": "SoundCast v2 48 kHz Audio + 1→2 Relay Distribution (Primary ≥1080p protected, Secondary 720p adaptive)",
    "dl.tf3": "Bonjour auto-discovery",
    "dl.tf3Alpha": "48 kHz SoundCast v2 audio + 1→2 dual-stream relay",
    "dl.sf3": "Launch at login",
    "dl.sf3Alpha": "48 kHz audio sync & --relay forwarding mode",
    "dl.teacherBtnStable": "Download Teacher",
    "dl.teacherBtnAlpha": "Download Teacher Alpha",
    "dl.studentBtnStable": "Download Student",
    "dl.studentBtnAlpha": "Download Student Alpha",
    "dl.metaStable": "v1.5.14 · Stable · Apple silicon · macOS 14+",
    "dl.metaAlpha": "v1.5.14-alpha · Audio + 1→2 Relay · Apple silicon · macOS 14+",
    "dl.historyTitle": "Version History",
    "dl.historySub": "Browse and download any release across Alpha, Stable, Delta, and Beta channels.",
    "dl.filterAll": "All",
    "dl.teacherDmg": "Teacher DMG",
    "dl.studentDmg": "Student DMG",
    "dl.releaseNotes": "Notes",
    "dl.altAudioPrefix": "Need system audio?",
    "dl.altTeacherAlpha": "Get Teacher Alpha (DMG) →",
    "dl.altStudentAlpha": "Get Student Alpha (DMG) →",
    "dl.altVideoPrefix": "Video-only classroom?",
    "dl.altTeacherStable": "Get Teacher Stable (DMG) →",
    "dl.altStudentStable": "Get Student Stable (DMG) →",
    "dl.copy": "Copy",
    "dl.copied": "Copied!",
    "dl.archiveTitle": "All historical versions",
    "dl.archiveSub": "Every tagged build. Source archives are always available; DMG installers are provided for versions we still host.",
    "dl.archiveRowHint": "Source is available from the matching GitHub tag; DMG installers are kept for selected versions.",
    "dl.sourceZip": "Source ZIP",
    "dl.sourceOnly": "Source only",
    "dl.viewAllTags": "View all tags ↗"
  };

  $$('[data-i18n]').forEach((el) => {
    defaultStrings[el.dataset.i18n] = el.innerHTML;
  });
  $$('[data-i18n-placeholder]').forEach((el) => {
    defaultStrings[el.dataset.i18nPlaceholder] = el.getAttribute('placeholder') || '';
  });

  function currentLang() {
    const lang = document.documentElement.lang;
    return (lang === 'zh-Hant' || lang === 'zh-Hans') ? lang : 'en';
  }

  function i18nOf(key) {
    const lang = currentLang();
    if (lang !== 'en' && DICT[lang] && DICT[lang][key] !== undefined) {
      return DICT[lang][key];
    }
    return defaultStrings[key] !== undefined ? defaultStrings[key] : key;
  }

  let refreshDemoUI = null;
  let refreshDownloadUI = null;
  let refreshHistoryUI = null;
  let refreshAllVersionsUI = null;

  /* ------------------------------------------------------------------
     Header: scroll state, progress bar, mobile menu
  ------------------------------------------------------------------ */
  const header = $('#siteHeader');
  const progress = $('#scrollProgress');
  const menuToggle = $('#menuToggle');
  const mobileMenu = $('#mobileMenu');
  let scrollTicking = false;

  function onScroll() {
    const y = window.scrollY || window.pageYOffset;
    header?.classList.toggle('is-scrolled', y > 8);
    if (progress) {
      const docHeight = document.documentElement.scrollHeight - window.innerHeight;
      const ratio = docHeight > 0 ? clamp(y / docHeight, 0, 1) : 0;
      progress.style.transform = `scaleX(${ratio})`;
    }
    scrollTicking = false;
  }

  window.addEventListener('scroll', () => {
    if (!scrollTicking) {
      scrollTicking = true;
      requestAnimationFrame(onScroll);
    }
  }, { passive: true });
  onScroll();

  function setMenu(open) {
    if (!menuToggle || !mobileMenu) return;
    menuToggle.setAttribute('aria-expanded', String(open));
    menuToggle.setAttribute('aria-label', open ? 'Close menu' : 'Open menu');
    mobileMenu.classList.toggle('is-open', open);
  }

  menuToggle?.addEventListener('click', () => {
    setMenu(menuToggle.getAttribute('aria-expanded') !== 'true');
  });

  $$('#mobileMenu a').forEach((link) => {
    link.addEventListener('click', () => setMenu(false));
  });

  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') setMenu(false);
  });

  window.addEventListener('resize', () => {
    if (window.innerWidth > 860) setMenu(false);
  }, { passive: true });

  /* ------------------------------------------------------------------
     Scroll reveal
  ------------------------------------------------------------------ */
  const revealItems = $$('[data-reveal]');
  if (prefersReduced() || !('IntersectionObserver' in window)) {
    revealItems.forEach((item) => item.classList.add('is-visible'));
  } else {
    const revealObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          entry.target.classList.add('is-visible');
          revealObserver.unobserve(entry.target);
        }
      });
    }, { threshold: 0.08, rootMargin: '0px 0px -6% 0px' });

    revealItems.forEach((item) => revealObserver.observe(item));
  }

  /* ------------------------------------------------------------------
     Hero stats counters
  ------------------------------------------------------------------ */
  const statsBlock = $('.hero-stats');
  const counters = $$('[data-count]');
  let countersPlayed = false;

  function animateCounter(el) {
    const target = Number(el.dataset.count || 0);
    if (prefersReduced() || target === 0) {
      el.textContent = String(target);
      return;
    }
    const duration = 1300;
    const start = performance.now();
    const tick = (now) => {
      const t = clamp((now - start) / duration, 0, 1);
      const eased = 1 - Math.pow(1 - t, 3);
      el.textContent = String(Math.round(target * eased));
      if (t < 1) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  }

  if (statsBlock && 'IntersectionObserver' in window) {
    const statsObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting && !countersPlayed) {
          countersPlayed = true;
          counters.forEach(animateCounter);
          statsObserver.disconnect();
        }
      });
    }, { threshold: 0.35 });
    statsObserver.observe(statsBlock);
  } else {
    counters.forEach(animateCounter);
  }

  /* ------------------------------------------------------------------
     Nav scroll spy
  ------------------------------------------------------------------ */
  const navLinks = $$('.nav-links a[href^="#"]');
  const spySections = navLinks
    .map((link) => $(link.getAttribute('href')))
    .filter(Boolean);

  if (spySections.length && 'IntersectionObserver' in window) {
    const visibleIds = new Set();
    const updateActiveNav = () => {
      let currentId = null;
      for (const section of spySections) {
        if (visibleIds.has(section.id)) {
          currentId = section.id;
          break;
        }
      }
      navLinks.forEach((link) => {
        const matches = currentId && link.getAttribute('href') === `#${currentId}`;
        link.classList.toggle('is-active', Boolean(matches));
      });
    };

    const spy = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          visibleIds.add(entry.target.id);
        } else {
          visibleIds.delete(entry.target.id);
        }
      });
      updateActiveNav();
    }, { rootMargin: '-20% 0px -60% 0px', threshold: 0 });

    spySections.forEach((section) => spy.observe(section));
  }

  /* ------------------------------------------------------------------
     Hero parallax (ultra-low GPU 2D micro-offset)
  ------------------------------------------------------------------ */
  const hero = $('.hero');
  const heroStage = $('#heroStage');
  let parallaxFrame = 0;
  let pointer = { x: 0, y: 0 };

  function applyParallax() {
    if (!heroStage) return;
    const tx = pointer.x * 8;
    const ty = pointer.y * 6;
    heroStage.style.transform = `translate3d(${tx}px, ${ty}px, 0)`;
    parallaxFrame = 0;
  }

  if (hero && heroStage && finePointer.matches && !prefersReduced()) {
    hero.addEventListener('pointermove', (event) => {
      const rect = hero.getBoundingClientRect();
      pointer = {
        x: clamp(((event.clientX - rect.left) / rect.width - 0.5) * 2, -1, 1),
        y: clamp(((event.clientY - rect.top) / rect.height - 0.5) * 2, -1, 1)
      };
      if (!parallaxFrame) parallaxFrame = requestAnimationFrame(applyParallax);
    }, { passive: true });

    hero.addEventListener('pointerleave', () => {
      pointer = { x: 0, y: 0 };
      if (!parallaxFrame) parallaxFrame = requestAnimationFrame(applyParallax);
    });
  }

  /* ------------------------------------------------------------------
     Hero background orbs: pause animations when off-screen to save CPU/GPU
  ------------------------------------------------------------------ */
  const orbs = $$('.orb');
  if (hero && orbs.length && 'IntersectionObserver' in window && !prefersReduced()) {
    const orbObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        orbs.forEach((orb) => orb.classList.toggle('orb-play', entry.isIntersecting));
      });
    }, { threshold: 0.05 });
    orbObserver.observe(hero);
  } else {
    orbs.forEach((orb) => orb.classList.add('orb-play'));
  }

  /* ------------------------------------------------------------------
     Bento card spotlight
  ------------------------------------------------------------------ */
  $$('.bento-card').forEach((card) => {
    card.addEventListener('pointermove', (event) => {
      const rect = card.getBoundingClientRect();
      card.style.setProperty('--mx', `${event.clientX - rect.left}px`);
      card.style.setProperty('--my', `${event.clientY - rect.top}px`);
    }, { passive: true });
  });

  /* ------------------------------------------------------------------
     Steps line
  ------------------------------------------------------------------ */
  const steps = $('#steps');
  if (steps && 'IntersectionObserver' in window) {
    const stepsObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          steps.classList.add('is-visible');
          stepsObserver.disconnect();
        }
      });
    }, { threshold: 0.25 });
    stepsObserver.observe(steps);
  } else {
    steps?.classList.add('is-visible');
  }

  /* ------------------------------------------------------------------
     Focus lock demonstration
  ------------------------------------------------------------------ */
  const focusVisual = $('#focusVisual');
  const replayLock = $('#replayLock');

  function showLock() {
    if (!focusVisual) return;
    focusVisual.classList.add('is-locked');
  }

  if (focusVisual && 'IntersectionObserver' in window && !prefersReduced()) {
    const lockObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) showLock();
      });
    }, { threshold: 0.38 });
    lockObserver.observe(focusVisual);
  } else {
    showLock();
  }

  replayLock?.addEventListener('click', () => {
    if (!focusVisual) return;
    focusVisual.classList.remove('is-locked');
    void focusVisual.offsetWidth;
    window.setTimeout(showLock, 120);
  });

  /* ------------------------------------------------------------------
     FAQ accordion
  ------------------------------------------------------------------ */
  $$('.faq-item').forEach((item) => {
    const button = $('.faq-q', item);
    button?.addEventListener('click', () => {
      const open = item.classList.toggle('is-open');
      button.setAttribute('aria-expanded', String(open));
    });
  });

  /* ------------------------------------------------------------------
     Shared Toast Helper
  ------------------------------------------------------------------ */
  const toast = $('#toast');
  let toastTimer = 0;

  function toastMessage(message) {
    if (!toast) return;
    window.clearTimeout(toastTimer);
    toast.textContent = message;
    toast.classList.add('is-visible');
    toastTimer = window.setTimeout(() => toast.classList.remove('is-visible'), 2400);
  }

  /* ------------------------------------------------------------------
     Live Demo State Machine
  ------------------------------------------------------------------ */
  const demoApp = $('#demoApp');
  const deviceList = $('#deviceList');
  const studentGrid = $('#studentGrid');
  const selectAll = $('#selectAll');
  const selectedCountLabel = $('#selectedCountLabel');
  const onlineCount = $('#onlineCount');
  const demoStatus = $('#demoStatus');
  const broadcastToggle = $('#broadcastToggle');
  const broadcastLabel = $('#broadcastLabel');
  const broadcastIcon = $('#broadcastIcon');
  const lockToggle = $('#lockToggle');
  const lockLabel = $('#lockLabel');
  const audioToggle = $('#audioToggle');
  const qualityGroup = $('#qualityGroup');
  const avgLatency = $('#avgLatency');
  const latencyStat = $('#latencyStat');
  const fpsReadout = $('#fpsReadout');
  const bitrateReadout = $('#bitrateReadout');
  const resolutionReadout = $('#resolutionReadout');
  const connectedStat = $('#connectedStat');
  const demoTimer = $('#demoTimer');
  const selectedHint = $('#selectedHint');
  const demoLiveBadge = $('#demoLiveBadge');
  const demoLog = $('#demoLog');
  const resetDemo = $('#resetDemo');

  if (demoApp && deviceList && studentGrid) {
    const DEVICES = [
      { id: '01', name: 'iMac 01', student: 'Ava', baseline: 12 },
      { id: '02', name: 'iMac 02', student: 'Leo', baseline: 14 },
      { id: '03', name: 'iMac 03', student: 'Mia', baseline: 11 },
      { id: '04', name: 'iMac 04', student: 'Noah', baseline: 18 },
      { id: '05', name: 'iMac 05', student: 'Iris', baseline: 22 },
      { id: '06', name: 'iMac 06', student: 'Kai', baseline: 16 }
    ];

    const QUALITY = {
      auto: { label: 'Auto', fps: 30, resolution: 'Native', bitrate: 'Adaptive' },
      low: { label: 'Low', fps: 24, resolution: '720p', bitrate: '1.2 Mbps' },
      medium: { label: 'Mid', fps: 30, resolution: '1080p', bitrate: '2.8 Mbps' },
      high: { label: 'High', fps: 30, resolution: 'Native', bitrate: '5.4 Mbps' }
    };

    const state = {
      devices: DEVICES.map((device) => ({ ...device, selected: true, latency: device.baseline })),
      broadcasting: false,
      locked: false,
      audio: false,
      quality: 'auto',
      startedAt: 0,
      elapsed: 0,
      latencyHistory: [],
      timerId: 0,
      latencyId: 0
    };

    function plural(n, singular, pluralForm) {
      return `${n} ${n === 1 ? singular : (pluralForm || `${singular}s`)}`;
    }

    function formatDemoHint(key, count) {
      return i18nOf(key)
        .replace(/\{n\}/g, String(count))
        .replace(/\{macs\}/g, plural(count, 'Mac'))
        .replace(/\{screens\}/g, plural(count, 'screen'));
    }

    function formatTime(seconds) {
      const mins = Math.floor(seconds / 60).toString().padStart(2, '0');
      const secs = Math.floor(seconds % 60).toString().padStart(2, '0');
      return `${mins}:${secs}`;
    }

    function iconMarkup(type) {
      if (type === 'stop') {
        return '<svg viewBox="0 0 24 24"><rect x="6" y="6" width="12" height="12" rx="1.5" fill="currentColor" stroke="none"/></svg>';
      }
      return '<svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z" fill="currentColor" stroke="none"/></svg>';
    }

    const deviceIcon = '<svg viewBox="0 0 24 24"><rect x="2" y="4" width="20" height="13" rx="2"/><path d="M8 21h8M12 17v4"/></svg>';
    const checkIcon = '<svg viewBox="0 0 24 24"><path d="m5 12 4.5 4.5L19 7"/></svg>';
    const lockIcon = '<svg viewBox="0 0 24 24"><rect x="4" y="10" width="16" height="11" rx="3"/><path d="M8 10V7a4 4 0 0 1 8 0v3"/></svg>';

    function renderDevices() {
      deviceList.innerHTML = state.devices.map((device) => `
        <button type="button" class="device-row" data-id="${device.id}" aria-pressed="true">
          <span class="device-check" aria-hidden="true">${checkIcon}</span>
          <span class="device-icon" aria-hidden="true">${deviceIcon}</span>
          <span class="device-info"><strong>${device.name}</strong><small>${device.student} · Online</small></span>
          <span class="device-latency">${device.latency} ms</span>
          <span class="device-lock" aria-hidden="true">${lockIcon}</span>
        </button>
      `).join('');
    }

    function renderTiles() {
      studentGrid.innerHTML = state.devices.map((device) => `
        <button type="button" class="student-tile" data-id="${device.id}" aria-pressed="true">
          <span class="tile-top">
            <span class="tile-status" aria-hidden="true"></span>
            <span class="tile-name">${device.name}</span>
            <span class="tile-state">Ready</span>
          </span>
          <span class="tile-screen">
            <span class="tile-mirror" aria-hidden="true"></span>
            <span class="tile-lock" aria-hidden="true">${lockIcon}<span class="tile-lock-text">Locked</span></span>
          </span>
          <span class="tile-foot">
            <span class="tile-latency">${device.latency} ms</span>
            <span class="tile-quality">Native</span>
          </span>
        </button>
      `).join('');

      const previewSlide = $('#previewSlide');
      if (previewSlide) {
        $$('.tile-mirror', studentGrid).forEach((mirror) => {
          const clone = previewSlide.cloneNode(true);
          clone.removeAttribute('id');
          mirror.appendChild(clone);
        });
      }
    }

    function selectedDevices() {
      return state.devices.filter((device) => device.selected);
    }

    function averageLatency() {
      const selected = selectedDevices();
      if (!selected.length) return 0;
      return Math.round(selected.reduce((sum, device) => sum + device.latency, 0) / selected.length);
    }

    function updateButtons() {
      if (broadcastToggle) {
        broadcastToggle.classList.toggle('is-on', state.broadcasting);
        broadcastToggle.setAttribute('aria-pressed', String(state.broadcasting));
      }
      if (broadcastLabel) broadcastLabel.textContent = i18nOf(state.broadcasting ? 'demo.stop' : 'demo.start');
      if (broadcastIcon) broadcastIcon.innerHTML = iconMarkup(state.broadcasting ? 'stop' : 'play');
      if (lockToggle) {
        lockToggle.classList.toggle('is-on', state.locked);
        lockToggle.setAttribute('aria-pressed', String(state.locked));
      }
      if (lockLabel) lockLabel.textContent = i18nOf(state.locked ? 'demo.unlock' : 'demo.lock');
      if (audioToggle) {
        audioToggle.classList.toggle('is-on', state.audio);
        audioToggle.setAttribute('aria-pressed', String(state.audio));
      }
    }

    function updateQuality() {
      const config = QUALITY[state.quality];
      $$('button[data-quality]', qualityGroup || document).forEach((button) => {
        const active = button.dataset.quality === state.quality;
        button.classList.toggle('is-active', active);
        button.setAttribute('aria-pressed', String(active));
      });
      if (fpsReadout) fpsReadout.textContent = String(config.fps);
      if (bitrateReadout) bitrateReadout.textContent = config.bitrate;
      if (resolutionReadout) resolutionReadout.textContent = config.resolution;
    }

    function updateTiles() {
      $$('.student-tile', studentGrid).forEach((tile) => {
        const device = state.devices.find((item) => item.id === tile.dataset.id);
        if (!device) return;
        const isLive = state.broadcasting && device.selected;
        const isLocked = state.locked && device.selected;
        tile.classList.toggle('is-selected', device.selected);
        tile.classList.toggle('is-live', isLive);
        tile.classList.toggle('is-locked', isLocked);
        tile.setAttribute('aria-pressed', String(device.selected));
        tile.setAttribute('aria-label', `${device.name}, ${device.student}, ${device.selected ? 'included' : 'excluded'}${isLive ? ', live' : ''}${isLocked ? ', locked' : ''}`);

        const stateLabel = $('.tile-state', tile);
        if (stateLabel) {
          if (isLocked) stateLabel.textContent = i18nOf('demo.tileLocked');
          else if (isLive) stateLabel.textContent = i18nOf('demo.tileLive');
          else if (device.selected) stateLabel.textContent = i18nOf('demo.tileReady');
          else stateLabel.textContent = i18nOf('demo.tileOff');
        }
        const lockText = $('.tile-lock-text', tile);
        if (lockText) lockText.textContent = i18nOf('demo.tileLocked');
        const latencyLabel = $('.tile-latency', tile);
        if (latencyLabel) latencyLabel.textContent = `${device.latency} ms`;
        const qualityLabel = $('.tile-quality', tile);
        if (qualityLabel) qualityLabel.textContent = QUALITY[state.quality].resolution;
      });
    }

    function updateDeviceRows() {
      $$('.device-row', deviceList).forEach((row) => {
        const device = state.devices.find((item) => item.id === row.dataset.id);
        if (!device) return;
        row.classList.toggle('is-selected', device.selected);
        row.classList.toggle('is-locked', state.locked && device.selected);
        row.setAttribute('aria-pressed', String(device.selected));
        row.setAttribute('aria-label', `${device.name}, ${device.student}, ${device.selected ? 'included' : 'excluded'}${state.locked && device.selected ? ', locked' : ''}`);
        const latency = $('.device-latency', row);
        if (latency) {
          latency.textContent = `${device.latency} ms`;
          latency.classList.toggle('is-high', device.latency > 30);
        }
      });
    }

    function updateSparkline() {
      const line = $('#latencyLine');
      const area = $('#latencyArea');
      if (!line || !area) return;

      if (!state.broadcasting || state.latencyHistory.length < 2) {
        line.setAttribute('points', '');
        area.setAttribute('d', '');
        return;
      }

      const width = 140;
      const height = 40;
      const pad = 4;
      const values = state.latencyHistory;
      const min = Math.min(...values) - 2;
      const max = Math.max(...values) + 2;
      const span = Math.max(max - min, 1);
      const points = values.map((value, index) => {
        const x = (index / (values.length - 1)) * width;
        const y = height - pad - ((value - min) / span) * (height - pad * 2);
        return `${x.toFixed(1)},${y.toFixed(1)}`;
      });
      line.setAttribute('points', points.join(' '));
      area.setAttribute('d', `M0,${height} L${points.join(' L')} L${width},${height} Z`);
    }

    function updateMetrics() {
      const selected = selectedDevices();
      const avg = state.broadcasting ? averageLatency() : 0;
      if (avgLatency) avgLatency.textContent = state.broadcasting ? `${avg} ms` : '— ms';
      if (latencyStat) latencyStat.textContent = state.broadcasting ? `${avg} ms` : '— ms';
      if (connectedStat) connectedStat.textContent = String(state.devices.length);
      if (onlineCount) onlineCount.textContent = String(state.devices.length);
      if (selectedCountLabel) {
        selectedCountLabel.textContent = formatDemoHint('demo.selectedFmt', selected.length);
      }
      if (selectAll) {
        selectAll.checked = selected.length === state.devices.length;
        selectAll.indeterminate = selected.length > 0 && selected.length < state.devices.length;
      }

      if (selectedHint) {
        if (!selected.length) selectedHint.textContent = i18nOf('demo.hintEmpty');
        else if (state.locked && state.broadcasting) selectedHint.textContent = formatDemoHint('demo.hintLiveLockedFmt', selected.length);
        else if (state.locked) selectedHint.textContent = formatDemoHint('demo.hintLockedFmt', selected.length);
        else if (state.broadcasting) selectedHint.textContent = formatDemoHint('demo.hintLiveFmt', selected.length);
        else selectedHint.textContent = formatDemoHint('demo.hintReadyFmt', selected.length);
      }

      if (demoStatus) {
        if (state.broadcasting && state.locked) demoStatus.textContent = i18nOf('demo.statusLiveLocked');
        else if (state.broadcasting) demoStatus.textContent = i18nOf('demo.statusLive');
        else if (state.locked) demoStatus.textContent = i18nOf('demo.statusLocked');
        else demoStatus.textContent = i18nOf('demo.statusReady');
      }

      if (demoTimer) demoTimer.textContent = formatTime(state.elapsed);
      if (demoLiveBadge) {
        const label = $('span', demoLiveBadge);
        if (label) label.textContent = i18nOf(state.broadcasting ? 'demo.liveBadge' : 'demo.previewBadge');
      }

      demoApp.classList.toggle('is-live', state.broadcasting);

      const eq = $('#previewEq');
      if (eq) {
        eq.style.opacity = state.audio ? '1' : '0.25';
      }

      updateQuality();
      updateButtons();
      updateTiles();
      updateDeviceRows();
      updateSparkline();
    }

    refreshDemoUI = updateMetrics;

    function updateLatencies() {
      selectedDevices().forEach((device) => {
        device.latency = clamp(device.baseline + random(-3, 5), 8, 38);
      });
      const avg = averageLatency();
      state.latencyHistory.push(avg);
      if (state.latencyHistory.length > 26) state.latencyHistory.shift();
      updateMetrics();
    }

    function startTimers() {
      window.clearInterval(state.timerId);
      window.clearInterval(state.latencyId);
      state.startedAt = Date.now() - state.elapsed * 1000;
      state.timerId = window.setInterval(() => {
        state.elapsed = Math.floor((Date.now() - state.startedAt) / 1000);
        if (demoTimer) demoTimer.textContent = formatTime(state.elapsed);
      }, 1000);
      updateLatencies();
      state.latencyId = window.setInterval(updateLatencies, 2200);
    }

    function stopTimers() {
      window.clearInterval(state.timerId);
      window.clearInterval(state.latencyId);
      state.timerId = 0;
      state.latencyId = 0;
    }

    function addLog(message, type) {
      if (!demoLog) return;
      const now = new Date();
      const time = now.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });
      const item = document.createElement('li');
      if (type) item.classList.add(`is-${type}`);
      const timeEl = document.createElement('time');
      timeEl.textContent = time;
      const dot = document.createElement('span');
      dot.className = 'log-dot';
      const text = document.createElement('span');
      text.textContent = message;
      item.append(timeEl, dot, text);
      demoLog.appendChild(item);
      while (demoLog.children.length > 30) demoLog.firstElementChild.remove();
      demoLog.scrollTop = demoLog.scrollHeight;
    }

    function toggleDevice(id) {
      const device = state.devices.find((item) => item.id === id);
      if (!device) return;
      device.selected = !device.selected;
      if (state.broadcasting) {
        addLog(`${device.name} ${device.selected ? 'joined' : 'left'} the broadcast`, device.selected ? 'good' : '');
      }
      if (!state.devices.some((item) => item.selected)) {
        toastMessage(i18nOf('demo.hintEmpty'));
      }
      updateMetrics();
    }

    function resetState(silent) {
      stopTimers();
      state.broadcasting = false;
      state.locked = false;
      state.audio = false;
      state.quality = 'auto';
      state.startedAt = 0;
      state.elapsed = 0;
      state.latencyHistory = [];
      state.devices = DEVICES.map((device) => ({ ...device, selected: true, latency: device.baseline }));
      if (demoLog) demoLog.innerHTML = '';
      addLog('Bonjour discovery complete · 6 students online', 'good');
      addLog('Ready. Select students, then start a broadcast.', '');
      updateMetrics();
      if (!silent) toastMessage('Demo reset. Ready when you are.');
    }

    deviceList.addEventListener('click', (event) => {
      const row = event.target.closest('.device-row');
      if (!row) return;
      toggleDevice(row.dataset.id);
    });

    studentGrid.addEventListener('click', (event) => {
      const tile = event.target.closest('.student-tile');
      if (!tile) return;
      toggleDevice(tile.dataset.id);
    });

    selectAll?.addEventListener('change', () => {
      const checked = selectAll.checked;
      state.devices.forEach((device) => { device.selected = checked; });
      if (state.broadcasting) {
        addLog(checked ? 'All students joined the broadcast' : 'Broadcast paused for all students', checked ? 'good' : '');
      }
      updateMetrics();
    });

    broadcastToggle?.addEventListener('click', () => {
      const selected = selectedDevices();
      if (!selected.length) {
        toastMessage(i18nOf('demo.hintEmpty'));
        selectAll?.focus();
        return;
      }
      state.broadcasting = !state.broadcasting;
      if (state.broadcasting) {
        state.startedAt = Date.now();
        state.latencyHistory = [];
        addLog(`Broadcast started · ${plural(selected.length, 'Mac')}`, 'accent');
        startTimers();
      } else {
        stopTimers();
        state.elapsed = 0;
        state.latencyHistory = [];
        addLog('Broadcast stopped', '');
      }
      updateMetrics();
    });

    lockToggle?.addEventListener('click', () => {
      const selected = selectedDevices();
      if (!selected.length) {
        toastMessage(i18nOf('demo.hintEmpty'));
        return;
      }
      state.locked = !state.locked;
      addLog(
        state.locked
          ? `Focus lock sent · ${plural(selected.length, 'screen')} locked`
          : `Focus lock released · ${plural(selected.length, 'screen')} unlocked`,
        state.locked ? 'warn' : 'good'
      );
      updateMetrics();
    });

    audioToggle?.addEventListener('click', () => {
      state.audio = !state.audio;
      addLog(
        state.audio
          ? 'SoundCast v2 enabled · 48 kHz stereo (Alpha)'
          : 'Audio stream disabled · Video only',
        state.audio ? 'good' : ''
      );
      toastMessage(state.audio ? 'Audio streaming enabled (48 kHz Alpha)' : 'Audio streaming disabled');
      updateMetrics();
    });

    qualityGroup?.addEventListener('click', (event) => {
      const button = event.target.closest('button[data-quality]');
      if (!button) return;
      const next = button.dataset.quality;
      if (!QUALITY[next] || next === state.quality) return;
      state.quality = next;
      addLog(`Quality set to ${QUALITY[next].label} · ${QUALITY[next].resolution}`, '');
      updateMetrics();
    });

    resetDemo?.addEventListener('click', () => resetState(false));

    renderDevices();
    renderTiles();
    resetState(true);

    document.addEventListener('visibilitychange', () => {
      if (document.hidden && state.broadcasting) {
        stopTimers();
      } else if (!document.hidden && state.broadcasting) {
        startTimers();
      }
    });
  }

  /* ------------------------------------------------------------------
     Download Channel Switcher (Stable v1.5.14 vs Alpha v1.5.14-alpha Audio)
  ------------------------------------------------------------------ */
  const DOWNLOAD_URLS = {
    stable: {
      teacher: '/downloads/FocusIn-Teacher.dmg',
      student: '/downloads/FocusIn-Student.dmg',
      fileTag: 'DMG'
    },
    alpha: {
      teacher: '/downloads/FocusIn-Alpha-Teacher.dmg',
      student: '/downloads/FocusIn-Alpha-Student.dmg',
      fileTag: 'ALPHA DMG'
    }
  };

  const downloadChannel = $('#downloadChannel');
  const downloadChannelDesc = $('#downloadChannelDesc');
  const dlTeacherBtn = $('#dlTeacherBtn');
  const dlTeacherLabel = $('#dlTeacherLabel');
  const dlTeacherFile = $('#dlTeacherFile');
  const dlTeacherMeta = $('#dlTeacherMeta');
  const dlTeacherFeature3 = $('#dlTeacherFeature3');
  const dlTeacherAlt = $('#dlTeacherAlt');
  const dlStudentBtn = $('#dlStudentBtn');
  const dlStudentLabel = $('#dlStudentLabel');
  const dlStudentFile = $('#dlStudentFile');
  const dlStudentMeta = $('#dlStudentMeta');
  const dlStudentFeature3 = $('#dlStudentFeature3');
  const dlStudentAlt = $('#dlStudentAlt');

  let activeChannel = 'stable';

  function setDownloadChannel(channel) {
    if (channel !== 'stable' && channel !== 'alpha') return;
    activeChannel = channel;
    const isAlpha = channel === 'alpha';
    const urls = DOWNLOAD_URLS[channel];
    const altUrls = DOWNLOAD_URLS[isAlpha ? 'stable' : 'alpha'];

    $$('button[data-channel]', downloadChannel || document).forEach((btn) => {
      const on = btn.dataset.channel === channel;
      btn.classList.toggle('is-active', on);
      btn.setAttribute('aria-pressed', String(on));
    });

    if (downloadChannelDesc) {
      downloadChannelDesc.textContent = i18nOf(isAlpha ? 'dl.descAlpha' : 'dl.descStable');
    }
    if (dlTeacherBtn) dlTeacherBtn.href = urls.teacher;
    if (dlStudentBtn) dlStudentBtn.href = urls.student;
    if (dlTeacherLabel) dlTeacherLabel.textContent = i18nOf(isAlpha ? 'dl.teacherBtnAlpha' : 'dl.teacherBtnStable');
    if (dlStudentLabel) dlStudentLabel.textContent = i18nOf(isAlpha ? 'dl.studentBtnAlpha' : 'dl.studentBtnStable');
    if (dlTeacherFile) dlTeacherFile.textContent = urls.fileTag;
    if (dlStudentFile) dlStudentFile.textContent = urls.fileTag;
    if (dlTeacherMeta) dlTeacherMeta.textContent = i18nOf(isAlpha ? 'dl.metaAlpha' : 'dl.metaStable');
    if (dlStudentMeta) dlStudentMeta.textContent = i18nOf(isAlpha ? 'dl.metaAlpha' : 'dl.metaStable');
    if (dlTeacherFeature3) dlTeacherFeature3.textContent = i18nOf(isAlpha ? 'dl.tf3Alpha' : 'dl.tf3');
    if (dlStudentFeature3) dlStudentFeature3.textContent = i18nOf(isAlpha ? 'dl.sf3Alpha' : 'dl.sf3');

    if (dlTeacherAlt) {
      const prefix = i18nOf(isAlpha ? 'dl.altVideoPrefix' : 'dl.altAudioPrefix');
      const linkText = i18nOf(isAlpha ? 'dl.altTeacherStable' : 'dl.altTeacherAlpha');
      dlTeacherAlt.innerHTML = `<span>${prefix}</span> <a href="${altUrls.teacher}">${linkText}</a>`;
    }
    if (dlStudentAlt) {
      const prefix = i18nOf(isAlpha ? 'dl.altVideoPrefix' : 'dl.altAudioPrefix');
      const linkText = i18nOf(isAlpha ? 'dl.altStudentStable' : 'dl.altStudentAlpha');
      dlStudentAlt.innerHTML = `<span>${prefix}</span> <a href="${altUrls.student}">${linkText}</a>`;
    }
  }

  refreshDownloadUI = () => setDownloadChannel(activeChannel);

  downloadChannel?.addEventListener('click', (event) => {
    const btn = event.target.closest('button[data-channel]');
    if (!btn) return;
    setDownloadChannel(btn.dataset.channel);
  });

  $$('[data-select-channel]').forEach((el) => {
    el.addEventListener('click', () => {
      setDownloadChannel(el.dataset.selectChannel);
    });
  });

  if (window.location.hash === '#download-alpha') {
    setDownloadChannel('alpha');
    $('#download')?.scrollIntoView({ behavior: 'smooth' });
  } else {
    setDownloadChannel('stable');
  }

  /* ------------------------------------------------------------------
     Language Switcher Wiring
  ------------------------------------------------------------------ */
  function setLanguage(lang) {
    document.documentElement.lang = lang;
    $$('.lang-btn').forEach((btn) => {
      btn.classList.toggle('is-active', btn.dataset.lang === lang);
    });

    $$('[data-i18n]').forEach((el) => {
      const key = el.dataset.i18n;
      if (lang === 'en') {
        if (defaultStrings[key] !== undefined) el.innerHTML = defaultStrings[key];
      } else if (DICT[lang] && DICT[lang][key] !== undefined) {
        el.innerHTML = DICT[lang][key];
      }
    });

    $$('[data-i18n-placeholder]').forEach((el) => {
      const key = el.dataset.i18nPlaceholder;
      if (lang !== 'en' && DICT[lang] && DICT[lang][key] !== undefined) {
        el.setAttribute('placeholder', DICT[lang][key]);
      } else if (defaultStrings[key] !== undefined) {
        el.setAttribute('placeholder', defaultStrings[key]);
      }
    });

    if (refreshDemoUI) refreshDemoUI();
    if (refreshDownloadUI) refreshDownloadUI();
    if (refreshHistoryUI) refreshHistoryUI();
  }

  $$('.lang-btn').forEach((btn) => {
    btn.addEventListener('click', () => setLanguage(btn.dataset.lang));
  });

  /* ------------------------------------------------------------------
     Homebrew 1-Click Copy
  ------------------------------------------------------------------ */
  const copyBrewBtn = $('#copyBrewBtn');
  copyBrewBtn?.addEventListener('click', () => {
    const cmd = 'curl -L -o ~/Downloads/FocusIn-Teacher.dmg https://focusin.pages.dev/downloads/FocusIn-Teacher.dmg';
    navigator.clipboard?.writeText(cmd).then(() => {
      const span = $('span', copyBrewBtn);
      if (span) span.textContent = i18nOf('dl.copied');
      toastMessage(i18nOf('dl.copied'));
      window.setTimeout(() => {
        if (span) span.textContent = i18nOf('dl.copy');
      }, 2000);
    }).catch(() => {
      toastMessage('Command: ' + cmd);
    });
  });

  /* ------------------------------------------------------------------
     License Key Generation (worker backend)
  ------------------------------------------------------------------ */
  const LICENSE_WORKER_URL = 'https://focusin-license.marcoattck.workers.dev';
  const licenseErr = $('#license-err');
  const licenseRes = $('#license-res');
  const licenseKeyText = $('#license-key-text');

  function showLicenseErr(msg) {
    if (!licenseErr) return;
    licenseErr.textContent = msg;
    licenseErr.style.display = msg ? 'block' : 'none';
  }

  $('#license-gen')?.addEventListener('click', async () => {
    const emailEl = $('#license-email');
    const adminEl = $('#license-admin');
    const monthsEl = $('#license-months');
    const btn = $('#license-gen');
    if (!emailEl || !adminEl || !monthsEl || !btn) return;

    const email = emailEl.value.trim();
    const admin = adminEl.value.trim();
    const months = parseInt(monthsEl.value, 10) || 1;
    if (licenseRes) licenseRes.hidden = true;

    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) {
      showLicenseErr(i18nOf('key.err'));
      return;
    }
    if (!admin) {
      showLicenseErr(i18nOf('key.errAdmin'));
      return;
    }
    showLicenseErr('');
    btn.disabled = true;
    btn.textContent = '...';
    try {
      const r = await fetch(LICENSE_WORKER_URL + '/api/license/gen', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'x-admin-key': admin },
        body: JSON.stringify({ email, months })
      });
      const data = await r.json();
      if (!r.ok || data.error) throw new Error(data.error || 'HTTP ' + r.status);
      if (licenseKeyText) licenseKeyText.textContent = data.key;
      if (licenseRes) {
        licenseRes.hidden = false;
        licenseRes.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
      }
      showLicenseErr('');
    } catch (e) {
      showLicenseErr(i18nOf('key.errServer') + ' (' + e.message + ')');
    } finally {
      btn.disabled = false;
      btn.textContent = i18nOf('key.genBtn');
    }
  });

  $('#license-copy')?.addEventListener('click', () => {
    const copyBtn = $('#license-copy');
    const key = licenseKeyText ? licenseKeyText.textContent : '';
    if (!key) return;
    navigator.clipboard?.writeText(key).then(() => {
      toastMessage(i18nOf('key.copied'));
      if (copyBtn) copyBtn.textContent = i18nOf('key.copied');
      window.setTimeout(() => {
        if (copyBtn) copyBtn.textContent = i18nOf('key.copy');
      }, 2000);
    }).catch(() => toastMessage(key));
  });

  /* ------------------------------------------------------------------
     Version History & All Releases Archive
  ------------------------------------------------------------------ */
  const REPO_BASE = 'https://github.com/marco-210/FocusIn';
  const CURATED_RELEASES = [
    {
      tag: 'v1.5.14',
      channel: 'stable',
      date: '2026-12-05',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': '重新打包：納入 CI 抓到的兩個可移植性修正（多播 socket buffer 型別、CGEventTap mask 編譯逾時），並含 v1.5.13 全部安全性強化。',
        'zh-Hans': '重新打包：纳入 CI 抓到的两个可移植性修复（多播 socket buffer 类型、CGEventTap mask 编译超时），并含 v1.5.13 全部安全强化。',
        en: 'Repack: includes the two portability fixes caught by CI (multicast socket buffer typing, CGEventTap mask compile timeout) plus all v1.5.13 security hardening.'
      }
    },
    {
      tag: 'v1.5.14-alpha',
      channel: 'alpha',
      date: '2026-12-05',
      teacherDmg: 'FocusIn-Alpha-Teacher.dmg',
      studentDmg: 'FocusIn-Alpha-Student.dmg',
      summary: {
        'zh-Hant': 'Alpha 重新打包：48 kHz SoundCast v2 音訊 + 1→2 中繼，並同步 v1.5.14 的安全性與可移植性修正。',
        'zh-Hans': 'Alpha 重新打包：48 kHz SoundCast v2 音频 + 1→2 中继，并同步 v1.5.14 的安全性与可移植性修复。',
        en: 'Alpha repack: 48 kHz SoundCast v2 audio + 1→2 relay, with the v1.5.14 security and portability fixes.'
      }
    },
    {
      tag: 'v1.5.13',
      channel: 'stable',
      date: '2026-12-05',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': '安全性強化：關機/重新啟動可繞過退出密碼、PBKDF2 密碼雜湊、危險指令 fail-closed、更新檔簽章驗證、Kiosk 鎖定持久化。',
        'zh-Hans': '安全强化：关机/重新启动可绕过退出密码、PBKDF2 密码哈希、危险指令 fail-closed、更新包签名验证、Kiosk 锁定持久化。',
        en: 'Security hardening: shutdown/restart bypasses the quit password, PBKDF2 password hashing, fail-closed destructive commands, signed updates, persistent kiosk lock.'
      }
    },
    {
      tag: 'v1.5.12-alpha',
      channel: 'alpha',
      date: '2026-12-02',
      teacherDmg: 'FocusIn-Alpha-Teacher.dmg',
      studentDmg: 'FocusIn-Alpha-Student.dmg',
      summary: {
        'zh-Hant': '1→2 兩級中繼分發引擎、FZT2 雙流同播（Primary ≥1080p 保護 + Secondary 720p 降規）、Non-HoL 48 kHz SoundCast v2 音訊與 80 項全量 E2E 驗證。',
        'zh-Hans': '1→2 两级中继分发引擎、FZT2 双流同播（Primary ≥1080p 保护 + Secondary 720p 降规）、Non-HoL 48 kHz SoundCast v2 音频与 80 项全量 E2E 验证。',
        en: '1→2 two-tier relay engine, FZT2 dual-stream simulcast (Primary ≥1080p protected + Secondary 720p degradation), non-HoL 48 kHz SoundCast v2 audio & full 80-test E2E verification.'
      }
    },
    {
      tag: 'v1.5.12',
      channel: 'stable',
      date: '2026-12-02',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': '穩定版純畫面廣播、1→2 中繼相容強化、多播 MTU 1472B 修正與執行緒安全補強。',
        'zh-Hans': '稳定版纯画面广播、1→2 中继兼容强化、多播 MTU 1472B 修复与线程安全加固。',
        en: 'Stable video broadcast with 1→2 relay support, multicast MTU 1472B compliance & concurrency hardening.'
      }
    },
    {
      tag: 'v1.5.12-delta',
      channel: 'delta',
      date: '2026-10-30',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '24H/48H 長時間廣播壓測引擎與網站極致效能優化。',
        'zh-Hans': '24H/48H 长时间广播压测引擎与网站极致性能优化。',
        en: '24H/48H broadcast stress test engine and website performance optimization.'
      }
    },
    {
      tag: 'v1.5.11-delta',
      channel: 'delta',
      date: '2026-10-28',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '遠端關機與系統重啟時正確繞過 QuitGuard 退出保護。',
        'zh-Hans': '远程关机与系统重启时正确绕过 QuitGuard 退出保护。',
        en: 'Bypass QuitGuard cleanly on remote or system shutdown.'
      }
    },
    {
      tag: 'v1.5.10-delta',
      channel: 'delta',
      date: '2026-10-25',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '單播音訊廣播修復、無限制傳輸模式與新版 DMG 打包。',
        'zh-Hans': '单播音频广播修复、无限制传输模式与新版 DMG 打包。',
        en: 'Unicast audio broadcast fixes, unrestricted transport & updated DMG packaging.'
      }
    },
    {
      tag: 'v1.5.9-delta',
      channel: 'delta',
      date: '2026-10-22',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '防熄屏保活、一鍵螢幕亮度調節與 1080p 級畫質優化。',
        'zh-Hans': '防熄屏保活、一键屏幕亮度调节与 1080p 级画质优化。',
        en: 'Display keep-alive, remote brightness control & 1080p quality tuning.'
      }
    },
    {
      tag: 'v1.5.8-delta',
      channel: 'delta',
      date: '2026-10-22',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '螢幕廣播還原原始畫面、移除銳化後處理並提高目標碼率。',
        'zh-Hans': '屏幕广播还原原始画面、移除锐化后处理并提高目标码率。',
        en: 'Restore native display fidelity, remove post-sharpening & boost target bitrate.'
      }
    },
    {
      tag: 'v1.5.7-delta',
      channel: 'delta',
      date: '2026-10-15',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': 'AVCC 直傳、動態廣播目標同步與解碼緩衝區修復。',
        'zh-Hans': 'AVCC 直传、动态广播目标同步与解码缓冲区修复。',
        en: 'Direct AVCC framing, dynamic broadcast target sync & decoder buffer fixes.'
      }
    },
    {
      tag: 'v1.5.6-delta',
      channel: 'delta',
      date: '2026-10-11',
      teacherDmg: 'FocusIn-Delta-Teacher.dmg',
      studentDmg: 'FocusIn-Delta-Student.dmg',
      summary: {
        'zh-Hant': '修正條件編譯與音訊封包相容性。',
        'zh-Hans': '修复条件编译与音频封包兼容性。',
        en: 'Build flag and audio conditional compilation fixes.'
      }
    },
    {
      tag: 'v1.5.1-beta',
      channel: 'beta',
      date: '2026-10-10',
      teacherDmg: 'FocusIn-Beta-Teacher.dmg',
      studentDmg: 'FocusIn-Beta-Student.dmg',
      summary: {
        'zh-Hant': 'Beta 版套用 MoodLab 暗色現代風格介面。',
        'zh-Hans': 'Beta 版套用 MoodLab 暗色现代风格界面。',
        en: 'MoodLab dark modern UI theme for Beta channel.'
      }
    },
    {
      tag: 'v1.5.0-beta',
      channel: 'beta',
      date: '2026-10-10',
      teacherDmg: 'FocusIn-Beta-Teacher.dmg',
      studentDmg: 'FocusIn-Beta-Student.dmg',
      summary: {
        'zh-Hant': 'H.264 硬體編解碼搭配 UDP 組播單流架構（支援 30 台課室擴容）。',
        'zh-Hans': 'H.264 硬件编解码搭配 UDP 组播单流架构（支持 30 台教室扩容）。',
        en: 'Hardware H.264 VideoToolbox + UDP multicast single-stream architecture.'
      }
    },
    {
      tag: 'v1.4.3',
      channel: 'stable',
      date: '2026-10-11',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': '穩定版編譯與多版本相容修正。',
        'zh-Hans': '稳定版编译与多版本兼容修复。',
        en: 'Stable build and cross-variant compilation fixes.'
      }
    },
    {
      tag: 'v1.4.2-alpha',
      channel: 'alpha',
      date: '2026-10-09',
      teacherDmg: 'FocusIn-Alpha-Teacher.dmg',
      studentDmg: 'FocusIn-Alpha-Student.dmg',
      summary: {
        'zh-Hant': '加入管理員緊急解鎖密碼與音訊測試支援。',
        'zh-Hans': '加入管理员紧急解锁密码与音频测试支持。',
        en: 'Added admin emergency unlock password and audio support.'
      }
    },
    {
      tag: 'v1.4.1',
      channel: 'stable',
      date: '2026-10-09',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': 'TUTTI 風格簡潔介面重構、Menu Bar 常駐與主頁／進階設定分頁。',
        'zh-Hans': 'TUTTI 风格简洁界面重构、Menu Bar 常驻与主页／高级设置分页。',
        en: 'TUTTI UI redesign, Menu Bar integration & split home/settings tabs.'
      }
    },
    {
      tag: 'v1.3.9',
      channel: 'stable',
      date: '2026-10-08',
      teacherDmg: 'FocusIn-Teacher.dmg',
      studentDmg: 'FocusIn-Student.dmg',
      summary: {
        'zh-Hant': '整合 QuitGuard 退出保護與統一管理員密碼機制。',
        'zh-Hans': '整合 QuitGuard 退出保护与统一管理员密码机制。',
        en: 'Integrated QuitGuard termination protection and unified admin password.'
      }
    }
  ];


  // 本機託管的 DMG（部署於 Cloudflare Pages /downloads/），可離線於 GitHub Releases 下載。
  const LOCAL_DMGS = {
    'v1.5.14': { teacher: '/downloads/FocusIn-Teacher.dmg', student: '/downloads/FocusIn-Student.dmg' },
    'v1.5.14-alpha': { teacher: '/downloads/FocusIn-Alpha-Teacher.dmg', student: '/downloads/FocusIn-Alpha-Student.dmg' },
    'v1.5.12-delta': { teacher: '/downloads/FocusIn-Delta-Teacher.dmg', student: '/downloads/FocusIn-Delta-Student.dmg' }
  };

  // 完整歷史版本清單（由 git tags 產生；新版本發佈後可重新產生）。
  const ALL_TAGS = [
  {
    "tag": "v1.5.14",
    "date": "2026-12-05",
    "channel": "stable"
  },
  {
    "tag": "v1.5.13",
    "date": "2026-12-05",
    "channel": "stable"
  },
  {
    "tag": "v1.5.12-delta",
    "date": "2026-10-30",
    "channel": "delta"
  },
  {
    "tag": "v1.5.11-delta",
    "date": "2026-10-28",
    "channel": "delta"
  },
  {
    "tag": "v1.5.10-delta",
    "date": "2026-10-25",
    "channel": "delta"
  },
  {
    "tag": "v1.5.9-delta",
    "date": "2026-10-22",
    "channel": "delta"
  },
  {
    "tag": "v1.5.8-delta",
    "date": "2026-10-22",
    "channel": "delta"
  },
  {
    "tag": "v1.5.7-delta",
    "date": "2026-10-15",
    "channel": "delta"
  },
  {
    "tag": "v1.4.3",
    "date": "2026-10-11",
    "channel": "stable"
  },
  {
    "tag": "v1.5.6-delta",
    "date": "2026-10-11",
    "channel": "delta"
  },
  {
    "tag": "v1.5.5-delta",
    "date": "2026-10-10",
    "channel": "delta"
  },
  {
    "tag": "v1.5.4-delta",
    "date": "2026-10-10",
    "channel": "delta"
  },
  {
    "tag": "v1.5.3-delta",
    "date": "2026-10-10",
    "channel": "delta"
  },
  {
    "tag": "v1.5.2-delta",
    "date": "2026-10-10",
    "channel": "delta"
  },
  {
    "tag": "v1.5.1-beta",
    "date": "2026-10-10",
    "channel": "beta"
  },
  {
    "tag": "v1.5.0-beta",
    "date": "2026-10-10",
    "channel": "beta"
  },
  {
    "tag": "v1.4.2",
    "date": "2026-10-09",
    "channel": "stable"
  },
  {
    "tag": "v1.4.2-alpha",
    "date": "2026-10-09",
    "channel": "alpha"
  },
  {
    "tag": "v1.4.2-beta",
    "date": "2026-10-09",
    "channel": "beta"
  },
  {
    "tag": "v1.4.3-beta",
    "date": "2026-10-09",
    "channel": "beta"
  },
  {
    "tag": "v1.4.1",
    "date": "2026-10-09",
    "channel": "stable"
  },
  {
    "tag": "v1.4.1-alpha",
    "date": "2026-10-09",
    "channel": "alpha"
  },
  {
    "tag": "v1.4.1-beta",
    "date": "2026-10-09",
    "channel": "beta"
  },
  {
    "tag": "v1.4.0-beta",
    "date": "2026-10-09",
    "channel": "beta"
  },
  {
    "tag": "v1.3.9",
    "date": "2026-10-08",
    "channel": "stable"
  },
  {
    "tag": "v1.3.7-alpha",
    "date": "2026-10-07",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.8",
    "date": "2026-10-07",
    "channel": "stable"
  },
  {
    "tag": "v1.3.8-beta",
    "date": "2026-10-07",
    "channel": "beta"
  },
  {
    "tag": "v1.3.9-beta",
    "date": "2026-10-07",
    "channel": "beta"
  },
  {
    "tag": "v1.3.6-alpha",
    "date": "2026-10-07",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.7",
    "date": "2026-10-07",
    "channel": "stable"
  },
  {
    "tag": "v1.3.7-beta",
    "date": "2026-10-07",
    "channel": "beta"
  },
  {
    "tag": "v1.3.6",
    "date": "2026-10-07",
    "channel": "stable"
  },
  {
    "tag": "v1.3.6-beta",
    "date": "2026-10-07",
    "channel": "beta"
  },
  {
    "tag": "v1.3.5-beta",
    "date": "2026-10-07",
    "channel": "beta"
  },
  {
    "tag": "v1.3.4",
    "date": "2026-09-30",
    "channel": "stable"
  },
  {
    "tag": "v1.3.4-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.5",
    "date": "2026-09-30",
    "channel": "stable"
  },
  {
    "tag": "v1.3.5-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.3",
    "date": "2026-09-30",
    "channel": "stable"
  },
  {
    "tag": "v1.3.3-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.2",
    "date": "2026-09-30",
    "channel": "stable"
  },
  {
    "tag": "v1.3.2-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3.1",
    "date": "2026-09-30",
    "channel": "stable"
  },
  {
    "tag": "v1.3.1-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3-alpha",
    "date": "2026-09-30",
    "channel": "alpha"
  },
  {
    "tag": "v1.3-beta",
    "date": "2026-09-30",
    "channel": "beta"
  },
  {
    "tag": "v1.3",
    "date": "2026-09-30",
    "channel": "stable"
  }
];

  function renderAllVersions() {
    const listEl = $('#allVersionsList');
    if (!listEl) return;
    listEl.innerHTML = ALL_TAGS.map((t) => {
      const dmg = LOCAL_DMGS[t.tag];
      const sourceUrl = `${REPO_BASE}/archive/refs/tags/${encodeURIComponent(t.tag)}.zip`;
      const dmgButtons = dmg
        ? `<a class="release-dl-btn release-dl-btn--primary" href="${escapeHTML(dmg.teacher)}" download>${escapeHTML(i18nOf('dl.teacherDmg'))}</a>
           <a class="release-dl-btn" href="${escapeHTML(dmg.student)}" download>${escapeHTML(i18nOf('dl.studentDmg'))}</a>`
        : `<span class="release-dl-btn is-disabled">${escapeHTML(i18nOf('dl.sourceOnly'))}</span>`;
      return `
        <div class="release-row">
          <div class="release-meta-col">
            <div class="release-ver-line">
              <span class="release-ver">${escapeHTML(t.tag)}</span>
              <span class="release-tag-badge release-tag-badge--${escapeHTML(t.channel)}">${escapeHTML(t.channel)}</span>
            </div>
            <span class="release-date">${escapeHTML(t.date)}</span>
          </div>
          <div class="release-summary">${escapeHTML(i18nOf('dl.archiveRowHint'))}</div>
          <div class="release-actions">
            ${dmgButtons}
            <a class="release-dl-btn" href="${sourceUrl}" target="_blank" rel="noopener">${escapeHTML(i18nOf('dl.sourceZip'))} ↗</a>
          </div>
        </div>`;
    }).join('');
  }

  refreshAllVersionsUI = renderAllVersions;

  let allReleases = CURATED_RELEASES.slice();
  let activeReleaseFilter = 'all';

  function detectChannel(tag) {
    const t = String(tag || '').toLowerCase();
    if (t.includes('alpha')) return 'alpha';
    if (t.includes('delta')) return 'delta';
    if (t.includes('beta')) return 'beta';
    return 'stable';
  }

  function escapeHTML(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function renderReleaseHistory() {
    const listEl = $('#releaseHistoryList');
    if (!listEl) return;
    const lang = currentLang();
    const filtered = activeReleaseFilter === 'all'
      ? allReleases
      : allReleases.filter((r) => r.channel === activeReleaseFilter);

    listEl.innerHTML = filtered.map((r) => {
      const summaryText = typeof r.summary === 'string'
        ? r.summary
        : (r.summary[lang] || r.summary.en || '');
      const local = LOCAL_DMGS[r.tag];
      const teacherUrl = (local && local.teacher) || r.teacherUrl;
      const studentUrl = (local && local.student) || r.studentUrl;
      const notesUrl = r.notesUrl || `${REPO_BASE}/releases/tag/${encodeURIComponent(r.tag)}`;
      const sourceUrl = `${REPO_BASE}/archive/refs/tags/${encodeURIComponent(r.tag)}.zip`;
      const dmgButtons = (teacherUrl && studentUrl)
        ? `<a class="release-dl-btn release-dl-btn--primary" href="${escapeHTML(teacherUrl)}" target="_blank" rel="noopener">${escapeHTML(i18nOf('dl.teacherDmg'))}</a>
           <a class="release-dl-btn" href="${escapeHTML(studentUrl)}" target="_blank" rel="noopener">${escapeHTML(i18nOf('dl.studentDmg'))}</a>`
        : `<a class="release-dl-btn" href="${sourceUrl}" target="_blank" rel="noopener">${escapeHTML(i18nOf('dl.sourceZip'))} ↗</a>`;
      return `
        <div class="release-row">
          <div class="release-meta-col">
            <div class="release-ver-line">
              <span class="release-ver">${escapeHTML(r.tag)}</span>
              <span class="release-tag-badge release-tag-badge--${escapeHTML(r.channel)}">${escapeHTML(r.channel)}</span>
            </div>
            <span class="release-date">${escapeHTML(r.date)}</span>
          </div>
          <div class="release-summary">${escapeHTML(summaryText)}</div>
          <div class="release-actions">
            ${dmgButtons}
            <a class="release-dl-btn" href="${escapeHTML(notesUrl)}" target="_blank" rel="noopener">${escapeHTML(i18nOf('dl.releaseNotes'))} ↗</a>
          </div>
        </div>`;
    }).join('');
  }

  refreshHistoryUI = renderReleaseHistory;

  $$('.release-filter-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      activeReleaseFilter = btn.dataset.filter || 'all';
      $$('.release-filter-btn').forEach((b) => {
        b.classList.toggle('is-active', b === btn);
      });
      renderReleaseHistory();
    });
  });

  renderReleaseHistory();
  renderAllVersions();

  // Merge live GitHub releases when publicly reachable (non-blocking)
  if (typeof fetch === 'function') {
    fetch('https://api.github.com/repos/marco-210/FocusIn/releases?per_page=30', {
      headers: { Accept: 'application/vnd.github+json' }
    }).then((res) => (res.ok ? res.json() : null)).then((items) => {
      if (!Array.isArray(items) || !items.length) return;
      const byTag = new Map(allReleases.map((r) => [r.tag, r]));
      items.forEach((rel) => {
        const tag = rel && rel.tag_name;
        if (!tag) return;
        const assets = Array.isArray(rel.assets) ? rel.assets : [];
        const tAsset = assets.find((a) => /teacher.*\.dmg$/i.test(a.name || ''));
        const sAsset = assets.find((a) => /student.*\.dmg$/i.test(a.name || ''));
        const existing = byTag.get(tag);
        const channel = detectChannel(tag);
        const entry = {
          tag,
          channel,
          date: (rel.published_at || rel.created_at || '').slice(0, 10) || (existing ? existing.date : ''),
          teacherDmg: tAsset ? tAsset.name : (existing ? existing.teacherDmg : 'FocusIn-Teacher.dmg'),
          studentDmg: sAsset ? sAsset.name : (existing ? existing.studentDmg : 'FocusIn-Student.dmg'),
          teacherUrl: tAsset ? tAsset.browser_download_url : undefined,
          studentUrl: sAsset ? sAsset.browser_download_url : undefined,
          notesUrl: rel.html_url || undefined,
          summary: existing ? existing.summary : (rel.name || rel.body || tag).split('\n')[0].slice(0, 160)
        };
        byTag.set(tag, entry);
      });
      allReleases = Array.from(byTag.values());
      renderReleaseHistory();
      const known = new Set(ALL_TAGS.map((t) => t.tag));
      items.forEach((rel) => {
        const tag = rel && rel.tag_name;
        if (!tag || known.has(tag)) return;
        ALL_TAGS.unshift({ tag, date: (rel.published_at || '').slice(0, 10), channel: detectChannel(tag) });
      });
      renderAllVersions();
    }).catch(() => {});
  }

})();
