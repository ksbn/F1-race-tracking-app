import base64, json, os, sys, zlib
sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from f1stream import Feed


def z(obj):
    c = zlib.compressobj(wbits=-zlib.MAX_WBITS)
    return base64.b64encode(c.compress(json.dumps(obj).encode()) + c.flush()).decode()


def test_feed_builds_rows_cars_and_messages():
    f = Feed()
    f.apply("DriverList", {"1": {"Tla": "VER", "FullName": "Max V", "TeamName": "RB", "TeamColour": "3671C6"}, "4": {"Tla": "NOR"}})
    f.apply("TimingData", {"Lines": {"1": {"Position": "2", "GapToLeader": "+1.5", "IntervalToPositionAhead": {"Value": "+1.5"},
            "LastLapTime": {"Value": "1:35.250"}, "NumberOfLaps": 3}, "4": {"Position": "1", "GapToLeader": ""}}})
    f.apply("TimingData", {"Lines": {"1": {"BestLapTime": {"Value": "1:34.000"}}}})  
    f.apply("TimingAppData", {"Lines": {"1": {"Stints": [{"Compound": "SOFT", "TotalLaps": 3}]}}})
    f.apply("RaceControlMessages", {"Messages": [{"Flag": "GREEN", "Category": "Flag", "Message": "GREEN LIGHT"}]})
    f.apply("Position.z", z({"Position": [{"Entries": {"1": {"Status": "OnTrack", "X": 10, "Y": 20, "Z": 0}}}]}))
    r = f.rows()
    assert [x["code"] for x in r] == [None if False else "NOR", "VER"]
    assert r[1]["gap"] == 1.5 and r[1]["last"] == 95.25 and r[1]["best"] == 94.0 and r[1]["tyre"] == "SOFT"
    assert f.cars == {"1": [10, 20]} and f.messages()[0]["flag"] == "GREEN" and f.lap_rows()[1][0]["lap_number"] == 3


def test_live_badge_labels():
    f = Feed()
    assert f.live() is None
    f.apply("SessionStatus", {"Status": "Started"})
    assert f.live() == "Live"
    f.apply("SessionStatus", {"Status": "Finalized"})
    assert f.live() == "Finished"

def test_replay_runs_until_live_timing_has_data(monkeypatch):
    import asyncio, f1stream
    calls = []

    async def fake_stream(feed, push):
        await push(status="F1 live stream unavailable (ConnectError); retrying")  # relay off
        await push()  # connected, but no session running
        feed.apply("DriverList", {"1": {"Tla": "VER"}})
        feed.apply("TimingData", {"Lines": {"1": {"Position": "1"}}})
        await push()  # live data arrives

    async def offline(status): calls.append(("offline", status))
    async def online(): calls.append(("online",))
    async def broadcast(): pass

    class DB:
        def save_laps(self, *a): pass

    monkeypatch.setattr(f1stream, "stream", fake_stream)
    state = {}
    asyncio.run(f1stream.run(state, {}, broadcast, DB(), offline=offline, online=online))
    assert [c[0] for c in calls] == ["offline", "offline", "online"]
    assert calls[1][1] == "no live session" and state["rows"][0]["code"] == "VER" and state["replay"] is False


def test_dropped_relay_hides_error_only_after_session_ends(monkeypatch):
    import asyncio, f1stream
    seen = []

    async def fake_stream(feed, push):
        feed.apply("DriverList", {"1": {"Tla": "VER"}})
        feed.apply("TimingData", {"Lines": {"1": {"Position": "1"}}})
        feed.apply("SessionStatus", {"Status": "Started"})
        await push(status="F1 live stream unavailable (ConnectError); retrying")
        seen.append(state["status"])
        feed.apply("SessionStatus", {"Status": "Finalized"})
        await push(status="F1 live stream unavailable (ConnectError); retrying")
        seen.append(state["status"])

    async def broadcast(): pass

    class DB:
        def save_laps(self, *a): pass

    monkeypatch.setattr(f1stream, "stream", fake_stream)
    state = {}
    asyncio.run(f1stream.run(state, {}, broadcast, DB()))
    assert seen[0].startswith("F1 live stream unavailable") and seen[1] == "ok"


def test_finished_session_laps_come_from_openf1(monkeypatch, tmp_path):
    import asyncio, db, f1stream
    monkeypatch.setattr(db, "PATH", str(tmp_path / "t.db"))
    db.init()

    async def fake_openf1(key):
        return {1: [{"lap_number": n, "lap_duration": 90.0 + n} for n in range(2, 6)]}

    async def fake_stream(feed, push):
        feed.apply("SessionInfo", {"Key": 11430})
        feed.apply("DriverList", {"1": {"Tla": "NOR"}})
        feed.apply("TimingData", {"Lines": {"1": {"Position": "1", "NumberOfLaps": 30, "LastLapTime": {"Value": "2:12.522"}}}})
        feed.apply("SessionStatus", {"Status": "Finalized"})
        await push()
        await push()  # the stream must not add its own (differently numbered) laps back

    async def broadcast(): pass

    monkeypatch.setattr(f1stream, "openf1_laps", fake_openf1)
    monkeypatch.setattr(f1stream, "stream", fake_stream)
    asyncio.run(f1stream.run({}, {}, broadcast, db))
    assert db.laps(11430) == {1: [[2, 92.0], [3, 93.0], [4, 94.0], [5, 95.0]]}
