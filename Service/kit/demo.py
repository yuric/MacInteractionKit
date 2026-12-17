"""Deterministic examples, never inserted into a customer's project."""
from collections import Counter
from datetime import timedelta
from functools import lru_cache
from math import sin
from uuid import UUID, uuid5

from django.utils import timezone
from .analytics import chart, decorate, duration, number, ranking


NAMESPACE = UUID("34b212fe-0215-4130-94cf-e77bf448e180")
COUNTS = (7, 14, 11, 9, 19, 17, 21, 15, 24, 28, 19, 30, 22, 33)


@lru_cache(maxsize=12)
def trace(index):
    rid = str(uuid5(NAMESPACE, str(index)))
    rows = []
    t = 0
    x, y = 120, 64
    routes = ("Library", "Editor", "Export")
    build = "2.4.1" if index < 151 else "2.4.0"

    def add(kind, **values):
        rows.append(dict(app="Luma", schema=1, build=build, recording=rid, sequence=len(rows) + 1,
                         elapsedMS=t, section=section, kind=kind, **values))

    for step, section in enumerate(routes):
        start = t
        # The public synthetic session follows the same layout contract as a Mac.
        # Use the center of each displayed control as the next pointer destination.
        targets = (("open.photo", "tab.Editor"), ("edit.exposure", "tab.Export"),
                   ("export.quality", "export.PNG"))[step]
        sidebar = [dict(id="tab." + route, role="AXTab", rect=[25, 49 + 56 * i, 166, 43])
                   for i, route in enumerate(routes)]
        content = (
            [dict(id=name, role="AXButton", rect=[235 + 224 * (i % 3), 102 + 207 * (i // 3), 204, 179])
             for i, name in enumerate(("open.photo", "select.photo", "favorite.photo",
                                       "recent.photos", "archive.photo", "import.photo"))],
            [dict(id="edit." + name, role="AXSlider", rect=[270, 116 + n * 82, 565, 54])
             for n, name in enumerate(("brightness", "contrast", "exposure", "shadows"))],
            [dict(id="export.format", role="AXPopUpButton", rect=[270, 102, 560, 58]),
             dict(id="export.quality", role="AXSlider", rect=[270, 187, 560, 58]),
             dict(id="export.metadata", role="AXCheckBox", rect=[270, 272, 560, 58]),
             dict(id="export.PNG", role="AXButton", rect=[593, 401, 237, 63])],
        )[step]
        nodes = sidebar + content
        add("sectionEntered", controls=[node["id"] for node in nodes],
            **({"catalog": list(routes)} if not step else {}))
        add("layout", viewport=[960, 540], nodes=nodes)
        for target in targets:
            node = next(n for n in nodes if n["id"] == target)
            left, top, width, height = node["rect"]
            destination = (left + width // 2, top + height // 2)
            ox, oy = x, y
            for frame in range(1, 16):
                progress = frame / 15
                ease = progress * progress * (3 - 2 * progress)
                x = round(ox + (destination[0] - ox) * ease)
                y = round(oy + (destination[1] - oy) * ease - 55 * sin(progress * 3.14159))
                t += 100 + (index % 3) * 9
                add("movement", point=[x, y], viewport=[960, 540])
            t += 90
            add("pointerDown", point=[x, y], viewport=[960, 540], button=0, control=target, role=node["role"])
            t += 450 + (index + step) % 11 * 110
        if step == 2:
            add("outcome", control="export.failed" if index % 9 == 2 else "export.saved")
            t += 1400
        if (step == 0 and index % 5 == 3) or (step == 1 and index % 7 == 5):
            add("sectionLeft", activeMS=t-start, keyWindowMS=t-start)
            break
        add("sectionLeft", activeMS=t-start, keyWindowMS=t-start)
        t += 20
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
    sections = {s: dict(section=s, visits=0, clicks=0, active=0, focused=0)
                for s in ("Library", "Editor", "Export")}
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
