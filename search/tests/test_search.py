import json
from pathlib import Path

import pytest

from bm25_demo import tokenize, split_sections
from bm25_index import BM25Index

ROOT = Path(__file__).resolve().parents[2]


def test_flags_and_mixed_language():
    assert tokenize("-r -R") == ["-r", "-R"]
    assert tokenize("Python-файлах") == tokenize("Python файлах")


def test_markdown_fence_is_not_heading():
    content = "# Title\n## First\n```bash\n## comment\n```\n## Second\ntext"
    assert [heading for heading, _ in split_sections(content)] == ["First", "Second"]


def test_bm25_snapshot_roundtrip():
    bm25 = BM25Index.build([["one", "one"], ["two"], ["one", "three"]])
    restored = BM25Index(**json.loads(json.dumps(bm25.snapshot())))
    assert restored.score(["one"]) == bm25.score(["one"])
    assert restored.matching_documents(["missing"]) == set()


def test_corpus_and_index_consistency(index):
    manifest = json.loads((ROOT / "corpus/manifest.json").read_text(encoding="utf-8"))
    ids = [doc["document_id"] for doc in manifest["documents"]]
    files = {path.stem for path in (ROOT / "corpus/docs").glob("*.md")}
    assert len(ids) == len(set(ids))
    assert set(ids) == files == {chunk["document_id"] for chunk in index["chunks"]}
    chunk_ids = [chunk["chunk_id"] for chunk in index["chunks"]]
    assert len(chunk_ids) == len(set(chunk_ids)) == index["meta"]["count"]


def test_ready_and_corpus(client):
    ready = client.get("/ready")
    corpus = client.get("/v1/corpus")
    assert ready.status_code == corpus.status_code == 200
    assert ready.json()["corpus_version"] == corpus.json()["corpus_version"]
    assert {d["id"] for d in corpus.json()["distributions"]} == {"debian", "fedora", "arch"}


@pytest.mark.parametrize("distribution,command", [("debian", "apt"), ("fedora", "dnf"), ("arch", "pacman")])
def test_distribution_package_search(client, distribution, command):
    response = client.post("/v1/search", json={"query": "Как обновить пакеты?", "distribution": distribution, "top_k": 5})
    assert response.status_code == 200
    items = response.json()["items"]
    assert 1 <= len(items) <= 5
    assert items[0]["command"] == command
    assert all({"distribution": distribution} in item["applies_to"] for item in items)
    assert all(item["source_url"] and item["chunk_id"] for item in items)


@pytest.mark.parametrize("payload,code", [
    ({"query": "ls", "distribution": "unknown", "top_k": 5}, "UNSUPPORTED_TARGET"),
    ({"query": "ls", "distribution": "debian", "top_k": 11}, "INVALID_REQUEST"),
    ({"query": "   ", "distribution": "debian", "top_k": 5}, "INVALID_REQUEST"),
])
def test_invalid_search(client, payload, code):
    response = client.post("/v1/search", json=payload)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == code


def test_unrelated_question(client):
    response = client.post("/v1/search", json={"query": "квантовая запутанность фотонов", "distribution": "debian", "top_k": 5})
    assert response.status_code == 200
    assert response.json()["items"] == []


def test_incomplete_index_returns_not_ready(monkeypatch, tmp_path):
    from fastapi.testclient import TestClient
    from app import api

    monkeypatch.delenv("RUNTIME_DIR", raising=False)
    (tmp_path / "current.json").write_text("{}", encoding="utf-8")
    load_index = api.load_index
    monkeypatch.setattr(api, "load_index", lambda: load_index(tmp_path))
    with TestClient(api.app) as client:
        assert client.get("/health").status_code == 200
        response = client.get("/ready")
        assert response.status_code == 503
        assert response.json()["error"]["code"] == "INDEX_NOT_READY"


@pytest.mark.parametrize("distribution", ["debian", "fedora", "arch"])
@pytest.mark.parametrize("query,command", [("Как создать пустой файл?", "touch"), ("Как узнать текущий каталог?", "pwd")])
def test_basic_file_operations(client, distribution, query, command):
    response = client.post("/v1/search", json={"query": query, "distribution": distribution, "top_k": 5})
    assert response.status_code == 200
    assert response.json()["items"][0]["command"] == command
