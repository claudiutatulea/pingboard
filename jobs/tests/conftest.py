"""Test setup for worker tests: a real Postgres database, separate from the app's.

Needs DATABASE_URL (pointing at the local Postgres). Tests that use `db` are
skipped if it isn't set; the check_url tests run either way.
"""

import os
from pathlib import Path
from urllib.parse import urlparse

import psycopg
import pytest

# The schema belongs to the API (it applies it at startup); tests reuse that file.
SCHEMA_FILE = Path(__file__).resolve().parents[2] / "api" / "app" / "schema.sql"


@pytest.fixture(scope="session")
def db_url():
    if "DATABASE_URL" not in os.environ:
        pytest.skip("DATABASE_URL not set; skipping database tests")
    url = urlparse(os.environ["DATABASE_URL"])
    test_db = f"{url.path.lstrip('/')}_jobs_test"

    # CREATE DATABASE can't run inside a transaction, hence autocommit=True.
    with psycopg.connect(url.geturl(), autocommit=True) as conn:
        if not conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (test_db,)).fetchone():
            conn.execute(f'CREATE DATABASE "{test_db}"')  # name is ours, not user input

    test_url = url._replace(path=f"/{test_db}").geturl()
    with psycopg.connect(test_url, autocommit=True) as conn:
        conn.execute(SCHEMA_FILE.read_text())
    return test_url


@pytest.fixture
def db(db_url):
    """A connection to an empty test database (tables truncated before each test)."""
    with psycopg.connect(db_url, autocommit=True) as conn:
        conn.execute("TRUNCATE monitors, checks RESTART IDENTITY")
        yield conn
