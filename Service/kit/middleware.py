from django.conf import settings


def site_context(request):
    return {"site": settings.SITE_URL, "hosted": settings.SITE_URL == "https://macinteractionkit.ageoflever.com",
            "retention": settings.RETENTION_DAYS, "capacity": settings.MAX_EVENTS,
            "registration": settings.SIGNUP_OPEN}


class BrowserHeaders:
    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        response = self.get_response(request)
        response["Content-Security-Policy"] = (
            "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
            "img-src 'self' data:; frame-ancestors 'none'; object-src 'none'; "
            "base-uri 'none'; form-action 'self'; connect-src 'self'"
        )
        response["Permissions-Policy"] = "camera=(), microphone=(), geolocation=()"
        # Only the image routes opt in to caching, as their bytes are immutable per hash.
        if "Cache-Control" not in response:
            response["Cache-Control"] = "private, no-store"
        return response
