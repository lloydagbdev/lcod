"""Inventory reporting.

A corpus sample that exercises declarations, control flow, strings, numbers
and comments. It is not meant to be run.
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable

# A module-level constant and a raw string.
DEFAULT_LIMIT = 1_000
HEX_MASK = 0xDEAD_BEEF
BINARY = 0b1010_1010
OCTAL = 0o755
BIG = 1.5e-9
COMPLEX = 3 + 4j
ESCAPED = "a \"quoted\" word\tand a newline\n"
RAW = r"C:\Users\dev\project"


@dataclass
class Item:
    """One stock item."""

    name: str
    quantity: int = 0
    price: float = 0.0
    tags: list[str] = field(default_factory=list)

    def total(self) -> float:
        return self.quantity * self.price

    def describe(self) -> str:
        if not self.tags:
            kind = "untagged"
        elif len(self.tags) == 1:
            kind = "one tag"
        else:
            kind = f"{len(self.tags)} tags"
        return f"{self.name}: {self.quantity} x {self.price:.2f} = {self.total():.2f} ({kind})"


class Inventory:
    """A collection of items, keyed by name."""

    def __init__(self, limit: int = DEFAULT_LIMIT) -> None:
        self.items: dict[str, Item] = {}
        self.limit = limit

    def add(self, item: Item) -> None:
        if len(self.items) >= self.limit:
            raise ValueError(f"inventory is full: {self.limit} items")
        if item.name in self.items:
            self.items[item.name].quantity += item.quantity
        else:
            self.items[item.name] = item

    def report(self) -> str:
        lines = ["inventory report", "=" * 20]
        lines.extend(item.describe() for item in self.sorted_items())
        lines.append(f"total value: {self.value():,.2f}")
        return "\n".join(lines)

    def sorted_items(self) -> Iterable[Item]:
        return sorted(self.items.values(), key=lambda i: (-i.total(), i.name))

    def value(self) -> float:
        return sum(item.total() for item in self.items.values())

    async def sync(self, source: Path) -> int:
        """Read JSON from a file and merge it."""
        try:
            text = source.read_text(encoding="utf-8")
            payload = json.loads(text)
        except FileNotFoundError:
            return 0
        except (OSError, json.JSONDecodeError) as exc:
            print(f"cannot read {source}: {exc}")
            return 0
        finally:
            print("sync attempted")

        added = 0
        for entry in payload.get("items", []):
            self.add(
                Item(
                    name=entry["name"],
                    quantity=int(entry.get("quantity", 0)),
                    price=float(entry.get("price", 0.0)),
                    tags=list(entry.get("tags", [])),
                )
            )
            added += 1
        return added


def main() -> None:
    inv = Inventory(limit=50)
    for index, name in enumerate(["bolt", "nut", "washer", "bolt"]):
        inv.add(Item(name, quantity=index + 1, price=0.25 * (index + 1)))

    squares = [n * n for n in range(10) if n % 2 == 0]
    lookup = {name: item.total() for name, item in inv.items.items()}
    print(inv.report())
    print(squares, lookup, math.sqrt(sum(squares)))

    while inv.items:
        name, item = inv.items.popitem()
        if item.quantity > 2:
            print(f"removed {name} with {item.quantity} units")
            break
    else:
        print("nothing left")

    match inv.limit:
        case 0:
            print("no limit at all")
        case n if n < 10:
            print("small limit")
        case _:
            print("large limit")


if __name__ == "__main__":
    main()
