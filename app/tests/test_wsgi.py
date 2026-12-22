import shortlink.wsgi


def test_wsgi_module_exposes_an_app():
    assert shortlink.wsgi.app.name == "shortlink.app"
