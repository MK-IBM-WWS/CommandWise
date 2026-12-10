from pathlib import Path
import shutil

import numpy as np

from app.api import load_index
from app.corpus_store import CorpusStore

ROOT = Path(__file__).resolve().parents[2]


class FakeEmbedder:
    dimensions = 2

    def index(self, chunks, previous=None):
        return np.ones((len(chunks), self.dimensions), dtype=np.float32)


def test_seed_update_preserves_uploaded_document(tmp_path):
    seed = tmp_path / "seed"
    shutil.copytree(ROOT / "corpus", seed)
    store = CorpusStore(tmp_path / "state", seed, FakeEmbedder(), load_index)
    initial = store.load()
    document = {
        "document_id": "local-test", "path": "docs/local-test.md",
        "package": "local-test", "package_version": "1",
        "source_url": "https://example.com/manual", "collected_at": "2026-01-01",
        "verified_targets": [{"distribution": "debian"}],
    }
    uploaded = store.publish(initial["corpus"], initial, document, "# Local\n## Example\nTest content.\n")
    unchanged = store.load()
    assert unchanged["meta"]["corpus_version"] == uploaded["meta"]["corpus_version"]
    # Edit the shipped documentation without manually bumping seed_revision.
    with (seed / "docs/ls.md").open("a", encoding="utf-8") as file:
        file.write("\n## Новый пример проверки\nПример обновления документа.\n")
    updated = store.load()
    assert updated["meta"]["corpus_version"] != uploaded["meta"]["corpus_version"]
    assert "local-test" in updated["commands"]
    assert any(chunk["section"] == "Новый пример проверки" for chunk in updated["chunks"])
    assert store.load()["meta"]["corpus_version"] == updated["meta"]["corpus_version"]
