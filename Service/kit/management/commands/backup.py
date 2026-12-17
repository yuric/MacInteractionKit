import os
import sqlite3
import tarfile
import tempfile
from pathlib import Path
from django.conf import settings
from django.core.management.base import BaseCommand


class Command(BaseCommand):
    help = "Write a consistent, private service backup to stdout, including the signing key."

    def handle(self, **options):
        with tempfile.TemporaryDirectory() as folder:
            db = Path(folder) / "service.sqlite3"
            with sqlite3.connect(settings.DATABASES["default"]["NAME"]) as source, sqlite3.connect(db) as target:
                source.backup(target)
            with os.fdopen(os.dup(1), "wb") as output, tarfile.open(mode="w|gz", fileobj=output) as archive:
                archive.add(db, arcname=db.name)
                archive.add(settings.DATA / "signing.key", arcname="signing.key")
