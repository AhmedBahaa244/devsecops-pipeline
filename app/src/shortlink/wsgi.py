"""Entry point for gunicorn."""

from shortlink import create_app

app = create_app()
