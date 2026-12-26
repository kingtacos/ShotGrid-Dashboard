"""Writes demo/demo.json: made-up data for the explainer video (SGD_DEMO=1).

Nothing here comes from ShotGrid. Shots, people, notes and media are invented;
the app draws the thumbnails and movies for it at demo start.
"""
import json
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent
TODAY = date(2026, 10, 11)
NOW = datetime(2026, 10, 11, 15, 0, tzinfo=timezone.utc)


def day(offset):
    return (TODAY + timedelta(days=offset)).isoformat()


def ago(days, hours=0):
    return (NOW - timedelta(days=days, hours=hours)).isoformat()


STATUS = {
    "rdy": "Ready to Start", "wtg": "Waiting to Start", "ip": "In Progress",
    "revs": "Revisions", "techkb": "Tech Kickback", "dr-ret": "Director Retake",
    "ptech": "Pending Tech", "prew": "Pending Review", "dpr": "Director Approved",
    "adapr": "AD Approved", "ias": "Internal Approved",
}
ART = ["Riley Park", "Jordan Lee", "Sam Okafor", "Morgan Diaz"]  # invented names


def step(code, text, tone, detail=None, checklist=None):
    """code: nextsteps.STEP_CODES, what the app acts on."""
    return {"code": code, "text": text, "tone": tone, "detail": detail, "checklist": checklist or []}


def note(nid, author, days, content, for_me=True, dept="FX", replies=()):
    return {"id": nid, "author": author, "created": ago(days), "content": content,
            "version": None, "scope": "task", "forMe": for_me, "department": dept,
            "replies": [{"author": a, "created": ago(days - 0.2), "content": c} for a, c in replies]}


_ids = iter(range(5000, 9000))


def task(shot, status, due, nxt, *, episode="sq010", asset=False, bid=0.5, cut=80,
         notes=None, task_name="FX", tags=(), shading=None):
    tid = next(_ids)
    return {
        "id": tid, "entityKind": "Task", "linkType": "Asset" if asset else "Shot",
        "linkId": tid + 100000, "linkName": shot, "taskName": task_name, "shading": shading,
        "title": shot, "subtitle": f"{'Asset' if asset else 'Shot'} · {task_name}",
        "status": status, "statusName": STATUS[status], "bidDays": bid,
        "due": day(due) if due is not None else None, "wipDue": None, "created": None,
        "episode": None if asset else f"s01_{episode}", "shotEpisode": None if asset else f"s01_{episode}",
        "tags": list(tags), "fxTags": list(tags), "cutDuration": None if asset else cut, "cutOrder": None,
        "taskStatusName": None, "thumb": f"demo/thumbs/{shot}.png", "thumbSource": "fx",
        "notes": notes, "nextStep": nxt,
    }


def version(shot, status, task_status, nxt, *, episode="sq010", asset=False, v=2, created=3):
    vid = next(_ids)
    code = f"{shot}_fx_playblast_v{v:03d}"
    return {
        "id": vid, "entityKind": "Version", "linkType": "Asset" if asset else "Shot",
        "linkId": vid + 100000, "linkName": shot, "taskName": None, "shading": None,
        "title": code, "subtitle": shot,
        "status": status, "statusName": STATUS[status], "bidDays": None, "due": None, "wipDue": None,
        "created": ago(created), "episode": None if asset else f"s01_{episode}",
        "shotEpisode": None if asset else f"s01_{episode}", "tags": [], "cutDuration": None,
        "cutOrder": None, "taskStatusName": STATUS[task_status],
        "thumb": f"demo/thumbs/{shot}.png", "thumbSource": "version", "nextStep": nxt,
        "notes": [dict(note(vid, ART[vid % len(ART)], created + 1, "Timing reads well; tighten the fade at the end."),
                       version=code)],
    }


def check(label, state, detail, kind="cache"):
    return {"label": label, "state": state, "detail": detail, "kind": kind}


ready = [
    task("s01_sq010_sh0100", "rdy", -12, step("start", "Overdue: start now", "warning"), tags=["dust_burst_a"]),
    task("s01_sq010_sh0110", "ip", -3, step("submit_playblast", "Overdue: submit playblast", "warning", "Latest: sh0110_fx_playblast_v001")),
    task("comet_trail_a", "rdy", -12, step("start", "Overdue: start now", "warning"), asset=True,
         shading={"id": 1, "status": "rdy", "statusName": "Ready to Start"}),
    task("s01_sq020_sh0200", "ip", 2, step("in_review", "Playblast in review", "waiting", "sh0200_fx_playblast_v002 submitted 1 day ago"),
         episode="sq020", notes=[note(11, ART[0], 2, "Love the timing. Push the secondary sparks a touch brighter.")]),
    task("s01_sq020_sh0210", "rdy", 3, step("start", "Start work", "action"), episode="sq020"),
    task("s01_sq020_sh0220", "wtg", 9, step("wait_upstream", "Waiting on upstream", "blocked", "animation (In Progress)"), episode="sq020"),
    task("ember_swirl_b", "rdy", 30, step("start", "Start work", "action"), asset=True,
         shading={"id": 2, "status": "fin", "statusName": "Final"}),
    task("s01_sq030_sh0300", "rdy", None, step("start", "Start work", "action"), episode="sq030"),
]
for t in ready:
    t["notes"] = t["notes"] or []

revisions = [
    task("s01_sq010_sh0140", "revs", -20, step("kickback_revs", "Address notes and resubmit", "warning", "2 notes"),
         notes=[note(21, ART[1], 5, "Smoke reads too dense in the first 20 frames, thin it out. Slow the drift a touch. Keep the rim light from v002.",
                     replies=[(ART[2], "Will do, sending a v003 tomorrow.")]),
                note(22, ART[3], 9, "Camera moved in layout; please re-check the framing.", False, "layout")]),
    task("s01_sq020_sh0230", "techkb", -6, step("kickback_techkb", "Fix tech kickback and resubmit", "warning", "1 note"),
         episode="sq020", notes=[note(23, ART[2], 3, "Cache is missing the last 4 frames.")]),
    task("s01_sq030_sh0310", "revs", 4, step("resubmitted", "Resubmitted: awaiting review", "waiting", "sh0310_fx_playblast_v004 2 hours ago"),
         episode="sq030", notes=[note(24, ART[0], 2, "Slow the debris down ~20%.")]),
    task("lantern_glow_a", "dr-ret", -2, step("kickback_dr_ret", "Address director retake and resubmit", "warning", "1 note"),
         asset=True, notes=[note(25, ART[0], 1, "Director: warmer core, softer falloff.")]),
]

pending_review = [
    version("s01_sq020_sh0200", "prew", "ip", step("wait_review", "Waiting on review", "waiting", "Submitted 1 day ago"), episode="sq020", created=1),
]
pending_tech = [
    task("s01_sq040_sh0400", "ptech", -1, step("tech_check", "Waiting on tech check", "waiting"), episode="sq040",
         notes=[note(26, ART[2], 1, "Checking memory on the sim farm, should be cleared today.")]),
]

approvals = [
    version("s01_sq010_sh0120", "dpr", "ias", step("send_qc", "Send QC render", "action", "Caches 2/2 published", [
        check("dust_burst_a", "ok", "Published v002 3 days ago"),
        check("debris_fine_a", "ok", "Published v001 3 days ago")]), v=3, created=4),
    version("s01_sq010_sh0130", "dpr", "ias", step("publish_caches", "Publish caches", "action", "Caches 1/2 · missing sparks_b", [
        check("dust_burst_a", "ok", "Published v001 2 days ago"),
        check("sparks_b", "missing", "Not published yet"),
        check("smoke_puff_a", "extra", "Published v001 2 days ago, but not tagged on the task. Check the tags or the publish name")]),
        v=2, created=2),
    version("s01_sq020_sh0240", "dpr", "ias", step("qc_waiting", "QC submitted: awaiting final", "waiting", "sh0240_fx_qcrender_v001 · 1 day ago", [
        check("Submitted, waiting for review", "info", "sh0240_fx_qcrender_v001 · 1 day ago", "qc"),
        check("glass_shatter_a", "stale", "Published v001 30 days ago, before the approved playblast. May need republishing")]),
        episode="sq020", created=5),
    version("s01_sq030_sh0320", "adapr", "ias", step("send_qc_optional", "Optional: send QC render", "optional", "Waiting on director · Caches 1/1 published", [
        check("rain_sheet_a", "ok", "Published v002 1 day ago")]), episode="sq030", created=1),
    version("frost_bloom_a", "dpr", "ias", step("flip_final", "Flip task status to Final", "action", "Manual step; assets have no QC"),
            asset=True, created=6),
]

sections = [
    {"id": "ready", "title": "Ready and Waiting", "kind": "task", "grouping": "dueCluster+episode", "items": ready},
    {"id": "pendingReview", "title": "Pending Review", "kind": "version", "grouping": "episode", "items": pending_review},
    {"id": "revisions", "title": "Revisions", "kind": "task", "grouping": "dueCluster", "items": revisions},
    {"id": "pendingTech", "title": "Pending Tech", "kind": "task", "grouping": "dueDate", "items": pending_tech},
    {"id": "approvals", "title": "Approvals", "kind": "version", "grouping": "status+episode", "items": approvals},
]

inbox = []
for i, (who, shot, text, d) in enumerate([
    (ART[0], "s01_sq010_sh0140", "Smoke reads too dense in the first 20 frames, thin it out.", 0.1),
    (ART[3], "s01_sq020_sh0200", "Nice! Approved for the director session.", 0.4),
    (ART[1], "s01_sq010_sh0120", "QC passed on lighting side, FX looks good.", 1.2),
    (ART[2], "lantern_glow_a", "Director: warmer core, softer falloff.", 1.5),
    (ART[0], "s01_sq030_sh0310", "Slow the debris down ~20%.", 2.3),
    (ART[3], "s01_sq020_sh0230", "Cache is missing the last 4 frames.", 3.0),
]):
    inbox.append({
        "id": 900 + i, "subject": f"{who}'s note on {shot}", "content": text, "author": who,
        "created": ago(d), "links": [shot], "replies": 0, "playlist": None, "status": "opn",
        "entity": {"type": "Shot", "id": 1, "name": shot, "thumb": f"demo/thumbs/{shot}.png"},
        "version": {"type": "Version", "id": 2, "name": f"{shot}_fx_playblast_v002", "thumb": None},
    })

# Web-inbox activity: a status change and a new version (made up).
inbox.insert(1, {
    "id": 1_000_000_001, "kind": "status", "subject": f"{ART[3]} changed the status of this Version",
    "content": "Pending Review → Director Approved", "author": ART[3], "created": ago(0.2), "activity": ago(0.2),
    "links": ["s01_sq020_sh0200", "s01_sq020_sh0200_fx_playblast_v002"], "replies": 0, "playlist": None,
    "status": None, "statusFrom": "prew", "statusTo": "dpr",
    "target": {"type": "Version", "id": 3, "name": "s01_sq020_sh0200_fx_playblast_v002", "thumb": None},
    "entity": {"type": "Shot", "id": 1, "name": "s01_sq020_sh0200", "thumb": "demo/thumbs/s01_sq020_sh0200.png"},
    "version": {"type": "Version", "id": 3, "name": "s01_sq020_sh0200_fx_playblast_v002", "thumb": None},
})
inbox.insert(3, {
    "id": 2_000_000_001, "kind": "version", "subject": f"{ART[1]} created a Version on this Shot",
    "content": "s01_sq010_sh0120_fx_playblast_v004", "author": ART[1], "created": ago(0.9), "activity": ago(0.9),
    "links": ["s01_sq010_sh0120"], "replies": 0, "playlist": None, "status": None,
    "entity": {"type": "Shot", "id": 1, "name": "s01_sq010_sh0120", "thumb": "demo/thumbs/s01_sq010_sh0120.png"},
    "version": {"type": "Version", "id": 4, "name": "s01_sq010_sh0120_fx_playblast_v004", "thumb": None},
})
inbox[0]["thread"] = [{"author": ART[2], "created": ago(0.05), "content": "Thinning it now."}]
inbox[0]["replies"] = 1


def media(shot, asset=False):
    out, vid = [], 70000
    if asset:
        for v, status in [(3, "prew"), (2, "revs"), (1, "revs")]:
            vid += 1
            out.append({"id": vid, "code": f"{shot}_design_v{v:03d}", "track": "Design", "task": "Design",
                        "status": status, "statusName": STATUS.get(status, status), "created": ago(10 - v * 3),
                        "author": ART[3], "thumb": f"demo/thumbs/{shot}.png", "kind": "image",
                        "mediaURL": f"demo/media/{shot}_design_v{v:03d}.png", "fps": 24, "frames": None,
                        "firstFrame": None,
                        "notes": [{"id": vid, "author": ART[0], "created": ago(9 - v * 3),
                                   "content": f"Design v{v:03d}: {'love it' if v == 3 else 'push the colour further'}",
                                   "replies": 0}]})
        return {"entityType": "Asset", "entityId": 1, "tracks": ["Design"], "versions": out}
    for track, kind, versions in [("Animation", "anm", 2), ("FX", "fx", 3), ("FX QC", "qc", 1)]:
        for v in range(versions, 0, -1):
            vid += 1
            code = f"{shot}_{kind}_v{v:03d}"
            out.append({"id": vid, "code": code, "track": track, "task": track,
                        "status": "prew" if v == versions else "revs", "statusName": "Pending Review" if v == versions else "Revisions",
                        "created": ago(v), "author": ART[v % 4], "thumb": f"demo/thumbs/{shot}.png", "kind": "movie",
                        "mediaURL": f"demo/media/{code}.mp4", "fps": 24, "frames": 48, "firstFrame": 1001,
                        "notes": [{"id": vid, "author": ART[(v + 1) % 4], "created": ago(v - 0.5),
                                   "content": f"{track} v{v:03d}: {'reads well, small pop at f1012-1020' if v == versions else 'timing feels late'}",
                                   "replies": 0}]})
    return {"entityType": "Shot", "entityId": 1, "tracks": ["Animation", "FX", "FX QC"], "versions": out}


demo = {
    "project": "Demo Show",
    "patch": {"site": "https://example.invalid", "user": "Demo Artist", "sections": sections, "notes": inbox,
              "apiCalls": 0},
    "shotMedia": media("s01_sq010_sh0140"),
    "assetMedia": media("comet_trail_a", asset=True),
}
(ROOT / "demo.json").write_text(json.dumps(demo, indent=1))
print("wrote", ROOT / "demo.json")
