"""Houdini actions for the dashboard's buttons, through the bridge.

Runs with Houdini-Session-Tools' Python. Every call goes through the bridge's
client, so studio requests use its current transport (PCoIP by default) and
nothing falls back on its own. Only ever run from an explicit click.

    houdini.py <local|studio> <shot id>            set the shot (ShotGrid → Houdini helper's checks)
    houdini.py <local|studio> status               is the bridge reachable? (no Houdini request,
                                                   except a PCoIP ping when the studio's been quiet)
    houdini.py <local|studio> context              the current studio shot (read-only)
    houdini.py <local|studio> qc <shot id> [step]  open Launcher's QC window for that shot (never
                                                   submits; Houdini's own shot isn't changed)
    houdini.py <local|studio> qcrenders <shot>...  newest farm QC render per shot and its Tractor
                                                   status (read-only)
    houdini.py <local|studio> caches               the scene's cacher nodes (read-only)
    houdini.py <local|studio> assets               the scene's pipeline elements, their cachers and
                                                   whether each is in the shot inventory (read-only)
    houdini.py <local|studio> cache <cacher>... [--existing skip|new_version|overwrite]
                                                   Save++ the scene, then cache those cachers in a
                                                   background hython job (writes files)
    houdini.py <local|studio> hipassets <shot id>  the shot's latest saved scene's elements and cachers,
                                                   read from the .hip file without opening it
                                                   (read-only; only on the artist's click)
    houdini.py <local|studio> cachestatus [job]    a cache job's progress, or recent jobs (read-only)
    houdini.py <local|studio> publish <cacher>... [--inventory skip|update]
                                                   publish those caches through the pipeline's Animation
                                                   Publisher. Stops at an inventory difference
                                                   unless --inventory is given (the artist's choice)
    houdini.py <local|studio> frame <n>            put the playhead on frame n (a note's frame link)
    houdini.py <local|studio> open <shot id> [refuse|save|backup|discard]
                                                   set the shot and open its latest work scene
                                                   (the studio workspace API, T50). With unsaved
                                                   changes and "refuse", nothing changes and the
                                                   result says so.

    houdini.py <local|studio> call <op> [json]     any bridge operation in BRIDGE_OPS, with its
                                                   parameters as one JSON object

Prints one JSON object: {"ok": true, "result": ...} or {"ok": false, "error": ...}.
"""
import contextlib
import json
import os
import sys
from pathlib import Path

CODEX = Path(__file__).resolve().parent.parent
HELPER = Path(os.environ.get("SHOTGRID_HOUDINI_ROOT", CODEX / "ShotGrid-Houdini"))


def status(connection):
    """{"state": "connected" | "offline" | "unknown", "detail": what to do}. Nothing runs in Houdini."""
    from houdini_session_tools import local_connection, pcoip
    if connection == "local":
        result = local_connection.status()
        state = result.get("status")
        if state == "running":
            return {"state": "connected"}
        if state == "stopped":
            return {"state": "offline", "detail": "Houdini is open but Session Tools is stopped."}
        if state == "offline":
            return {"state": "offline", "detail": "Houdini isn't running on this Mac."}
        return {"state": "offline", "detail": result.get("reason") or str(state)}
    if pcoip.transport() != "pcoip":
        return {"state": "unknown", "detail": "Studio goes through the Backup Relay, which isn't checked ahead."}
    try:
        pcoip.ensure_ready()
    except pcoip.NotReady as error:
        # The first sentences say what to do; the rest is the relay switch for the MCP side.
        return {"state": "offline", "detail": str(error).split(" Nothing was sent.")[0]}
    return {"state": "connected"}


# Bridge operations the dashboard may call by name ("call <op> <json>"). New
# operations go here instead of growing a command each. "write" ones change the
# scene, files or ShotGrid: the app only calls them from a click it confirmed.
BRIDGE_OPS = {
    "get_shot_context": "read", "list_scenes": "read", "scene_assets": "read", "hip_assets": "read",
    "cache_status": "read", "qc_renders": "read",
    "cache_cachers": "write", "cache_cancel": "write",
    # QC after the farm: the QC Queue window on the workstation. Daniel reviews in RV
    # and submits from RV's Studio menu (Submit Daily); nothing is submitted unseen.
    "qc_queue_open": "write",
    # Shot automation (Session Tools): the checklist and status are reads; the rest act.
    "shot_checklist": "read", "shot_status": "read",
    "shot_run": "write", "shot_answer": "write", "shot_cancel": "write",
    # Review Playblast: the workstation's playblasts (a folder listing), slimRV, Submit Daily.
    "playblasts": "read", "open_playblast": "write", "open_playblasts": "write", "submit_playblast_open": "write",
    # "Published" from the studio pipeline database (immediate; ShotGrid's sync can lag an hour).
    "cache_publishes": "read",
    # The open scene exactly as a revision run will see it (its "hip"), after setup.
    "get_context": "read",
}


def _split(argv, flag, allowed):
    """Names, and the value after `flag` (checked against `allowed`)."""
    names, value, rest = [], None, iter(argv)
    for arg in rest:
        if arg == flag:
            value = next(rest, None)
            if value not in allowed:
                raise ValueError(f"{flag} must be one of {', '.join(allowed)}")
        else:
            names.append(arg)
    return names, value


def main(argv):
    connection, command = argv[0], argv[1]
    if connection not in ("local", "studio"):
        raise ValueError("Unknown connection: " + connection)
    sys.path.insert(0, str(HELPER))
    import native_host  # adds Houdini-Session-Tools to the import path itself
    from houdini_session_tools import client

    # The bridge may print diagnostics; keep stdout for the one JSON result.
    with contextlib.redirect_stdout(sys.stderr):
        if command == "call":
            op = argv[2] if len(argv) > 2 else ""
            if op not in BRIDGE_OPS:
                raise ValueError(f"{op or 'No operation'} isn't one the dashboard calls")
            params = json.loads(argv[3]) if len(argv) > 3 else {}
            if not isinstance(params, dict):
                raise ValueError("Parameters must be one JSON object")
            return client.call_connection(connection, op, **params)
        if command.isdigit():
            return native_host.dispatch({"type": "setShot", "connection": connection, "shotgridId": int(command)})
        if command == "status":
            return status(connection)
        if command == "context":
            return client.call_connection(connection, "get_shot_context")
        if command == "qc":
            step = argv[3] if len(argv) > 3 else None
            return client.call_connection(connection, "open_qc_render", shotgrid_id=int(argv[2]), step=step)
        if command == "qcrenders":
            return client.call_connection(connection, "qc_renders", shots=argv[2:])
        if command == "caches":
            return client.call_connection(connection, "scene_caches")
        if command == "assets":
            return client.call_connection(connection, "scene_assets", include_inventory=True)
        if command == "cache":
            cachers, existing = _split(argv[2:], "--existing", ("skip", "new_version", "overwrite"))
            if not cachers:
                raise ValueError("Name the cachers to cache")
            # The saved scene is what gets cached, so it's saved as a new version first.
            return client.call_connection(connection, "cache_cachers", cachers=cachers,
                                          existing=existing or "skip", save="version", background=True)
        if command == "hipassets":
            # The open scene isn't touched: the latest work scene is found by ShotGrid ID
            # and read from the file (no frame ranges: expressions aren't evaluated).
            scenes = client.call_connection(connection, "list_scenes", shotgrid_id=int(argv[2]), limit=1)
            latest = scenes.get("latest")
            if not latest:
                return {"hip": None, "assets": [], "other_cachers": [], "problem": "No saved scene of yours for this shot and step yet."}
            result = client.call_connection(connection, "hip_assets", path=latest)
            result["version"] = (scenes.get("scenes") or [{}])[-1].get("version")
            return result
        if command == "cachestatus":
            return client.call_connection(connection, "cache_status", job=argv[2] if len(argv) > 2 else None)
        if command == "publish":
            cachers, inventory = _split(argv[2:], "--inventory", ("skip", "update"))
            if not cachers:
                raise ValueError("Name the cachers to publish")
            from houdini_session_tools import server
            return server._publish_scene_caches(connection, cachers, inventory=inventory)
        if command == "frame":
            # The artist asked for this frame, so it isn't put back afterwards.
            frame = int(argv[2])
            return client.call_connection(connection, "execute_python", code=f"hou.setFrame({frame})",
                                          label="Go to frame", preserve_context=False)
        if command in ("setasset", "openasset"):
            # An asset by its ShotGrid id: the studio's folder for it (Session Tools'
            # shotgrid_level, b827480), then the same set/open as a shot, in the fx step.
            asset_id = int(argv[2])
            unsaved = argv[3] if len(argv) > 3 else "refuse"
            current = client.call_connection(connection, "get_context")
            if command == "openasset" and unsaved == "refuse" and current.get("unsaved_changes"):
                return {"needs": "unsaved", "file": current.get("scene") or current.get("hip")}
            level = client.call_connection(connection, "shotgrid_level", shotgrid_id=asset_id, entity_type="Asset")
            context = client.call_connection(connection, "get_shot_context")
            if command == "setasset":
                return client.call_connection(connection, "set_current_shot", shot_path=level["path"],
                                              expected_revision=context.get("revision"), step="fx")
            scenes = client.call_connection(connection, "list_scenes", shot_path=level["path"], step="fx", limit=1)
            if not scenes.get("latest"):
                return {"problem": f"No saved fx scene of yours for {level.get('name') or 'this asset'} yet"}
            return client.call_connection(connection, "open_scene", shot_path=level["path"], step="fx",
                                          unsaved=unsaved, expected_revision=context.get("revision"), frame="start")
        if command == "assetround":
            # A Claude revision round on an asset (Rigs hub rules, 2026-10-21): the asset's
            # latest fx scene opened (unsaved work backed up) and Save++'d as "rN".
            asset_id, notes = int(argv[2]), argv[3]
            level = client.call_connection(connection, "shotgrid_level", shotgrid_id=asset_id, entity_type="Asset")
            scenes = client.call_connection(connection, "list_scenes", shot_path=level["path"], step="fx", limit=1)
            if not scenes.get("latest"):
                raise ValueError(f"No saved fx scene of yours for {level.get('name') or 'this asset'} yet")
            context = client.call_connection(connection, "get_shot_context")
            # On $FSTART before the Save++, so the round's version opens there too.
            opened = client.call_connection(connection, "open_scene", shot_path=level["path"], step="fx",
                                            unsaved="backup", expected_revision=context.get("revision"), frame="start")
            saved = client.call_connection(connection, "save_scene_version", notes=notes)
            after = client.call_connection(connection, "get_context")
            # Some asset scenes mark themselves changed right after a Save++ (no undo step:
            # a load or save callback on asset scenes). This is the
            # version we just made, so it's saved in place once, as Session Tools' own
            # runs do ("saved in place"), and checked again.
            if after.get("unsaved_changes"):
                client.call_connection(connection, "save_scene")
                after = client.call_connection(connection, "get_context")
            return {"saved": saved, "hip": after.get("hip") or after.get("scene"),
                    "unsaved_changes": after.get("unsaved_changes"), "asset": level,
                    "first_cook_at": opened.get("first_cook_at")}
        if command == "open":
            shot_id, unsaved = int(argv[2]), (argv[3] if len(argv) > 3 else "refuse")
            # Ask about unsaved work before anything changes (not after the shot switched).
            current = client.call_connection(connection, "get_context")
            if unsaved == "refuse" and current.get("unsaved_changes"):
                return {"needs": "unsaved", "file": current.get("scene") or current.get("hip")}
            # A shot you've never worked on (a lookup) has no scene of yours: say so, not fail.
            scenes = client.call_connection(connection, "list_scenes", shotgrid_id=shot_id, limit=1)
            if not scenes.get("latest"):
                name = (scenes.get("level") or {}).get("name") or "this shot"
                return {"problem": f"No {scenes.get('step') or ''} scene of yours for {name} yet. Set Houdini Shot, then build or open one there".replace("  ", " ")}
            native_host.dispatch({"type": "setShot", "connection": connection, "shotgridId": shot_id})
            return client.call_connection(connection, "open_scene", unsaved=unsaved, frame="start")
    raise ValueError("Unknown command: " + command)


if __name__ == "__main__":
    try:
        out = {"ok": True, "result": main(sys.argv[1:])}
    except Exception as exc:
        out = {"ok": False, "error": str(exc) or type(exc).__name__}
    json.dump(out, sys.stdout, default=str)
