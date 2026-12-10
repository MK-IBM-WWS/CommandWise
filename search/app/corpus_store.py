"""Stage, validate and activate a whole corpus version atomically."""

from datetime import date
import hashlib
import json
import logging
import os
from pathlib import Path
import re
import shutil
import tempfile
import threading
from urllib.parse import urlsplit
from uuid import uuid4

import numpy as np

from app.distributions import DISTRIBUTIONS
from app.indexer import as_bytes, build, write_json
from bm25_demo import SKIP_SECTIONS, split_sections

logger = logging.getLogger(__name__)
MAX_UPLOAD = 512 * 1024
DOCUMENT_ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}")
LEGACY_BUILTINS = frozenset((
    "cat chmod cp df du find grep head kill ls mkdir mv ps rm sort ssh tail tar uniq wc"
).split())


class InvalidDocument(ValueError):
    pass


class DocumentExists(ValueError):
    pass


class CorpusStore:
    def __init__(self, directory, seed, embedder, load_index):
        self.directory = directory
        self.seed = seed
        self.embedder = embedder
        self.load_index = load_index
        self.lock = threading.Lock()
        self.releases = directory / "releases"
        self.pointer = directory / "active"
        self.releases.mkdir(parents=True, exist_ok=True)
        for path in self.releases.glob(".stage-*"):
            shutil.rmtree(path)

    def load(self):
        if not self.pointer.exists():
            return self.publish(self.seed)
        name = self.pointer.read_text(encoding="ascii").strip()
        if not re.fullmatch(r"[a-f0-9]{32}", name):
            raise ValueError("Invalid active corpus pointer")
        path = self.releases / name
        source = self.read_corpus(path)
        snapshot = None
        try:
            index = self.load_index(path / "index")
            vectors = np.load(path / "vectors.npy", allow_pickle=False)
            snapshot = self.attach(index, source, vectors)
        except (OSError, ValueError, KeyError, TypeError, EOFError):
            logger.warning("Снимок индекса повреждён. Пересобираем опубликованный корпус.", exc_info=True)

        if source["seed_fingerprint"] != self.seed_fingerprint():
            return self.publish(self.seed, snapshot or source)
        if snapshot is None:
            return self.publish(source["corpus"], source)
        return snapshot

    def publish(self, base, previous=None, document=None, content=None):
        stage = Path(tempfile.mkdtemp(prefix=".stage-", dir=self.releases))
        release = None
        ready = False
        try:
            corpus = stage / "corpus"
            if base == self.seed:
                self.copy_seed(corpus)
                if previous is not None:
                    self.merge_uploaded_documents(corpus, previous)
            else:
                shutil.copytree(base, corpus)
            if document is not None:
                manifest_path = corpus / "manifest.json"
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                if any(item["document_id"] == document["document_id"] for item in manifest["documents"]):
                    raise DocumentExists("Идентификатор документа уже занят.")
                manifest["documents"].append(document)
                write_json(manifest_path, manifest)
                (corpus / document["path"]).write_text(content, encoding="utf-8")

            build(corpus, stage / "index")
            index = self.load_index(stage / "index")
            vectors = self.embedder.index(index["chunks"], previous)
            np.save(stage / "vectors.npy", vectors, allow_pickle=False)
            release = self.releases / uuid4().hex
            os.replace(stage, release)
            snapshot = self.attach(index, self.read_corpus(release), vectors)
            pointer = self.directory / (".active-" + release.name)
            try:
                pointer.write_text(release.name + "\n", encoding="ascii")
                os.replace(pointer, self.pointer)
                ready = True
            finally:
                pointer.unlink(missing_ok=True)
            try:
                self.prune(release, previous)
            except OSError:
                logger.exception("Could not inspect corpus releases")
            return snapshot
        finally:
            if stage.exists():
                shutil.rmtree(stage)
            if release is not None and not ready and release.is_dir():
                shutil.rmtree(release)

    def seed_fingerprint(self):
        manifest = json.loads((self.seed / "manifest.json").read_text(encoding="utf-8"))
        metadata = {key: value for key, value in manifest.items() if key != "corpus_version"}
        digest = hashlib.sha256(as_bytes(metadata))
        for document in sorted(manifest["documents"], key=lambda item: item["document_id"]):
            path = self.seed / document["path"]
            digest.update(as_bytes([document["document_id"], hashlib.sha256(path.read_bytes()).hexdigest()]))
        # A change in the lexical pipeline invalidates a persisted BM25 index.
        search_dir = Path(__file__).resolve().parents[1]
        for relative in ("bm25_demo.py", "bm25_index.py", "app/indexer.py"):
            digest.update(hashlib.sha256((search_dir / relative).read_bytes()).digest())
        return digest.hexdigest()

    def copy_seed(self, destination):
        manifest = json.loads((self.seed / "manifest.json").read_text(encoding="utf-8"))
        listed = {f'{item["document_id"]}.md' for item in manifest["documents"]}
        docs = self.seed / "docs"
        files = {path.name for path in docs.glob("*.md") if path.is_file()}
        missing = listed - files
        if missing:
            raise ValueError("Отсутствуют файлы встроенного корпуса: " + ", ".join(sorted(missing)))
        extras = files - listed
        if extras:
            logger.warning("Пропускаем файлы вне манифеста корпуса: %s", ", ".join(sorted(extras)))

        def ignore_unlisted(directory, names):
            if Path(directory) == docs:
                return [name for name in names if name.endswith(".md") and name not in listed]
            return []

        shutil.copytree(self.seed, destination, ignore=ignore_unlisted)
        manifest["seed_fingerprint"] = self.seed_fingerprint()
        write_json(destination / "manifest.json", manifest)

    def read_corpus(self, release):
        corpus = release / "corpus"
        manifest = json.loads((corpus / "manifest.json").read_text(encoding="utf-8"))
        return {
            "documents": manifest["documents"],
            "seed_revision": manifest.get("seed_revision"),
            "seed_fingerprint": manifest.get("seed_fingerprint"),
            "seed_document_ids": manifest.get("seed_document_ids", LEGACY_BUILTINS),
            "corpus": corpus,
            "vectors": {},
        }

    def attach(self, index, source, vectors):
        chunks = index["chunks"]
        if not isinstance(vectors, np.ndarray) or vectors.shape != (len(chunks), self.embedder.dimensions):
            raise ValueError("Embedding matrix does not match corpus")
        index.update(source)
        index["vectors"] = {item["chunk_id"]: vector for item, vector in zip(chunks, vectors)}
        return index

    def merge_uploaded_documents(self, corpus, previous):
        manifest_path = corpus / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        occupied = {item["document_id"] for item in manifest["documents"]}
        for old in previous["documents"]:
            source_id = old["document_id"]
            if source_id in previous["seed_document_ids"]:
                continue
            document = dict(old)
            document["verified_targets"] = list({
                target["distribution"]: {"distribution": target["distribution"]}
                for target in old["verified_targets"]
            }.values())
            for suffix in range(len(occupied) + 1):
                new_id = source_id if suffix == 0 else f"{source_id[:45]}-uploaded-{suffix}"
                if new_id not in occupied:
                    break
            document["document_id"] = new_id
            document["command"] = old.get("command", source_id)
            document["path"] = f"docs/{new_id}.md"
            shutil.copyfile(previous["corpus"] / old["path"], corpus / document["path"])
            occupied.add(new_id)
            manifest["documents"].append(document)
        write_json(manifest_path, manifest)

    def prune(self, release, previous):
        retained = {release}
        if previous is not None:
            retained.add(previous["corpus"].parent)
        for path in self.releases.iterdir():
            if path not in retained and re.fullmatch(r"[a-f0-9]{32}", path.name):
                try:
                    shutil.rmtree(path)
                except OSError:
                    logger.exception("Could not remove previous corpus release")


def clean_field(form, name, maximum):
    value = form.get(name)
    if not isinstance(value, str):
        raise InvalidDocument("Заполните все метаданные документа.")
    value = value.strip()
    if not value or len(value) > maximum or not value.isprintable():
        raise InvalidDocument("Проверьте заполнение и длину метаданных документа.")
    return value


def validate(form, data):
    document_id = clean_field(form, "document_id", 64)
    if DOCUMENT_ID.fullmatch(document_id) is None:
        raise InvalidDocument("Идентификатор: строчные латинские буквы, цифры, дефис или подчёркивание.")
    distribution = clean_field(form, "distribution", 12)
    if distribution not in DISTRIBUTIONS:
        raise InvalidDocument("Выберите поддерживаемый дистрибутив.")
    package = clean_field(form, "package", 80)
    package_version = clean_field(form, "package_version", 80)
    source_url = clean_field(form, "source_url", 2048)
    try:
        url = urlsplit(source_url)
        if url.scheme not in ("http", "https") or not url.hostname or url.username or url.password or any(c.isspace() for c in source_url) or "\\" in source_url:
            raise ValueError()
    except ValueError as exc:
        raise InvalidDocument("Укажите действительную HTTP(S)-ссылку на исходную документацию.") from exc
    collected_at = clean_field(form, "collected_at", 10)
    try:
        if date.fromisoformat(collected_at).isoformat() != collected_at:
            raise ValueError()
    except ValueError as exc:
        raise InvalidDocument("Дата проверки должна быть в формате ГГГГ-ММ-ДД.") from exc
    try:
        content = data.decode("utf-8-sig")
    except UnicodeDecodeError as exc:
        raise InvalidDocument("Сохраните Markdown в кодировке UTF-8.") from exc
    if "\0" in content:
        raise InvalidDocument("Файл содержит недопустимые символы.")
    sections = [text for heading, text in split_sections(content) if heading.lower() not in SKIP_SECTIONS and text.partition("\n")[2].strip()]
    if not sections:
        raise InvalidDocument("Добавьте раздел с заголовком ## или ### и текстом.")
    if len(sections) > 120 or any(len(text) > 4000 for text in sections):
        raise InvalidDocument("Допускается до 120 разделов, каждый до 4000 символов.")
    verified = {"distribution": distribution}
    return {
        "document_id": document_id, "path": f"docs/{document_id}.md",
        "package": package, "package_version": package_version, "source_url": source_url,
        "collected_at": collected_at, "verified_targets": [verified],
    }, content
