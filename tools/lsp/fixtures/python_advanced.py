"""A valid Python fixture with constructs that are easy to regress."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Callable, Mapping
from dataclasses import dataclass, field
from typing import Generic, Literal, Protocol, TypeVar, TypedDict, overload

T = TypeVar("T")
DISPLAY_NAME = "naïve 🚀"


class JobConfig(TypedDict):
    retries: int
    queue: Literal["fast", "slow"]


class SupportsRun(Protocol):
    def run(self, payload: bytes, /, *, retry: bool = ...) -> str: ...


@dataclass(slots=True)
class Batch(Generic[T]):
    items: list[T] = field(default_factory=list)
    labels: dict[str, str] = field(default_factory=dict)

    def add(self, item: T, /, *tags: str) -> None:
        self.items.append(item)
        self.labels[str(len(self.items))] = ",".join(tags)

    def first(self) -> T | None:
        return self.items[0] if self.items else None


@overload
def convert(value: int) -> str: ...


@overload
def convert(value: bytes) -> str: ...


def convert(value: int | bytes) -> str:
    match value:
        case int(number) if number >= 0:
            return f"{number=}"
        case bytes(raw):
            return raw.decode("utf-8", errors="replace")
        case _:
            raise ValueError("unsupported")


async def events(
    source: AsyncIterator[T], transform: Callable[[T], T]
) -> AsyncIterator[T]:
    async for item in source:
        yield transform(item)


def summarize(config: Mapping[str, object]) -> tuple[str, ...]:
    values = [
        f"{key}={value!r}" for key, value in sorted(config.items()) if value is not None
    ]
    return tuple(values)


async def main() -> None:
    batch = Batch[int]()
    batch.add(1, "warm", "cache")
    print(convert(batch.first() or 0))
    await asyncio.sleep(0)
