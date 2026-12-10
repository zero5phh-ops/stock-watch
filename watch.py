#!/usr/bin/env python3
"""股票哨兵 第一版。

跑一次做這些事：
  1. 讀持股：moomoo OpenD（只讀）→ 沒開就用 config.json 的 watchlist
  2. 抓新聞：Google 新聞（每支股票 + 每個關鍵人物），Reddit（常被擋，擋了就跳過）
  3. 新的消息一次丟給 AI 打分（-5 很壞 … +5 很好）
  4. 分數夠大、或股價動很大 → 通知你（Telegram；沒設定就 Mac 通知）
  5. 全部記在 data/watch.db，以後拿來對照「分數準不準」

用法：
  .venv/bin/python watch.py            跑一次
  .venv/bin/python watch.py --check    只檢查各個資料源通不通，不打分、不通知
  .venv/bin/python watch.py --report   把今天的分數整理成一份早報送出
  .venv/bin/python watch.py --dry      照常跑，但不送通知（印在畫面上）
  .venv/bin/python watch.py --status   印出目前狀態（給桌面 app 讀）
  .venv/bin/python watch.py --prices   只更新股價日線和其他訊號，不抓新聞、不打分

這個程式不會下單，也沒有下單的程式碼。
"""
import argparse
import email.utils
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path

import signals

HOME = Path(__file__).resolve().parent
DATA = HOME / "data"
DATA.mkdir(exist_ok=True)
DB_PATH = DATA / "watch.db"
LOG_PATH = DATA / "watch.log"
UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/120 Safari/537.36")


# ---------- 小工具 ----------

def log(msg):
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S} {msg}"
    print(line)
    with open(LOG_PATH, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def load_config():
    return json.loads((HOME / "config.json").read_text(encoding="utf-8"))


def load_secrets():
    """secrets.env：Telegram 的 token 和 chat id。這個檔不進 git。"""
    out = {}
    p = HOME / "secrets.env"
    if p.exists():
        for line in p.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k.strip()] = v.strip().strip('"')
    return out


def http_get(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def run_lock():
    """一次只准一輪在跑（手動按的和背景排程可能撞在一起）。拿不到回傳 None。"""
    import fcntl
    global _LOCK_FILE
    f = open(DB_PATH.parent / "run.lock", "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.close()
        return None
    _LOCK_FILE = f       # 留著不關，整輪跑完程式結束才放開
    return f


_LOCK_FILE = None


def db():
    con = sqlite3.connect(DB_PATH, timeout=30)
    con.executescript("""
    CREATE TABLE IF NOT EXISTS items(
        id TEXT PRIMARY KEY, seen_at TEXT, source TEXT, query TEXT,
        title TEXT, link TEXT, published TEXT);
    CREATE TABLE IF NOT EXISTS scores(
        item_id TEXT, code TEXT, impact INTEGER, importance INTEGER,
        reason TEXT, scored_at TEXT, engine TEXT,
        PRIMARY KEY(item_id, code));
    CREATE TABLE IF NOT EXISTS prices(
        code TEXT, at TEXT, price REAL, change_pct REAL);
    CREATE TABLE IF NOT EXISTS alerts(
        key TEXT PRIMARY KEY, sent_at TEXT, text TEXT);
    CREATE TABLE IF NOT EXISTS daily(
        code TEXT, date TEXT, close REAL, volume REAL, PRIMARY KEY(code, date));
    CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE IF NOT EXISTS runs(
        at TEXT, holdings TEXT, prices TEXT, status TEXT,
        n_items INTEGER, n_new INTEGER, n_scores INTEGER, n_alerts INTEGER,
        error TEXT);
    """)
    signals.ensure_tables(con)
    return con


# ---------- 1. 持股 ----------

def moomoo_installed():
    """moomoo 的讀取套件有沒有裝。沒裝也能用，只是讀不到 moomoo 的持股和日線。"""
    import importlib.util
    return importlib.util.find_spec("moomoo") is not None


def holdings_from_moomoo(cfg):
    """回傳 ({code: name}, {code: (price, change_pct)})，OpenD 沒開回傳 None。"""
    mc = cfg["moomoo"]
    if not mc.get("enabled"):
        return None
    import socket
    s = socket.socket()
    s.settimeout(2)
    try:
        s.connect((mc["host"], mc["port"]))
    except OSError:
        return None
    finally:
        s.close()

    if not moomoo_installed():
        log("moomoo 的套件沒裝（moomoo-api），這次不讀 moomoo 持股")
        return None
    import logging
    logging.disable(logging.CRITICAL)
    import moomoo as m
    m.SysConfig.enable_proto_encrypt(False)

    held = {}
    for market in mc["markets"]:
        ctx = m.OpenSecTradeContext(
            filter_trdmarket=getattr(m.TrdMarket, market),
            host=mc["host"], port=mc["port"],
            security_firm=getattr(m.SecurityFirm, mc["security_firm"]))
        try:
            ret, accs = ctx.get_acc_list()
            if ret != m.RET_OK:
                log(f"moomoo {market} 帳戶清單讀不到：{accs}")
                continue
            for _, acc in accs.iterrows():
                if acc.get("trd_env") != m.TrdEnv.REAL:
                    continue
                ret, pos = ctx.position_list_query(
                    trd_env=m.TrdEnv.REAL, acc_id=int(acc["acc_id"]),
                    refresh_cache=True)
                if ret != m.RET_OK:
                    log(f"moomoo {market} 持股讀不到：{pos}")
                    continue
                for _, p in pos.iterrows():
                    if float(p.get("qty", 0) or 0) > 0:
                        held[p["code"]] = p.get("stock_name") or p["code"]
        finally:
            ctx.close()

    prices = {}
    if held:
        q = m.OpenQuoteContext(host=mc["host"], port=mc["port"])
        try:
            ret, snap = q.get_market_snapshot(list(held))
            if ret == m.RET_OK:
                for _, r in snap.iterrows():
                    last, prev = r.get("last_price"), r.get("prev_close_price")
                    if last and prev:
                        prices[r["code"]] = (float(last), (last - prev) / prev * 100)
            else:
                log(f"moomoo 股價讀不到：{snap}")
        finally:
            q.close()
    return held, prices


def watchlist(cfg):
    return {k: v for k, v in cfg["watchlist"].items() if not k.startswith("_")}


def get_holdings(cfg):
    """回傳 (要盯的 {code: name}, 即時價, 來源說明, moomoo 讀到的代碼)。
    自訂清單一定盯（裡面有「只觀察、沒持有」的）；moomoo 讀得到持股時，兩邊合起來。"""
    wl = watchlist(cfg)
    got = holdings_from_moomoo(cfg)
    if got and got[0]:
        merged = dict(got[0])
        merged.update(wl)        # 清單裡的名字是挑過的搜尋用名字，優先用
        extra = sum(1 for c in wl if c not in got[0])
        src = f"moomoo {len(got[0])} 支" + (f"＋自訂清單另外 {extra} 支" if extra else "")
        return merged, got[1], src, list(got[0])
    why = "沒連 moomoo" if got is None else "moomoo 沒讀到持股"
    return wl, {}, f"自訂清單（{why}）", []


# ---------- 1b. 股價歷史（畫走勢圖用）----------

def history_moomoo(cfg, code, days):
    """從 OpenD 拿日線。回傳 [(date, close, volume)]。"""
    import logging
    logging.disable(logging.CRITICAL)
    import moomoo as m
    from datetime import timedelta
    mc = cfg["moomoo"]
    q = m.OpenQuoteContext(host=mc["host"], port=mc["port"])
    try:
        start = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d")
        end = datetime.now().strftime("%Y-%m-%d")
        # 一定要給 end：只給 start 的話 moomoo 只回 start 之後 365 天，最近的日子會拿不到
        ret, df, _ = q.request_history_kline(code, start=start, end=end, ktype=m.KLType.K_DAY,
                                             max_count=1000)
        if ret != m.RET_OK:
            raise RuntimeError(str(df))
        return [(str(r["time_key"])[:10], float(r["close"]), float(r["volume"]))
                for _, r in df.iterrows()]
    finally:
        q.close()


def history_nasdaq(code, days):
    """美股備用：nasdaq.com 的公開日線。回傳 [(date, close, volume)]。"""
    from datetime import timedelta
    sym = code.split(".", 1)[-1]
    to = datetime.now().strftime("%Y-%m-%d")
    frm = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d")
    last_err = None
    for asset in ("stocks", "etf"):
        url = (f"https://api.nasdaq.com/api/quote/{urllib.parse.quote(sym)}/historical"
               f"?assetclass={asset}&fromdate={frm}&todate={to}&limit=400")
        req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                j = json.loads(r.read())
            rows = (((j.get("data") or {}).get("tradesTable") or {}).get("rows")) or []
            out = []
            for row in rows:
                mm, dd, yy = row["date"].split("/")
                close = float(row["close"].replace("$", "").replace(",", ""))
                vol = row.get("volume", "0").replace(",", "")
                out.append((f"{yy}-{mm}-{dd}", close, float(vol) if vol.isdigit() else 0.0))
            if out:
                return sorted(out)
        except Exception as e:
            last_err = e
    raise RuntimeError(f"Nasdaq 沒有 {sym} 的資料（{last_err}）")


def update_history(cfg, con, holdings, force=False):
    """每支股票最多 3 小時抓一次日線，存進 daily 表。回傳狀態文字。"""
    use_moomoo = cfg["moomoo"].get("enabled") and opend_open(cfg) and moomoo_installed()
    ok, skipped, failed, need_moomoo = 0, 0, [], 0
    no_right = {}                 # 市場 → 幾支：moomoo 帳戶沒有那個市場的報價權限
    codes = list(holdings)
    if any(c.startswith("US.") for c in codes) and signals.BENCH not in codes:
        codes.append(signals.BENCH)   # 大盤，算動能時拿來比
    for code in codes:
        market = code.split(".", 1)[0]
        key = f"history:{code}"
        row = con.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        if row and not force and time.time() - float(row[0]) < 3 * 3600:
            skipped += 1
            continue
        if market in no_right:    # 這個市場已經知道沒權限，不再一支一支問
            no_right[market] += 1
            continue
        try:
            bars = None
            if use_moomoo:
                try:
                    bars = history_moomoo(cfg, code, 400)
                except Exception as e:
                    if "權限" in str(e) or "permission" in str(e).lower():
                        if market != "US":
                            no_right[market] = 1
                            continue
                    elif market != "US":
                        raise
            if bars is None:
                if market == "US":
                    bars = history_nasdaq(code, 400)
                    time.sleep(1)
                else:
                    need_moomoo += 1
                    continue
            con.executemany("INSERT OR REPLACE INTO daily VALUES(?,?,?,?)",
                            [(code, d, c, v) for d, c, v in bars])
            con.execute("INSERT OR REPLACE INTO meta VALUES(?,?)", (key, str(time.time())))
            ok += 1
        except Exception as e:
            failed.append(f"{code}（{str(e)[:80]}）")
    con.commit()
    src = "moomoo（美股拿不到時用 Nasdaq 公開日線）" if use_moomoo else "Nasdaq 公開日線"
    text = f"{src}：更新 {ok} 支、還新鮮跳過 {skipped} 支"
    if need_moomoo:
        text += f"、{need_moomoo} 支非美股要 moomoo OpenD 開著才有"
    names = {"MY": "馬股", "HK": "港股", "SG": "新加坡股"}
    for market, n in no_right.items():
        text += f"、{n} 支{names.get(market, market)}沒有走勢（moomoo 帳戶沒開這個市場的報價權限）"
    if failed:
        text += "、拿不到 " + "；".join(failed[:5]) + (f" 等 {len(failed)} 支" if len(failed) > 5 else "")
    return text


# ---------- 2. 消息 ----------

def google_news(query, cfg):
    q = f"{query} when:{cfg['news']['lookback']}"
    url = ("https://news.google.com/rss/search?q=" + urllib.parse.quote(q)
           + "&hl=en-US&gl=US&ceid=US:en")
    root = ET.fromstring(http_get(url))
    out = []
    for it in root.iter("item"):
        out.append({
            "source": "google_news",
            "title": (it.findtext("title") or "").strip(),
            "link": it.findtext("link") or "",
            "published": it.findtext("pubDate") or "",
        })
        if len(out) >= cfg["news"]["max_items_per_query"]:
            break
    return out


def bing_news(query, cfg):
    """備用新聞來源：Google 擋的時候用。只留 24 小時內的。"""
    url = ("https://www.bing.com/news/search?format=rss&qft=interval%3d%227%22&q="
           + urllib.parse.quote(query))
    root = ET.fromstring(http_get(url))
    out = []
    for it in root.iter("item"):
        pub = it.findtext("pubDate") or ""
        try:
            age = datetime.now(timezone.utc) - email.utils.parsedate_to_datetime(pub)
            if age.total_seconds() > 86400:
                continue
        except Exception:
            pass
        link = it.findtext("link") or ""
        real = urllib.parse.parse_qs(urllib.parse.urlparse(link).query).get("url")
        out.append({"source": "bing_news", "title": (it.findtext("title") or "").strip(),
                    "link": real[0] if real else link, "published": pub})
        if len(out) >= cfg["news"]["max_items_per_query"]:
            break
    return out


def news(query, cfg, counts):
    """先問 Google 新聞；被擋就等一下再試一次；還是不行改問 Bing。"""
    for attempt in (1, 2):
        try:
            got = google_news(query, cfg)
            counts["google"] += 1
            return got
        except Exception as e:
            last = e
            if attempt == 1:
                time.sleep(6)
    try:
        got = bing_news(query.replace(" stock", ""), cfg)
        counts["bing"] += 1
        return got
    except Exception as e2:
        counts["fail"] += 1
        log(f"新聞抓不到（Google：{last}；Bing：{e2}）：{query}")
        return []


def reddit(query, cfg):
    url = ("https://www.reddit.com/search.rss?sort=new&t=day&q="
           + urllib.parse.quote(query))
    raw = http_get(url)
    ns = {"a": "http://www.w3.org/2005/Atom"}
    root = ET.fromstring(raw)
    out = []
    for e in root.findall("a:entry", ns):
        link = e.find("a:link", ns)
        out.append({
            "source": "reddit",
            "title": (e.findtext("a:title", "", ns) or "").strip(),
            "link": link.get("href") if link is not None else "",
            "published": e.findtext("a:updated", "", ns),
        })
        if len(out) >= cfg["news"]["max_items_per_query"]:
            break
    return out


def search_name(code, name):
    """搜尋用的字：美股用代碼 + 名字，其他市場用名字。"""
    sym = code.split(".", 1)[-1]
    if code.startswith("US."):
        return f'"{sym}" OR "{name}" stock'
    return f'"{name}"'


def collect(cfg, holdings, status):
    items = []
    queries = [(code, search_name(code, name)) for code, name in holdings.items()]
    # 人物／機構：一般是整個名字照字找；自己帶引號的（"A" OR "B"）照原樣搜
    queries += [(f"人物:{p}", p if '"' in p else f'"{p}"') for p in cfg["people"]["list"]]
    counts = {"google": 0, "bing": 0, "fail": 0}
    for tag, q in queries:
        for it in news(q, cfg, counts):
            it["query"] = tag
            items.append(it)
        time.sleep(2)
    status["新聞"] = (f"Google {counts['google']} 個查詢、Bing 備用 {counts['bing']} 個、"
                    f"抓不到 {counts['fail']} 個")
    if cfg["news"].get("reddit"):
        for code, name in holdings.items():
            try:
                for it in reddit(code.split(".", 1)[-1] if code.startswith("US.") else name, cfg):
                    it["query"] = code
                    items.append(it)
                status["reddit"] = "OK"
            except Exception as e:
                status["reddit"] = f"被擋或失敗：{e}"
                break  # 被擋一次就整輪跳過，不要一直敲
            time.sleep(2)
    for it in items:
        it["id"] = hashlib.sha1((it["title"] + "|" + it["query"]).encode()).hexdigest()[:16]
    return items


# ---------- 3. AI 打分 ----------

SYSTEM = (
    "你是股票新聞分類員。你只判斷每則消息對指定股票是好消息還是壞消息、多重要，"
    "不給買賣建議。只回 JSON，不要其他字。"
)


def build_prompt(holdings, items):
    lines = ["持有/盯的股票："]
    for code, name in holdings.items():
        lines.append(f"- {code}（{name}）")
    lines.append("")
    lines.append("消息清單（id | 來源 | 搜尋詞 | 標題）：")
    for it in items:
        lines.append(f"{it['id']} | {it['source']} | {it['query']} | {it['title']}")
    lines.append("""
對每一則消息，判斷它跟上面哪幾支股票有關（無關的消息就不要列）。每個「消息×股票」回一筆：
{"id": 消息id, "code": 股票代碼（照上面寫法）, "impact": -5 到 5 的整數（-5 很壞，0 中性，5 很好）,
 "importance": 0 到 3 的整數（0 雜訊，1 小事，2 值得注意，3 可能讓股價大動）,
 "reason": 繁體中文一句話，20 字內}
人物消息：只有在這個人的話會影響上面某支股票時才列。
公司名字很短、是縮寫、或會跟別的詞撞名時，標題要明確在講這家公司才算；不確定是不是同一家，就不要列。
同一件事被好幾篇報導，只給其中最清楚的一篇 importance ≥ 2，其他給 0。
只回一個 JSON 陣列。""")
    return "\n".join(lines)


def ask_claude(prompt, cfg):
    cmd = ["claude", "-p", "--model", cfg["ai"]["claude_model"],
           "--tools", "", "--strict-mcp-config", "--no-session-persistence",
           "--system-prompt", SYSTEM]
    try:
        r = subprocess.run(cmd, input=prompt, capture_output=True, text=True, timeout=300)
    except FileNotFoundError:
        raise RuntimeError("找不到 claude 指令。打分要用 Claude Code（先安裝並登入），"
                           "或到設定把 AI 改成本機的 Splash")
    if r.returncode != 0:
        raise RuntimeError(f"claude 回錯：{(r.stderr.strip() or r.stdout.strip())[:300]}")
    return r.stdout


def ask_splash(prompt, cfg):
    body = json.dumps({
        "messages": [{"role": "system", "content": SYSTEM},
                     {"role": "user", "content": prompt}],
        "temperature": 0.1,
    }).encode()
    req = urllib.request.Request(cfg["ai"]["splash_url"], data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=900) as r:
        return json.loads(r.read())["choices"][0]["message"]["content"]


def parse_json_array(text):
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.S)
    m = re.search(r"\[.*\]", text, flags=re.S)
    if not m:
        raise ValueError(f"AI 沒回 JSON：{text[:200]}")
    return json.loads(m.group(0))


def score(cfg, holdings, items):
    if not items:
        return []
    engine = cfg["ai"]["engine"]
    out = []
    for i in range(0, len(items), 60):  # 一批最多 60 則，省額度
        prompt = build_prompt(holdings, items[i:i + 60])
        raw = ask_claude(prompt, cfg) if engine == "claude" else ask_splash(prompt, cfg)
        ids = {it["id"] for it in items[i:i + 60]}
        for s in parse_json_array(raw):
            if s.get("id") in ids and s.get("code") in holdings:
                s["impact"] = max(-5, min(5, int(s.get("impact", 0))))
                s["importance"] = max(0, min(3, int(s.get("importance", 0))))
                out.append(s)
    return out


# ---------- 4. 通知 ----------

def notify(text, secrets, dry):
    if dry:
        print("\n----- 通知（--dry，沒送出）-----\n" + text + "\n-----")
        return "dry"
    tok, chat = secrets.get("TELEGRAM_BOT_TOKEN"), secrets.get("TELEGRAM_CHAT_ID")
    if tok and chat:
        body = urllib.parse.urlencode({"chat_id": chat, "text": text,
                                       "disable_web_page_preview": "true"}).encode()
        urllib.request.urlopen(f"https://api.telegram.org/bot{tok}/sendMessage",
                               data=body, timeout=15).read()
        return "telegram"
    first = text.splitlines()[0][:80].replace('"', "'")
    rest = " ".join(text.splitlines()[1:])[:200].replace('"', "'")
    subprocess.run(["osascript", "-e",
                    f'display notification "{rest}" with title "股票哨兵" subtitle "{first}"'])
    return "mac"


def already_sent(con, key):
    return con.execute("SELECT 1 FROM alerts WHERE key=?", (key,)).fetchone() is not None


def mark_sent(con, key, text):
    con.execute("INSERT OR IGNORE INTO alerts VALUES(?,?,?)",
                (key, datetime.now().isoformat(timespec="seconds"), text))


def record_run(con, at, holdings, prices, status, n_items, n_new, n_scores, n_alerts, error):
    con.execute("INSERT INTO runs VALUES(?,?,?,?,?,?,?,?,?)",
                (at, json.dumps(holdings, ensure_ascii=False),
                 json.dumps(prices), json.dumps(status, ensure_ascii=False),
                 n_items, n_new, n_scores, n_alerts, error))


def opend_open(cfg):
    import socket
    s = socket.socket()
    s.settimeout(1)
    try:
        s.connect((cfg["moomoo"]["host"], cfg["moomoo"]["port"]))
        return True
    except OSError:
        return False
    finally:
        s.close()


def known_holdings(cfg, con):
    """不連 moomoo 的情況下，現在該盯哪些：上次是從 moomoo 讀到的就沿用，否則用設定裡的清單。"""
    last = con.execute("SELECT holdings, prices, status FROM runs WHERE holdings != '{}'"
                       " ORDER BY at DESC LIMIT 1").fetchone()
    wl = watchlist(cfg)
    st = json.loads(last[2] or "{}") if last else {}
    if last and st.get("持股來源", "").startswith("moomoo"):
        held = json.loads(last[0])
        if "moomoo代碼" in st:      # 只留 moomoo 讀到的；自訂清單用現在的（可能剛改過）
            held = {c: n for c, n in held.items() if c in st["moomoo代碼"]}
        held.update(wl)
        return held, json.loads(last[1] or "{}")
    return wl, {}


def status_json():
    """給桌面 app 讀的狀態。不連網、不打分，只讀本機資料。"""
    cfg, secrets = load_config(), load_secrets()
    con = db()
    last = con.execute("SELECT at, holdings, prices, status, n_items, n_new, n_scores,"
                       " n_alerts, error FROM runs ORDER BY at DESC LIMIT 1").fetchone()
    holdings, prices = known_holdings(cfg, con)
    from datetime import timedelta
    since = (datetime.now() - timedelta(hours=24)).isoformat(timespec="seconds")
    stocks = []
    short = {k: v for k, v in (cfg.get("short_names") or {}).items() if not k.startswith("_")}
    for code, name in holdings.items():
        rows = con.execute("""
            SELECT s.impact, s.importance, s.reason, i.title, i.link, i.source, s.scored_at
            FROM scores s JOIN items i ON i.id = s.item_id
            WHERE s.code=? AND s.scored_at>=?
            ORDER BY s.importance DESC, ABS(s.impact) DESC, s.scored_at DESC""",
                           (code, since)).fetchall()
        pr = prices.get(code)
        hist = con.execute("SELECT date, close FROM daily WHERE code=? ORDER BY date DESC"
                           " LIMIT 260", (code,)).fetchall()[::-1]
        day_scores = con.execute("""
            SELECT substr(scored_at, 1, 10), SUM(impact*importance) FROM scores
            WHERE code=? GROUP BY 1 ORDER BY 1""", (code,)).fetchall()
        price, change, price_date = (pr[0], pr[1], None) if pr else (None, None, None)
        if price is None and len(hist) >= 2:   # 沒有即時價：用最後一天收盤
            price = hist[-1][1]
            change = (hist[-1][1] - hist[-2][1]) / hist[-2][1] * 100
            price_date = hist[-1][0]
        stocks.append({
            "code": code, "name": name,
            "ticker": short.get(code) or code.split(".", 1)[-1],
            "market": code.split(".", 1)[0] if "." in code else "",
            "price": price,
            "change_pct": change,
            "price_date": price_date,
            "history": [{"d": d, "c": c} for d, c in hist],
            "day_scores": [{"d": d, "s": sc} for d, sc in day_scores],
            "signals": signals.for_stock(con, cfg, code),
            "score": sum(r[0] * r[1] for r in rows),
            "n": len(rows),
            "n_big": sum(1 for r in rows if r[1] >= 2),
            "items": [{"impact": r[0], "importance": r[1], "reason": r[2],
                       "title": r[3], "link": r[4], "source": r[5], "at": r[6]}
                      for r in rows[:20]],
        })
    alerts = [{"at": a, "text": t} for a, t in con.execute(
        "SELECT sent_at, text FROM alerts ORDER BY sent_at DESC LIMIT 30")]
    out = {
        "last_run": None if not last else {
            "at": last[0], "status": json.loads(last[3] or "{}"),
            "n_items": last[4], "n_new": last[5], "n_scores": last[6],
            "n_alerts": last[7], "error": last[8]},
        "stocks": stocks,
        "alerts": alerts,
        "opend_open": bool(cfg["moomoo"].get("enabled")) and opend_open(cfg),
        "telegram": bool(secrets.get("TELEGRAM_BOT_TOKEN") and secrets.get("TELEGRAM_CHAT_ID")),
        "engine": cfg["ai"]["engine"],
    }
    print(json.dumps(out, ensure_ascii=False))


def test_notify():
    """送一則測試通知。Telegram 填了 token 但沒填 chat id：自動去找（要先對機器人說過一句話）。"""
    secrets = load_secrets()
    tok, chat = secrets.get("TELEGRAM_BOT_TOKEN"), secrets.get("TELEGRAM_CHAT_ID")
    if tok and not chat:
        raw = json.loads(http_get(f"https://api.telegram.org/bot{tok}/getUpdates"))
        chats = [u["message"]["chat"]["id"] for u in raw.get("result", []) if "message" in u]
        if not chats:
            print("找不到 Chat ID：先在 Telegram 對你的機器人說一句話，再按一次。")
            sys.exit(1)
        chat = str(chats[-1])
        secrets["TELEGRAM_CHAT_ID"] = chat
        p = HOME / "secrets.env"
        p.write_text("# Telegram 機器人資料。只留在這台 Mac。\n"
                     f"TELEGRAM_BOT_TOKEN={tok}\nTELEGRAM_CHAT_ID={chat}\n", encoding="utf-8")
        os.chmod(p, 0o600)
    via = notify("股票哨兵\n測試：看到這則，代表通知通了。", secrets, False)
    print({"telegram": "已送到 Telegram，去手機看", "mac": "已送 Mac 通知，看螢幕右上角"}[via])


# ---------- 主流程 ----------

def run(args):
    cfg, secrets = load_config(), load_secrets()
    con = db()
    status = {}
    holdings, prices, hsrc, from_moomoo = get_holdings(cfg)
    status["持股來源"] = hsrc
    if from_moomoo:
        status["moomoo代碼"] = from_moomoo
    log(f"盯 {len(holdings)} 支（{hsrc}）")
    now = datetime.now().isoformat(timespec="seconds")
    for code, (p, chg) in prices.items():
        con.execute("INSERT INTO prices VALUES(?,?,?,?)", (code, now, p, chg))
    status["走勢圖"] = update_history(cfg, con, holdings)
    status["其他訊號"] = signals.update(cfg, con, holdings)
    signals.log_today(con, cfg, holdings)
    con.commit()     # 先存好：下面抓新聞、打分要好幾分鐘，不能一直佔著資料庫

    items = collect(cfg, holdings, status)
    new = [it for it in items
           if not con.execute("SELECT 1 FROM items WHERE id=?", (it["id"],)).fetchone()]
    log(f"抓到 {len(items)} 則，新的 {len(new)} 則")

    if args.check:
        print(json.dumps(status, ensure_ascii=False, indent=2))
        for it in new[:10]:
            print(f"  [{it['source']}] {it['query']} | {it['title'][:90]}")
        return

    scores = score(cfg, holdings, new) if new else []
    by_id = {it["id"]: it for it in new}
    for it in new:
        con.execute("INSERT OR IGNORE INTO items VALUES(?,?,?,?,?,?,?)",
                    (it["id"], now, it["source"], it["query"], it["title"],
                     it["link"], it["published"]))
    for s in scores:
        con.execute("INSERT OR REPLACE INTO scores VALUES(?,?,?,?,?,?,?)",
                    (s["id"], s["code"], s["impact"], s["importance"],
                     s.get("reason", ""), now, cfg["ai"]["engine"]))
    log(f"打分 {len(scores)} 筆（{cfg['ai']['engine']}）")

    # 要通知的：大消息 + 股價大動
    al = cfg["alert"]
    msgs = []
    for s in sorted(scores, key=lambda s: -abs(s["impact"])):
        if abs(s["impact"]) >= al["news_impact_at_least"] and s["importance"] >= 2:
            key = f"news:{s['id']}:{s['code']}"
            if already_sent(con, key):
                continue
            it = by_id[s["id"]]
            arrow = "📈" if s["impact"] > 0 else "📉"
            msgs.append((key, f"{arrow} {signals.label(cfg, s['code'])} {s['impact']:+d}｜{s.get('reason','')}\n"
                              f"{it['title']}\n{it['link']}"))
    today = datetime.now().strftime("%Y-%m-%d")
    for code, (p, chg) in prices.items():
        if abs(chg) >= al["price_move_pct_at_least"]:
            key = f"price:{code}:{today}:{int(chg // al['price_move_pct_at_least'])}"
            if not already_sent(con, key):
                msgs.append((key, f"⚠️ {signals.label(cfg, code)} 今天 {chg:+.1f}%（現價 {p}）"))

    for key, text in signals.alerts(con, cfg, holdings):
        if not already_sent(con, key):
            msgs.append((key, text))

    for key, text in msgs:
        via = notify("股票哨兵\n" + text, secrets, args.dry)
        if not args.dry:
            mark_sent(con, key, text)
        log(f"通知（{via}）：{text.splitlines()[0]}")
    if not msgs:
        log("沒有要通知的")
    record_run(con, now, holdings, prices, status, len(items), len(new),
               len(scores), len(msgs), "")
    con.commit()


def report(args):
    cfg, secrets = load_config(), load_secrets()
    con = db()
    since = datetime.now().strftime("%Y-%m-%d")
    rows = con.execute("""
        SELECT code, SUM(impact*importance), COUNT(*),
               SUM(CASE WHEN importance>=2 THEN 1 ELSE 0 END)
        FROM scores WHERE scored_at >= ? GROUP BY code ORDER BY 2""", (since,)).fetchall()
    if not rows:
        text = f"股票哨兵 早報 {since}\n今天還沒有打過分的消息。"
    else:
        lines = [f"股票哨兵 早報 {since}",
                 "分數 = 每則消息（好壞 × 重要）加起來，只是參考，不是買賣建議。"]
        for code, tot, n, big in rows:
            lines.append(f"{code}：{tot:+d}（{n} 則，重要 {big} 則）")
            for imp, reason in con.execute("""
                SELECT impact, reason FROM scores WHERE code=? AND scored_at>=?
                AND importance>=2 ORDER BY ABS(impact) DESC LIMIT 3""", (code, since)):
                lines.append(f"   {imp:+d} {reason}")
        text = "\n".join(lines)
    via = notify(text, secrets, args.dry)
    log(f"早報送出（{via}）")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--report", action="store_true")
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--status", action="store_true")
    ap.add_argument("--test-notify", action="store_true")
    ap.add_argument("--prices", action="store_true")
    a = ap.parse_args()
    if a.prices:
        if run_lock() is None:      # 有一輪正在跑，它自己會更新股價
            print("有一輪正在看，這次不重抓")
            sys.exit(0)
        cfg = load_config()
        con = db()
        hold, _ = known_holdings(cfg, con)
        print(update_history(cfg, con, hold))
        print("其他訊號：" + signals.update(cfg, con, hold))
        signals.log_today(con, cfg, hold)
        con.commit()
        sys.exit(0)
    if a.test_notify:
        try:
            test_notify()
        except Exception as e:
            print(f"{type(e).__name__}: {e}")
            sys.exit(1)
        sys.exit(0)
    if a.status:
        status_json()
        sys.exit(0)
    if not a.report and run_lock() is None:
        log("已經有一輪在看了，這次跳過")
        sys.exit(0)
    try:
        report(a) if a.report else run(a)
    except Exception as e:
        log(f"出錯：{type(e).__name__}: {e}")
        if not (a.report or a.check):
            con = db()
            record_run(con, datetime.now().isoformat(timespec="seconds"),
                       {}, {}, {}, 0, 0, 0, 0, f"{type(e).__name__}: {e}"[:300])
            con.commit()
        sys.exit(1)
