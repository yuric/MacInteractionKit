"""Generate an owner download containing a single publishable app token."""
import plistlib
from io import BytesIO
from zipfile import ZipFile

from django.http import HttpResponse


def configuration_download(token):
    data = BytesIO()
    with ZipFile(data, "w") as files:
        files.writestr(".env", f"MACINTERACTIONKIT_TOKEN={token}\n")
        files.writestr("MacInteractionKit.xcconfig", '#include ".env"\n')
        files.writestr("MacInteractionKit.plist", plistlib.dumps({
            "MACINTERACTIONKIT_TOKEN": "$(MACINTERACTIONKIT_TOKEN)",
        }))
        files.writestr("README.txt", """MacInteractionKit for Xcode

1. Keep this folder together in your project, including the hidden .env file.
   Do not add these files to Copy Bundle Resources. The upload token is public.
   Keep passwords and other secrets out of this folder.
2. Add MacInteractionKit.xcconfig to Xcode without target membership. Under
   Project > Info > Configurations, assign it to your app target for each
   configuration. If you already have a config, include this one from it
   instead of replacing it. Use a path relative to your existing config.
3. For an existing Info.plist, merge the single key and string from
   MacInteractionKit.plist into it. For a generated plist, keep Generate
   Info.plist File set to Yes and set Info.plist File to the project-relative
   path of MacInteractionKit.plist.
4. Add the MacInteractionKit package (1.3.0 or later). Use the shorter
   modifier on your app setup page, including server for self-hosting.
   Build, opt in, click, then open the dashboard.

After rotating your token, replace the entry in .env and rebuild.
An environment variable of the same name overrides the bundled value.
""")
    return HttpResponse(data.getvalue(), content_type="application/zip", headers={
        "Content-Disposition": 'attachment; filename="MacInteractionKit-Xcode.zip"',
    })
