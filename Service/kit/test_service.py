import json
import plistlib
from zipfile import ZipFile
from datetime import timedelta
from io import BytesIO, StringIO
from uuid import uuid4
from unittest.mock import patch

from django.contrib.auth import get_user_model
from django.core.cache import cache
from django.core.management import call_command
from django.db import connection
from django.test import Client, TestCase, override_settings
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from .models import Event, Project
from .validation import MAX_BYTES


PASSWORD = "yI3V%Cp86Gx1sR"


def interaction(recording, **fields):
    return {
        "schema": 1,
        "app": "com.example.Reader",
        "build": "8.2",
        "recording": str(recording),
        "sequence": 1,
        "elapsedMS": 250,
        "section": "library",
        "kind": "outcome",
        "control": "open",
        **fields,
    }


@override_settings(
    SIGNUP_OPEN=True,
    RETENTION_DAYS=14,
    SECURE_SSL_REDIRECT=False,
    PASSWORD_HASHERS=["django.contrib.auth.hashers.MD5PasswordHasher"],
)
class ServiceTests(TestCase):
    @classmethod
    def setUpTestData(cls):
        users = get_user_model()
        cls.owner = users.objects.create_user(username="owner")
        cls.other_owner = users.objects.create_user(username="other-owner")
        cls.project = Project.objects.create(owner=cls.owner, name="Private Reader")
        cls.other_project = Project.objects.create(owner=cls.other_owner, name="Other Reader")

    def setUp(self):
        cache.clear()
        self.addCleanup(cache.clear)
        self.app = f"/apps/{self.project.pk}/"
        self.anonymous = Client(enforce_csrf_checks=True)
        self.recording = uuid4()

    def ingest(self, key, *, events=None, body=None, content_type="application/json", **headers):
        if body is None:
            body = json.dumps({"events": events}).encode()
        if key is not None:
            headers["HTTP_AUTHORIZATION"] = f"Bearer {key}"
        return self.anonymous.post("/v1/batch", body, content_type=content_type, **headers)

    def exported(self):
        response = self.client.get(self.app + "export/")
        self.assertEqual(response.status_code, 200)
        body = b"".join(response.streaming_content) if response.streaming else response.content
        return [json.loads(line) for line in body.splitlines()]

    def test_email_signup_and_legacy_login(self):
        signup = {"username": "not-an-email", "password1": PASSWORD, "password2": PASSWORD}
        self.assertEqual(self.client.post("/signup/", signup).status_code, 200)
        signup["username"] = " Kit+Test@Example.org "
        self.assertRedirects(self.client.post("/signup/", signup), "/apps/new/")
        user = get_user_model().objects.get(username="kit+test@example.org")
        self.assertEqual(user.email, user.username)
        self.client.logout()
        self.assertEqual(self.client.post("/signup/", signup).status_code, 200)
        self.assertRedirects(self.client.post("/login/", {
            "username": "KIT+test@Example.org", "password": PASSWORD}), "/apps/")
        self.client.logout()
        self.owner.set_password(PASSWORD)
        self.owner.save()
        self.assertRedirects(self.client.post("/login/", {
            "username": self.owner.username, "password": PASSWORD}), "/apps/")

    def test_owner_profile_exposes_only_own_app_tokens_and_can_rotate_one(self):
        self.assertRedirects(self.client.get("/account/"), "/login/?next=/account/",
                             fetch_redirect_response=False)
        second = self.owner.projects.create(name="My second app")
        self.client.force_login(self.owner)
        page = self.client.get("/account/")
        self.assertContains(page, 'href="/apps/new/"')
        self.assertContains(page, "MACINTERACTIONKIT_TOKEN=" + second.key)
        self.assertContains(page, self.project.key)
        self.assertNotContains(page, self.other_project.key)
        self.assertNotContains(page, self.other_project.name)
        self.assertIn("no-store", page["Cache-Control"])
        self.assertRedirects(self.client.post(self.app + "rotate/", {"from_profile": "1"}), "/account/")
        updated = self.client.get("/account/")
        self.assertNotContains(updated, self.project.key)
        self.assertContains(updated, second.key)
        self.project.refresh_from_db()
        self.assertContains(updated, self.project.key)

    def test_password_change_validates_old_password_and_invalidates_other_sessions(self):
        self.owner.set_password(PASSWORD)
        self.owner.save()
        self.client.force_login(self.owner)
        other = Client()
        other.force_login(self.owner)
        new = "an-independent-long-password-967!"
        fields = {"old_password": "wrong", "new_password1": new, "new_password2": new}
        self.assertEqual(self.client.post("/account/", fields).status_code, 200)
        self.assertEqual(other.get("/apps/").status_code, 200)
        fields["old_password"] = PASSWORD
        self.assertRedirects(self.client.post("/account/", fields), "/account/")
        self.assertRedirects(other.get("/apps/"), "/login/?next=/apps/", fetch_redirect_response=False)
        self.owner.refresh_from_db()
        self.assertTrue(self.owner.check_password(new))

    def test_xcode_package_is_private_and_contains_only_app_configuration(self):
        url = self.app + "xcode.zip"
        self.assertEqual(self.client.get(url).status_code, 302)
        self.client.force_login(self.other_owner)
        self.assertEqual(self.client.get(url).status_code, 404)
        self.client.force_login(self.owner)
        response = self.client.get(url)
        self.assertEqual(response["Content-Type"], "application/zip")
        self.assertIn("no-store", response["Cache-Control"])
        with ZipFile(BytesIO(response.content)) as archive:
            self.assertEqual(set(archive.namelist()), {".env", "MacInteractionKit.xcconfig",
                                                      "MacInteractionKit.plist", "README.txt"})
            self.assertEqual(archive.read(".env").decode().strip(), "MACINTERACTIONKIT_TOKEN=" + self.project.key)
            self.assertEqual(archive.read("MacInteractionKit.xcconfig").strip(), b'#include ".env"')
            self.assertEqual(plistlib.loads(archive.read("MacInteractionKit.plist")),
                             {"MACINTERACTIONKIT_TOKEN": "$(MACINTERACTIONKIT_TOKEN)"})

    def test_login_returns_to_dashboard_links_on_this_site_only(self):
        self.owner.set_password(PASSWORD)
        self.owner.save()
        for target in (self.app, "/account/", "//other.example/", "https://other.example/"):
            self.client.logout()
            result = self.client.post("/login/?next=" + target,
                                      {"username": self.owner.username, "password": PASSWORD})
            self.assertRedirects(result, target if target in (self.app, "/account/") else "/apps/")

    @override_settings(SITE_URL="http://localhost:8118")
    def test_setup_has_both_token_instructions_and_direct_sdk(self):
        self.client.force_login(self.owner)
        page = self.client.get(self.app + "setup/")
        self.assertContains(page, "MACINTERACTIONKIT_TOKEN=" + self.project.key)
        self.assertContains(page, ".macInteractionKit(")
        self.assertContains(page, "1.4.0")
        self.assertContains(page, 'server: URL(string: "http://localhost:8118")!')

    def test_signup_login_logout_and_project_creation(self):
        self.assertRedirects(self.client.get("/apps/"), "/login/?next=/apps/",
                             fetch_redirect_response=False)
        account = {"username": "reader@example.test", "password1": PASSWORD, "password2": PASSWORD}
        self.assertIn(self.client.post("/signup/", account).status_code, (302, 303))
        apps = self.client.get("/apps/")
        self.assertEqual(apps.status_code, 200)
        self.assertNotContains(apps, self.project.name)
        self.assertIn(self.client.post("/apps/new/", {"name": "My Reader"}).status_code, (302, 303))
        project = Project.objects.get(name="My Reader")
        self.assertEqual(project.owner.username, account["username"])
        self.assertContains(self.client.get("/apps/"), project.name)
        self.assertContains(self.client.get(f"/apps/{project.pk}/setup/"), project.key)
        self.assertIn(self.client.post("/logout/").status_code, (302, 303))
        self.assertRedirects(self.client.get("/apps/"), "/login/?next=/apps/",
                             fetch_redirect_response=False)
        login = {"username": account["username"], "password": PASSWORD}
        self.assertIn(self.client.post("/login/", login).status_code, (302, 303))
        self.assertContains(self.client.get("/apps/"), project.name)

    def test_owner_isolation_for_reads_and_mutations(self):
        event = interaction(self.recording)
        self.assertEqual(self.ingest(self.project.key, events=[event]).status_code, 204)
        session = self.app + f"sessions/{self.recording}/"
        self.client.force_login(self.other_owner)
        self.assertContains(self.client.get("/apps/"), self.other_project.name)
        self.assertNotContains(self.client.get("/apps/"), self.project.name)
        for path in (self.app, self.app + "setup/", session, self.app + "export/"):
            with self.subTest(path=path):
                self.assertEqual(self.client.get(path).status_code, 404)
        for action, form in (("rotate/", {}), ("delete/", {"confirm": self.project.name})):
            with self.subTest(action=action):
                self.assertEqual(self.client.post(self.app + action, form).status_code, 404)
        self.assertEqual(Project.objects.get(pk=self.project.pk).key, self.project.key)
        self.assertEqual(Event.objects.filter(project=self.project).count(), 1)
        self.client.force_login(self.owner)
        self.assertEqual(self.client.get(session).status_code, 200)
        self.assertEqual(self.exported(), [event])

    def test_duplicate_retry_is_idempotent_and_recordings_are_scoped_by_project(self):
        event = interaction(self.recording)
        for key in (self.project.key, self.project.key, self.other_project.key):
            self.assertEqual(self.ingest(key, events=[event]).status_code, 204)
        self.assertCountEqual(Event.objects.values_list("project_id", "recording", "sequence"), [
            (self.project.pk, self.recording, 1),
            (self.other_project.pk, self.recording, 1),
        ])

    def test_ingest_rejects_bad_requests_without_persisting_events(self):
        event = interaction(self.recording)
        cases = (
            (401, None, {}),
            (401, "mik_unknown", {}),
            (403, self.project.key, {"HTTP_ORIGIN": "https://example.com"}),
            (415, self.project.key, {"content_type": "text/plain"}),
            (413, self.project.key, {"body": b" " * (MAX_BYTES + 1)}),
            (400, self.project.key, {"events": [event, {**event, "sequence": 0}]}),
        )
        for status, key, options in cases:
            with self.subTest(status=status, options=tuple(options)):
                payload = {"events": [event], **options}
                self.assertEqual(self.ingest(key, **payload).status_code, status)
                self.assertFalse(Event.objects.exists())

    def test_rotate_revokes_old_key_and_delete_requires_exact_confirmation(self):
        self.client.force_login(self.owner)
        old_key = self.project.key
        self.assertEqual(self.ingest(old_key, events=[interaction(self.recording)]).status_code, 204)
        self.assertIn(self.client.post(self.app + "rotate/").status_code, (302, 303))
        self.project.refresh_from_db()
        self.assertNotEqual(self.project.key, old_key)
        next_event = interaction(self.recording, sequence=2)
        self.assertEqual(self.ingest(old_key, events=[next_event]).status_code, 401)
        self.assertEqual(self.ingest(self.project.key, events=[next_event]).status_code, 204)
        self.client.post(self.app + "delete/", {"confirm": self.project.name.lower()})
        self.assertTrue(Project.objects.filter(pk=self.project.pk).exists())
        self.assertEqual(Event.objects.filter(project=self.project).count(), 2)
        self.assertIn(self.client.post(self.app + "delete/", {"confirm": self.project.name}).status_code,
                      (302, 303))
        self.assertFalse(Project.objects.filter(pk=self.project.pk).exists())
        self.assertFalse(Event.objects.filter(project=self.project).exists())
        self.assertEqual(self.ingest(self.project.key, events=[next_event]).status_code, 401)

    def test_expired_events_are_hidden_before_prune(self):
        expired = interaction(uuid4())
        retained = interaction(self.recording)
        self.assertEqual(self.ingest(self.project.key, events=[expired, retained]).status_code, 204)
        expired_rows = Event.objects.filter(project=self.project, recording=expired["recording"])
        self.assertEqual(expired_rows.update(received=timezone.now() - timedelta(days=15)), 1)
        self.client.force_login(self.owner)
        self.assertEqual(self.client.get(self.app + f"sessions/{expired['recording']}/").status_code, 404)
        self.assertEqual(self.exported(), [retained])
        self.assertTrue(expired_rows.exists())
        call_command("prune", stdout=StringIO())
        self.assertFalse(expired_rows.exists())
        self.assertEqual(self.exported(), [retained])

    def test_public_docs_and_demo(self):
        for path in ("/docs/", "/demo/"):
            with self.subTest(path=path):
                self.assertEqual(self.anonymous.get(path).status_code, 200)

    def test_checkpoints_measure_one_visit_without_counting_it_twice(self):
        self.client.force_login(self.owner)
        base = interaction(self.recording)
        del base["control"]
        rows = [
            {**base, "kind": "sectionEntered", "controls": []},
            {**base, "kind": "sectionTime", "sequence": 2, "elapsedMS": 30000,
             "keyWindowMS": 30000, "activeMS": 22000},
            {**base, "kind": "sectionLeft", "sequence": 3, "elapsedMS": 35000,
             "keyWindowMS": 5000, "activeMS": 2000},
        ]
        self.assertEqual(self.ingest(self.project.key, events=rows).status_code, 204)
        dashboard = self.client.get(self.app)
        self.assertEqual(dashboard.context["active"], "24s")
        self.assertEqual(dashboard.context["focused"], "35s")
        self.assertEqual(dashboard.context["sections"][0]["visits"], 1)
        self.assertContains(dashboard, "Active 24,000 ms · Focused 35,000 ms")
        self.assertEqual(self.exported(), rows)

    def test_dashboard_shows_subsecond_section_timing_alongside_clicks_and_replay(self):
        self.client.force_login(self.owner)
        base = interaction(self.recording)
        del base["control"]
        rows = [
            {**base, "kind": "sectionEntered", "elapsedMS": 0, "controls": ["open"]},
            interaction(self.recording, kind="pointerDown", sequence=2, elapsedMS=400,
                        point=[12, 18], viewport=[800, 600], button=0),
            {**base, "kind": "sectionTime", "sequence": 3, "elapsedMS": 900,
             "keyWindowMS": 513, "activeMS": 312},
            {**base, "kind": "sectionLeft", "sequence": 4, "elapsedMS": 2200,
             "keyWindowMS": 237, "activeMS": 108},
            {**base, "kind": "sectionEntered", "sequence": 5, "elapsedMS": 2200,
             "section": "editor", "controls": []},
        ]
        self.assertEqual(self.ingest(self.project.key, events=rows).status_code, 204)
        dashboard = self.client.get(self.app)
        self.assertEqual(dashboard.context["active"], "420 ms")
        self.assertEqual(dashboard.context["focused"], "750 ms")
        sections = dashboard.context["sections"]
        self.assertEqual([(section["section"], section["value"]) for section in sections],
                         [("library", "420 ms"), ("editor", "0s")])
        self.assertContains(dashboard, "Active 420 ms · Focused 750 ms")
        self.assertContains(dashboard, "Active 0 ms · Focused 0 ms")
        self.assertContains(dashboard, "1 visit · 1 click")
        self.assertContains(dashboard, "1 visit · 0 clicks")
        replay_url = self.app + f"sessions/{self.recording}/"
        self.assertContains(dashboard, f'href="{replay_url}"')
        self.assertEqual(self.client.get(replay_url).context["events"], rows)

    @override_settings(MAX_EVENTS=1)
    def test_quota_allows_retry_and_reopens_after_deletion(self):
        self.client.force_login(self.owner)
        first = interaction(self.recording)
        second = interaction(uuid4())
        for event, code in ((first, 204), (first, 204), (second, 429)):
            self.assertEqual(self.ingest(self.project.key, events=[event]).status_code, code)
        self.client.post(self.app + f"sessions/{self.recording}/delete/")
        self.assertEqual(self.ingest(self.project.key, events=[second]).status_code, 204)

    @override_settings(SIGNUP_OPEN=False)
    def test_closed_signup_and_csrf_protection(self):
        self.assertEqual(self.client.get("/signup/").status_code, 403)
        self.assertEqual(self.client.post("/signup/", {}).status_code, 403)
        self.anonymous.force_login(self.owner)
        self.assertEqual(self.anonymous.post(self.app + "rotate/").status_code, 403)

    @override_settings(MIN_FREE_MB=0, MAX_DB_MB=4096)
    def test_ingestion_readiness_is_public_uncached_and_read_only(self):
        with CaptureQueriesContext(connection) as queries:
            response = self.anonymous.get("/ready/")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"ok": True})
        self.assertIn("no-store", response["Cache-Control"])
        self.assertFalse(response.cookies)
        self.assertTrue(all(query["sql"].startswith("SELECT ") for query in queries))

    @override_settings(MIN_FREE_MB=0, MAX_DB_MB=4096)
    def test_ingestion_readiness_tracks_storage_and_recovers(self):
        event = interaction(self.recording)
        for limits in ({"MIN_FREE_MB": 10**15}, {"MAX_DB_MB": 0}):
            with self.subTest(limits=limits):
                with self.settings(**limits):
                    response = self.anonymous.get("/ready/")
                    self.assertEqual(response.status_code, 503)
                    self.assertEqual(response.json(), {"ok": False})
                    self.assertIn("no-store", response["Cache-Control"])
                    health = self.anonymous.get("/health/")
                    self.assertEqual(health.status_code, 200)
                    self.assertEqual(health.json(), {"ok": True})
                    upload = self.ingest(self.project.key, events=[event])
                    self.assertEqual(upload.status_code, 503)
                    self.assertEqual(upload["Retry-After"], "60")
                    self.assertFalse(Event.objects.exists())
                recovered = self.anonymous.get("/ready/")
                self.assertEqual(recovered.status_code, 200)
                self.assertEqual(recovered.json(), {"ok": True})
        self.assertEqual(self.ingest(self.project.key, events=[event]).status_code, 204)

    def test_ingestion_readiness_rejects_post(self):
        response = self.client.post("/ready/")
        self.assertEqual(response.status_code, 405)
        self.assertEqual(response["Allow"], "GET")

    def test_delete_account_requires_password_and_preserves_other_projects(self):
        self.owner.set_password(PASSWORD)
        self.owner.save()
        self.client.force_login(self.owner)
        self.ingest(self.project.key, events=[interaction(self.recording)])
        self.client.post("/account/delete/", {"password": "wrong"})
        self.assertTrue(Event.objects.exists())
        self.client.post("/account/delete/", {"password": PASSWORD})
        self.assertFalse(Event.objects.exists())
        self.assertTrue(Project.objects.filter(pk=self.other_project.pk).exists())
        self.assertFalse(Project.objects.filter(pk=self.project.pk).exists())

    def test_deleted_session_stays_deleted_on_late_and_mixed_batches(self):
        self.client.force_login(self.owner)
        first = interaction(self.recording)
        other = interaction(uuid4())
        self.assertEqual(self.ingest(self.project.key, events=[first]).status_code, 204)
        self.client.post(self.app + f"sessions/{self.recording}/delete/")
        self.assertEqual(self.ingest(self.project.key, events=[first]).status_code, 204)
        self.assertEqual(self.ingest(self.project.key, events=[other, {**first, "sequence": 2}]).status_code, 204)
        self.assertEqual(self.exported(), [other])
        self.assertEqual(self.ingest(self.other_project.key, events=[first]).status_code, 204)
        self.assertEqual(self.other_project.events.count(), 1)

    @patch("kit.views.PAGE", 2)
    def test_page_boundary_preserves_absolute_clock_and_previous_sequence(self):
        self.client.force_login(self.owner)
        rows = [interaction(self.recording, sequence=i, elapsedMS=i * 100000) for i in (1, 2, 4, 5)]
        self.assertEqual(self.ingest(self.project.key, events=rows).status_code, 204)
        page = self.client.get(self.app + f"sessions/{self.recording}/?page=2")
        self.assertContains(page, 'data-previous="2"')
        self.assertEqual(page.context["events"], rows[2:])
