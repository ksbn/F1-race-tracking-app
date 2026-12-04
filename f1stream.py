import asyncio, base64, json, logging, os, time, urllib.parse, zlib

import httpx

BASE = "https://livetiming.formula1.com/signalrcore"
HEADERS = {"User-Agent": "BestHTTP", "Accept-Encoding": "gzip,identity"}
TOPICS = ["Heartbeat", "WeatherData", "TrackStatus", "SessionStatus", "DriverList", "RaceControlMessages",
          "SessionInfo", "LapCount", "TimingData", "TimingAppData", "Position.z"]
OPENF1 = "https://api.openf1.org/v1"  # lap history after a session (free once it has ended; same session keys as F1)
log = logging.getLogger("f1stream")
# Optional SOCKS proxy for the F1 connection only, e.g. socks5://172.30.0.1:1080 (the home relay).
# F1 refuses connections from cloud servers, so on a cloud VM the stream goes out through a home connection.
PROXY = os.getenv("F1_PROXY") or None


def norm(v):  # lists become {"0": ..} so partial updates (keyed by index) can be merged
    if isinstance(v, list):
        return {str(i): norm(x) for i, x in enumerate(v)}
    return {k: norm(x) for k, x in v.items()} if isinstance(v, dict) else v


def merge(dst, src):
    for k, v in src.items():
        if k == "_deleted":
            continue
        if isinstance(v, dict) and isinstance(dst.get(k), dict):
            merge(dst[k], v)
        else:
            dst[k] = v


def secs(s):
    try:
        m, _, x = str(s).rpartition(":")
        return (int(m) * 60 if m else 0) + float(x)
    except ValueError:
        return None


def num(s):  # "+1.234" -> 1.234 ; "1L" stays text ; "" -> None
    if s in (None, ""):
        return None
    try:
        return float(str(s).lstrip("+"))
    except ValueError:
        return str(s)


class Feed:
    def __init__(self):
        self.s, self.cars, self.outline, self.laps, self._ref = {}, {}, [], {}, None
        self.cur_key = None
        self.refresh = False
        self._seen = {}
        self.seen, self.sample, self.err = {}, None, None  # diagnostics: topics received, a Position.z sample, last decode error

    def apply(self, topic, data):
        self.seen[topic] = self.seen.get(topic, 0) + 1
        if topic.endswith(".z"):
            try:
                data = json.loads(zlib.decompress(base64.b64decode(data), -zlib.MAX_WBITS))
            except Exception as e:  # a bad frame must not drop the whole connection
                self.err = f"{topic}: {type(e).__name__}: {e}"
                return
            if self.sample is None:
                self.sample = json.dumps(data)[:400]
        data = norm(data)
        if topic == "SessionInfo" and data.get("Key") not in (None, self.cur_key):
            if self.cur_key is not None:  # a new session started: drop laps, cars and outline of the previous one
                self.laps, self.cars, self.outline, self._ref = {}, {}, [], None
                self._seen = {}
                for name in ("TimingData", "TimingAppData", "DriverList", "RaceControlMessages"):
                    self.s.pop(name, None)  # drivers and messages of the old session
                self.refresh = True  # reconnect so F1 resends the full state for the new session
            self.cur_key = data["Key"]
        if topic == "Position.z":
            for frame in data.get("Position", {}).values():
                for n, e in frame.get("Entries", {}).items():
                    if e.get("Status") == "OnTrack" and "X" in e:
                        self.cars[n] = [e["X"], e["Y"]]
                        self._ref = self._ref or n  # trace one car to draw the circuit outline
                        if n == self._ref and len(self.outline) < 400:
                            self.outline.append([e["X"], e["Y"]])
        elif isinstance(data, dict):
            merge(self.s.setdefault(topic, {}), data)

    def rows(self):
        drv, app = self.s.get("DriverList", {}), self.s.get("TimingAppData", {}).get("Lines", {})
        out = []
        for n, l in self.s.get("TimingData", {}).get("Lines", {}).items():
            try:
                pos = int(l.get("Position") or 0)
            except ValueError:
                pos = 0
            if not pos:
                continue
            d, stints = drv.get(n, {}), app.get(n, {}).get("Stints", {})
            st = stints[max(stints, key=int)] if stints else {}
            last = secs((l.get("LastLapTime") or {}).get("Value"))
            if last and l.get("NumberOfLaps"):
                mine = self.laps.setdefault(int(n), {})
                if self.s.get("SessionInfo", {}).get("Type") not in ("Practice", "Qualifying"):  # races: F1's own lap counter
                    mine[int(l["NumberOfLaps"])] = last
                elif self._seen.get(n) != (l["NumberOfLaps"], last):  # practice/qualifying: number the timed laps 1, 2, 3...
                    self._seen[n] = (l["NumberOfLaps"], last)
                    mine[len(mine) + 1] = last
            out.append({"pos": pos, "num": int(n), "code": d.get("Tla"), "name": d.get("FullName"), "team": d.get("TeamName"),
                        "colour": "#" + (d.get("TeamColour") or "888888"), "gap": num(l.get("GapToLeader") or l.get("TimeDiffToFastest")),
                        "interval": num((l.get("IntervalToPositionAhead") or {}).get("Value") or l.get("TimeDiffToPositionAhead")),
                        "lap": l.get("NumberOfLaps"), "last": last, "best": secs((l.get("BestLapTime") or {}).get("Value")),
                        "tyre": st.get("Compound"), "tyre_age": st.get("TotalLaps")})
        out.sort(key=lambda r: r["pos"])
        if len({r["pos"] for r in out}) != len(out):  # never show duplicate positions
            for i, r in enumerate(out, 1):
                r["pos"] = i
        return out

    def messages(self):
        m = self.s.get("RaceControlMessages", {}).get("Messages", {})
        return [{"date": v.get("Utc"), "flag": v.get("Flag"), "category": v.get("Category"), "message": v.get("Message")}
                for _, v in sorted(m.items(), key=lambda kv: int(kv[0]))][-40:]

    def weather(self):
        w = self.s.get("WeatherData")
        return {"air_temperature": w.get("AirTemp"), "track_temperature": w.get("TrackTemp"),
                "rainfall": int(float(w.get("Rainfall") or 0))} if w else None

    def session(self):
        i = self.s.get("SessionInfo", {})
        mt = i.get("Meeting", {})
        return {"session_name": i.get("Name"), "session_type": i.get("Type"), "date_start": None, "date_end": None,
                "circuit_short_name": mt.get("Circuit", {}).get("ShortName"), "country_name": mt.get("Country", {}).get("Name")}

    def live(self):  # label for the page badge, from F1's own session status
        st = self.s.get("SessionStatus", {}).get("Status")
        return {"Started": "Live", "Finished": "Finished", "Finalized": "Finished", "Ends": "Finished",
                "Inactive": "Waiting for session", "Aborted": "Suspended"}.get(st)

    def key(self):
        return int(self.s.get("SessionInfo", {}).get("Key") or 0)

    def lap_rows(self):
        return {n: [{"lap_number": k, "lap_duration": v} for k, v in sorted(ls.items())] for n, ls in self.laps.items()}


async def stream(feed, push):
    import websockets  # imported here so the rest of the app runs without it
    delay = 2
    while True:
        try:
            async with httpx.AsyncClient(headers=HEADERS, timeout=15, proxy=PROXY) as c:
                r = await c.post(f"{BASE}/negotiate", params={"negotiateVersion": 1})
                r.raise_for_status()
                url = f"wss://livetiming.formula1.com/signalrcore?id={urllib.parse.quote(r.json()['connectionToken'])}"
                cookie = "; ".join(f"{k}={v}" for k, v in c.cookies.items())
            async with websockets.connect(url, additional_headers={**HEADERS, "Cookie": cookie},
                                          **({"proxy": PROXY} if PROXY else {})) as ws:
                await ws.send(json.dumps({"protocol": "json", "version": 1}) + "\x1e")
                await ws.recv()
                await ws.send(json.dumps({"arguments": [TOPICS], "invocationId": "1", "target": "Subscribe", "type": 1}) + "\x1e")
                log.info("subscribed to F1 live timing")
                delay, last, started = 2, 0, time.time()
                async for raw in ws:
                    if time.time() - started > 600:  # reconnect every 10 minutes to pick up a new session
                        break
                    force = False
                    text = raw.decode() if isinstance(raw, bytes) else raw  # frames may arrive as bytes or text
                    for part in filter(None, text.split("\x1e")):
                        m = json.loads(part)
                        if m.get("type") == 6:
                            await ws.send('{"type":6}\x1e')
                        elif m.get("type") == 3 and isinstance(m.get("result"), dict):
                            feed.s = {}  # a full state replaces what we had, so drivers of earlier sessions disappear
                            for topic, data in sorted(m["result"].items(), key=lambda kv: kv[0] != "SessionInfo"):
                                feed.apply(topic, data)
                            feed.refresh = False
                            force = True
                        elif m.get("type") == 1 and m.get("target") == "feed":
                            feed.apply(m["arguments"][0], m["arguments"][1])
                    if feed.refresh:
                        feed.refresh = False
                        break
                    if force or time.time() - last >= 1:  # at most one browser update per second
                        last = time.time()
                        await push()
        except asyncio.CancelledError:
            raise
        except Exception as e:
            log.warning("F1 stream problem (%s: %s); retrying in %ss", type(e).__name__, e, delay)
            hint = "; check that the home relay is running" if PROXY else ""
            await push(status=f"F1 live stream unavailable ({type(e).__name__}); retrying{hint}")
        await asyncio.sleep(delay)
        delay = min(delay * 2, 60)


async def openf1_laps(key):
    """Every lap of a finished session from OpenF1, as {driver: [{lap_number, lap_duration}]}, or None if not there yet."""
    async with httpx.AsyncClient(timeout=20) as c:
        r = await c.get(f"{OPENF1}/laps", params={"session_key": key})
    if r.status_code != 200 or not isinstance(r.json(), list):
        return None  # locked while another session is live, rate-limited, or not published yet: try again later
    out: dict = {}
    for l in r.json():
        if l.get("lap_duration"):
            out.setdefault(int(l["driver_number"]), []).append({"lap_number": l["lap_number"], "lap_duration": l["lap_duration"]})
    return out or None


async def run(state, raw, broadcast, db, extra_outline=None, offline=None, online=None):
    """offline(reason) is called while there is no live timing to show (F1 unreachable, e.g. the home relay is off,
    or no session running), so the app can show a replay meanwhile; online() is called before live data is shown."""
    feed, saved = Feed(), 0
    filled, tried = set(), 0.0  # sessions whose laps came from OpenF1; time of the last attempt

    async def backfill(key):
        """The stream only sends laps while it is connected (e.g. not while the home relay was off), so once a session
        has ended, take its full lap list from OpenF1 instead. It numbers laps differently, so it replaces ours."""
        nonlocal tried
        tried = time.time()
        try:
            laps = await openf1_laps(key)
        except Exception as e:
            log.warning("OpenF1 lap backfill for %s failed (%s)", key, type(e).__name__)
            return
        if laps and sum(map(len, laps.values())) >= sum(map(len, feed.laps.values())):
            await asyncio.to_thread(db.replace_laps, key, laps)
            filled.add(key)
            log.info("lap history of session %s taken from OpenF1", key)

    async def push(status=None):
        nonlocal saved
        rows = feed.rows()
        if not rows and offline:  # nothing live to show: keep the replay running
            await offline(status or "no live session")
            return
        if online:
            await online()
        if status and feed.live() not in ("Live", "Suspended"):
            status = None  # session over: its results are final, so a dropped relay is not worth an error
        state.update(rows=rows, cars=feed.cars, messages=feed.messages(), weather=feed.weather(), session=feed.session(),
                     replay=False, fallback=False, live=feed.live(), debug={"topics": feed.seen, "pos_sample": feed.sample, "error": feed.err}, has_outline=len(feed.outline) >= 400 or bool(extra_outline and extra_outline()), updated=time.strftime("%H:%M:%S"),
                     status=status or ("ok" if rows else "Connected to F1 live timing; waiting for a session"))
        raw.update(outline=feed.outline, key=feed.key() or None)
        if raw["key"] and raw["key"] not in filled:
            if feed.live() == "Finished" and time.time() - tried > 300:
                await backfill(raw["key"])
            if raw["key"] not in filled and time.time() - saved > 30 and feed.laps:
                saved = time.time()
                await asyncio.to_thread(db.save_laps, raw["key"], feed.lap_rows())
        await broadcast()

    state["status"] = "Connecting to F1 live timing..."
    await stream(feed, push)