import pytest

from shortlink.app import CODE_LENGTH, MAX_TARGET_LENGTH, new_code


def test_healthz(client):
    response = client.get("/healthz")
    assert response.status_code == 200
    assert response.get_json() == {"status": "ok"}


def test_readyz(client):
    response = client.get("/readyz")
    assert response.status_code == 200
    assert response.get_json() == {"status": "ready", "links": 0}


def test_new_code_is_the_right_shape():
    code = new_code()
    assert len(code) == CODE_LENGTH
    assert code.isalnum()


def test_shorten_returns_a_code(client):
    response = client.post("/shorten", json={"url": "https://example.com/a?b=c"})
    assert response.status_code == 201
    body = response.get_json()
    assert len(body["code"]) == CODE_LENGTH
    assert body["target"] == "https://example.com/a?b=c"
    assert body["short_url"].endswith(body["code"])


def test_shorten_trims_the_url(client):
    response = client.post("/shorten", json={"url": "  https://example.com  "})
    assert response.status_code == 201
    assert response.get_json()["target"] == "https://example.com"


@pytest.mark.parametrize(
    "payload",
    [
        {},
        {"url": ""},
        {"url": "   "},
        {"url": 42},
        {"url": "ftp://example.com"},
        {"url": "example.com"},
        {"url": "https://" + "a" * MAX_TARGET_LENGTH},
        [],
    ],
)
def test_shorten_rejects_bad_input(client, payload):
    response = client.post("/shorten", json=payload)
    assert response.status_code == 400
    assert "error" in response.get_json()


def test_shorten_without_a_json_body(client):
    response = client.post("/shorten", data="not json", content_type="text/plain")
    assert response.status_code == 400


def test_shorten_gives_up_when_no_code_is_free(store, client):
    class FullStore:
        def add(self, code, target):
            return None

    client.application.config["STORE"] = FullStore()
    response = client.post("/shorten", json={"url": "https://example.com"})
    assert response.status_code == 503


def test_follow_redirects_and_counts(client):
    code = client.post("/shorten", json={"url": "https://example.com/x"}).get_json()["code"]
    response = client.get("/" + code)
    assert response.status_code == 302
    assert response.headers["Location"] == "https://example.com/x"
    info = client.get("/api/links/" + code).get_json()
    assert info["hits"] == 1


def test_follow_unknown_code(client):
    response = client.get("/nope123")
    assert response.status_code == 404
    assert response.get_json() == {"error": "unknown code"}


def test_link_info_unknown_code(client):
    assert client.get("/api/links/nope123").status_code == 404


def test_stats_count_links_and_hits(client):
    first = client.post("/shorten", json={"url": "https://example.com/1"}).get_json()["code"]
    client.post("/shorten", json={"url": "https://example.com/2"})
    client.get("/" + first)
    assert client.get("/stats").get_json() == {"links": 2, "hits": 1}
