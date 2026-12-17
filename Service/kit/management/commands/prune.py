from django.core.management.base import BaseCommand
from django.contrib.sessions.models import Session
from django.utils import timezone
from kit.models import Event, cutoff


class Command(BaseCommand):
    help = "Purge expired events and web sessions in bounded transactions."

    def handle(self, **options):
        before = cutoff()
        count = 0
        while True:
            ids = list(Event.objects.filter(received__lte=before).values_list("pk", flat=True)[:1000])
            if not ids:
                break
            count += Event.objects.filter(pk__in=ids).delete()[0]
        Session.objects.filter(expire_date__lte=timezone.now()).delete()
        self.stdout.write(f"Pruned {count} expired events")
