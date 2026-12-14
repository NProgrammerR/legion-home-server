#!/usr/bin/env python3
"""Nordic Green (Enoro "Oma Virta") hourly consumption -> Home Assistant long-term statistics.

The portal has no JSON API: POST /Meter/Consumption/GetView returns HTML whose
#chart-container carries data-serie-data (hourly kWh). Value i is the hour that
starts at fromTimeAsUnixTimestamp + i h (UTC); data-serie-pointstart is a CET
wall-clock label and is ignored. Data lags ~1 day, so we import statistics
(recorder/import_statistics) rather than a live sensor. Every run recomputes the
cumulative sum from the meter's first day, so it is idempotent.

Also imports nordicgreen:cost_<n> (EUR) from FI spot prices (HA nordpool, fallback
sahkotin.fi; cached in ~/nordicgreen/prices.json) + VAT + margin + monthly fee + grid transfer + electricity tax.

Config (env file, chmod 600): NG_USER, NG_PASS, HA_TOKEN, optional NG_MARGIN_C, NG_MONTHLY_FEE,
NG_TRANSFER_C, NG_TAX_C, NG_TRANSFER_FEE, NG_CONTRACTS
(comma list, default "2"), HA_WS (default ws://127.0.0.1:8123/api/websocket).
"""
import json, os, re, sys, time
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

import requests

BASE = "https://omavirta.nordicgreen.fi"
H = 3600_000
VAT = 0.255  # set from NG_VAT in main(), after load_env()


def token_from(html):
    m = re.search(r'name="__RequestVerificationToken"[^>]*value="([^"]+)"', html)
    if not m:
        raise RuntimeError("no __RequestVerificationToken")
    return m.group(1)


def login(s):
    r = s.get(f"{BASE}/Users/Account/LogOn", timeout=30)
    r = s.post(f"{BASE}/Users/Account/LogOn", data={
        "userNameOrEmail": os.environ["NG_USER"],
        "password": os.environ["NG_PASS"],
        "rememberMe": "false",
        "__RequestVerificationToken": token_from(r.text),
    }, timeout=30)
    if "/SystemUpdate" in r.url:
        # Portal maintenance page. Not an error: every run re-imports the full history,
        # so the next successful run backfills the gap.
        print("skipped: Nordic Green portal is in maintenance (redirected to /SystemUpdate)")
        sys.exit(0)
    if ".ASPXAUTH" not in s.cookies:
        raise RuntimeError("login failed (no .ASPXAUTH cookie)")
    return token_from(s.get(f"{BASE}/Meter/Consumption", timeout=30).text)


def get_view(s, tok, contract, frm, to):
    r = s.post(f"{BASE}/Meter/Consumption/GetView", data={
        "contractNo": contract, "resolution": "",
        "fromTimeAsUnixTimestamp": frm, "toTimeAsUnixTimestamp": to,
        "__RequestVerificationToken": tok,
    }, timeout=60)
    r.raise_for_status()
    return r.text


def hourly(s, tok, contract):
    now = int(time.time() * 1000) // H * H
    # Probe to find the meter's first available day (datepicker data_mindate).
    html = get_view(s, tok, contract, now - 2 * 86400_000, now)
    m = re.search(r'data_mindate="(\d+)"', html)
    start = int(m.group(1)) // H * H if m else now - 400 * 86400_000
    out = {}
    frm = start
    while frm < now:  # chunks of ~90 days
        to = min(frm + 90 * 86400_000, now)
        html = get_view(s, tok, contract, frm, to)
        m = re.search(r'id="chart-container"[^>]*data-serie-data="([^"]*)"', html) or \
            re.search(r'data-serie-data="([^"]*)"[^>]*', html)
        if not m:
            raise RuntimeError(f"no data-serie-data in GetView response for {frm}..{to} (portal changed?)")
        data = json.loads(m.group(1).replace("&quot;", '"'))
        for i, v in enumerate(data):
            t = frm + i * H
            if t < to and v is not None:
                out[t] = float(v)
        frm = to
    return out


class HA:
    def __init__(self):
        from websocket import create_connection  # lazy: --dry-run/--help work without websocket-client
        self.ws = create_connection(os.environ.get("HA_WS", "ws://127.0.0.1:8123/api/websocket"), timeout=60)
        self.ws.recv()
        self.ws.send(json.dumps({"type": "auth", "access_token": os.environ["HA_TOKEN"]}))
        if json.loads(self.ws.recv()).get("type") != "auth_ok":
            raise RuntimeError("HA auth failed")
        self.n = 0

    def call(self, **msg):
        self.n += 1
        msg["id"] = self.n
        self.ws.send(json.dumps(msg))
        while True:
            r = json.loads(self.ws.recv())
            if r.get("id") == self.n:
                return r

    def import_sum(self, stat_id, name, unit, unit_class, values):
        total, stats = 0.0, []
        for t in sorted(values):
            total += values[t]
            stats.append({"start": datetime.fromtimestamp(t / 1000, timezone.utc).isoformat(),
                          "state": round(values[t], 4), "sum": round(total, 4)})
        r = self.call(type="recorder/import_statistics", metadata={
            "statistic_id": stat_id, "source": "nordicgreen", "name": name,
            "unit_of_measurement": unit, "unit_class": unit_class,
            "has_sum": True, "mean_type": 0}, stats=stats)
        if not r.get("success"):
            raise RuntimeError(f"import {stat_id} failed: {r}")
        return len(stats), total, stats[-1]["start"] if stats else None


# ---- spot prices (FI, EUR/MWh excl. VAT, hourly mean of 15-min prices) ----
CACHE = os.path.expanduser("~/nordicgreen/prices.json")


def nordpool_day(ha, entry, day):
    r = ha.call(type="call_service", domain="nordpool", service="get_prices_for_date",
                service_data={"config_entry": entry, "date": day, "areas": "FI", "currency": "EUR"},
                return_response=True)
    if not r.get("success"):
        return None
    out = {}
    for p in r["result"]["response"]["FI"]:
        t = int(datetime.fromisoformat(p["start"]).timestamp() * 1000) // H * H
        out.setdefault(t, []).append(p["price"])
    return out


def sahkotin(frm, to):
    iso = lambda t: datetime.fromtimestamp(t / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    r = requests.get("https://sahkotin.fi/prices", params={"start": iso(frm), "end": iso(to)}, timeout=60)
    r.raise_for_status()
    return {int(datetime.fromisoformat(p["date"].replace("Z", "+00:00")).timestamp() * 1000): [p["value"]]
            for p in r.json()["prices"]}


MARKET_TZ = ZoneInfo("Europe/Berlin")  # Nord Pool market day is CET/CEST


def spot_prices(ha, hours, write_cache=True):
    cache = {}
    if os.path.exists(CACHE):
        cache = {int(k): v for k, v in json.load(open(CACHE)).items()}
    missing = sorted(t for t in hours if t not in cache)
    if missing:
        r = ha.call(type="config_entries/get", domain="nordpool") if ha else {}
        entry = r["result"][0]["entry_id"] if r.get("success") and r["result"] else None
        days = sorted({datetime.fromtimestamp(t / 1000, MARKET_TZ).date().isoformat() for t in missing})
        got = {}
        for d in reversed(days):  # newest first; market day d (CET) covers 23:00Z/22:00Z of d-1 .. d
            res = nordpool_day(ha, entry, d) if entry else None
            if not res:
                break  # Nord Pool via HA only reaches ~2 months back; older days come from sahkotin
            got.update(res)
        still = [t for t in missing if t not in got]
        if still:
            for a in range(still[0], still[-1] + 1, 30 * 86400_000):
                got.update(sahkotin(a, min(a + 30 * 86400_000, still[-1] + H)))
        for t, v in got.items():
            if len(v) in (1, 4):  # complete hour
                cache[t] = round(sum(v) / len(v), 4)
        if write_cache:
            os.makedirs(os.path.dirname(CACHE), exist_ok=True)
            with open(CACHE + ".tmp", "w") as f:
                json.dump({str(k): v for k, v in sorted(cache.items())}, f)
            os.replace(CACHE + ".tmp", CACHE)  # atomic: a crash can't leave a half-written cache
    return cache


TZ = ZoneInfo("Europe/Helsinki")


def fee_per_hour(t):
    """Monthly fee (EUR incl. VAT) spread evenly over the hours of that local month."""
    d = datetime.fromtimestamp(t / 1000, TZ)
    a = datetime(d.year, d.month, 1, tzinfo=TZ)
    b = datetime(d.year + (d.month == 12), d.month % 12 + 1, 1, tzinfo=TZ)
    return MONTHLY_FEE / ((b.timestamp() - a.timestamp()) / 3600)


def hour_cost(kwh, spot_mwh):
    """EUR for one hour: (spot + VAT, no VAT on negative) + margin, all c/kWh."""
    spot_c = spot_mwh / 10
    if spot_c > 0:
        spot_c *= 1 + VAT
    return kwh * (spot_c + MARGIN_C) / 100


def load_env(path=os.path.expanduser("~/.config/nordicgreen/env")):
    if os.path.exists(path):
        for line in open(path):
            k, sep, v = line.rstrip("\n").partition("=")
            if sep and k.strip() and not k.startswith("#"):
                os.environ.setdefault(k.strip(), v)


def summary(stat_id, values):
    """What import_sum would write, without HA."""
    if not values:
        return f"{stat_id}: nothing"
    first, last = min(values), max(values)
    fmt = lambda t: datetime.fromtimestamp(t / 1000, timezone.utc).isoformat()
    return f"{stat_id}: {len(values)} hours {fmt(first)} .. {fmt(last)}, sum {sum(values.values()):.2f}"


def main():
    load_env()
    dry = "--dry-run" in sys.argv[1:]
    if {"-h", "--help"} & set(sys.argv[1:]):
        print("usage: sync.py [--dry-run]\n  --dry-run  fetch from the portal (read-only), use cached/sahkotin prices,"
              " print what would be imported; no HA connection, no cache write")
        return
    global MARGIN_C, MONTHLY_FEE, VAT
    VAT = float(os.environ.get("NG_VAT", "0.255"))
    MONTHLY_FEE = float(os.environ.get("NG_MONTHLY_FEE", "2.99"))  # EUR/month incl. VAT (5.98 - 2.99 discount)
    MARGIN_C = float(os.environ.get("NG_MARGIN_C", "0.34"))  # c/kWh incl. VAT (0.68 - 0.34 discount)
    # Grid (Turku Energia Sahkoverkot, Yleissiirto 3x25) + electricity tax class 1, incl. VAT
    MARGIN_C += float(os.environ.get("NG_TRANSFER_C", "1.91")) + float(os.environ.get("NG_TAX_C", "2.917875"))
    MONTHLY_FEE += float(os.environ.get("NG_TRANSFER_FEE", "7.63"))
    contracts = [c.strip() for c in os.environ.get("NG_CONTRACTS", "2").split(",")]
    s = requests.Session()
    s.headers["User-Agent"] = "Mozilla/5.0 (X11; Linux x86_64) nordicgreen-ha-sync"
    tok = login(s)
    ha = None if dry else HA()
    for c in contracts:
        vals = hourly(s, tok, c)
        if dry:
            print("[dry-run]", summary(f"nordicgreen:consumption_{c}", vals))
            prices = spot_prices(None, vals.keys(), write_cache=False)
            cost = {t: hour_cost(v, prices[t]) + fee_per_hour(t) for t, v in vals.items() if t in prices}
            print("[dry-run]", summary(f"nordicgreen:cost_{c}", cost), f"(missing prices {len(vals) - len(cost)})")
            continue
        n, total, last = ha.import_sum(f"nordicgreen:consumption_{c}", f"Electricity (Nordic Green {c})",
                                       "kWh", "energy", vals)
        print(f"contract {c}: {n} hours, {total:.1f} kWh total, last hour {last}")
        prices = spot_prices(ha, vals.keys())
        cost = {t: hour_cost(v, prices[t]) + fee_per_hour(t) for t, v in vals.items() if t in prices}
        if cost:
            n, total, last = ha.import_sum(f"nordicgreen:cost_{c}", f"Electricity cost (Nordic Green {c})",
                                           "EUR", None, cost)
            print(f"contract {c}: cost {n} hours, {total:.2f} EUR total, missing prices {len(vals) - n}")
    if ha:
        ha.ws.close()


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(1)
