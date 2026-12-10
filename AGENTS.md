先讀老闆的房間：~/Documents/Lonny-OS（我是誰.md、我的語氣.md、員工手冊.md、playbooks/）。

# 股票哨兵 · 這間房的規矩

## 這間房做什麼
盯 Lonny 的股票（moomoo 持股或自訂清單）：抓新聞、AI 打分、畫走勢圖、有事通知他。是提醒工具，不是預測工具。

## 去哪找
- 門牌和夾地圖：README.md
- 做事的程式：watch.py（新聞、股價、打分、通知）、signals.py（內部人買進、動能、放空餘額）；畫面：app/StockWatch.swift；打包：app/build.sh；Artifact 版的頁面：artifact/index.html
- 實際在跑的那份和所有紀錄：~/Library/Application Support/StockWatch/（data/watch.db、data/watch.log）
- 訊號的研究和出處：docs/訊號研究.md

## 交什麼
- 改完程式要跑 `bash app/build.sh`，再打開桌面的 app 看過畫面才算交。
- app 自己帶一份 watch.py、signals.py、config.json 範本（在 Contents/Resources）。別台 Mac 第一次打開時，它把這些放到 Application Support、建 Python 環境、裝 moomoo-api。測這條路：`STOCKWATCH_HOME=<空資料夾> <app>/Contents/MacOS/StockWatch`，不會碰真的那一份。
- app 的啟動參數可以拿來測：`--run-now`、`--expand US.KO`、`--scroll-to signals-US.KO`、`--filter 全部`（或 美股／馬股／有動靜）、`--settings`、`--start-hidden`、`--preview-menu`、`--background-on`、`--background-off`、`--login-on`、`--login-off`。
- 「登入自動開」怎麼測：先結束 app，再 `launchctl kickstart gui/$(id -u)/com.lonny.stock-watch.menubar`，看它是不是只出現在選單列、沒有視窗。
- 選單列的小面板要用真的滑鼠點才準（用 System Events 的 click 會把主視窗叫出來，那是假象）。
- 新加的訊號要寫明出處和「多久前的資料」，畫面上不能讓人以為是即時或保證。

## 不准做
- 不准加任何下單、改單、撤單的程式碼；moomoo 只讀。
- 不准給買賣建議（「該買」「該賣」「會漲」）；只講消息是好是壞、有多重要。
- 不准編數字或準確率；沒回測過就說沒回測過。
- 不准把 Telegram token、持股內容貼到對話、記錄檔或外部服務。Lonny 真正的清單只放在 Application Support 的 config.json；這個資料夾裡的 config.json 是範本，只放範例。
- 不准繞過網站的機器人驗證（Stooq、Reddit 擋了就換來源）。

## 踩過的坑
- 執行檔和資料不能放桌面或文件夾：背景排程（launchd）讀那裡會被 macOS 擋，所以放 Application Support。
- Google 新聞短時間問太多次會回 429；程式已經會等、再試、改問 Bing。不要把間隔調短。
- Yahoo Finance、Reddit 匿名抓會被擋；Stooq 有機器人驗證。
- 從 Finder 開的 app 沒有終端機的 PATH，叫 `claude` 要自己補 PATH（toolPath）。
- 圖表日期要寫死「月/日」，跟著系統地區會變成「日/月」。
- moomoo 馬來西亞帳戶：security_firm 用 FUTUMY，市場 US、MY。
- SEC：data.sec.gov 和 efts.sec.gov 用一般的程式名稱就給資料；www.sec.gov（內部人申報原始檔）要在請求裡留聯絡 email 才給。Lonny 2026-12-10 選擇不留 email，內部人資料改用 OpenInsider。沒問過他不准把 email 放進任何請求。
- FINRA 放空餘額 API：不能排序，要用日期範圍篩（dateRangeFilters），拿回來自己排。
- SwiftUI 的 Window 關掉後，舊畫面還活著、還收得到 onChange；「要展開哪一支」這種請求不能在畫面裡清掉，要留在 Store 讓新視窗也拿得到。
- 訊號門檻（10%、20%、90 天）是程式自己定的，不是研究數字；畫面和文件都要這樣寫清楚。
- 內部人「買進」不全是高層自己掏錢：有的公司每個月有幾十位主管同一天同一個價各買幾千美元（員工認股計畫）。同一天、同一個價、5 人以上的買進不算、也不通知（這條規則也是程式自己定的）。
- FINRA 放空資料有 `stockSplitFlag`：拆股那一期的股數會暴增（看過一期顯示 +990%），不能跟上一期比；SEC 的股本數這時還是拆股前的，也不能拿來算佔比。
- 外國公司（年報是 20-F／40-F）：SEC 封面的股數是原股，美國掛的是存託憑證，單位不同，不算佔股本多少。ETF 沒有內部人，放空也不當訊號。
- OpenInsider 沒資料的頁面，CSS 裡還是有 `tinytable` 這個字；要找真的 `<table class="tinytable">`，不然會誤判成「網站改版」。
- 一次只能一輪在跑：兩輪一起寫資料庫會 `database is locked`。程式用 data/run.lock 擋，第二輪自己跳過。整輪要好幾分鐘（清單大的時候），手動按和背景排程很容易撞。
- app 結束時，它叫起來的那一輪也會跟著斷（輸出管子斷掉）。有人在按「看一次」的時候不要重新打包。
- 登入自動開 = `~/Library/LaunchAgents/com.lonny.stock-watch.menubar.plist`，登入時叫 `open -g -a <app> --args --start-hidden`。app 搬位置後要打開一次，它會把路徑改對。
- `.defaultLaunchBehavior(.suppressed)` 要 macOS 15，所以最低版本是 15。躲在選單列時視窗根本沒開，點桌面圖示要靠 `applicationShouldHandleReopen` 把它叫出來。
- 馬股代碼寫 `MY.四位數`。2026-12-10 OpenD 登入後對過：moomoo 認得 `MY.` 加四位數這種寫法，但這個帳戶沒有馬股報價權限（回「無權限獲取…請檢查馬來西亞證券市場股票報價權限」），所以馬股沒有股價和走勢圖。程式遇到這個錯，同一輪就不再一支一支問。畫面和通知上的短名（交易所的英文短名）在 config 的 `short_names`。
- OpenD 的 11111 埠開著不等於登入了；持股讀不到時程式會退回自訂清單。moomoo 的歷史日線有額度（2026-12-10 看到的是每 30 天 300 支），美股拿不到時自動改用 Nasdaq。
- 測 moomoo 那一段時只印「幾支、代碼長什麼樣」，不印股數、成本、名字。
- 這個 repo 是公開的：文件、程式註解、截圖、範本都不准出現 Lonny 清單上的股票名字或代碼、清單有幾支、每一輪抓了幾則。舉例用跟他無關的（範本用的是 US.KO、US.JNJ）。推之前照 README「發行」那一節掃一次。
- 程式檔是在一輪開始時讀進去的：一輪跑到一半才換檔，那一輪還是用舊的。2026-12-10 就是這樣多發了一批員工認股的通知。
- 馬股的英文名很容易撞名（公司名裡的縮寫剛好是別的意思、或跟別家公司同一個字）。給 AI 的指示裡有一條「不確定是不是同一家就不要列」；改搜尋字之前先看 `items` 表裡實際抓到什麼。
- Artifact 版（`artifact/index.html`）：artifact 的頁面不能自己連外面的網站，所以它靠「裝成 app」後的 desktop 能力去叫本機的 `watch.py --status`。頁面本身不准放清單或分數。改完用 publish_files 重新發佈到 Lonny 自己那一頁（連結記在記憶筆記，不寫在這裡）。本機試看：做一份注入假 `window.claude` 的副本，用無頭 Chrome 開（Browser 面板開專案外的 file:// 只會是靜態快照）。
- 用滑鼠點選單列之前，先確定真的拿到圖示的位置；拿不到就不要點（2026-12-10 點到過 (115, 0)）。app 的 bundle id 是 `com.lonny.stock-watch.app`。
