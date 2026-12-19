from datetime import timedelta
from django.core.management.base import BaseCommand
from django.contrib.sessions.models import Session
from django.utils import timezone
from kit.models import Event, Project, cutoff, drop_unreferenced_frames

# Image bytes may arrive before the event naming them, so give new frames time to be claimed.
FRAME_GRACE = timedelta(hours=1)


class Command(BaseCommand):
    help = "Purge expired events, unreferenced frames and web sessions in bounded transactions."

    def handle(self, **options):
        before = cutoff()
        count = 0
        while True:
            ids = list(Event.objects.filter(received__lte=before).values_list("pk", flat=True)[:1000])
            if not ids:
                break
            count += Event.objects.filter(pk__in=ids).delete()[0]
        frames = 0
        old = timezone.now() - FRAME_GRACE
        for project in Project.objects.filter(frames__received__lte=old).distinct().iterator():
            last = 0
            while True:
                rows = list(project.frames.filter(received__lte=old, pk__gt=last).order_by("pk")
                            .values_list("pk", "sha256")[:200])
                if not rows:
                    break
                last = rows[-1][0]
                frames += drop_unreferenced_frames(project, [sha for _, sha in rows])
        Session.objects.filter(expire_date__lte=timezone.now()).delete()
        self.stdout.write(f"Pruned {count} expired events and {frames} unreferenced frames")
