"""新聞以外的三個訊號：內部人買進、動能、放空餘額。

只有美股有。每一項都是「幾百檔股票平均起來，機率稍微偏一邊」的研究結果，
不是哪一支會漲會跌的預告。研究出處在 docs/訊號研究.md。

資料來源：
  內部人買進  OpenInsider（第三方網站，整理 SEC Form 4 申報）
  動能        自己用股價日線算，跟大盤（SPY）比
  放空餘額    FINRA 官方（每月公布兩次）；股本數用 SEC 官方 XBRL

下面標「我設的門檻」的數字是這個程式自己定的，不是研究裡的數字，可以在 config.json 的 signals 改。
"""
import html
import json
import re
import time
import urllib.parse
import urllib.request
from datetime import datetime, timedelta

BROWSER_UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
              "(KHTML, like Gecko) Chrome/120 Safari/537.36")
PLAIN_UA = "StockWatch/0.1 (personal research tool)"
BENCH = "US.SPY"   # 大盤的代表：追蹤 S&P 500 的 ETF

DEFAULTS = {
    "short_pct_warn": 10,        # 放空佔股本超過這個 % 就標警示（我設的門檻）
    "short_change_warn": 20,     # 放空比上一期多這個 % 就標警示（我設的門檻）
    "momentum_gap_pp": 10,       # 12 個月漲幅比大盤多/少這麼多個百分點才算強/弱（我設的門檻）
    "market_drawdown_warn": 20,  # 大盤離一年高點跌超過這個 % 就提醒動能容易失靈（我設的門檻）
    "insider_days": 90, "insider_plan_min_people": 5,          # 內部人買進看最近幾天
}


def label(cfg, code):
    """通知裡叫這支股票的名字：config 的 short_names 有就用（馬股在交易所的短名），沒有就用代號。"""
    short = (cfg.get("short_names") or {}).get(code)
    return short or code.split(".", 1)[-1]


def opts(cfg):
    return {**DEFAULTS, **{k: v for k, v in (cfg.get("signals") or {}).items()
                           if not k.startswith("_")}}


def _get(url, ua=BROWSER_UA, data=None, headers=None, timeout=20):
    h = {"User-Agent": ua}
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def ensure_tables(con):
    con.executescript("""
    CREATE TABLE IF NOT EXISTS insider(
        code TEXT, filed TEXT, trade_date TEXT, name TEXT, title TEXT, type TEXT,
        price REAL, qty REAL, value REAL,
        PRIMARY KEY(code, filed, name, type, qty));
    CREATE TABLE IF NOT EXISTS short_interest(
        code TEXT, settle TEXT, short_qty REAL, prev_qty REAL, change_pct REAL,
        adv REAL, days_to_cover REAL, PRIMARY KEY(code, settle));
    CREATE TABLE IF NOT EXISTS shares_out(code TEXT PRIMARY KEY, shares REAL, as_of TEXT);
    CREATE TABLE IF NOT EXISTS signal_log(
        date TEXT, code TEXT, key TEXT, level TEXT, text TEXT,
        PRIMARY KEY(date, code, key));
    CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE IF NOT EXISTS stock_kind(code TEXT PRIMARY KEY, kind TEXT, at REAL);
    """)
    if "split" not in [r[1] for r in con.execute("PRAGMA table_info(short_interest)")]:
        con.execute("ALTER TABLE short_interest ADD COLUMN split TEXT")


def _fresh(con, key, hours):
    row = con.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    return bool(row) and time.time() - float(row[0]) < hours * 3600


def _touch(con, key):
    con.execute("INSERT OR REPLACE INTO meta VALUES(?,?)", (key, str(time.time())))


def _num(s):
    s = (s or "").replace("$", "").replace(",", "").replace("+", "").strip()
    try:
        return float(s)
    except ValueError:
        return 0.0


# ---------- 內部人買進（OpenInsider）----------

def fetch_insider(sym):
    """回傳 [(filed, trade_date, name, title, type, price, qty, value)]，近 180 天。"""
    url = ("http://openinsider.com/screener?s=" + urllib.parse.quote(sym)
           + "&fd=180&xp=1&xs=1&cnt=100")
    page = _get(url).decode("utf-8", "replace")
    m = re.search(r'<table[^>]*class="[^"]*tinytable', page)
    if not m:
        if "openinsider" in page.lower():
            return []          # 網站有回應，只是這支沒有資料
        raise RuntimeError("OpenInsider 回的不是預期的頁面")
    table = page[m.start():]
    heads = [html.unescape(re.sub(r"<[^>]+>", "", h)).replace("\xa0", " ").strip()
             for h in re.findall(r"<th[^>]*>(.*?)</th>", table, flags=re.S)]
    want = ["Filing Date", "Trade Date", "Ticker", "Insider Name", "Title", "Trade Type",
            "Price", "Qty", "Owned"]
    # 欄位順序要跟下面取 cells[1]、[2]、[4]… 的位置對得上；網站改版就停下來，不要亂讀
    if "Filing Date" not in heads or heads[heads.index("Filing Date"):][:9] != want \
            or heads.index("Filing Date") != 1 or heads[11:12] != ["Value"]:
        raise RuntimeError("OpenInsider 的表格欄位變了，要改程式")
    out = []
    for row in re.findall(r"<tr[^>]*>(.*?)</tr>", table, flags=re.S):
        cells = [html.unescape(re.sub(r"<[^>]+>", "", c)).replace("\xa0", " ").strip()
                 for c in re.findall(r"<td[^>]*>(.*?)</td>", row, flags=re.S)]
        if len(cells) < 12 or not re.match(r"\d{4}-\d\d-\d\d", cells[1]):
            continue
        out.append((cells[1][:10], cells[2][:10], cells[4], cells[5], cells[6],
                    _num(cells[7]), _num(cells[8]), _num(cells[11])))
    return out


# ---------- 放空餘額（FINRA）和股本（SEC）----------

def fetch_short_interest(sym):
    """回傳 [(settle, short_qty, prev_qty, change_pct, adv, days_to_cover, split)]，近 75 天。
    split：FINRA 標這一期有拆股（'S'），這時候跟上一期的股數不能比。"""
    body = json.dumps({
        "limit": 50,
        "compareFilters": [{"compareType": "EQUAL", "fieldName": "symbolCode",
                            "fieldValue": sym}],
        "dateRangeFilters": [{"fieldName": "settlementDate",
                              "startDate": (datetime.now() - timedelta(days=75)).strftime("%Y-%m-%d"),
                              "endDate": datetime.now().strftime("%Y-%m-%d")}],
    }).encode()
    raw = _get("https://api.finra.org/data/group/otcMarket/name/consolidatedShortInterest",
               ua=PLAIN_UA, data=body,
               headers={"Content-Type": "application/json", "Accept": "application/json"})
    rows = json.loads(raw) if raw.strip() else []
    if isinstance(rows, dict):
        raise RuntimeError(str(rows.get("message", rows))[:200])
    return [(r["settlementDate"], r.get("currentShortPositionQuantity") or 0,
             r.get("previousShortPositionQuantity") or 0, r.get("changePercent") or 0,
             r.get("averageDailyVolumeQuantity") or 0, r.get("daysToCoverQuantity") or 0,
             (r.get("stockSplitFlag") or "").strip() or None)
            for r in rows]


def fetch_kind(sym):
    """這支是什麼：stock（一般個股）、etf、foreign（外國公司的存託憑證 ADR）。來源：nasdaq.com 公開資料。"""
    for asset in ("stocks", "etf"):
        try:
            j = json.loads(_get(f"https://api.nasdaq.com/api/quote/{urllib.parse.quote(sym)}/info"
                                f"?assetclass={asset}", ua=PLAIN_UA,
                                headers={"Accept": "application/json"}))
        except Exception:
            continue
        d = j.get("data")
        if d:
            if asset == "etf":
                return "etf"
            return "foreign" if "depositary" in (d.get("stockType") or "").lower() else "stock"
        time.sleep(0.4)
    return None


def kind_of(con, code):
    r = con.execute("SELECT kind FROM stock_kind WHERE code=?", (code,)).fetchone()
    return r[0] if r else None


def fetch_shares_outstanding(sym):
    """SEC 官方：公司財報封面寫的流通股數。回傳 (shares, as_of, form) 或 None。"""
    raw = json.loads(_get("https://efts.sec.gov/LATEST/search-index?keysTyped="
                          + urllib.parse.quote(sym), ua=PLAIN_UA))
    cik = None
    for h in raw.get("hits", {}).get("hits", []):
        tickers = [t.strip().upper() for t in (h["_source"].get("tickers") or "").split(",")]
        if sym.upper() in tickers:
            cik = int(h["_id"])
            break
    if cik is None:
        return None
    time.sleep(0.3)
    j = json.loads(_get(f"https://data.sec.gov/api/xbrl/companyconcept/CIK{cik:010d}"
                        "/dei/EntityCommonStockSharesOutstanding.json", ua=PLAIN_UA))
    units = (j.get("units") or {}).get("shares") or []
    if not units:
        return None
    last = max(units, key=lambda u: u["end"])
    return float(last["val"]), last["end"], last.get("form") or ""


# ---------- 更新（每次看的時候叫一次，有快取）----------

def update(cfg, con, holdings, force=False):
    """抓三個訊號要的資料。回傳狀態文字。"""
    ensure_tables(con)
    us = [c for c in holdings if c.startswith("US.")]
    done, failed = 0, []
    for code in us:
        sym = code.split(".", 1)[1]
        if kind_of(con, code) is None or not _fresh(con, f"kind:{code}", 24 * 30):
            k = fetch_kind(sym)
            if k:
                con.execute("INSERT OR REPLACE INTO stock_kind VALUES(?,?,?)", (code, k, time.time()))
                _touch(con, f"kind:{code}")
            time.sleep(0.5)
        if kind_of(con, code) == "etf":
            continue       # ETF 沒有內部人，放空也不當訊號（研究看的是個股）
        try:
            if force or not _fresh(con, f"insider:{code}", 6):
                for r in fetch_insider(sym):
                    con.execute("INSERT OR IGNORE INTO insider VALUES(?,?,?,?,?,?,?,?,?)",
                                (code,) + r)
                _touch(con, f"insider:{code}")
                done += 1
                time.sleep(1.5)
        except Exception as e:
            failed.append(f"內部人 {sym}（{e}）")
        try:
            if force or not _fresh(con, f"short:{code}", 24):
                for r in fetch_short_interest(sym):
                    con.execute("INSERT OR REPLACE INTO short_interest VALUES(?,?,?,?,?,?,?,?)",
                                (code,) + r)
                _touch(con, f"short:{code}")
                done += 1
                time.sleep(0.5)
        except Exception as e:
            failed.append(f"放空 {sym}（{e}）")
        try:
            if force or not _fresh(con, f"shares:{code}", 24 * 7):
                got = fetch_shares_outstanding(sym)
                if got and got[2] in ("20-F", "40-F"):
                    # 外國公司：封面的股數是原股，美國掛牌的可能是存託憑證，單位不同，不拿來算佔比
                    con.execute("INSERT OR REPLACE INTO stock_kind VALUES(?,?,?)",
                                (code, "foreign", time.time()))
                    con.execute("DELETE FROM shares_out WHERE code=?", (code,))
                elif got:
                    con.execute("INSERT OR REPLACE INTO shares_out VALUES(?,?,?)",
                                (code, got[0], got[1]))
                _touch(con, f"shares:{code}")
                time.sleep(0.5)
        except Exception as e:
            failed.append(f"股本 {sym}（{e}）")
    con.commit()
    text = f"更新 {done} 項" if done else "都還新鮮，沒重抓"
    if failed:
        text += "；拿不到：" + "；".join(failed)
    return text


# ---------- 算訊號 ----------

def _closes(con, code):
    return [r[0] for r in con.execute(
        "SELECT close FROM daily WHERE code=? ORDER BY date", (code,))]


def _mom_12_1(closes):
    """過去 12 個月、不算最近 1 個月的漲幅。資料不夠回 None。"""
    if len(closes) < 253:
        return None
    return closes[-22] / closes[-253] - 1


def momentum(con, cfg, code):
    o = opts(cfg)
    last_date = con.execute("SELECT MAX(date) FROM daily WHERE code=?", (code,)).fetchone()[0]
    sig = {"key": "momentum", "title": "動能", "level": "none", "as_of": last_date,
           "source": "用股價日線自己算，跟大盤（SPY）比",
           "detail": "研究：過去一年漲得多的股票，之後 3–12 個月傾向繼續強。"
                     "這是幾百檔的平均，不是保證；大盤急跌後反彈時這個訊號會失靈。"}
    m = _mom_12_1(_closes(con, code))
    if m is None:
        sig["text"] = ("股價資料不到一年，還算不出來" if last_date or code.startswith("US.")
                       else "沒有這支的股價資料，算不出來（馬股要 moomoo 帳戶有馬股報價權限）")
        return sig
    bench = _closes(con, BENCH) if code.startswith("US.") else []
    b = _mom_12_1(bench)
    if b is None:
        sig.update(level="neutral", text=f"過去 12 個月（不算最近 1 個月）{m:+.0%}；沒有大盤可以比")
        return sig
    gap = (m - b) * 100
    if gap >= o["momentum_gap_pp"]:
        level, word = "good", f"比大盤強 {gap:.0f} 個百分點"
    elif gap <= -o["momentum_gap_pp"]:
        level, word = "warn", f"比大盤弱 {-gap:.0f} 個百分點"
    else:
        level, word = "neutral", "跟大盤差不多"
    text = f"過去 12 個月（不算最近 1 個月）{m:+.0%}，大盤 {b:+.0%}，{word}"
    year = bench[-252:]
    dd = (year[-1] / max(year) - 1) * 100
    if dd <= -o["market_drawdown_warn"]:
        text += f"。注意：大盤離一年高點 {dd:.0f}%，這種時候動能容易失靈"
    sig.update(level=level, text=text, value=round(gap, 1))
    return sig


def _split_plan_buys(buys, min_people):
    """buys 每筆的前三欄要是 (日期, 名字, 價格)。
    同一天、同一個價格、min_people 人以上一起買 → 看起來是公司的員工認股計畫（每月固定扣款買），
    不是高層自己決定掏錢買，研究講的不是這種。回傳 (算數的, 計畫式的批數)。
    這條規則是程式自己定的，不是研究裡的。"""
    groups = {}
    for r in buys:
        groups.setdefault((r[0], round(r[2] or 0, 2)), set()).add(r[1])
    plan = {k for k, names in groups.items() if len(names) >= min_people}
    real = [r for r in buys if (r[0], round(r[2] or 0, 2)) not in plan]
    return real, len(plan)


def insider(con, cfg, code):
    o = opts(cfg)
    sig = {"key": "insider", "title": "內部人買進", "level": "none", "as_of": None,
           "source": "OpenInsider（第三方網站，整理 SEC 的 Form 4 申報）",
           "detail": "研究：公司高層自己掏錢在公開市場買自家股票，之後一年平均表現較好；"
                     "賣出沒有參考價值（可能只是要用錢）。幾百檔的平均，不是保證。"}
    if not code.startswith("US."):
        sig["text"] = "只有美股有這項資料"
        return sig
    if kind_of(con, code) == "etf":
        sig["text"] = "ETF 沒有內部人，這項不適用"
        return sig
    row = con.execute("SELECT value FROM meta WHERE key=?", (f"insider:{code}",)).fetchone()
    if not row:
        sig["text"] = "還沒抓到資料"
        return sig
    sig["as_of"] = datetime.fromtimestamp(float(row[0])).strftime("%Y-%m-%d")
    days = o["insider_days"]
    since = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d")
    since30 = (datetime.now() - timedelta(days=30)).strftime("%Y-%m-%d")
    rows = con.execute("SELECT trade_date, name, price, title, type, qty, value FROM insider"
                       " WHERE code=? AND trade_date>=? ORDER BY trade_date DESC",
                       (code, since)).fetchall()
    buys, n_plan = _split_plan_buys([r for r in rows if r[4].startswith("P - Purchase")],
                                    o["insider_plan_min_people"])
    sells = [r for r in rows if r[4].startswith("S - Sale")]
    plan_note = (f"（另有 {n_plan} 批多人同一天同一個價的買進，看起來是員工認股計畫，不算）"
                 if n_plan else "")
    if not buys:
        sig.update(level="neutral",
                   text=f"近 {days} 天沒有內部人在公開市場買進"
                        + (f"（有 {len(sells)} 筆賣出，賣出不算訊號）" if sells else "")
                        + plan_note)
        return sig
    buyers = sorted({r[1] for r in buys})
    recent = {r[1] for r in buys if r[0] >= since30}
    total = sum(abs(r[6]) for r in buys)
    text = f"近 {days} 天有 {len(buyers)} 位內部人在公開市場買進，共約 ${total:,.0f}"
    if len(recent) >= 2:
        text += f"；其中 {len(recent)} 位在近 30 天內（多人同時買）"
    last = buys[0]
    text += f"。最近一筆：{last[0]} {last[1]}（{last[3]}）" + plan_note
    sig.update(level="good", text=text, value=len(buyers))
    return sig


def short_interest(con, cfg, code):
    o = opts(cfg)
    sig = {"key": "short", "title": "放空餘額", "level": "none", "as_of": None,
           "source": "FINRA 官方（每月公布兩次，結算日後約 7 個營業日才公布）；股本數來自 SEC",
           "detail": "放空 = 借股票來賣，賭它跌。研究：放空比例高的股票，之後平均表現較差。"
                     "當風險提醒看，不是保證會跌；放空的人被迫回補時股價反而會急漲。"}
    if not code.startswith("US."):
        sig["text"] = "只有美股有這項資料"
        return sig
    kind = kind_of(con, code)
    if kind == "etf":
        sig["text"] = "ETF 不看這項（研究看的是個股）"
        return sig
    r = con.execute("SELECT settle, short_qty, change_pct, days_to_cover, split FROM short_interest"
                    " WHERE code=? ORDER BY settle DESC LIMIT 1", (code,)).fetchone()
    if not r:
        sig["text"] = "還沒抓到資料"
        return sig
    settle, qty, chg, dtc, split = r
    sh = con.execute("SELECT shares, as_of FROM shares_out WHERE code=?", (code,)).fetchone()
    last_split = con.execute("SELECT MAX(settle) FROM short_interest WHERE code=?"
                             " AND split IS NOT NULL AND split != ''", (code,)).fetchone()[0]
    pct, note = None, None
    if kind == "foreign":
        note = "外國公司，股本的算法不同，不算佔股本多少"
    elif sh and sh[0]:
        if last_split and sh[1] <= last_split:
            note = "最近拆過股，官方的股本數還是拆股前的，先不算佔股本多少"
        else:
            pct = qty / sh[0] * 100
            if pct > 100:        # 不可能的數字：兩邊資料對不上，寧可不寫
                pct, note = None, "股本數對不上，不算佔股本多少"
    parts = [f"放空 {qty / 1e6:,.1f} 百萬股"]
    if pct is not None:
        parts.append(f"約佔股本 {pct:.1f}%")
    if split:
        parts.append("這一期有拆股，跟上一期不能比")
    else:
        parts.append(f"比上一期 {chg:+.1f}%")
    parts.append(f"約等於 {dtc:g} 天的成交量")
    text = "，".join(parts) + (f"（{note}）" if note else "")
    warn = (pct is not None and pct >= o["short_pct_warn"]) \
        or (not split and chg >= o["short_change_warn"])
    sig.update(level="warn" if warn else "neutral", text=text, as_of=settle,
               value=round(pct, 2) if pct is not None else None)
    return sig


def for_stock(con, cfg, code):
    ensure_tables(con)
    return [insider(con, cfg, code), momentum(con, cfg, code), short_interest(con, cfg, code)]


# ---------- 記錄和通知 ----------

def log_today(con, cfg, holdings):
    """每天把三個訊號的狀態記一筆，以後拿來對照股價。"""
    today = datetime.now().strftime("%Y-%m-%d")
    for code in holdings:
        for s in for_stock(con, cfg, code):
            if s["level"] != "none":
                con.execute("INSERT OR REPLACE INTO signal_log VALUES(?,?,?,?,?)",
                            (today, code, s["key"], s["level"], s.get("text", "")))


def alerts(con, cfg, holdings):
    """回傳 [(key, text)]：新的內部人買進、放空餘額大增。"""
    o = opts(cfg)
    out = []
    since = (datetime.now() - timedelta(days=4)).strftime("%Y-%m-%d")
    for code in holdings:
        if not code.startswith("US."):
            continue
        new = con.execute(
            "SELECT trade_date, name, price, filed, title, qty, value FROM insider WHERE code=?"
            " AND filed>=? AND type LIKE 'P - Purchase%'", (code, since)).fetchall()
        new, _ = _split_plan_buys(new, o["insider_plan_min_people"])
        for _d, name, _p, filed, title, qty, value in new:
            out.append((f"insider:{code}:{filed}:{name}",
                        f"🟢 {label(cfg, code)} 內部人買進｜{name}（{title}）買 {abs(qty):,.0f} 股，"
                        f"約 ${abs(value):,.0f}\n申報日 {filed}，資料：OpenInsider"))
        r = con.execute("SELECT settle, change_pct, short_qty, split FROM short_interest WHERE code=?"
                        " ORDER BY settle DESC LIMIT 1", (code,)).fetchone()
        if r and r[1] >= o["short_change_warn"] and not r[3] and kind_of(con, code) != "etf":
            out.append((f"short:{code}:{r[0]}",
                        f"⚠️ {label(cfg, code)} 放空餘額比上一期 {r[1]:+.1f}%（{r[2] / 1e6:,.1f} 百萬股）\n"
                        f"結算日 {r[0]}，資料：FINRA"))
    return out
