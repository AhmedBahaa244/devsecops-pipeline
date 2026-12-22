import pytest

from shortlink import create_app
from shortlink.store import LinkStore


@pytest.fixture
def store():
    return LinkStore()


@pytest.fixture
def client(store):
    app = create_app(store)
    app.config["TESTING"] = True
    return app.test_client()
