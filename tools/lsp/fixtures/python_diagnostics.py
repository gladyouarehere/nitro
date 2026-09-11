"""A syntactically valid fixture containing subtle semantic diagnostics."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Literal

Mode = Literal["fast", "safe"]


@dataclass
class Request:
    mode: Mode
    retries: int


def decode(request: Request) -> int:
    if request.mode == "fast":
        return "cached"
    return request.retries


def dispatch(name: str) -> str:
    payload = make_payload(name)
    return payload["body"]


def choose(request: Request) -> str:
    match request.mode:
        case "fast":
            return "cache"
        case "safe":
            return "network"
