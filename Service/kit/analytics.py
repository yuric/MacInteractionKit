"""Roll up the retained event stream. Durations come only from the SDK's measured intervals."""
from datetime import timedelta
from django.db.models import Count, FloatField, Max, Min, Q, Sum
from django.db.models.functions import Cast, TruncDate
from django.utils import timezone


def duration(ms):
    ms = int(ms or 0)
    if 0 < ms < 1000:
        return f"{ms} ms"
    seconds = ms // 1000
    if seconds >= 3600:
        return f"{seconds // 3600}h {seconds // 60 % 60}m"
    return f"{seconds // 60}m {seconds % 60}s" if seconds >= 60 else f"{seconds}s"


def number(value):
    return f"{value:,}"


def chart(counts, days):
    start = timezone.now().date() - timedelta(days=days - 1)
    peak = max([1, *counts.values()])
    points = []
    for index in range(days):
        day = start + timedelta(days=index)
        value = counts.get(day, 0)
        points.append(dict(x=round(12 + index * 936 / max(days - 1, 1), 2),
                           y=round(185 - value * 164 / peak, 2), value=number(value),
                           label=day.strftime("%b %-d")))
    path = "M" + " L".join(f"{p['x']},{p['y']}" for p in points)
    return dict(points=points, path=path, peak=number(peak),
                labels=[points[i] for i in sorted({round(n * (days - 1) / 4) for n in range(5)})])


def ranking(rows, field):
    peak = max([1, *(row[field] for row in rows)])
    for row in rows:
        row["width"] = round(row[field] * 100 / peak, 1)
        if field == "active":
            row["value"] = duration(row["active"])
            row["active_ms"] = number(int(row["active"]))
            row["focused_ms"] = number(int(row["focused"]))
        else:
            row["value"] = number(row[field])
    return rows


def milliseconds(field):
    # A large collection of individually valid wire integers may overflow SQLite SUM.
    return Sum(Cast(field, FloatField()))


def summary(events, days):
    stats = events.aggregate(sessions=Count("recording", distinct=True), total=Count("id", filter=~Q(kind="frame")),
                             clicks=Count("id", filter=Q(kind="pointerDown")),
                             active=milliseconds("active"), focused=milliseconds("focused"))
    daily = (events.annotate(day=TruncDate("received")).values("day")
             .annotate(count=Count("recording", distinct=True)))
    sections = (events.values("section").annotate(active=milliseconds("active"), focused=milliseconds("focused"),
                clicks=Count("id", filter=Q(kind="pointerDown")),
                visits=Count("id", filter=Q(kind="sectionEntered"))).order_by("-active", "-clicks", "section"))
    def controls(kind):
        return list(events.filter(kind=kind).exclude(control="").values("control")
                    .annotate(count=Count("id")).order_by("-count", "control")[:100])
    return dict(total=number(stats["total"]), sessions=number(stats["sessions"]),
                clicks=number(stats["clicks"]), active=duration(stats["active"]), focused=duration(stats["focused"]),
                chart=chart({r["day"]: r["count"] for r in daily}, days),
                sections=ranking(list(sections[:100]), "active"), controls=ranking(controls("pointerDown"), "count"),
                outcomes=ranking(controls("outcome"), "count"))


def recordings(events):
    return (events.values("recording").annotate(
        first_seen=Min("received"), latest=Max("received"), build_id=Max("build"),
        clicks=Count("id", filter=Q(kind="pointerDown")), count=Count("id", filter=~Q(kind="frame")),
        length=Max("elapsed"), active_time=milliseconds("active"))
        .order_by("-latest", "recording"))


def decorate(rows):
    for row in rows:
        row["duration"] = duration(row["length"])
        row["engaged"] = duration(row["active_time"])
        row["short"] = str(row["recording"])[:8]
    return rows
