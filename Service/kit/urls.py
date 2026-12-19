from django.urls import path
from django.views.generic import TemplateView
from . import views as v

urlpatterns = [
    path("", v.home, name="home"),
    path("health/", v.health),
    path("ready/", v.ready),
    path("docs/", TemplateView.as_view(template_name="docs.html"), name="docs"),
    path("privacy/", TemplateView.as_view(template_name="privacy.html"), name="privacy"),
    path("demo/", v.demo_dashboard, name="demo"),
    path("demo/<uuid:recording>/", v.demo_recording, name="demo_recording"),
    path("demo/frames/<slug:name>.jpg", v.demo_frame, name="demo_frame"),
    path("signup/", v.signup, name="signup"),
    path("login/", v.signin, name="login"),
    path("logout/", v.signout, name="logout"),
    path("account/", v.account, name="account"),
    path("account/delete/", v.delete_account, name="delete_account"),
    path("apps/", v.apps, name="apps"),
    path("apps/new/", v.new_project, name="new_project"),
    path("apps/<uuid:pk>/", v.dashboard, name="dashboard"),
    path("apps/<uuid:pk>/setup/", v.setup, name="setup"),
    path("apps/<uuid:pk>/xcode.zip", v.xcode_setup, name="xcode_setup"),
    path("apps/<uuid:pk>/rotate/", v.rotate, name="rotate"),
    path("apps/<uuid:pk>/delete/", v.delete_project, name="delete_project"),
    path("apps/<uuid:pk>/export/", v.export, name="export"),
    path("apps/<uuid:pk>/sessions/<uuid:recording>/", v.recording, name="recording"),
    path("apps/<uuid:pk>/sessions/<uuid:recording>/delete/", v.delete_recording, name="delete_recording"),
    path("apps/<uuid:pk>/frames/<slug:sha>.jpg", v.frame_image, name="frame_image"),
    path("apps/<uuid:pk>/recordings/delete/", v.delete_recordings, name="delete_recordings"),
    path("apps/<uuid:pk>/status/", v.status, name="status"),
    path("v1/batch", v.collect, name="collect"),
    path("v1/frames/<str:sha>", v.collect_frame, name="collect_frame"),
]
