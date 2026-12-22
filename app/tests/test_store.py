def test_add_returns_the_link(store):
    link = store.add("abc1234", "https://example.com")
    assert link.code == "abc1234"
    assert link.hits == 0


def test_add_refuses_a_taken_code(store):
    store.add("abc1234", "https://example.com")
    assert store.add("abc1234", "https://other.example") is None


def test_get_does_not_count_a_hit(store):
    store.add("abc1234", "https://example.com")
    assert store.get("abc1234").hits == 0
    assert store.get("missing") is None


def test_visit_counts_a_hit(store):
    store.add("abc1234", "https://example.com")
    assert store.visit("abc1234").hits == 1
    assert store.visit("abc1234").hits == 2
    assert store.total_hits() == 2


def test_visit_unknown_code(store):
    assert store.visit("missing") is None
    assert store.total_hits() == 0


def test_count(store):
    assert store.count() == 0
    store.add("a", "https://example.com")
    store.add("b", "https://example.com")
    assert store.count() == 2


def test_as_dict(store):
    link = store.add("abc1234", "https://example.com")
    assert link.as_dict() == {
        "code": "abc1234",
        "target": "https://example.com",
        "hits": 0,
    }
