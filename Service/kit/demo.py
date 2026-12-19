"""Deterministic examples, never inserted into a customer's project.

The demo replays synthetic sessions over real screenshots of the Leverage Mac app,
stored in demo_frames/. Rectangles are whole points in the 1581 × 957 pt window
content those screenshots show.
"""
from collections import Counter
from datetime import timedelta
from functools import lru_cache
from math import sin
from uuid import UUID, uuid5

from django.utils import timezone
from .analytics import chart, decorate, duration, number, ranking


APP_NAME = "Leverage"
NAMESPACE = UUID("34b212fe-0215-4130-94cf-e77bf448e180")
COUNTS = (7, 14, 11, 9, 19, 17, 21, 15, 24, 28, 19, 30, 22, 33)
VIEWPORT = [1581, 957]
ROUTES = ("taskBoard", "needsYou", "imaginarium")

SIDEBAR = [dict(id="nav." + name, role="AXButton", rect=[14, 56 + 34 * i, 172, 32])
           for i, name in enumerate(("taskBoard", "needsYou", "chat", "decidedForYou", "activity",
                                     "agents", "credentials", "handoff", "imaginarium", "rules"))]
TOOLBAR = [dict(id="task.add", role="AXButton", rect=[1478, 15, 87, 35]),
           dict(id="recording.toggle", role="AXButton", rect=[1318, 20, 146, 25])]
BOARD = [dict(id="filter.project", role="AXPopUpButton", rect=[250, 63, 123, 22]),
         dict(id="filter.agent", role="AXPopUpButton", rect=[443, 63, 140, 22]),
         dict(id="view.board", role="AXRadioButton", rect=[1231, 63, 56, 22]),
         dict(id="view.list", role="AXRadioButton", rect=[1289, 63, 52, 22]),
         dict(id="board.showCancelled", role="AXCheckBox", rect=[1358, 66, 112, 16]),
         dict(id="board.card", role="AXButton", rect=[668, 332, 208, 171]),
         dict(id="board.card", role="AXButton", rect=[668, 511, 208, 178])]
REQUESTS = [dict(id="settings.notifications", role="AXButton", rect=[216, 86, 159, 24])] + [
    dict(id="request." + name, role="AXButton", rect=[228, top + 32 * n, width, 23])
    for top in (279, 599)
    for n, (name, width) in enumerate((("granted", 247), ("keepOpen", 337), ("cancel", 137)))]
FILTERS = [dict(id="gallery." + name, role="AXButton", rect=[left, 221, width, 27])
           for name, left, width in (("all", 217, 39), ("pictures", 265, 76), ("websites", 350, 82),
                                     ("apps", 441, 52), ("games", 503, 67), ("automations", 578, 103))]
GALLERY = FILTERS + [dict(id="gallery.surprise", role="AXButton", rect=[1404, 140, 137, 36])] + [
    dict(id="prompt.tryIt", role="AXButton", rect=[left, top, 64, 36])
    for top in (503, 777) for left in (228, 501, 773, 1046)]
APPS = FILTERS + [dict(id="prompt.tryIt", role="AXButton", rect=[left, 480, 64, 36])
                  for left in (228, 501, 773, 1046)]

# Each screen is a screenshot plus the control layout visible in it.
SCREENS = {
    "taskboard": SIDEBAR + TOOLBAR + BOARD,
    "tasklist": SIDEBAR + TOOLBAR + BOARD[:5],
    "needsyou": SIDEBAR + TOOLBAR + REQUESTS,
    "imaginarium": SIDEBAR + TOOLBAR + GALLERY,
    "imaginarium-apps": SIDEBAR + TOOLBAR + APPS,
}


def _center(nodes, target, pick=0):
    matches = [n for n in nodes if n["id"] == target]
    left, top, width, height = matches[pick % len(matches)]["rect"]
    return left + width // 2, top + height // 2


@lru_cache(maxsize=12)
def trace(index):
    rid = str(uuid5(NAMESPACE, str(index)))
    rows = []
    state = dict(t=0, x=780, y=420, section=ROUTES[0], screen=None)
    build = "508" if index < 151 else "505"

    def add(kind, **values):
        rows.append(dict(app=APP_NAME, schema=1, build=build, recording=rid, sequence=len(rows) + 1,
                         elapsedMS=state["t"], section=state["section"], kind=kind, **values))

    def show(screen, settle):
        # The SDK sends the layout first, then a screenshot once the window settles.
        if screen == state["screen"]:
            return
        state["screen"] = screen
        add("layout", viewport=VIEWPORT, nodes=SCREENS[screen])
        state["t"] += settle
        add("frame", viewport=VIEWPORT, pixels=VIEWPORT, frame="leverage-" + screen)

    def click(target, pick=0, then=None, pause=0):
        nodes = SCREENS[state["screen"]]
        node = [n for n in nodes if n["id"] == target][pick % sum(n["id"] == target for n in nodes)]
        dx, dy = _center(nodes, target, pick)
        ox, oy = state["x"], state["y"]
        for frame in range(1, 16):
            progress = frame / 15
            ease = progress * progress * (3 - 2 * progress)
            state["x"] = round(ox + (dx - ox) * ease)
            state["y"] = round(oy + (dy - oy) * ease - 70 * sin(progress * 3.14159))
            state["t"] += 70 + (index % 3) * 9
            add("movement", point=[state["x"], state["y"]], viewport=VIEWPORT)
        state["t"] += 90
        add("pointerDown", point=[state["x"], state["y"]], viewport=VIEWPORT, button=0,
            control=target, role=node["role"])
        if then:
            show(then, 350)
        state["t"] += 650 + pause

    def enter(section, screen):
        state["section"] = section
        add("sectionEntered", controls=sorted({n["id"] for n in SCREENS[screen]}),
            **({"catalog": sorted(ROUTES)} if not rows else {}))
        state["t"] += 60
        state["screen"] = None
        show(screen, 400)
        state["t"] += 500 + index % 7 * 140

    def leave(start):
        add("sectionLeft", activeMS=state["t"] - start, keyWindowMS=state["t"] - start)
        state["t"] += 20

    start = state["t"]
    enter("taskBoard", "taskboard")
    click("view.list", then="tasklist", pause=index % 5 * 180)
    click("view.board", then="taskboard")
    if index % 5 == 3:
        leave(start)
        return rows
    click("nav.needsYou", pause=-500)
    leave(start)

    start = state["t"]
    enter("needsYou", "needsyou")
    click("request.keepOpen", pick=index % 2, pause=900 + index % 4 * 260)
    if index % 7 == 5:
        leave(start)
        return rows
    click("nav.imaginarium", pause=-500)
    leave(start)

    start = state["t"]
    enter("imaginarium", "imaginarium")
    click("gallery.apps", then="imaginarium-apps", pause=index % 3 * 400)
    click("prompt.tryIt", pick=index % 4)
    add("outcome", control="task.notCreated" if index % 9 == 2 else "task.created")
    state["t"] += 1400
    leave(start)
    return rows


def directory():
    today = timezone.now().replace(hour=0, minute=0, second=0, microsecond=0)
    for offset, count in enumerate(reversed(COUNTS)):
        for pos in range(count):
            index = sum(COUNTS[len(COUNTS)-offset:]) + pos
            at = today - timedelta(days=offset) + (timezone.now() - today if not offset else timedelta(hours=23)) * ((count-pos)/(count+1))
            yield index, uuid5(NAMESPACE, str(index)), at


@lru_cache(maxsize=1)
def _stats():
    sections = {s: dict(section=s, visits=0, clicks=0, active=0, focused=0) for s in ROUTES}
    clicks, outcomes = Counter(), Counter()
    total = active = 0
    sessions = []
    for index in range(sum(COUNTS)):
        events = trace(index)
        total += len(events)
        presses = elapsed = 0
        for event in events:
            section = sections[event["section"]]
            match event["kind"]:
                case "sectionEntered":
                    section["visits"] += 1
                case "sectionLeft":
                    elapsed += event["activeMS"]
                    section["active"] += event["activeMS"]
                    section["focused"] += event["keyWindowMS"]
                case "pointerDown":
                    presses += 1
                    clicks[event["control"]] += 1
                    section["clicks"] += 1
                case "outcome":
                    outcomes[event["control"]] += 1
        active += elapsed
        sessions.append(dict(build_id=events[0]["build"], clicks=presses, count=len(events),
                             length=events[-1]["elapsedMS"], active_time=elapsed))

    def named(counter):
        return ranking([dict(control=k, count=v) for k,v in counter.most_common()], "count")
    return sessions, dict(total=number(total), sessions=number(len(sessions)), clicks=number(sum(clicks.values())),
                          active=duration(active), focused=duration(sum(s["focused"] for s in sections.values())),
                          controls=named(clicks), outcomes=named(outcomes),
                          sections=ranking(sorted(sections.values(), key=lambda r: -r["active"]), "active"))


def dashboard():
    stats, summary = _stats()
    rows = decorate([dict(stats[i], recording=rid, latest=seen) for i, rid, seen in directory()])
    daily = Counter(row["latest"].date() for row in rows)
    return rows, dict(summary, chart=chart(daily, 14))
