# Copyright (c) 2026 Atick Faisal
# SPDX-License-Identifier: MIT

from __future__ import annotations

from typing import Any

import pytest

from conftest import make_settings
from obstack.errors import setup_error_reporting


def test_no_dsn_is_not_an_error() -> None:
    assert setup_error_reporting(make_settings()) is False


def test_init_carries_the_label_contract(monkeypatch: pytest.MonkeyPatch) -> None:
    sentry_sdk = pytest.importorskip("sentry_sdk")
    captured: dict[str, Any] = {}

    # A real Client, so an option sentry-sdk no longer accepts fails here instead of
    # at startup in someone's app. Not the real init, and no integrations: those
    # install a global client and patch FastAPI and logging for every later test.
    def fake_init(**kwargs: Any) -> None:
        client = sentry_sdk.Client(
            **kwargs, default_integrations=False, auto_enabling_integrations=False
        )
        captured.update(client.options)

    monkeypatch.setattr(sentry_sdk, "init", fake_init)

    assert setup_error_reporting(make_settings(error_dsn="http://key@localhost:8000/1")) is True

    assert captured["environment"] == "production"
    assert captured["release"] == "demo-api@1.2.3"
    # Not socket.gethostname(): the same string the metrics, logs and traces carry
    # as `host`, so an error can be traced back to the box it happened on.
    assert captured["server_name"] == "test-host"
    # OTel owns tracing.
    assert captured["traces_sample_rate"] is None
    assert captured["traces_sampler"] is None
