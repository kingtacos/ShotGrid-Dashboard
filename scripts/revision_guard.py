#!/usr/bin/env python3
"""PreToolUse guard for unattended revision runs (Revisions.swift launches them).

Blocks, before it happens, any Houdini call a round must never make, whatever the run
decides: a call not to studio Houdini, any shot_run (the dashboard playblasts after the run),
a Save++ whose notes aren't exactly this round's "rN", and (for now) a capture at
another frame or wider than 640. Exit 2 blocks the call and
tells the run why (Claude Code hooks). Agreed with the Rigs and shots hub, 2026-10-15.
"""
import json
import os
import sys


def block(reason):
    sys.stderr.write("Blocked by the revision-run guard: " + reason + "\n")
    sys.exit(2)


def main():
    call = json.load(sys.stdin)
    name = call.get("tool_name") or ""
    args = call.get("tool_input") or {}
    if "houdini_session" not in name:
        return
    if args.get("connection") != "studio":
        block("every Houdini call in a revision run uses connection='studio'.")
    if name.endswith("__shot_run"):  # the playblast is the dashboard's, after the run ends
        block("a revision run never calls shot_run; write result.json and stop, the dashboard playblasts.")
    # 1370, 2026-10-16: a capture at another frame (a full-shot cook, then a flipbook)
    # left studio Houdini and its PCoIP agent silent. Until the cause is known: the
    # current frame only, small (Session Tools hub).
    if name.endswith("__capture_houdini"):
        if args.get("frame") is not None:
            block("capture_houdini at another frame is off for now (it stalled studio Houdini); "
                  "capture the current frame, or use inspections and numbers.")
        try:
            max_width = int(args.get("max_width") or 1280)
        except (TypeError, ValueError):
            block("capture_houdini max_width must be an integer (640 or less) in a revision run.")
        if max_width > 640:
            block("capture_houdini max_width must be 640 or less in a revision run.")
    # The dashboard sets the scene up before the run (Rigs hub 465ba88).
    # load_studio_asset is allowed so Claude can add extra rig instances (e.g. multiple proxies).
    for setup in ("__open_scene", "__save_scene_version", "__set_shotgrid_shot"):
        if name.endswith(setup):
            block("the dashboard already set the scene up (brief.setup); a run never opens, "
                  "Save++'s, or switches the shot.")


if __name__ == "__main__":
    main()
