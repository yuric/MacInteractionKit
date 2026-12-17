"""New owners sign in with email. Older username accounts still work."""
from django import forms
from django.contrib.auth import get_user_model
from django.contrib.auth.forms import AuthenticationForm, UserCreationForm


class SignupForm(UserCreationForm):
    username = forms.EmailField(label="Email", max_length=150,
                                widget=forms.EmailInput(attrs={"autocomplete": "username", "autofocus": True}))

    def clean_username(self):
        self.cleaned_data["username"] = self.cleaned_data["username"].lower()
        return super().clean_username()

    def save(self, commit=True):
        self.instance.email = self.cleaned_data["username"]
        return super().save(commit=commit)


class SignInForm(AuthenticationForm):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.fields["username"].label = "Email or username"

    def clean_username(self):
        username = self.cleaned_data["username"]
        if "@" in username and username != username.lower():
            # Preserve exact matches for addresses registered as legacy usernames.
            if not get_user_model().objects.filter(username=username).exists():
                return username.lower()
        return username
