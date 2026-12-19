"""One-origin service. The persistent directory contains both the signing key and the database."""
import os
import secrets
from pathlib import Path
from urllib.parse import urlsplit

BASE = Path(__file__).resolve().parent.parent
DATA = Path(os.getenv("MIK_DATA", BASE / "data"))
DATA.mkdir(mode=0o700, parents=True, exist_ok=True)
SITE_URL = os.getenv("MIK_URL", "http://localhost:8118").rstrip("/")
origin = urlsplit(SITE_URL)
if (not origin.hostname or origin.username or origin.password or origin.path or origin.query
        or origin.fragment or origin.scheme not in ("http", "https")):
    raise ValueError("MIK_URL must be an origin without a path.")
SECURE = origin.scheme == "https"
if not SECURE and origin.hostname not in ("localhost", "127.0.0.1"):
    raise ValueError("Use HTTPS outside the local Mac.")
ALLOWED_HOSTS = [origin.hostname] if SECURE else ["localhost", "127.0.0.1", "[::1]"]
if SECURE:
    # Only use behind a proxy which replaces the incoming header.
    SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
    SECURE_SSL_REDIRECT = True
    SECURE_HSTS_SECONDS = 2592000
    # Only domain owners who control all nested sites can opt in to these.
    SECURE_HSTS_INCLUDE_SUBDOMAINS = os.getenv("MIK_HSTS_SUBDOMAINS") == "1"
    SECURE_HSTS_PRELOAD = SECURE_HSTS_INCLUDE_SUBDOMAINS and os.getenv("MIK_HSTS_PRELOAD") == "1"
    if SECURE_HSTS_PRELOAD:
        SECURE_HSTS_SECONDS = 31536000

key = DATA / "signing.key"
if not key.exists():
    try:
        with os.fdopen(os.open(key, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as out:
            out.write(secrets.token_urlsafe(64))
    except FileExistsError:
        pass
SECRET_KEY = key.read_text().strip()
if len(SECRET_KEY) < 64:
    raise RuntimeError("Missing or truncated signing key")
DEBUG = False
ROOT_URLCONF = "kit.urls"
WSGI_APPLICATION = "kit.wsgi.application"
INSTALLED_APPS = [
    "django.contrib.auth", "django.contrib.contenttypes", "django.contrib.sessions",
    "django.contrib.messages", "django.contrib.staticfiles", "kit",
]
MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "whitenoise.middleware.WhiteNoiseMiddleware",
    "kit.middleware.BrowserHeaders",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]
TEMPLATES = [{
    "BACKEND": "django.template.backends.django.DjangoTemplates",
    "DIRS": [BASE / "templates"],
    "APP_DIRS": True,
    "OPTIONS": {"context_processors": [
        "django.template.context_processors.request", "django.contrib.auth.context_processors.auth",
        "django.contrib.messages.context_processors.messages", "kit.middleware.site_context",
    ]},
}]
DATABASES = {"default": {
    "ENGINE": "django.db.backends.sqlite3",
    "NAME": DATA / "service.sqlite3",
    "OPTIONS": {"transaction_mode": "IMMEDIATE", "timeout": 8,
                "init_command": "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"},
}}
DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"
USE_TZ = True
TIME_ZONE = "UTC"
LANGUAGE_CODE = "en-us"
STATIC_URL = "/static/"
STATIC_ROOT = BASE / "assets"
STATICFILES_DIRS = [BASE / "static"]
STORAGES = {"default": {"BACKEND": "django.core.files.storage.FileSystemStorage"},
            "staticfiles": {"BACKEND": "whitenoise.storage.CompressedStaticFilesStorage"}}
WHITENOISE_MAX_AGE = 300
SESSION_COOKIE_SECURE = CSRF_COOKIE_SECURE = SECURE
SESSION_COOKIE_HTTPONLY = CSRF_COOKIE_HTTPONLY = True
SESSION_COOKIE_NAME = "__Host-mik" if SECURE else "mik_session"
CSRF_COOKIE_NAME = "__Host-mik_csrf" if SECURE else "mik_csrf"
SESSION_COOKIE_AGE = 14 * 86400
LOGIN_URL = "/login/"
AUTH_PASSWORD_VALIDATORS = [
    {"NAME": "django.contrib.auth.password_validation." + name}
    for name in ("UserAttributeSimilarityValidator", "MinimumLengthValidator",
                 "CommonPasswordValidator", "NumericPasswordValidator")
]
DATA_UPLOAD_MAX_MEMORY_SIZE = 131072
DATA_UPLOAD_MAX_NUMBER_FIELDS = 24
DATA_UPLOAD_MAX_NUMBER_FILES = 0
RETENTION_DAYS = int(os.getenv("MIK_RETENTION_DAYS", "14"))
MAX_EVENTS = int(os.getenv("MIK_MAX_EVENTS", "500000"))
MAX_APPS = int(os.getenv("MIK_MAX_APPS", "10"))
MAX_FRAME_MB = int(os.getenv("MIK_MAX_FRAME_MB", "512"))
MIN_FREE_MB = int(os.getenv("MIK_MIN_FREE_MB", "256"))
MAX_DB_MB = int(os.getenv("MIK_MAX_DB_MB", "4096"))
if min(MIN_FREE_MB, MAX_DB_MB, RETENTION_DAYS, MAX_EVENTS, MAX_APPS, MAX_FRAME_MB) <= 0 or RETENTION_DAYS > 3650:
    raise ValueError("Use positive service limits and at most 3650 days of retention.")
SIGNUP_OPEN = os.getenv("MIK_SIGNUP", "open") == "open"
