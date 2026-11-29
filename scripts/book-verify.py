#!/usr/bin/env python3
"""Compare independent Planck and Maxwell resting-order CSV exports."""

import argparse
import csv
import re
import sys
from collections import defaultdict
from pathlib import Path
from typing import NamedTuple

HEADER = ['instrument_id', 'order_id', 'side', 'price_ticks', 'remaining_quantity']


class Order(NamedTuple):
    side: str
    price: int
    quantity: int


def integer(value, minimum, maximum):
    if not re.fullmatch(r'-?[0-9]+', value):
        raise ValueError(f'invalid integer: {value!r}')
    result = int(value)
    if not minimum <= result <= maximum:
        raise ValueError(f'integer outside allowed range: {value!r}')
    return result


def read_book(path):
    orders = {}
    with path.open(encoding='utf-8', newline='') as stream:
        reader = csv.reader(stream, strict=True)
        if next(reader, None) != HEADER:
            raise ValueError(f'{path}: invalid CSV header')
        for row in reader:
            try:
                if len(row) != len(HEADER):
                    raise ValueError('incorrect field count')
                instrument, order_id, side, price, quantity = row
                key = (integer(instrument, 1, 2**32 - 1),
                       integer(order_id, 1, 2**64 - 1))
                if side not in ('BUY', 'SELL'):
                    raise ValueError(f'invalid side: {side!r}')
                if key in orders:
                    raise ValueError(f'duplicate order key: {key}')
                orders[key] = Order(side, integer(price, -2**31, 2**31 - 1),
                                    integer(quantity, 1, 2**32 - 1))
            except ValueError as error:
                raise ValueError(f'{path}:{reader.line_num}: {error}') from error
    return orders


def summarize(orders):
    levels = defaultdict(int)
    for (instrument, _), order in orders.items():
        levels[instrument, order.side, order.price] += order.quantity
    sides = defaultdict(list)
    for (instrument, side, price), quantity in levels.items():
        sides[instrument, side].append((price, quantity))
    depth = {key: len(values) for key, values in sides.items()}
    bbo = {key: (max(values) if key[1] == 'BUY' else min(values))
           for key, values in sides.items()}
    return dict(levels), depth, bbo


def compare(label, expected, actual):
    differences = 0
    for key in sorted(expected.keys() | actual.keys()):
        if expected.get(key) != actual.get(key):
            print(f'{label} {key}: Planck={expected.get(key)!r} '
                  f'Maxwell={actual.get(key)!r}', file=sys.stderr)
            differences += 1
    print(f'{label}: differences={differences}')
    return differences


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('planck', type=Path)
    parser.add_argument('maxwell', type=Path)
    parser.add_argument('--allow-empty', action='store_true',
                        help='permit matching empty exports (diagnostic only)')
    args = parser.parse_args()
    try:
        if args.planck.samefile(args.maxwell):
            raise ValueError('exports must be distinct files')
        planck = read_book(args.planck)
        maxwell = read_book(args.maxwell)
        if not args.allow_empty and (not planck or not maxwell):
            raise ValueError('nonempty books required; use --allow-empty for smoke tests')
    except (OSError, ValueError, csv.Error) as error:
        print(f'Invalid input: {error}', file=sys.stderr)
        return 2
    print(f'Planck orders={len(planck)} Maxwell orders={len(maxwell)}')
    differences = compare('orders', planck, maxwell)
    instruments = lambda orders: {key[0]: True for key in orders}
    differences += compare('active instruments', instruments(planck), instruments(maxwell))
    for label, expected, actual in zip(('price levels', 'depth', 'BBO'),
                                       summarize(planck), summarize(maxwell)):
        differences += compare(label, expected, actual)
    print(f'result={"failed" if differences else "passed"}')
    return int(bool(differences))


if __name__ == '__main__':
    sys.exit(main())

