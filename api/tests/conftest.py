"""Shared test setup: point the API at a separate test database.

Needs DATABASE_URL to be set (the same one you'd use for the app). Tests never
touch that database: they use "<name>_test" next to it, created if missing.
"""

import os
from urllib.parse import urlparse

import psycopg
import pytest
from fastapi.testclient import TestClient


def _test_database_url() -> str:
    try:
        url = urlparse(os.environ["DATABASE_URL"])
    except KeyError:
        pytest.exit("Set DATABASE_URL first (see api/README or docs/progress.md, step 4)", returncode=2)
    main_db = url.path.lstrip("/")
    test_db = f"{main_db}_test"

    # CREATE DATABASE can't run inside a transaction, hence autocommit=True.
    with psycopg.connect(url.geturl(), autocommit=True) as conn:
        exists = conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (test_db,)).fetchone()
        if not exists:
            conn.execute(f'CREATE DATABASE "{test_db}"')  # name is ours, not user input

    return url._replace(path=f"/{test_db}").geturl()


@pytest.fixture(scope="session")
def client():
    """One API instance for the whole test run, connected to the test database."""
    os.environ["DATABASE_URL"] = _test_database_url()
    from app.main import app

    # Using TestClient as a context manager runs the lifespan (store.init / close).
    with TestClient(app) as c:
        yield c


@pytest.fixture(autouse=True)
def clean_db(client):
    """Empty the tables before every test so tests don't see each other's data."""
    from app import store

    store.reset()
    yield
