import shutil
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app import api
from app.indexer import build

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope="session")
def index_dir(tmp_path_factory):
    root = tmp_path_factory.mktemp("search-index")
    corpus = root / "corpus"
    shutil.copytree(ROOT / "corpus", corpus)
    directory = root / "index"
    build(corpus, directory)
    return directory


@pytest.fixture(scope="session")
def index(index_dir):
    return api.load_index(index_dir)


@pytest.fixture
def client(monkeypatch, index_dir):
    monkeypatch.delenv("RUNTIME_DIR", raising=False)
    load_index = api.load_index
    monkeypatch.setattr(api, "load_index", lambda: load_index(index_dir))
    with TestClient(api.app) as test_client:
        yield test_client
