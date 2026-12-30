-- Zcash (ZEC) live price, recent changes, network activity, and shielded pools.
-- Built with RexKit: https://github.com/ZBGC/rexkit

---@type rexkit
local kit = require("block_rex_zec.rexkit")

-- ---------------------------------------------------------------------------
-- Embedded self-contained Python 3 (stdlib-only) data fetchers.
-- Embedded here so `rexkit install` and `rexkit share` need only block.lua.
-- ---------------------------------------------------------------------------

local MARKET_PY = [=[
import json, urllib.request
from datetime import datetime

HEADERS = {"User-Agent": "rex-zec/1.0", "Accept": "application/json"}

def get_json(url, timeout=10):
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))

def downsample(vals, target=56):
    vals = [round(float(v), 4) for v in vals if v is not None]
    n = len(vals)
    if n <= target:
        return vals
    out = [vals[round(i * (n - 1) / (target - 1))] for i in range(target)]
    out[-1] = vals[-1]
    return out

def pct(now, old):
    if old and old > 0:
        return round((now - old) / old * 100.0, 4)
    return None

now_str = datetime.now().strftime("%H:%M:%S")

# Primary: CoinGecko Markets API
try:
    url = (
        "https://api.coingecko.com/api/v3/coins/markets"
        "?vs_currency=usd&ids=zcash&sparkline=true"
        "&price_change_percentage=1h,24h,7d,30d"
    )
    rows = get_json(url, timeout=10)
    d = rows[0]
    spark = downsample((d.get("sparkline_in_7d") or {}).get("price") or [], 56)
    out = {
        "source": "coingecko",
        "price": d.get("current_price"),
        "change_1h": d.get("price_change_percentage_1h_in_currency"),
        "change_24h": d.get("price_change_percentage_24h_in_currency")
            if d.get("price_change_percentage_24h_in_currency") is not None
            else d.get("price_change_percentage_24h"),
        "change_24h_usd": d.get("price_change_24h"),
        "change_7d": d.get("price_change_percentage_7d_in_currency"),
        "change_30d": d.get("price_change_percentage_30d_in_currency"),
        "high_24h": d.get("high_24h"),
        "low_24h": d.get("low_24h"),
        "volume_24h": d.get("total_volume"),
        "market_cap": d.get("market_cap"),
        "market_cap_rank": d.get("market_cap_rank"),
        "circulating_supply": d.get("circulating_supply"),
        "max_supply": d.get("max_supply") or 21000000.0,
        "sparkline": spark,
        "fetched_at": now_str,
        "error": None,
    }
    print(json.dumps(out))
    raise SystemExit(0)
except Exception as cg_err:
    first_err = str(cg_err)

# Fallback: Kraken Ticker + hourly OHLC
try:
    t = get_json("https://api.kraken.com/0/public/Ticker?pair=ZECUSD", timeout=10)
    res = t.get("result") or {}
    pair = res.get("XZECZUSD") or next(iter(res.values()))
    price = float(pair["c"][0])
    open_24h = float(pair["o"])
    high_24h = float(pair["h"][1])
    low_24h = float(pair["l"][1])
    vol_zec_24h = float(pair["v"][1])
    vwap_24h = float(pair["p"][1])

    ohlc_resp = get_json("https://api.kraken.com/0/public/OHLC?pair=ZECUSD&interval=60", timeout=10)
    ores = ohlc_resp.get("result") or {}
    candles = None
    for k, v in ores.items():
        if k != "last" and isinstance(v, list):
            candles = v
            break
    closes = [float(c[4]) for c in (candles or [])]
    spark = downsample(closes[-168:], 56) if closes else []
    c1h = pct(price, closes[-2]) if len(closes) >= 2 else None
    c24h = pct(price, closes[-25]) if len(closes) >= 25 else pct(price, open_24h)
    c24h_usd = (price - closes[-25]) if len(closes) >= 25 else (price - open_24h)
    c7d = pct(price, closes[-169]) if len(closes) >= 169 else (pct(price, closes[0]) if closes else None)
    c30d = pct(price, closes[-720]) if len(closes) >= 720 else (pct(price, closes[0]) if len(closes) > 168 else None)

    out = {
        "source": "kraken",
        "price": round(price, 2),
        "change_1h": c1h,
        "change_24h": c24h,
        "change_24h_usd": round(c24h_usd, 2) if c24h_usd is not None else None,
        "change_7d": c7d,
        "change_30d": c30d,
        "high_24h": round(high_24h, 2),
        "low_24h": round(low_24h, 2),
        "volume_24h": round(vol_zec_24h * vwap_24h, 2),
        "market_cap": None,
        "market_cap_rank": None,
        "circulating_supply": None,
        "max_supply": 21000000.0,
        "sparkline": spark,
        "fetched_at": now_str,
        "error": None,
    }
    print(json.dumps(out))
except Exception as k_err:
    print(json.dumps({
        "fetched_at": now_str,
        "error": "cg: " + first_err[:60] + " | kr: " + str(k_err)[:60],
    }))
]=]

local NETWORK_PY = [=[
import json, urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

HEADERS = {"User-Agent": "rex-zec/1.0", "Accept": "application/json"}

POOLS = [
    ("Foundry", "Foundry"),
    ("ViaBTC", "ViaBTC"),
    ("f2pool", "F2Pool"),
    ("F2Pool", "F2Pool"),
    ("Luxor", "Luxor"),
    ("2Miners", "2Miners"),
    ("AntPool", "AntPool"),
    ("Poolin", "Poolin"),
    ("zpool", "Zpool"),
    ("solopool", "Solopool"),
    ("NanoPool", "NanoPool"),
    ("nanopool", "NanoPool"),
    ("Binance", "Binance"),
    ("Flypool", "Flypool"),
    ("Herominers", "HeroMiners"),
    ("K1Pool", "K1Pool"),
]

def get_json(url, timeout=12):
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))

def parse_age(ts_str, now_utc):
    if not ts_str:
        return None
    try:
        dt = datetime.strptime(ts_str, "%Y-%m-%d %H:%M:%S").replace(tzinfo=timezone.utc)
        return max(0, int((now_utc - dt).total_seconds()))
    except Exception:
        return None

def decode_miner(hex_str, guessed):
    if hex_str:
        try:
            raw = bytes.fromhex(hex_str)
            txt = "".join(chr(b) if 32 <= b <= 126 else " " for b in raw)
            for needle, label in POOLS:
                if needle.lower() in txt.lower():
                    return label
            cleaned = " ".join(part for part in txt.split() if len(part) >= 3)
            if cleaned and (not guessed or guessed == "Unknown"):
                return cleaned[:16]
        except Exception:
            pass
    if guessed and guessed != "Unknown":
        return str(guessed)[:16]
    return "Unknown"

now_utc = datetime.now(timezone.utc)
now_str = datetime.now().strftime("%H:%M:%S")

try:
    with ThreadPoolExecutor(max_workers=2) as ex:
        f_stats = ex.submit(get_json, "https://api.blockchair.com/zcash/stats")
        f_blocks = ex.submit(get_json, "https://api.blockchair.com/zcash/blocks?limit=8")
        stats_resp = f_stats.result()
        blocks_resp = f_blocks.result()

    s = stats_resp.get("data") or {}
    blks_raw = blocks_resp.get("data") or []
    blocks = []
    for b in blks_raw[:8]:
        blocks.append({
            "height": b.get("id"),
            "time": b.get("time"),
            "age_s": parse_age(b.get("time"), now_utc),
            "txs": b.get("transaction_count"),
            "size": b.get("size"),
            "fee_usd": b.get("fee_total_usd"),
            "shielded_delta_zec": (b.get("shielded_value_delta_total") or 0) / 1e8,
            "miner": decode_miner(b.get("coinbase_data_hex"), b.get("guessed_miner")),
        })

    largest = s.get("largest_transaction_24h") or {}
    try:
        hashrate = float(s.get("hashrate_24h"))
    except Exception:
        hashrate = None

    out = {
        "source": "blockchair",
        "height": s.get("best_block_height"),
        "best_block_time": s.get("best_block_time"),
        "best_block_age_s": parse_age(s.get("best_block_time"), now_utc),
        "blocks_24h": s.get("blocks_24h"),
        "transactions_24h": s.get("transactions_24h"),
        "mempool_txs": s.get("mempool_transactions"),
        "mempool_size": s.get("mempool_size"),
        "mempool_tps": s.get("mempool_tps"),
        "mempool_fee_usd": s.get("mempool_total_fee_usd"),
        "hashrate_sol_s": hashrate,
        "difficulty": s.get("difficulty"),
        "avg_fee_usd": s.get("average_transaction_fee_usd_24h"),
        "median_fee_usd": s.get("median_transaction_fee_usd_24h"),
        "nodes": s.get("nodes"),
        "btc_price": s.get("market_price_btc"),
        "blockchair_price_usd": s.get("market_price_usd"),
        "blockchair_mcap_usd": s.get("market_cap_usd"),
        "inflation_24h_zec": (s.get("inflation_24h") or 0) / 1e8,
        "largest_tx_usd": largest.get("value_usd"),
        "blockchain_size_gb": (s.get("blockchain_size") or 0) / 1e9,
        "hodling_addresses": s.get("hodling_addresses"),
        "blocks": blocks,
        "fetched_at": now_str,
        "error": None,
    }
    print(json.dumps(out))
except Exception as e:
    print(json.dumps({"fetched_at": now_str, "error": str(e)[:120]}))
]=]

local SHIELDED_PY = [=[
import json, urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

BASE = "https://raw.githubusercontent.com/ZecHub/zechub-wiki/main/public/data/zcash/"
HEADERS = {"User-Agent": "rex-zec/1.0", "Accept": "application/json"}

def get_last(name):
    req = urllib.request.Request(BASE + name, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=12) as r:
        data = json.loads(r.read().decode("utf-8"))
    if isinstance(data, list) and data:
        return data[-1]
    return {}

now_str = datetime.now().strftime("%H:%M:%S")
files = [
    "shieldedStatsJSON.json",
    "ironwood_supply.json",
    "orchard_supply.json",
    "sapling_supply.json",
    "sprout_supply.json",
]

try:
    with ThreadPoolExecutor(max_workers=5) as ex:
        futs = {name: ex.submit(get_last, name) for name in files}
        res = {name: f.result() for name, f in futs.items()}

    st = res["shieldedStatsJSON.json"]
    ir = res["ironwood_supply.json"]
    oc = res["orchard_supply.json"]
    sp = res["sapling_supply.json"]
    sr = res["sprout_supply.json"]

    date_val = ir.get("close") or oc.get("close") or st.get("Date") or st.get("date") or ""
    # shieldedStatsJSON uses various casing for date across snapshots
    if not date_val:
        for k, v in st.items():
            if "date" in k.lower() or "close" in k.lower():
                date_val = str(v)
                break

    tx_pct = st.get("Shielded_Transaction_Percentage")
    if tx_pct is not None and tx_pct <= 1.0:
        tx_pct = tx_pct * 100.0

    ironwood = float(ir.get("supply") or 0)
    orchard = float(oc.get("supply") or 0)
    sapling = float(sp.get("supply") or 0)
    sprout = float(sr.get("supply") or 0)
    total_sh = st.get("Total_Shielded_Supply")
    if total_sh is None:
        total_sh = ironwood + orchard + sapling + sprout

    out = {
        "source": "zechub",
        "date": str(date_val),
        "ironwood_zec": ironwood,
        "orchard_zec": orchard,
        "sapling_zec": sapling,
        "sprout_zec": sprout,
        "total_shielded_zec": float(total_sh),
        "lockbox_zec": float(st.get("Total_Lockbox_Supply") or 0),
        "shielded_mcap_usd": st.get("Shielded_Market_Cap"),
        "shielded_tx_pct": tx_pct,
        "net_ironwood_flow": st.get("Net_Ironwood_Flow"),
        "net_orchard_flow": st.get("Net_Orchard_Flow"),
        "net_sapling_flow": st.get("Net_Sapling_Flow"),
        "tx_transparent": st.get("Total_Transparent_TXs"),
        "tx_ironwood": st.get("Total_Ironwood_TXs"),
        "tx_orchard": st.get("Total_Orchard_TXs"),
        "tx_sapling": st.get("Total_Sapling_TXs"),
        "nodes_zebra": st.get("Zebra_Nodes"),
        "nodes_zakura": st.get("Zakura_Nodes"),
        "nodes_zcashd": st.get("Zcashd_Nodes"),
        "nodes_total": st.get("Total_Node_Count"),
        "fetched_at": now_str,
        "error": None,
    }
    print(json.dumps(out))
except Exception as e:
    print(json.dumps({"fetched_at": now_str, "error": str(e)[:120]}))
]=]

local PYTHON = "/usr/bin/env"
local SCRIPTS = {
  market = MARKET_PY,
  network = NETWORK_PY,
  shielded = SHIELDED_PY,
}

-- ---------------------------------------------------------------------------
-- Theme & typography
-- ---------------------------------------------------------------------------

local FONT_UI = "Avenir Next, SF Pro Display, Helvetica Neue"
local FONT_MONO = "SF Mono, Menlo, Monaco"

local C = {
  bg = "#0d0f14",
  card = "#151821",
  card_stroke = "#232836",
  chip = "#1c202d",
  chip_active = "#2a2312",
  chip_stroke = "#2d3447",
  gold = "#f4b728",
  gold_dim = "#9c741a",
  gold_soft = "#2a2312",
  green = "#3dd68c",
  green_bg = "#122920",
  red = "#f26d6d",
  red_bg = "#2b171b",
  text = "#f5f7fb",
  text2 = "#c4cad8",
  muted = "#8b93a7",
  dim = "#5b6378",
  divider = "#202533",
  ironwood = "#f4b728",
  orchard = "#4cc9f0",
  sapling = "#9b72f2",
  sprout = "#64748b",
  transparent = "#252b3b",
}

local TABS = { "overview", "blocks", "pools" }

-- ---------------------------------------------------------------------------
-- Formatting helpers (Lua 5.1 safe)
-- ---------------------------------------------------------------------------

local function with_commas(n)
  local s = tostring(math.floor(math.abs(n) + 0.5))
  local out = s
  while true do
    local k
    out, k = out:gsub("^(%d+)(%d%d%d)", "%1,%2")
    if k == 0 then break end
  end
  return (n < 0 and "-" or "") .. out
end

local function fmt_usd(v, decimals)
  if type(v) ~= "number" then return "--" end
  local d = decimals
  if d == nil then
    local a = math.abs(v)
    if a >= 100 then d = 2
    elseif a >= 1 then d = 2
    elseif a >= 0.01 then d = 3
    else d = 4 end
  end
  local sign = v < 0 and "-" or ""
  local a = math.abs(v)
  if a >= 1000 then
    local int_part = math.floor(a)
    local frac = math.floor((a - int_part) * (10 ^ d) + 0.5)
    if frac >= 10 ^ d then
      int_part = int_part + 1
      frac = 0
    end
    if d == 0 then return sign .. "$" .. with_commas(int_part) end
    return sign .. "$" .. with_commas(int_part) .. "." .. string.format("%0" .. d .. "d", frac)
  end
  return sign .. "$" .. string.format("%." .. d .. "f", a)
end

local function fmt_compact(v, prefix)
  if type(v) ~= "number" then return "--" end
  local p = prefix or ""
  local sign = v < 0 and "-" or ""
  local a = math.abs(v)
  if a >= 1e12 then return sign .. p .. string.format("%.2fT", a / 1e12) end
  if a >= 1e9 then return sign .. p .. string.format("%.2fB", a / 1e9) end
  if a >= 1e6 then return sign .. p .. string.format("%.2fM", a / 1e6) end
  if a >= 1e3 then return sign .. p .. string.format("%.1fK", a / 1e3) end
  return sign .. p .. with_commas(a)
end

local function fmt_pct(v)
  if type(v) ~= "number" then return "--" end
  local sign = v > 0 and "+" or ""
  return sign .. string.format("%.2f%%", v)
end

local function fmt_signed_usd(v)
  if type(v) ~= "number" then return "--" end
  local sign = v > 0 and "+" or (v < 0 and "-" or "")
  return sign .. fmt_usd(math.abs(v), 2)
end

local function fmt_signed_zec(v)
  if type(v) ~= "number" then return "--" end
  local sign = v > 0 and "+" or (v < 0 and "-" or "")
  local a = math.abs(v)
  if a >= 1000 then return sign .. with_commas(math.floor(a + 0.5)) end
  if a >= 1 then return sign .. string.format("%.2f", a) end
  return sign .. string.format("%.3f", a)
end

local function fmt_age(secs)
  if type(secs) ~= "number" then return "--" end
  if secs < 60 then return string.format("%ds ago", math.floor(secs)) end
  if secs < 3600 then return string.format("%dm ago", math.floor(secs / 60)) end
  if secs < 86400 then return string.format("%dh ago", math.floor(secs / 3600)) end
  return string.format("%dd ago", math.floor(secs / 86400))
end

local function fmt_hashrate(sol_s)
  if type(sol_s) ~= "number" then return "--" end
  if sol_s >= 1e9 then return string.format("%.2f GSol/s", sol_s / 1e9) end
  if sol_s >= 1e6 then return string.format("%.2f MSol/s", sol_s / 1e6) end
  if sol_s >= 1e3 then return string.format("%.1f KSol/s", sol_s / 1e3) end
  return string.format("%.0f Sol/s", sol_s)
end

local function fmt_bytes(b)
  if type(b) ~= "number" then return "--" end
  if b >= 1e6 then return string.format("%.1f MB", b / 1e6) end
  if b >= 1e3 then return string.format("%.1f KB", b / 1e3) end
  return string.format("%d B", math.floor(b))
end

local function delta_colors(v)
  if type(v) ~= "number" then return C.muted, C.chip end
  if v >= 0 then return C.green, C.green_bg end
  return C.red, C.red_bg
end

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

local function valid_payload(key, obj)
  if type(obj) ~= "table" then return false end
  if key == "market" then return type(obj.price) == "number" end
  if key == "network" then return type(obj.height) == "number" end
  if key == "shielded" then return type(obj.total_shielded_zec) == "number" end
  return false
end

local function apply_payload(self, key, text, err)
  self.cache.errors = self.cache.errors or {}
  if text and text ~= "" then
    local ok, obj = pcall(rex.json.decode, text)
    if ok and valid_payload(key, obj) then
      self.cache[key] = obj
      self.cache.errors[key] = nil
      self.cache.updated_at = obj.fetched_at or self.cache.updated_at
      return
    elseif ok and type(obj) == "table" and obj.error then
      self.cache.errors[key] = tostring(obj.error)
      return
    end
  end
  if err and err ~= "" then
    self.cache.errors[key] = tostring(err)
  end
end

-- ---------------------------------------------------------------------------
-- State & actions
-- ---------------------------------------------------------------------------

local function current_tab(self)
  local t = (self.state or {}).tab
  if t == "blocks" or t == "pools" then return t end
  return "overview"
end

local function set_tab(self, tab)
  self.state = { tab = tab }
  self:redraw()
end

local function next_tab(self)
  local cur = current_tab(self)
  for i, t in ipairs(TABS) do
    if t == cur then
      set_tab(self, TABS[(i % #TABS) + 1])
      return { tab = current_tab(self) }
    end
  end
  set_tab(self, "overview")
  return { tab = "overview" }
end

local function do_refresh(self)
  if self.cache.refreshing then return { refreshing = true } end
  self.cache.refreshing = true
  self.cache.pending = 3
  self:redraw()
  for key, script in pairs(SCRIPTS) do
    kit.work(self, { command = { PYTHON, "python3", "-c", script }, timeout = 20 }, function(block, result)
      apply_payload(block, key, result.text, result.error)
      block.cache.pending = math.max(0, (block.cache.pending or 1) - 1)
      if block.cache.pending == 0 then
        block.cache.refreshing = false
      end
      block:redraw()
    end)
  end
  return { refreshing = true }
end

-- ---------------------------------------------------------------------------
-- Drawing primitives
-- ---------------------------------------------------------------------------

local function card(page, x, y, w, h, fill)
  page:rect(x, y, w, h, { fill = fill or C.card, stroke = C.card_stroke, stroke_width = 1, radius = 10 })
end

local function draw_logo(page, cx, cy, r)
  local s = r * 0.52
  page:circle(cx, cy, r, { fill = C.gold })
  page:svg(string.format(
    '<path d="M %.2f %.2f L %.2f %.2f M %.2f %.2f L %.2f %.2f L %.2f %.2f L %.2f %.2f" '
      .. 'fill="none" stroke="%s" stroke-width="%.2f" stroke-linecap="round" stroke-linejoin="round"/>',
    cx, cy - s * 1.25, cx, cy + s * 1.25,
    cx - s * 0.85, cy - s * 0.72,
    cx + s * 0.85, cy - s * 0.72,
    cx - s * 0.85, cy + s * 0.72,
    cx + s * 0.85, cy + s * 0.72,
    C.bg, math.max(1.8, r * 0.22)
  ))
end

local function draw_header(self, page, is_narrow)
  local pad = is_narrow and 12 or 14
  local h = 42
  local cy = 22

  -- Subtle bottom hairline
  page:rect(pad, h - 1, page.width - pad * 2, 1, { fill = C.divider })

  -- Left brand mark
  draw_logo(page, pad + 11, cy, 11)
  page:text(pad + 28, cy + 5, "ZCASH", { font = FONT_UI, size = is_narrow and 14 or 16, weight = 700, fill = C.text })
  if not is_narrow then
    page:text(pad + 86, cy + 5, "ZEC", { font = FONT_MONO, size = 11, weight = 600, fill = C.gold })
  end

  -- Right navigation pills + Refresh button
  local active = current_tab(self)
  local defs = is_narrow and {
    { id = "overview", label = "Over", w = 44 },
    { id = "blocks", label = "Blks", w = 42 },
    { id = "pools", label = "Pool", w = 42 },
  } or {
    { id = "overview", label = "Overview", w = 66 },
    { id = "blocks", label = "Blocks", w = 54 },
    { id = "pools", label = "Pools", w = 50 },
  }

  local ref_w = is_narrow and 30 or 62
  local gap = 5
  local total_w = ref_w
  for _, d in ipairs(defs) do total_w = total_w + d.w + gap end

  local x = page.width - pad - total_w
  local by = 10
  local bh = 23

  for _, d in ipairs(defs) do
    local on = (active == d.id)
    page:rect(x, by, d.w, bh, {
      fill = on and C.gold_soft or C.chip,
      stroke = on and C.gold_dim or C.card_stroke,
      stroke_width = 1,
      radius = 6,
    })
    page:text(x + d.w / 2, by + 15.5, d.label, {
      font = FONT_UI,
      size = is_narrow and 10.5 or 11.5,
      weight = on and 600 or 500,
      fill = on and C.gold or C.text2,
      align = "center",
    })
    local target = d.id
    page:button(x, by, d.w, bh, function(blk) set_tab(blk, target) end)
    x = x + d.w + gap
  end

  local refreshing = self.cache.refreshing
  page:rect(x, by, ref_w, bh, {
    fill = refreshing and C.gold_soft or C.chip,
    stroke = C.card_stroke,
    stroke_width = 1,
    radius = 6,
  })
  local ref_lbl = is_narrow and (refreshing and ".." or "R") or (refreshing and "..." or "Refresh")
  page:text(x + ref_w / 2, by + 15.5, ref_lbl, {
    font = FONT_UI,
    size = is_narrow and 10.5 or 11,
    weight = 500,
    fill = refreshing and C.gold or C.text2,
    align = "center",
  })
  page:button(x, by, ref_w, bh, do_refresh)
end

local function draw_footer(self, page, is_narrow)
  local pad = is_narrow and 12 or 14
  local fy = page.height - 8
  local hints = is_narrow and "1 Over · 2 Blks · 3 Pool · r Ref" or "1 Overview · 2 Blocks · 3 Pools · Tab Next · r Refresh"
  page:text(pad, fy, hints, { font = FONT_UI, size = 10, fill = C.dim })

  local errs = self.cache.errors or {}
  local err_list = {}
  for k, _ in pairs(errs) do err_list[#err_list + 1] = k end
  table.sort(err_list)

  local right_txt, right_col
  if #err_list > 0 then
    right_txt = "Retry: " .. table.concat(err_list, ",")
    if self.cache.updated_at then right_txt = right_txt .. " · " .. self.cache.updated_at end
    right_col = C.gold
  elseif self.cache.updated_at then
    right_txt = (is_narrow and "" or "Live · ") .. self.cache.updated_at
    right_col = C.muted
  else
    right_txt = "Connecting..."
    right_col = C.muted
  end
  page:text(page.width - pad - 4, fy, right_txt, { font = FONT_MONO, size = 9.5, fill = right_col, align = "right" })
end

local function draw_sparkline(page, x, y, w, h, points, change_7d)
  if type(points) ~= "table" or #points < 2 then
    page:text(x + w / 2, y + h / 2 + 4, "Loading chart...", {
      font = FONT_UI, size = 11, fill = C.dim, align = "center",
    })
    return nil, nil
  end
  local lo, hi = points[1], points[1]
  for i = 2, #points do
    local p = points[i]
    if p < lo then lo = p end
    if p > hi then hi = p end
  end
  local span = hi - lo
  if span < 0.0001 then span = 1 end

  local stroke = (type(change_7d) == "number" and change_7d < 0) and C.red or C.gold
  local pad_y = 6
  local plot_h = math.max(10, h - pad_y * 2)

  local coords = {}
  local n = #points
  local lx, ly = x, y + h / 2
  for i = 1, n do
    local px = x + ((i - 1) / (n - 1)) * w
    local py = y + pad_y + (1 - (points[i] - lo) / span) * plot_h
    coords[#coords + 1] = string.format("%.1f,%.1f", px, py)
    lx, ly = px, py
  end

  local line_path = "M" .. table.concat(coords, " L")
  local area_path = string.format("%s L%.1f,%.1f L%.1f,%.1f Z", line_path, x + w, y + h, x, y + h)
  local grad_id = "zecGrad_" .. math.floor(x) .. "_" .. math.floor(y)

  -- Dashed reference line for starting price
  local start_y = y + pad_y + (1 - (points[1] - lo) / span) * plot_h
  local svg = table.concat({
    string.format('<defs><linearGradient id="%s" x1="0" y1="0" x2="0" y2="1">', grad_id),
    string.format('<stop offset="0%%" stop-color="%s" stop-opacity="0.28"/>', stroke),
    string.format('<stop offset="100%%" stop-color="%s" stop-opacity="0.01"/>', stroke),
    '</linearGradient></defs>',
    string.format('<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" stroke="%s" stroke-width="1" stroke-dasharray="3,4"/>', x, start_y, x + w, start_y, C.card_stroke),
    string.format('<path d="%s" fill="url(#%s)"/>', area_path, grad_id),
    string.format('<path d="%s" fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>', line_path, stroke),
    string.format('<circle cx="%.1f" cy="%.1f" r="5" fill="%s" opacity="0.24"/>', lx, ly, stroke),
    string.format('<circle cx="%.1f" cy="%.1f" r="2.6" fill="%s"/>', lx, ly, stroke),
  })
  page:svg(svg)
  return lo, hi
end

local function draw_pool_bar(page, x, y, w, h, sh, mkt)
  local total_supply = (mkt and mkt.circulating_supply) or 17100000
  local iw = (sh and sh.ironwood_zec) or 0
  local oc = (sh and sh.orchard_zec) or 0
  local sp = (sh and sh.sapling_zec) or 0
  local sr = (sh and sh.sprout_zec) or 0
  local shielded = math.max(iw + oc + sp + sr, (sh and sh.total_shielded_zec) or 0)
  if total_supply < shielded then total_supply = shielded end

  local clip_id = "zecPoolClip_" .. math.floor(x) .. "_" .. math.floor(y) .. "_" .. math.floor(h)
  local r = math.min(h / 2, 5)
  local parts = {
    string.format('<defs><clipPath id="%s"><rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" rx="%.1f"/></clipPath></defs>', clip_id, x, y, w, h, r),
    string.format('<g clip-path="url(#%s)">', clip_id),
    string.format('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="%s"/>', x, y, w, h, C.transparent),
  }

  local segs = {
    { val = iw, col = C.ironwood },
    { val = oc, col = C.orchard },
    { val = sp, col = C.sapling },
    { val = sr, col = C.sprout },
  }
  local cx = x
  for _, seg in ipairs(segs) do
    if seg.val > 0 then
      local sw = (seg.val / total_supply) * w
      if sw < 2 then sw = 2 end
      parts[#parts + 1] = string.format('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" fill="%s"/>', cx, y, sw, h, seg.col)
      cx = cx + sw
    end
  end
  parts[#parts + 1] = '</g>'
  page:svg(table.concat(parts))
end

local function draw_metric_tile(page, x, y, w, h, label, value, sub, val_col)
  page:rect(x, y, w, h, { fill = C.chip, radius = 6 })
  local compact = h < 38
  local lbl_y = compact and (y + 10) or (y + 13)
  local lbl_sz = compact and 7.5 or 9
  local val_y = compact and (y + h - 5.5) or (y + h - 8)
  local val_sz = compact and 10.5 or 12
  local sub_sz = compact and 8.5 or 9.5
  page:text(x + 9, lbl_y, label, { font = FONT_UI, size = lbl_sz, weight = 600, fill = C.muted, width = w - 16 })
  page:text(x + 9, val_y, value, { font = FONT_MONO, size = val_sz, weight = 600, fill = val_col or C.text, width = w - (sub and 56 or 16) })
  if sub then
    page:text(x + w - 8, val_y, sub, { font = FONT_MONO, size = sub_sz, fill = C.muted, align = "right" })
  end
end

local function draw_price_card(page, x, y, w, h, mkt, net)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28

  page:text(px, y + 19, "SPOT PRICE", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
  local src = mkt and mkt.source and string.upper(mkt.source) or "LOADING"
  page:text(x + w - 14, y + 19, src, { font = FONT_MONO, size = 9, fill = C.dim, align = "right" })

  local price = mkt and mkt.price
  local p_str = price and fmt_usd(price, 2) or "--"
  local tall = h >= 190
  local compact_h = h < 170
  local p_size = (w < 280) and 25 or (tall and 34 or 28)
  local py = y + (tall and 58 or (compact_h and 47 or 51))
  page:text(px, py, p_str, { font = FONT_UI, size = p_size, weight = 700, fill = C.text })

  -- 24h badge pill on right of price
  local ch24 = mkt and mkt.change_24h
  if type(ch24) == "number" then
    local fg, bg = delta_colors(ch24)
    local btxt = fmt_pct(ch24)
    local bw = math.max(58, #btxt * 7 + 14)
    local bx = x + w - 14 - bw
    local by = py - 21
    page:rect(bx, by, bw, 22, { fill = bg, radius = 11 })
    page:text(bx + bw / 2, by + 14.5, btxt, { font = FONT_MONO, size = 11, weight = 600, fill = fg, align = "center" })
  end

  -- Secondary line: BTC price + 24h USD change
  local sub_parts = {}
  if net and type(net.btc_price) == "number" then
    sub_parts[#sub_parts + 1] = string.format("%.5f BTC", net.btc_price)
  end
  if mkt and type(mkt.change_24h_usd) == "number" then
    sub_parts[#sub_parts + 1] = fmt_signed_usd(mkt.change_24h_usd) .. " (24h)"
  end
  page:text(px, py + (compact_h and 16 or 19), #sub_parts > 0 and table.concat(sub_parts, "  ·  ") or "Fetching market feed...", {
    font = FONT_MONO, size = 10, fill = C.muted, width = inner_w,
  })

  -- 4 timeframe pills: 1H, 24H, 7D, 30D
  local tf_y = py + (compact_h and 26 or 31)
  local tf_h = tall and 30 or 26
  local tf_gap = 6
  local tf_w = (inner_w - tf_gap * 3) / 4
  local tfs = {
    { "1H", mkt and mkt.change_1h },
    { "24H", mkt and mkt.change_24h },
    { "7D", mkt and mkt.change_7d },
    { "30D", mkt and mkt.change_30d },
  }
  for i, tf in ipairs(tfs) do
    local tx = px + (i - 1) * (tf_w + tf_gap)
    local fg, bg = delta_colors(tf[2])
    page:rect(tx, tf_y, tf_w, tf_h, { fill = bg, radius = 6 })
    page:text(tx + tf_w / 2, tf_y + 10, tf[1], { font = FONT_UI, size = 8.5, weight = 600, fill = C.muted, align = "center" })
    page:text(tx + tf_w / 2, tf_y + tf_h - 5, fmt_pct(tf[2]), { font = FONT_MONO, size = 10, weight = 600, fill = fg, align = "center" })
  end

  -- 24h Range bar
  local ry = tf_y + tf_h + (tall and 20 or (compact_h and 13 or 14))
  local lo = mkt and mkt.low_24h
  local hi = mkt and mkt.high_24h
  if type(lo) == "number" and type(hi) == "number" and type(price) == "number" and hi > lo then
    local frac = clamp((price - lo) / (hi - lo), 0, 1)
    page:text(px, ry, "24H LOW " .. fmt_usd(lo, 2), { font = FONT_MONO, size = 9, fill = C.dim })
    page:text(x + w - 14, ry, "HIGH " .. fmt_usd(hi, 2), { font = FONT_MONO, size = 9, fill = C.dim, align = "right" })
    local by = ry + 6
    page:rect(px, by, inner_w, 4, { fill = C.chip, radius = 2 })
    page:rect(px, by, math.max(4, inner_w * frac), 4, { fill = C.gold, radius = 2 })
    page:circle(px + inner_w * frac, by + 2, 4, { fill = C.text, stroke = C.bg, stroke_width = 1.5 })
  else
    page:text(px, ry, "24H RANGE  --", { font = FONT_MONO, size = 9, fill = C.dim })
  end

  -- Bottom row: MCap & 24h Vol
  local my = y + h - 11
  local mcap = (mkt and mkt.market_cap) or (net and net.blockchair_mcap_usd)
  local rank = mkt and mkt.market_cap_rank and (" (#" .. mkt.market_cap_rank .. ")") or ""
  local vol = mkt and mkt.volume_24h
  page:text(px, my, "MCap " .. fmt_compact(mcap, "$") .. rank, { font = FONT_MONO, size = 10, fill = C.text2 })
  page:text(x + w - 14, my, "Vol " .. fmt_compact(vol, "$"), { font = FONT_MONO, size = 10, fill = C.text2, align = "right" })
end

local function draw_spark_card(page, x, y, w, h, mkt)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28
  page:text(px, y + 19, "7D PRICE TREND", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })

  local ch7 = mkt and mkt.change_7d
  if type(ch7) == "number" then
    local fg = delta_colors(ch7)
    page:text(x + w - 14, y + 19, fmt_pct(ch7) .. " (7d)", { font = FONT_MONO, size = 10, weight = 600, fill = fg, align = "right" })
  end

  local chart_y = y + 30
  local chart_h = math.max(50, h - 54)
  local lo, hi = draw_sparkline(page, px, chart_y, inner_w, chart_h, mkt and mkt.sparkline, ch7)

  local fy = y + h - 11
  if lo and hi then
    page:text(px, fy, "L " .. fmt_usd(lo, 2) .. "  ·  H " .. fmt_usd(hi, 2), { font = FONT_MONO, size = 9.5, fill = C.dim })
  else
    page:text(px, fy, "7d hourly series", { font = FONT_MONO, size = 9.5, fill = C.dim })
  end
  if mkt and mkt.price then
    page:text(x + w - 14, fy, "Now " .. fmt_usd(mkt.price, 2), { font = FONT_MONO, size = 9.5, fill = C.text2, align = "right" })
  end
end

local function draw_network_card(page, x, y, w, h, net)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28
  page:text(px, y + 19, "NETWORK ACTIVITY", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })

  local nodes_lbl = (net and net.nodes) and (with_commas(net.nodes) .. " nodes") or "Zcash mainnet"
  page:circle(x + w - 14 - #nodes_lbl * 5.6 - 8, y + 15.5, 3, { fill = net and C.green or C.dim })
  page:text(x + w - 14, y + 19, nodes_lbl, { font = FONT_MONO, size = 9.5, fill = C.muted, align = "right" })

  local gap = 5
  local cols = 2
  local rows = 3
  local tw = (inner_w - gap) / cols
  local grid_y = y + 26
  local grid_h = h - 34
  local th = (grid_h - gap * (rows - 1)) / rows

  local height_val = (net and net.height) and ("#" .. with_commas(net.height)) or "--"
  local height_sub = (net and net.best_block_age_s) and fmt_age(net.best_block_age_s) or nil
  local tx_val = (net and net.transactions_24h) and with_commas(net.transactions_24h) or "--"
  local mp_val = (net and net.mempool_txs) and (with_commas(net.mempool_txs) .. " txs") or "--"
  local mp_sub = (net and net.mempool_size) and fmt_bytes(net.mempool_size) or nil
  local hr_val = (net and net.hashrate_sol_s) and fmt_hashrate(net.hashrate_sol_s) or "--"
  local blks_val = (net and net.blocks_24h) and with_commas(net.blocks_24h) or "--"
  local fee_val = (net and net.median_fee_usd) and fmt_usd(net.median_fee_usd, 4) or "--"

  local items = {
    { "BLOCK HEIGHT", height_val, height_sub, C.gold },
    { "TXS (24H)", tx_val, nil, C.text },
    { "MEMPOOL", mp_val, mp_sub, C.text },
    { "HASHRATE", hr_val, nil, C.text },
    { "BLOCKS (24H)", blks_val, nil, C.text },
    { "MEDIAN FEE", fee_val, nil, C.green },
  }
  for i, it in ipairs(items) do
    local r = math.floor((i - 1) / cols)
    local c = (i - 1) % cols
    local tx = px + c * (tw + gap)
    local ty = grid_y + r * (th + gap)
    draw_metric_tile(page, tx, ty, tw, th, it[1], it[2], it[3], it[4])
  end
end

local function draw_shielded_and_blocks_card(page, x, y, w, h, sh, net, mkt)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28

  page:text(px, y + 19, "SHIELDED SUPPLY", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
  local circ = (mkt and mkt.circulating_supply) or 17100000
  local total_sh = sh and sh.total_shielded_zec
  local pct_str = (total_sh and circ > 0) and string.format("%.1f%%", (total_sh / circ) * 100) or "--"
  page:text(x + w - 14, y + 19, (total_sh and (fmt_compact(total_sh) .. " ZEC · " .. pct_str) or "--"), {
    font = FONT_MONO, size = 9.5, weight = 600, fill = C.gold, align = "right",
  })

  draw_pool_bar(page, px, y + 27, inner_w, 10, sh, mkt)

  -- Mini legend
  local ly = y + 48
  local legend = {
    { "IW", sh and sh.ironwood_zec, C.ironwood },
    { "OR", sh and sh.orchard_zec, C.orchard },
    { "SA", sh and sh.sapling_zec, C.sapling },
  }
  local lx = px
  for _, lg in ipairs(legend) do
    page:circle(lx + 3.5, ly - 3, 3, { fill = lg[3] })
    local lbl = lg[1] .. " " .. fmt_compact(lg[2])
    page:text(lx + 10, ly, lbl, { font = FONT_MONO, size = 8.5, fill = C.text2 })
    lx = lx + math.min(inner_w / 3, #lbl * 5.6 + 18)
  end

  -- Divider before recent blocks
  local div_y = y + 57
  page:rect(px, div_y, inner_w, 1, { fill = C.divider })
  page:text(px, div_y + 13, "RECENT BLOCKS", { font = FONT_UI, size = 9.5, weight = 700, fill = C.muted })

  local blocks = (net and net.blocks) or {}
  local max_rows = math.min(#blocks, math.max(1, math.floor((y + h - (div_y + 20)) / 19)))
  for i = 1, max_rows do
    local b = blocks[i]
    local ry = div_y + 20 + (i - 1) * 19
    page:rect(px, ry, inner_w, 16, { fill = C.chip, radius = 4 })
    page:text(px + 6, ry + 11.5, "#" .. with_commas(b.height or 0), { font = FONT_MONO, size = 9.5, weight = 600, fill = C.gold })
    page:text(px + 78, ry + 11.5, (b.txs or 0) .. " txs", { font = FONT_MONO, size = 9.5, fill = C.text2 })
    if inner_w >= 230 then
      page:text(px + 132, ry + 11.5, fmt_bytes(b.size), { font = FONT_MONO, size = 9.5, fill = C.muted })
    end
    page:text(x + w - 20, ry + 11.5, fmt_age(b.age_s), { font = FONT_MONO, size = 9.5, fill = C.muted, align = "right" })
  end
  if #blocks == 0 then
    page:text(px, div_y + 34, "Loading latest blocks...", { font = FONT_UI, size = 10, fill = C.dim })
  end
end

local function draw_blocks_table_card(page, x, y, w, h, net, max_rows, is_narrow)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28
  page:text(px, y + 19, "LATEST BLOCKS", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
  if net and net.best_block_time then
    page:text(x + w - 14, y + 19, "Tip " .. net.best_block_time .. " UTC", {
      font = FONT_MONO, size = 9, fill = C.dim, align = "right",
    })
  end

  local hy = y + 36
  page:rect(px, hy + 4, inner_w, 1, { fill = C.divider })

  local c_h = px + 6
  local c_age = px + (is_narrow and 86 or 96)
  local c_txs = px + (is_narrow and 152 or 178)
  local c_size = px + (is_narrow and 204 or 236)
  local c_sh = px + (is_narrow and 272 or 320)
  local c_fee = px + 422
  local c_miner = x + w - 20

  page:text(c_h, hy, "HEIGHT", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
  page:text(c_age, hy, "AGE", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
  page:text(c_txs, hy, "TXS", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
  page:text(c_size, hy, "SIZE", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
  if not is_narrow then
    page:text(c_sh, hy, "SHIELDED Δ", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
    if inner_w >= 510 then
      page:text(c_fee, hy, "FEE", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim })
      page:text(c_miner, hy, "MINER", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim, align = "right" })
    end
  else
    page:text(c_miner, hy, "SHIELDED Δ", { font = FONT_UI, size = 8.5, weight = 700, fill = C.dim, align = "right" })
  end

  local blocks = (net and net.blocks) or {}
  local avail = y + h - (hy + 12) - 8
  local row_h = math.min(28, math.max(19, math.floor(avail / math.max(1, max_rows))))
  local count = math.min(#blocks, max_rows, math.max(1, math.floor(avail / row_h)))
  for i = 1, count do
    local b = blocks[i]
    local ry = hy + 10 + (i - 1) * row_h
    if i % 2 == 1 then
      page:rect(px, ry, inner_w, row_h - 3, { fill = C.chip, radius = 5 })
    end
    local by = ry + (row_h - 3) / 2 + 3.5
    page:text(c_h, by, "#" .. with_commas(b.height or 0), { font = FONT_MONO, size = 10, weight = 600, fill = C.gold })
    page:text(c_age, by, fmt_age(b.age_s), { font = FONT_MONO, size = 9.5, fill = C.muted })
    page:text(c_txs, by, tostring(b.txs or 0), { font = FONT_MONO, size = 9.5, fill = C.text })
    page:text(c_size, by, fmt_bytes(b.size), { font = FONT_MONO, size = 9.5, fill = C.text2 })

    local sd = b.shielded_delta_zec or 0
    local sd_col = sd > 0 and C.green or (sd < 0 and C.red or C.dim)
    if not is_narrow then
      page:text(c_sh, by, fmt_signed_zec(sd) .. " ZEC", { font = FONT_MONO, size = 9.5, fill = sd_col })
      if inner_w >= 510 then
        page:text(c_fee, by, fmt_usd(b.fee_usd, 3), { font = FONT_MONO, size = 9.5, fill = C.text2 })
        page:text(c_miner, by, tostring(b.miner or "Unknown"), { font = FONT_UI, size = 9.5, fill = C.text2, align = "right" })
      end
    else
      page:text(c_miner, by, fmt_signed_zec(sd) .. " Z", { font = FONT_MONO, size = 9.5, fill = sd_col, align = "right" })
    end
  end
  if #blocks == 0 then
    page:text(px + 6, hy + 34, "Loading blocks...", { font = FONT_UI, size = 11, fill = C.dim })
  end
end

local function draw_shielded_detail_card(page, x, y, w, h, sh, mkt)
  card(page, x, y, w, h)
  local px = x + 14
  local inner_w = w - 28
  page:text(px, y + 19, "SHIELDED POOLS", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
  local dt = (sh and sh.date and sh.date ~= "") and ("ZecHub · " .. sh.date) or "ZecHub"
  page:text(x + w - 14, y + 19, dt, { font = FONT_MONO, size = 9, fill = C.dim, align = "right" })

  local circ = (mkt and mkt.circulating_supply) or 17100000
  local total_sh = (sh and sh.total_shielded_zec) or 0
  local sh_pct = (circ > 0 and total_sh > 0) and (total_sh / circ * 100) or 0

  page:text(px, y + 46, total_sh > 0 and (fmt_compact(total_sh) .. " ZEC") or "--", {
    font = FONT_UI, size = 22, weight = 700, fill = C.text,
  })
  page:text(x + w - 14, y + 44, string.format("%.1f%% of supply", sh_pct), {
    font = FONT_MONO, size = 10.5, weight = 600, fill = C.gold, align = "right",
  })

  draw_pool_bar(page, px, y + 54, inner_w, 12, sh, mkt)

  -- Per-pool rows
  local pools = {
    { "Ironwood", sh and sh.ironwood_zec, sh and sh.net_ironwood_flow, C.ironwood },
    { "Orchard", sh and sh.orchard_zec, sh and sh.net_orchard_flow, C.orchard },
    { "Sapling", sh and sh.sapling_zec, sh and sh.net_sapling_flow, C.sapling },
    { "Sprout", sh and sh.sprout_zec, nil, C.sprout },
  }
  local py = y + 76
  local row_h = math.min(26, math.max(19, math.floor((h - 86 - 24) / 4)))
  for _, p in ipairs(pools) do
    page:circle(px + 5, py + row_h / 2 - 1, 3.5, { fill = p[4] })
    page:text(px + 15, py + row_h / 2 + 3, p[1], { font = FONT_UI, size = 10.5, weight = 600, fill = C.text2 })
    local bal = p[2] and (with_commas(math.floor(p[2] + 0.5)) .. " ZEC") or "--"
    page:text(px + 100, py + row_h / 2 + 3, bal, { font = FONT_MONO, size = 10, fill = C.text })
    if p[3] ~= nil and inner_w >= 260 then
      local fc = p[3] >= 0 and C.green or C.red
      page:text(x + w - 14, py + row_h / 2 + 3, fmt_signed_zec(p[3]) .. " flow", {
        font = FONT_MONO, size = 9.5, fill = fc, align = "right",
      })
    elseif p[2] and total_sh > 0 then
      page:text(x + w - 14, py + row_h / 2 + 3, string.format("%.1f%%", p[2] / total_sh * 100), {
        font = FONT_MONO, size = 9.5, fill = C.muted, align = "right",
      })
    end
    py = py + row_h
  end

  local by = y + h - 10
  local tx_pct = sh and sh.shielded_tx_pct
  local lk = sh and sh.lockbox_zec
  page:text(px, by, "Shielded TXs: " .. (tx_pct and string.format("%.1f%%", tx_pct) or "--"), { font = FONT_MONO, size = 9.5, fill = C.muted })
  page:text(x + w - 14, by, "Lockbox: " .. fmt_compact(lk) .. " ZEC", { font = FONT_MONO, size = 9.5, fill = C.muted, align = "right" })
end

-- ---------------------------------------------------------------------------
-- Tab views
-- ---------------------------------------------------------------------------

local function draw_overview(self, page, is_narrow, is_wide)
  local mkt = self.cache.market
  local net = self.cache.network
  local sh = self.cache.shielded
  local pad = is_narrow and 12 or 14
  local gap = 12
  local top = 50
  local bottom = page.height - 22
  local avail_h = bottom - top

  if is_narrow then
    local cw = page.width - pad * 2
    local h1 = 172
    local h2 = 108
    local h3 = 140
    local h4 = math.max(112, avail_h - h1 - h2 - h3 - gap * 3)
    draw_price_card(page, pad, top, cw, h1, mkt, net)
    draw_spark_card(page, pad, top + h1 + gap, cw, h2, mkt)
    draw_network_card(page, pad, top + h1 + h2 + gap * 2, cw, h3, net)
    draw_shielded_and_blocks_card(page, pad, top + h1 + h2 + h3 + gap * 3, cw, h4, sh, net, mkt)
  elseif is_wide then
    local cw = (page.width - pad * 2 - gap) / 2
    local r1 = 190
    local r2 = 186
    local r3 = math.max(136, avail_h - r1 - r2 - gap * 2)
    draw_price_card(page, pad, top, cw, r1, mkt, net)
    draw_spark_card(page, pad + cw + gap, top, cw, r1, mkt)
    draw_network_card(page, pad, top + r1 + gap, cw, r2, net)
    draw_shielded_detail_card(page, pad + cw + gap, top + r1 + gap, cw, r2, sh, mkt)
    draw_blocks_table_card(page, pad, top + r1 + r2 + gap * 2, page.width - pad * 2, r3, net, 6, false)
  else
    local cw = (page.width - pad * 2 - gap) / 2
    local r1 = math.floor(avail_h * 0.50)
    local r2 = avail_h - r1 - gap
    draw_price_card(page, pad, top, cw, r1, mkt, net)
    draw_spark_card(page, pad + cw + gap, top, cw, r1, mkt)
    draw_network_card(page, pad, top + r1 + gap, cw, r2, net)
    draw_shielded_and_blocks_card(page, pad + cw + gap, top + r1 + gap, cw, r2, sh, net, mkt)
  end
end

local function draw_blocks_tab(self, page, is_narrow)
  local net = self.cache.network
  local pad = is_narrow and 12 or 14
  local gap = 12
  local top = 50
  local bottom = page.height - 22
  local cw = page.width - pad * 2

  -- Summary strip card
  local sum_h = is_narrow and 124 or 74
  card(page, pad, top, cw, sum_h)
  local cols = is_narrow and 2 or 4
  local rows = is_narrow and 2 or 1
  local tgap = 8
  local tw = (cw - 24 - tgap * (cols - 1)) / cols
  local th = (sum_h - 18 - tgap * (rows - 1)) / rows

  local tiles = {
    { "MEMPOOL", (net and net.mempool_txs) and (with_commas(net.mempool_txs) .. " txs") or "--", (net and net.mempool_size) and fmt_bytes(net.mempool_size) or nil, C.text },
    { "BLOCKS (24H)", (net and net.blocks_24h) and with_commas(net.blocks_24h) or "--", (net and net.best_block_age_s) and fmt_age(net.best_block_age_s) or nil, C.gold },
    { "INFLATION (24H)", (net and net.inflation_24h_zec) and (with_commas(math.floor(net.inflation_24h_zec + 0.5)) .. " ZEC") or "--", nil, C.text2 },
    { "LARGEST TX (24H)", (net and net.largest_tx_usd) and fmt_compact(net.largest_tx_usd, "$") or "--", nil, C.green },
  }
  for i, it in ipairs(tiles) do
    local r = math.floor((i - 1) / cols)
    local c = (i - 1) % cols
    draw_metric_tile(page, pad + 12 + c * (tw + tgap), top + 9 + r * (th + tgap), tw, th, it[1], it[2], it[3], it[4])
  end

  local table_y = top + sum_h + gap
  local table_h = math.max(120, bottom - table_y)
  draw_blocks_table_card(page, pad, table_y, cw, table_h, net, 8, is_narrow)
end

local function draw_pools_tab(self, page, is_narrow)
  local sh = self.cache.shielded
  local mkt = self.cache.market
  local net = self.cache.network
  local pad = is_narrow and 12 or 14
  local gap = 12
  local top = 50
  local bottom = page.height - 22
  local cw = page.width - pad * 2
  local circ = (mkt and mkt.circulating_supply) or 17100000
  local total_sh = (sh and sh.total_shielded_zec) or 0
  local sh_pct = (circ > 0 and total_sh > 0) and (total_sh / circ * 100) or 0

  -- Hero shielded supply card
  local hero_h = is_narrow and 148 or 106
  card(page, pad, top, cw, hero_h)
  page:text(pad + 14, top + 20, "TOTAL SHIELDED SUPPLY", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
  local dt = (sh and sh.date and sh.date ~= "") and ("ZecHub · " .. sh.date) or "ZecHub dataset"
  page:text(pad + cw - 14, top + 20, dt, { font = FONT_MONO, size = 9, fill = C.dim, align = "right" })

  page:text(pad + 14, top + 50, total_sh > 0 and (with_commas(math.floor(total_sh + 0.5)) .. " ZEC") or "Loading...", {
    font = FONT_UI, size = is_narrow and 22 or 26, weight = 700, fill = C.text,
  })
  page:text(pad + cw - 14, top + 48, string.format("%.2f%% of circulating", sh_pct), {
    font = FONT_MONO, size = 10.5, weight = 600, fill = C.gold, align = "right",
  })

  draw_pool_bar(page, pad + 14, top + 62, cw - 28, 14, sh, mkt)

  local sub_y = top + (is_narrow and 98 or 94)
  local smcap = (sh and sh.shielded_mcap_usd) and fmt_compact(sh.shielded_mcap_usd, "$") or "--"
  local stx = (sh and sh.shielded_tx_pct) and string.format("%.1f%%", sh.shielded_tx_pct) or "--"
  local lk = (sh and sh.lockbox_zec) and (fmt_compact(sh.lockbox_zec) .. " ZEC") or "--"
  if is_narrow then
    page:text(pad + 14, sub_y, "Shielded MCap: " .. smcap, { font = FONT_MONO, size = 10, fill = C.text2 })
    page:text(pad + 14, sub_y + 18, "Shielded TXs: " .. stx, { font = FONT_MONO, size = 10, fill = C.text2 })
    page:text(pad + 14, sub_y + 36, "Lockbox: " .. lk, { font = FONT_MONO, size = 10, fill = C.text2 })
  else
    page:text(pad + 14, sub_y, "Shielded MCap: " .. smcap, { font = FONT_MONO, size = 10, fill = C.text2 })
    page:text(pad + cw / 2, sub_y, "Shielded TXs: " .. stx, { font = FONT_MONO, size = 10, fill = C.text2, align = "center" })
    page:text(pad + cw - 14, sub_y, "Lockbox: " .. lk, { font = FONT_MONO, size = 10, fill = C.text2, align = "right" })
  end

  -- 4 Pool breakdown tiles
  local pgrid_y = top + hero_h + gap
  local pcols = 2
  local prows = 2
  local ph = is_narrow and 156 or 126
  local ptw = (cw - gap) / pcols
  local pth = (ph - gap) / prows
  local pdefs = {
    { "IRONWOOD", sh and sh.ironwood_zec, sh and sh.net_ironwood_flow, sh and sh.tx_ironwood, C.ironwood },
    { "ORCHARD", sh and sh.orchard_zec, sh and sh.net_orchard_flow, sh and sh.tx_orchard, C.orchard },
    { "SAPLING", sh and sh.sapling_zec, sh and sh.net_sapling_flow, sh and sh.tx_sapling, C.sapling },
    { "SPROUT", sh and sh.sprout_zec, nil, nil, C.sprout },
  }
  for i, pd in ipairs(pdefs) do
    local r = math.floor((i - 1) / pcols)
    local c = (i - 1) % pcols
    local tx = pad + c * (ptw + gap)
    local ty = pgrid_y + r * (pth + gap)
    card(page, tx, ty, ptw, pth)
    page:rect(tx, ty + 10, 3, pth - 20, { fill = pd[5], radius = 1.5 })
    page:text(tx + 14, ty + 19, pd[1], { font = FONT_UI, size = 9.5, weight = 700, fill = pd[5] })
    local share = (pd[2] and total_sh > 0) and string.format("%.1f%%", pd[2] / total_sh * 100) or "--"
    page:text(tx + ptw - 12, ty + 19, share, { font = FONT_MONO, size = 9.5, fill = C.muted, align = "right" })
    local bal = pd[2] and (with_commas(math.floor(pd[2] + 0.5)) .. " ZEC") or "--"
    page:text(tx + 14, ty + pth / 2 + 6, bal, { font = FONT_MONO, size = is_narrow and 12.5 or 14, weight = 600, fill = C.text })
    local foot = ""
    if pd[3] ~= nil then
      foot = "Flow " .. fmt_signed_zec(pd[3]) .. " ZEC"
    elseif pd[1] == "SPROUT" then
      foot = "Legacy pool (turnstile)"
    end
    local fcol = (pd[3] and pd[3] >= 0) and C.green or (pd[3] and C.red or C.dim)
    page:text(tx + 14, ty + pth - 9, foot, { font = FONT_MONO, size = 9, fill = fcol })
    if pd[4] and not is_narrow then
      page:text(tx + ptw - 12, ty + pth - 9, with_commas(pd[4]) .. " txs", { font = FONT_MONO, size = 9, fill = C.dim, align = "right" })
    end
  end

  -- Node client distribution card
  local ny = pgrid_y + ph + gap
  local nh = bottom - ny
  if nh >= 48 then
    card(page, pad, ny, cw, nh)
    page:text(pad + 14, ny + 19, "NODE CLIENTS & CHAIN", { font = FONT_UI, size = 10, weight = 700, fill = C.muted })
    local z_total = (sh and sh.nodes_total) or (net and net.nodes)
    local line = string.format(
      "Zebra: %s   ·   Zakura: %s   ·   Zcashd: %s   ·   Total: %s",
      (sh and sh.nodes_zebra) and tostring(sh.nodes_zebra) or "--",
      (sh and sh.nodes_zakura) and tostring(sh.nodes_zakura) or "--",
      (sh and sh.nodes_zcashd) and tostring(sh.nodes_zcashd) or "--",
      z_total and tostring(z_total) or "--"
    )
    if is_narrow then
      page:text(pad + 14, ny + 38, string.format("Zebra %s · Zakura %s · Zcashd %s",
        (sh and sh.nodes_zebra) or "--",
        (sh and sh.nodes_zakura) or "--",
        (sh and sh.nodes_zcashd) or "--"), { font = FONT_MONO, size = 10, fill = C.text2 })
      page:text(pad + 14, ny + 56, string.format("Chain size: %s · Diff: %s",
        (net and net.blockchain_size_gb) and string.format("%.1f GB", net.blockchain_size_gb) or "--",
        (net and net.difficulty) and fmt_compact(net.difficulty) or "--"), { font = FONT_MONO, size = 10, fill = C.muted })
    else
      page:text(pad + 14, ny + 40, line, { font = FONT_MONO, size = 10.5, fill = C.text2 })
      if net and net.blockchain_size_gb then
        local meta = string.format("%.1f GB chain", net.blockchain_size_gb)
        if net.nodes then meta = meta .. " · " .. with_commas(net.nodes) .. " reachable" end
        page:text(pad + cw - 14, ny + 19, meta, {
          font = FONT_MONO, size = 9, fill = C.dim, align = "right",
        })
      end
    end
  end
end

local function draw_tui_fallback(self, frame)
  local mkt = self.cache.market
  local net = self.cache.network
  local sh = self.cache.shielded
  local gold = rex.tui.style{ fg = C.gold, bold = true }
  local dim = rex.tui.style{ dim = true }
  frame:print(2, 1, gold("ZCASH (ZEC)"), dim("  1:Overview 2:Blocks 3:Pools r:Refresh"))
  frame:print(2, 3, "Price:   " .. (mkt and fmt_usd(mkt.price, 2) or "Loading...")
    .. "   1h: " .. fmt_pct(mkt and mkt.change_1h)
    .. "   24h: " .. fmt_pct(mkt and mkt.change_24h)
    .. "   7d: " .. fmt_pct(mkt and mkt.change_7d))
  frame:print(2, 4, "MCap:    " .. fmt_compact(mkt and mkt.market_cap, "$")
    .. "   Vol 24h: " .. fmt_compact(mkt and mkt.volume_24h, "$"))
  frame:print(2, 6, "Height:  " .. ((net and net.height) and ("#" .. with_commas(net.height)) or "--")
    .. "   24h Txs: " .. ((net and net.transactions_24h) and with_commas(net.transactions_24h) or "--")
    .. "   Mempool: " .. ((net and net.mempool_txs) and tostring(net.mempool_txs) or "--"))
  frame:print(2, 7, "Hashrate: " .. fmt_hashrate(net and net.hashrate_sol_s)
    .. "   Nodes: " .. ((net and net.nodes) and tostring(net.nodes) or "--"))
  frame:print(2, 9, "Shielded: " .. fmt_compact(sh and sh.total_shielded_zec) .. " ZEC"
    .. " (IW " .. fmt_compact(sh and sh.ironwood_zec)
    .. " / OR " .. fmt_compact(sh and sh.orchard_zec)
    .. " / SA " .. fmt_compact(sh and sh.sapling_zec) .. ")")
  local y = 11
  for i = 1, math.min(6, #((net and net.blocks) or {})) do
    local b = net.blocks[i]
    frame:print(2, y, string.format("#%s  %3d txs  %8s  %s",
      with_commas(b.height or 0), b.txs or 0, fmt_bytes(b.size), fmt_age(b.age_s)))
    y = y + 1
  end
end

-- ---------------------------------------------------------------------------
-- Block declaration
-- ---------------------------------------------------------------------------

kit.block{
  name = "local.rex-zec.block",
  title = "Zcash (ZEC)",
  description = "Live ZEC price, recent changes, Zcash network activity, and shielded pools.",
  live = {
    market = { command = { PYTHON, "python3", "-c", MARKET_PY }, every = 30, timeout = 20 },
    network = { command = { PYTHON, "python3", "-c", NETWORK_PY }, every = 45, timeout = 20 },
    shielded = { command = { PYTHON, "python3", "-c", SHIELDED_PY }, every = 300, timeout = 20 },
  },
  on_live = function(self, key, data)
    apply_payload(self, key, data.text, data.error)
  end,
  on = { mouse = kit.click },
  methods = {
    overview = {
      title = "Overview",
      description = "Show ZEC price, sparkline, and network overview.",
      keys = "1",
      run = function(self)
        set_tab(self, "overview")
        return { tab = "overview" }
      end,
    },
    blocks = {
      title = "Blocks",
      description = "Show recent Zcash blocks and mempool details.",
      keys = "2",
      run = function(self)
        set_tab(self, "blocks")
        return { tab = "blocks" }
      end,
    },
    pools = {
      title = "Shielded pools",
      description = "Show Zcash shielded pool supply and node breakdown.",
      keys = "3",
      run = function(self)
        set_tab(self, "pools")
        return { tab = "pools" }
      end,
    },
    next_tab = {
      title = "Next tab",
      description = "Cycle through Overview, Blocks, and Pools.",
      keys = "tab",
      run = next_tab,
    },
    refresh = {
      title = "Refresh",
      description = "Refresh ZEC price and network data now.",
      keys = "r",
      run = do_refresh,
    },
    snapshot = {
      title = "Snapshot",
      description = "Return cached ZEC market, network, and shielded metrics.",
      run = function(self)
        return {
          tab = current_tab(self),
          market = self.cache.market,
          network = self.cache.network,
          shielded = self.cache.shielded,
          errors = self.cache.errors,
          updated_at = self.cache.updated_at,
        }
      end,
    },
  },
  draw = function(self, frame)
    local page = kit.canvas(self, frame)
    -- First rect must be solid full-bleed (no radius/opacity) so Rex can fill padding.
    page:rect(0, 0, page.width, page.height, { fill = C.bg })

    local is_narrow = page.width < 520
    local is_wide = page.width >= 760 and page.height >= 500

    draw_header(self, page, is_narrow)

    local tab = current_tab(self)
    if tab == "blocks" then
      draw_blocks_tab(self, page, is_narrow)
    elseif tab == "pools" then
      draw_pools_tab(self, page, is_narrow)
    else
      draw_overview(self, page, is_narrow, is_wide)
    end

    draw_footer(self, page, is_narrow)

    local shown, why = page:show()
    if not shown and why ~= "loading" then
      draw_tui_fallback(self, frame)
    end
  end,
}
