from collections.abc import Iterable
from dataclasses import dataclass


@dataclass
class User:
	name: str
	tags: list[str]


def normalize(user: User, *, aliases: dict[str, str] | None = None) -> dict[str, str]:
	aliases = aliases or {}
	return {
		key.strip().lower(): value.strip()
		for key, value in aliases.items()
		if key.strip()
	}
