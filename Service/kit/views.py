import json
import re
import shutil
from datetime import timedelta
from math import ceil
from pathlib import Path

from django.conf import settings
from django.contrib import messages
from django.contrib.auth import login, logout, update_session_auth_hash
from django.contrib.auth.decorators import login_required
from django.contrib.auth.forms import PasswordChangeForm
from django.core.cache import cache
from django.core.paginator import Paginator
from django.core.exceptions import RequestDataTooBig
from django.db import transaction, connection
from django.db.models import Count, Max, Q, Sum
from django.db.models.functions import Length
from django.http import Http404, HttpResponse, JsonResponse, StreamingHttpResponse
from django.shortcuts import get_object_or_404, redirect, render
from django.urls import reverse
from django.utils import timezone
from django.utils.http import url_has_allowed_host_and_scheme
from django.views.decorators.csrf import csrf_exempt
from django.views.decorators.http import require_POST, require_GET, require_http_methods

from . import analytics, demo
from .forms import SignInForm, SignupForm
from .models import Event, Frame, Project, RemovedRecording, app_key, cutoff, drop_unreferenced_frames
from .xcode import configuration_download
from .validation import (parse_batch, parse_frame, MAX_BYTES, MAX_FRAME_BYTES, BatchTooLarge, FrameTooLarge,
                         FRAME_HASH)

APP_NAME = getattr(demo, "APP_NAME", "Luma")
DEMO_FRAMES_URL = "/demo/frames/{frame}.jpg"
TOKEN = re.compile(r"Bearer (mik_[A-Za-z0-9_-]{32})")
DEMO_FRAME = re.compile(r"[a-z0-9-]{1,64}")
PAGE = 10000
MAX_LAYOUT_LOOKBACK = 10000
REPLAY_PAGE_BYTES = 4 * 1024**2


def limit(scope, identity, count, period=60):
    # One Gunicorn worker with threads. Use a shared cache before adding workers.
    key = f"limit:{scope}:{identity}"
    if cache.add(key, 1, period):
        return False
    try:
        return cache.incr(key) > count
    except ValueError:
        return False


def client_ip(request):
    if settings.SECURE:
        return request.META.get("HTTP_X_REAL_IP", request.META["REMOTE_ADDR"])
    return request.META.get("REMOTE_ADDR", "local")


def busy():
    return HttpResponse("Please try again in a minute.", status=429, headers={"Retry-After": "60"})


@require_GET
def health(request):
    with connection.cursor() as db:
        db.execute("SELECT id FROM kit_project LIMIT 1")
    return JsonResponse({"ok": True})


def storage_full():
    if shutil.disk_usage(settings.DATA).free < settings.MIN_FREE_MB * 1024**2:
        return True
    # SQLite reuses pages after pruning. Include WAL changes and exclude free pages.
    with connection.cursor() as cursor:
        cursor.execute("SELECT (page_count - freelist_count) * page_size "
                       "FROM pragma_page_count(), pragma_freelist_count(), pragma_page_size()")
        return cursor.fetchone()[0] >= settings.MAX_DB_MB * 1024**2


@require_GET
def ready(request):
    ok = not storage_full()
    return JsonResponse({"ok": ok}, status=200 if ok else 503)


@csrf_exempt
@require_POST
def collect(request):
    # This endpoint intentionally never uses the browser session.
    if "Origin" in request.headers or "Sec-Fetch-Site" in request.headers:
        return HttpResponse(status=403)
    if request.content_type != "application/json":
        return HttpResponse(status=415)
    if limit("ip", client_ip(request), 600):
        return busy()
    match = TOKEN.fullmatch(request.headers.get("Authorization", ""))
    if not match:
        return HttpResponse(status=401)
    key = match[1]
    project = Project.objects.filter(key=key, owner__is_active=True).only("id").first()
    if project is None:
        return HttpResponse(status=401)
    if limit("app", project.pk, 240):
        return busy()
    try:
        if int(request.META.get("CONTENT_LENGTH") or 0) > MAX_BYTES:
            return HttpResponse(status=413)
        payload = parse_batch(request.read(MAX_BYTES + 1))
    except (RequestDataTooBig, BatchTooLarge):
        return HttpResponse(status=413)
    except ValueError:
        return HttpResponse(status=400)
    if storage_full():
        return HttpResponse(status=503, headers={"Retry-After": "60"})
    unique = {}
    for row in payload:
        unique.setdefault((row["recording"], row["sequence"]), row)
    with transaction.atomic():
        # Recheck under the same write lock as key rotation and project deletion.
        if not Project.objects.filter(id=project.pk, key=key, owner__is_active=True).exists():
            return HttpResponse(status=401)
        removed = {str(rid) for rid in project.removals.filter(
            recording__in={rid for rid, _ in unique}).values_list("recording", flat=True)}
        unique = {pair: row for pair, row in unique.items() if pair[0] not in removed}
        if not unique:
            return HttpResponse(status=204)
        found = Q()
        for rid, seq in unique:
            found |= Q(recording=rid, sequence=seq)
        for rid, seq in project.events.filter(found).values_list("recording", "sequence"):
            unique.pop((str(rid), seq), None)
        if unique:
            if project.events.count() + len(unique) > settings.MAX_EVENTS:
                return HttpResponse(status=429, headers={"Retry-After": "3600"})
            Event.objects.bulk_create([Event.from_wire(project, e) for e in unique.values()])
    return HttpResponse(status=204)


@csrf_exempt
@require_http_methods(["PUT"])
def collect_frame(request, sha):
    # Same trust model as collect(): an upload-only app key, never the browser session.
    if "Origin" in request.headers or "Sec-Fetch-Site" in request.headers:
        return HttpResponse(status=403)
    if request.content_type != "image/jpeg":
        return HttpResponse(status=415)
    if limit("ip", client_ip(request), 600):
        return busy()
    match = TOKEN.fullmatch(request.headers.get("Authorization", ""))
    if not match:
        return HttpResponse(status=401)
    key = match[1]
    project = Project.objects.filter(key=key, owner__is_active=True).only("id").first()
    if project is None:
        return HttpResponse(status=401)
    if limit("frame", project.pk, 120):
        return busy()
    if not FRAME_HASH.fullmatch(sha):
        return HttpResponse(status=400)
    try:
        if int(request.META.get("CONTENT_LENGTH") or 0) > MAX_FRAME_BYTES:
            return HttpResponse(status=413)
        # Read the stream directly: DATA_UPLOAD_MAX_MEMORY_SIZE only guards request.body.
        body = request.read(MAX_FRAME_BYTES + 1)
        width, height = parse_frame(sha, body)
    except FrameTooLarge:
        return HttpResponse(status=413)
    except ValueError:
        return HttpResponse(status=400)
    if storage_full():
        return HttpResponse(status=503, headers={"Retry-After": "60"})
    with transaction.atomic():
        # Recheck under the same write lock as key rotation and project deletion.
        if not Project.objects.filter(id=project.pk, key=key, owner__is_active=True).exists():
            return HttpResponse(status=401)
        if project.frames.filter(sha256=sha).update(received=timezone.now()):
            return HttpResponse(status=204)
        stored = project.frames.aggregate(total=Sum("size"))["total"] or 0
        if stored + len(body) > settings.MAX_FRAME_MB * 1024**2:
            return HttpResponse(status=429, headers={"Retry-After": "3600"})
        Frame.objects.create(project=project, sha256=sha, width=width, height=height,
                             size=len(body), data=body)
    return HttpResponse(status=204)


@require_GET
def home(request):
    return render(request, "home.html", {"preview": demo.trace(0), "app_name": APP_NAME,
                                         "frames_url": DEMO_FRAMES_URL})


@require_http_methods(["GET", "POST"])
def signup(request):
    if request.user.is_authenticated:
        return redirect("apps")
    if not settings.SIGNUP_OPEN:
        return render(request, "auth.html", {"closed": True}, status=403)
    if request.method == "POST" and limit("signup", client_ip(request), 8, 3600):
        return busy()
    form = SignupForm(request.POST if request.method == "POST" else None)
    if request.method == "POST" and form.is_valid():
        user = form.save()
        login(request, user)
        return redirect("new_project")
    return render(request, "auth.html", {"form": form, "creating": True})


@require_http_methods(["GET", "POST"])
def signin(request):
    if request.user.is_authenticated:
        return redirect("apps")
    if request.method == "POST" and limit("login", client_ip(request), 15):
        return busy()
    form = SignInForm(request, data=request.POST if request.method == "POST" else None)
    if request.method == "POST" and form.is_valid():
        login(request, form.get_user())
        target = request.GET.get("next", "")
        if target.startswith("/") and url_has_allowed_host_and_scheme(target, allowed_hosts=set()):
            return redirect(target)
        return redirect("apps")
    return render(request, "auth.html", {"form": form})


@require_POST
def signout(request):
    logout(request)
    return redirect("home")


@login_required
@require_http_methods(["GET", "POST"])
def account(request):
    if request.method == "POST" and limit("password", request.user.pk, 12):
        return busy()
    form = PasswordChangeForm(request.user, request.POST if request.method == "POST" else None)
    if not form.is_bound:
        form.fields["old_password"].widget.attrs.pop("autofocus", None)
    if request.method == "POST" and form.is_valid():
        update_session_auth_hash(request, form.save())
        messages.success(request, "Password updated.")
        return redirect("account")
    return render(request, "account.html", {
        "form": form, "projects": request.user.projects.order_by("name"),
    })


@login_required
@require_POST
def delete_account(request):
    if limit("password", request.user.pk, 12):
        return busy()
    if not request.user.check_password(request.POST.get("password", "")):
        messages.error(request, "Check your current password and try again.")
        return redirect("account")
    user = request.user
    logout(request)
    user.delete()
    return redirect("home")


def owned(request, pk):
    return get_object_or_404(Project, pk=pk, owner=request.user)


@login_required
@require_GET
def apps(request):
    valid = Q(events__received__gt=cutoff())
    projects = request.user.projects.annotate(
        last=Max("events__received", filter=valid),
        count=Count("events__recording", filter=valid, distinct=True)
    ).order_by("-last", "-created")
    return render(request, "apps.html", {"projects": projects})


@login_required
@require_http_methods(["GET", "POST"])
def new_project(request):
    error = ""
    if request.method == "POST":
        name = request.POST.get("name", "").strip()
        with transaction.atomic():
            if not name or len(name) > 80 or not name.isprintable():
                error = "Choose an app name between 1 and 80 characters."
            elif request.user.projects.count() >= settings.MAX_APPS:
                error = f"You can register up to {settings.MAX_APPS} apps."
            elif request.user.projects.filter(name__iexact=name).exists():
                error = "You already have an app with that name."
            else:
                project = request.user.projects.create(name=name)
                return redirect("setup", pk=project.pk)
    return render(request, "new.html", {"error": error})


@login_required
@require_GET
def setup(request, pk):
    project = owned(request, pk)
    return render(request, "setup.html", {"project": project,
                                         "connected": project.retained().exists()})


@login_required
@require_GET
def xcode_setup(request, pk):
    return configuration_download(owned(request, pk).key)


@login_required
@require_GET
def status(request, pk):
    return JsonResponse({"connected": owned(request, pk).retained().exists()})


@login_required
@require_POST
def rotate(request, pk):
    project = owned(request, pk)
    project.key = app_key()
    project.save(update_fields=["key"])
    messages.success(request, f"Token rotated for {project.name}. Update your app with the new token.")
    if request.POST.get("from_profile") == "1":
        return redirect("account")
    return redirect("setup", pk=pk)


@login_required
@require_POST
def delete_project(request, pk):
    project = owned(request, pk)
    if request.POST.get("confirm") != project.name:
        messages.error(request, "Type the exact app name to confirm deletion.")
        return redirect("setup", pk=pk)
    project.delete()
    messages.success(request, "App and recordings deleted.")
    return redirect("apps")


@login_required
@require_GET
def dashboard(request, pk):
    project = owned(request, pk)
    events = project.retained()
    periods = sorted({min(n, settings.RETENTION_DAYS) for n in (1, 7, settings.RETENTION_DAYS)})
    days = next((n for n in periods if str(n) == request.GET.get("days")), periods[-1])
    builds = list(events.order_by("build").values_list("build", flat=True).distinct()[:200])
    build = request.GET.get("build", "")
    if build not in builds:
        build = ""
    if build:
        events = events.filter(build=build)
    start = timezone.now().replace(hour=0, minute=0, second=0, microsecond=0)
    selected = events.filter(received__gte=start - timedelta(days=days-1))
    if days == settings.RETENTION_DAYS:
        # Include the partial date at the leading edge of a rolling retention window.
        selected = events
    page = Paginator(analytics.recordings(selected), 25).get_page(request.GET.get("page"))
    rows = analytics.decorate(list(page.object_list))
    return render(request, "dashboard.html", dict(project=project, rows=rows, page=page, days=days,
        periods=periods, builds=builds, build=build, connected=bool(builds),
        **analytics.summary(selected, days + int(days == settings.RETENTION_DAYS))))


def previous_layout(events, first):
    if first["kind"] in {"sectionEntered", "sectionLeft", "layout"}:
        return None
    sequence = first["sequence"]
    elapsed = first["elapsedMS"]
    section = first["section"]
    viewport = tuple(map(ceil, first["viewport"])) if "viewport" in first else None
    # Scan only the metadata needed to establish continuity. Fetch a single full snapshot.
    history = events.filter(sequence__gte=max(1, sequence - MAX_LAYOUT_LOOKBACK), sequence__lt=sequence)
    newest_first = history.order_by("-sequence").values_list(
        "sequence", "elapsed", "section", "kind", "detail__viewport"
    )
    for prior, time, prior_section, kind, size in newest_first.iterator(chunk_size=128):
        if (prior != sequence - 1 or time > elapsed or prior_section != section
                or kind in {"sectionEntered", "sectionLeft"}):
            break
        if size is not None:
            size = tuple(map(ceil, size))
            if viewport is not None and size != viewport:
                break
            viewport = size
        if kind == "layout":
            snapshot = events.filter(sequence=prior).first()
            return snapshot.wire() if snapshot else None
        sequence, elapsed = prior, time
    return None


@login_required
@require_GET
def recording(request, pk, recording):
    project = owned(request, pk)
    events = project.retained().filter(recording=recording).order_by("sequence")
    sizes = events.aggregate(largest=Max(Length("detail")),
                             layout=Max(Length("detail"), filter=Q(kind="layout")))
    largest = sizes["largest"] or 1
    # A later page can embed one snapshot in addition to its own events.
    reserve = sizes["layout"] + 512 if sizes["layout"] else 0
    overhead = 512 if reserve else 256
    limit_per_page = min(PAGE, max(1, (REPLAY_PAGE_BYTES - reserve) // (largest + overhead)))
    page = Paginator(events, limit_per_page).get_page(request.GET.get("page"))
    rows = [r.wire() for r in page.object_list]
    if not rows:
        raise Http404
    previous = (events.values_list("sequence", flat=True)[page.start_index() - 2]
                if page.has_previous() else 0)
    layout = None
    if reserve and previous and previous == rows[0]["sequence"] - 1:
        layout = previous_layout(events, rows[0])
    frame = None
    if page.has_previous():
        latest = events.filter(kind="frame", sequence__lt=rows[0]["sequence"]).order_by("-sequence").first()
        frame = latest.wire() if latest else None
    # The player substitutes each event's hash for the placeholder.
    frames_url = reverse("frame_image", args=[pk, "0" * 64]).replace("0" * 64, "{frame}")
    return render(request, "recording.html", dict(project=project, recording=recording, events=rows,
                  previous=previous, previous_layout=layout, previous_frame=frame, frames_url=frames_url,
                  page=page, build=rows[0]["build"], size=len(rows)))


@login_required
@require_POST
def delete_recording(request, pk, recording):
    project = owned(request, pk)
    with transaction.atomic():
        shas = set(project.events.filter(recording=recording, kind="frame")
                   .values_list("detail__frame", flat=True))
        deleted, _ = project.events.filter(recording=recording).delete()
        if deleted:
            project.removals.get_or_create(recording=recording)
            drop_unreferenced_frames(project, shas)
    messages.success(request, "Recording deleted.")
    return redirect("dashboard", pk=pk)


@login_required
@require_POST
def delete_recordings(request, pk):
    project = owned(request, pk)
    if request.POST.get("confirm") != project.name:
        messages.error(request, "Type the exact app name to confirm deletion.")
        return redirect("dashboard", pk=pk)
    with transaction.atomic():
        ids = set(project.events.values_list("recording", flat=True).distinct())
        RemovedRecording.objects.bulk_create(
            [RemovedRecording(project=project, recording=rid) for rid in ids], ignore_conflicts=True)
        while batch := list(project.events.values_list("pk", flat=True)[:1000]):
            Event.objects.filter(pk__in=batch).delete()
        project.frames.all().delete()
    messages.success(request, f"{len(ids)} recording{'s' if len(ids) != 1 else ''} deleted.")
    return redirect("dashboard", pk=pk)


@login_required
@require_GET
def frame_image(request, pk, sha):
    project = owned(request, pk)
    if not FRAME_HASH.fullmatch(sha):
        raise Http404
    data = project.frames.filter(sha256=sha).values_list("data", flat=True).first()
    if data is None:
        raise Http404
    return HttpResponse(bytes(data), content_type="image/jpeg",
                        headers={"Cache-Control": "private, max-age=86400, immutable"})


@login_required
@require_GET
def export(request, pk):
    events = owned(request, pk).retained()
    if rid := request.GET.get("recording"):
        if not re.fullmatch(r"[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", rid):
            raise Http404
        events = events.filter(recording=rid)
    stream = (json.dumps(e.wire(), separators=(",", ":")) + "\n"
              for e in events.order_by("recording", "sequence").iterator(chunk_size=250))
    response = StreamingHttpResponse(stream, content_type="application/x-ndjson")
    response["Content-Disposition"] = 'attachment; filename="mac-interactions.ndjson"'
    return response


@require_GET
def demo_dashboard(request):
    rows, stats = demo.dashboard()
    page = Paginator(rows, 25).get_page(request.GET.get("page"))
    return render(request, "dashboard.html", dict(project={"name": APP_NAME}, demo=True, connected=True,
                  days=14, page=page, rows=page.object_list, **stats))


@require_GET
def demo_recording(request, recording):
    for index, rid, _ in demo.directory():
        if recording == rid:
            events = demo.trace(index)
            return render(request, "recording.html", dict(project={"name": APP_NAME}, demo=True,
                          recording=rid, events=events, build=events[0]["build"], size=len(events),
                          frames_url=DEMO_FRAMES_URL))
    raise Http404


@require_GET
def demo_frame(request, name):
    if not DEMO_FRAME.fullmatch(name):
        raise Http404
    try:
        data = (Path(__file__).parent / "demo_frames" / f"{name}.jpg").read_bytes()
    except OSError:
        raise Http404 from None
    return HttpResponse(data, content_type="image/jpeg", headers={"Cache-Control": "public, max-age=86400"})
