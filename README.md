# 股票哨兵

幫你盯股票新聞的 Mac 小工具。

它會盯你清單上的股票：抓新聞、讓 AI 判斷每則消息是好是壞和有多重要，有大消息或股價大動就跳通知。平常待在螢幕上方的選單列，點開能看走勢圖和每則消息的分數。美股另外看三個訊號：內部人買進、動能、放空餘額。

它只是提醒你去看，不是投資建議。**這個程式不會下單，也沒有下單的程式碼。**

免費、開源。要 Apple 晶片的 Mac（macOS 15 以上）、Python 3，打分用 Claude Code。[下載在這裡](https://github.com/zero5phh-ops/stock-watch/releases/latest)。

覺得好用的話，可以[請我喝杯咖啡 ☕](https://buymeacoffee.com/lonnypang)。

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20me%20a%20coffee-%E2%98%95-FFDD00?style=flat&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/lonnypang)

<img src="docs/demo.png" alt="股票哨兵的畫面：一支範例股票的走勢圖、消息分數和其他訊號" width="380">

## 下載安裝

到 [Releases](https://github.com/zero5phh-ops/stock-watch/releases) 下載 `StockWatch-mac.zip`，解壓縮，把「股票哨兵.app」拖到「應用程式」或桌面。

要有的東西：
- Mac，Apple 晶片（M1 以後），macOS 15 以上。
- Python 3（沒有的話：到 python.org 下載，或在終端機跑 `xcode-select --install`）。
- 打分用 [Claude Code](https://claude.com/claude-code)（要先安裝並登入；算在你自己的 Claude 方案額度裡），或本機的 Splash。
- 想讀 moomoo 持股才需要：moomoo OpenD，開著並登入。

第一次打開：
1. 這個 app 沒有 Apple 的開發者簽章，macOS 會擋。點兩下被擋之後，到「系統設定 → 隱私權與安全性」往下捲，按「強制打開」。只要做一次。
2. 打開後它會自己把執行用的東西裝到 `~/Library/Application Support/StockWatch/`（要連網路，大約一兩分鐘）。
3. 到右下角「設定」把範例清單換成你自己要盯的股票，按「現在看一次」。

也可以自己從原始碼打包：`bash app/build.sh`（要有 Xcode 的命令列工具）。

## 怎麼用

桌面上的「股票哨兵」點兩下就開。開著的時候，螢幕最上面的選單列（menu bar）會有一個小圖示。
「登入 Mac 時自動開」打開後，開機登入它會自己待在選單列，不跳視窗。

**選單列**
- 圖示旁邊的字（例如「KO -13」）：消息分數離 0 最遠的那一支。
- 點一下跳出小面板：只列最有動靜的 6 支（走勢線、漲跌、分數、亮燈的訊號），其他的收成一行「其他 N 支在完整視窗」；可以「看一次」、開關背景自動盯和登入自動開。
- 點面板裡的某一支：打開完整視窗並展開那一支。
- 把視窗關掉，哨兵還在選單列。要完全結束：小面板的「結束哨兵」。

**完整視窗**
- **現在看一次**：馬上抓新聞、打分。
- **背景自動盯**：開關打開後，每 30 分鐘自己看一次，app 關掉也會跑（Mac 睡著時不會）。
- **分類**（清單超過 8 支才出現）：有動靜／美股／馬股／全部，每一類照動靜大小排。
- **點一支股票**：走勢圖（1 月／3 月／1 年）、每天的消息分數、其他訊號、每則消息的分數和原因；點消息開原文。
- **設定**（右下角）：改盯哪些股票、關鍵人物、通知門檻、用哪個 AI、Telegram。

## 三個其他訊號（只有美股）

| 訊號 | 白話 | 什麼時候亮燈 | 資料 |
|---|---|---|---|
| 內部人買進 | 公司高層自己掏錢在公開市場買自家股票 | 近 90 天有人買就亮綠；有新的買進會通知 | OpenInsider（第三方網站，整理 SEC 申報） |
| 動能 | 過去 12 個月（不算最近 1 個月）的漲幅，跟大盤比 | 比大盤強 10 個百分點亮綠，弱 10 個百分點亮橘 | 用股價日線自己算 |
| 放空餘額 | 多少股票被借去賭它跌 | 佔股本 10% 以上，或比上一期多 20% 以上亮橘並通知 | FINRA 官方（每月兩次）、SEC（股本數） |

- 上面的 10、20、90 是這個程式自己定的門檻，不是研究裡的數字，可以在 `config.json` 的 `signals` 改。
- 這三項是研究裡「幾百檔平均起來機率稍微偏一邊」的訊號，不是哪一支會漲會跌的預告。出處在 `docs/訊號研究.md`。
- 每天的訊號狀態會記在資料庫（`signal_log`），以後可以對照股價看準不準。
- 不算的情況（都是程式自己定的規則）：ETF 沒有內部人、放空也不當訊號；外國公司（年報是 20-F／40-F）不算放空佔股本多少；拆股那一期的放空不跟上一期比；同一天、同一個價、5 人以上的內部人買進當成員工認股計畫，不算也不通知。

## 夾地圖

| 在哪 | 是什麼 |
|---|---|
| `watch.py` | 真正做事的程式（抓持股、新聞、股價、打分、通知） |
| `signals.py` | 三個其他訊號（抓資料、算、通知） |
| `config.json` | 設定的範本（第一次安裝才會用到） |
| `app/StockWatch.swift` | Mac app 的畫面（視窗 + 選單列） |
| `artifact/index.html` | Artifact 版的那一頁（見下面「Artifact 版」） |
| `app/build.sh` | 打包：`bash app/build.sh` → 更新桌面的 app 和執行用的程式 |
| `docs/訊號研究.md` | 除了新聞，還有哪些訊號有證據（2026-12-10 查） |
| `~/Library/Application Support/StockWatch/` | **實際在跑的那一份**：程式、設定、Telegram 資料、所有紀錄（`data/watch.db`） |
| `~/Desktop/股票哨兵.app` | 桌面的 app |
| GitHub | <https://github.com/zero5phh-ops/stock-watch>（公開。你的清單、紀錄、Telegram 資料都只在你自己的 Mac，不在 repo 裡） |

改了程式或畫面，要重跑一次 `bash app/build.sh` 才會生效。

## 資料從哪來

| 資料 | 來源 | 備註 |
|---|---|---|
| 持股、即時價 | moomoo OpenD（只讀） | OpenD 要開著並登入。讀到的持股和設定裡的自訂清單合起來盯；沒開就只盯自訂清單 |
| 新聞 | Google 新聞 RSS，被擋時改用 Bing 新聞 RSS | 免費，不用帳號 |
| 走勢圖 | moomoo（OpenD 開著時）／nasdaq.com 公開日線（只有美股） | Nasdaq 那份是收盤價，不是即時。馬股要 moomoo 帳戶有馬股報價權限；2026-12-10 實測這個帳戶沒有，所以馬股沒有走勢圖和股價 |
| 內部人買賣 | openinsider.com | 第三方、非官方；網站改版程式會停下來報錯，不會亂讀 |
| 放空餘額 | FINRA 官方 API | 每月兩次，結算日後約 7 個營業日才公布 |
| 股本數 | SEC 官方（data.sec.gov） | 公司財報封面的數字 |
| 打分 | Claude Code（haiku）或本機 Splash | Claude 算在 Claude 方案額度裡 |
| 通知 | Telegram（設了才有）／Mac 通知 | |

試過被擋的：Reddit、Yahoo Finance、Stooq；SEC 的內部人申報原始檔要留聯絡 email 才給（2026-12-10 Lonny 選擇改用 OpenInsider）。

## Artifact 版

同一個哨兵也可以放一頁在 Claude 的 artifact（Claude 幫你放在 claude.ai 上的私人頁面）。原始檔是 `artifact/index.html`，請 Claude 幫你發佈成你自己的一頁就能用。

- 這一頁本身不放任何清單或分數。它要在 Mac 的 Claude app 裡「裝成 app」才有內容；裝好後，它叫這台 Mac 上的 `watch.py --status` 讀資料，畫面跟桌面 app 一樣（分類、走勢圖、訊號、消息），也能「現在看一次」，選單列有圖示。
- 第一次開會問兩個權限：完整存取（讀哨兵的資料、執行哨兵的程式）和選單列圖示。
- 改清單、通知門檻、Telegram、背景自動盯：還是在桌面的「股票哨兵」app 裡設定，這一頁不改設定。
- 改了 `artifact/index.html` 要重新發佈才會生效。

## 發行（放新版到 GitHub）

1. `bash app/build.sh`，打開 app 看過。
2. 推之前掃一次：repo 裡不能有自己清單上的股票名字、代碼、清單大小、Telegram 資料。
3. `ditto -c -k --keepParent build/股票哨兵.app StockWatch-mac.zip`，放到 GitHub Release。

## 現在做到哪（2026-12-10）

- 做好、測過：抓新聞、AI 打分、Mac 通知、桌面 app、走勢圖、背景自動盯的開關、三個其他訊號、選單列和小面板、登入自動開（用 launchd 測，沒真的登出再登入）、分類頁籤、從 moomoo 讀美股持股和日線、app 第一次打開自己安裝（用空資料夾模擬，不是真的另一台 Mac）。
- **還沒測**：在別台 Mac 下載後第一次打開（macOS 擋未簽章 app 那一步）、Artifact 版裝成 app 之後的實際畫面、Telegram、Splash 本機打分。
- 馬股：moomoo 帳戶沒有馬股報價權限的話，馬股只有新聞分數，沒有股價和走勢圖。
- 知道的問題：公司名字會跟別的詞撞名，新聞可能配錯。給 AI 的指示裡有一條「不確定是不是同一家就不要列」，效果還沒對過。
- 三個訊號的門檻和「不算」的規則都是程式自己定的，沒有回測過準不準。

## 授權

MIT，全文在 [LICENSE](LICENSE)。可以自由拿去用、改、再發佈，要保留授權聲明；不附任何保證。
