import django.db.models.deletion
import django.utils.timezone
from django.db import migrations, models


class Migration(migrations.Migration):

    dependencies = [
        ("kit", "0002_removedrecording"),
    ]

    operations = [
        migrations.CreateModel(
            name="Frame",
            fields=[
                ("id", models.BigAutoField(auto_created=True, primary_key=True, serialize=False, verbose_name="ID")),
                ("sha256", models.CharField(max_length=64)),
                ("received", models.DateTimeField(db_index=True, default=django.utils.timezone.now)),
                ("width", models.PositiveIntegerField()),
                ("height", models.PositiveIntegerField()),
                ("size", models.PositiveIntegerField()),
                ("data", models.BinaryField()),
                ("project", models.ForeignKey(on_delete=django.db.models.deletion.CASCADE, related_name="frames", to="kit.project")),
            ],
            options={
                "constraints": [models.UniqueConstraint(fields=("project", "sha256"), name="unique_frame")],
            },
        ),
    ]
