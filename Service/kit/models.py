import secrets
import uuid
from datetime import timedelta

from django.conf import settings
from django.db import models
from django.utils import timezone


def app_key():
    # A publishable write-only routing token. Never grants access to the dashboard.
    return "mik_" + secrets.token_urlsafe(24)


def cutoff():
    return timezone.now() - timedelta(days=settings.RETENTION_DAYS)


class Project(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    owner = models.ForeignKey(settings.AUTH_USER_MODEL, on_delete=models.CASCADE, related_name="projects")
    name = models.CharField(max_length=80)
    key = models.CharField(max_length=36, unique=True, default=app_key)
    created = models.DateTimeField(auto_now_add=True)

    class Meta:
        constraints = [models.UniqueConstraint(fields=("owner", "name"), name="owner_name")]

    def retained(self):
        return self.events.filter(received__gt=cutoff())


class Event(models.Model):
    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="events")
    recording = models.UUIDField()
    sequence = models.PositiveBigIntegerField()
    received = models.DateTimeField(default=timezone.now, db_index=True)
    elapsed = models.PositiveBigIntegerField()
    kind = models.CharField(max_length=24)
    section = models.CharField(max_length=64)
    control = models.CharField(max_length=64, blank=True)
    build = models.CharField(max_length=160)
    active = models.PositiveBigIntegerField(default=0)
    focused = models.PositiveBigIntegerField(default=0)
    detail = models.JSONField()

    class Meta:
        constraints = [
            models.UniqueConstraint(fields=("project", "recording", "sequence"), name="unique_event")
        ]
        indexes = [models.Index(fields=("project", "received"), name="project_date")]

    @classmethod
    def from_wire(cls, project, row):
        detail = row.copy()
        return cls(project=project, recording=detail.pop("recording"), sequence=detail.pop("sequence"),
                   elapsed=detail.pop("elapsedMS"), kind=detail.pop("kind"), section=detail.pop("section"),
                   control=detail.pop("control", ""), build=detail.pop("build"),
                   active=detail.pop("activeMS", 0), focused=detail.pop("keyWindowMS", 0), detail=detail)

    def wire(self):
        body = dict(self.detail, recording=str(self.recording), sequence=self.sequence,
                    elapsedMS=self.elapsed, kind=self.kind, section=self.section, build=self.build)
        if self.control:
            body["control"] = self.control
        if self.kind in ("sectionLeft", "sectionTime"):
            body.update(keyWindowMS=self.focused, activeMS=self.active)
        return body


class Frame(models.Model):
    """A JPEG of the app's own window, shared by every `frame` event naming its hash."""

    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="frames")
    sha256 = models.CharField(max_length=64)
    received = models.DateTimeField(default=timezone.now, db_index=True)
    width = models.PositiveIntegerField()
    height = models.PositiveIntegerField()
    size = models.PositiveIntegerField()
    data = models.BinaryField()

    class Meta:
        constraints = [
            models.UniqueConstraint(fields=("project", "sha256"), name="unique_frame")
        ]


def drop_unreferenced_frames(project, shas):
    """Delete the project's frames among `shas` that no stored `frame` event names."""
    shas = sorted(set(shas))
    count = 0
    for start in range(0, len(shas), 500):
        chunk = shas[start:start + 500]
        used = set(project.events.filter(kind="frame", detail__frame__in=chunk)
                   .values_list("detail__frame", flat=True))
        count += project.frames.filter(sha256__in=set(chunk) - used).delete()[0]
    return count


class RemovedRecording(models.Model):
    """Remember only the scoped opaque ID to suppress delayed retries after deletion."""

    project = models.ForeignKey(Project, on_delete=models.CASCADE, related_name="removals")
    recording = models.UUIDField()

    class Meta:
        constraints = [
            models.UniqueConstraint(fields=("project", "recording"), name="unique_removal")
        ]
