#!/usr/bin/env python3
"""Deterministic Planck v4 order-entry workload; hold session until venue stops."""
import argparse
from contextlib import ExitStack
import csv
import socket
import struct
import time
from pathlib import Path

HEADER = struct.Struct('<HBB')
SIZES = {2: 40, 3: 8, 4: 4, 0x20: 32, 0x21: 16,
         0x22: 48, 0x23: 32, 0x24: 16}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class Client:
    def __init__(self, sock):
        self.sock = sock
        self.buffer = bytearray()
        self.interval = 1.0
        self.last_send = time.monotonic()
        self.client_order = 0

    def send(self, kind, body=b''):
        self.sock.sendall(HEADER.pack(4 + len(body), kind, 0) + body)
        self.last_send = time.monotonic()

    def receive(self, deadline):
        while time.monotonic() < deadline:
            if len(self.buffer) >= 4:
                size, kind, reserved = HEADER.unpack_from(self.buffer)
                require(reserved == 0 and SIZES.get(kind) == size,
                        f'invalid report header: {size}, {kind}, {reserved}')
                if len(self.buffer) >= size:
                    frame = bytes(self.buffer[:size])
                    del self.buffer[:size]
                    if kind != 4:
                        return kind, frame
                    continue
            if time.monotonic() - self.last_send >= self.interval:
                self.send(4)
            try:
                data = self.sock.recv(4096)
            except socket.timeout:
                continue
            if not data:
                raise EOFError('venue closed connection')
            self.buffer.extend(data)
        raise TimeoutError('report deadline expired')

    def expect(self, kind):
        actual, frame = self.receive(time.monotonic() + 10)
        require(actual == kind, f'expected report {kind:#x}, got {actual:#x}')
        return frame

    def login(self, client_id):
        self.send(1, struct.pack('<HHIIQQQ', 4, 0, client_id, 0, 0, 0, 0))
        frame = self.expect(2)
        _, idle, _, first, live, last = struct.unpack_from('<HHQQQQ', frame, 4)
        require(first == live and last == 0, 'expected a fresh session')
        self.interval = min(1.0, idle / 3000) if idle else 1.0

    def order(self, symbol, side, price, qty):
        self.client_order += 1
        self.send(0x10, struct.pack('<HBBQiIB7x', symbol, side, 0,
                                   self.client_order, price, qty, 0))
        frame = self.expect(0x20)
        client_id, order_id = struct.unpack_from('<QQ', frame, 8)
        require(client_id == self.client_order and order_id != 0,
                'invalid order acceptance')
        return order_id

    def fills(self, expected):
        actual = {}
        matches = set()
        for _ in expected:
            frame = self.expect(0x22)
            order, match, price, qty, leaves = struct.unpack_from('<QQiII', frame, 8)
            require(order not in actual, 'duplicate fill report')
            actual[order] = (price, qty, leaves)
            matches.add(match)
        require(actual == expected and len(matches) == 1,
                f'unexpected fills: {actual!r}, expected {expected!r}')

    def cancel(self, order, qty):
        self.send(0x11, struct.pack('<IQ', 0, order))
        frame = self.expect(0x23)
        actual, removed = struct.unpack_from('<QI', frame, 8)
        require(frame[4] == 0 and (actual, removed) == (order, qty),
                'unexpected cancellation report')


def workload(client):
    bid = client.order(1, 0, 10000, 100)
    lower = client.order(1, 0, 9999, 40)
    ask = client.order(1, 1, 10005, 150)
    sell = client.order(1, 1, 10000, 25)
    client.fills({bid: (10000, 25, 75), sell: (10000, 25, 0)})
    buy = client.order(1, 0, 10005, 150)
    client.fills({ask: (10005, 150, 0), buy: (10005, 150, 0)})
    client.cancel(lower, 40)
    lower = client.order(1, 0, 9998, 60)
    ask = client.order(1, 1, 10006, 90)
    bid2 = client.order(2, 0, 20000, 110)
    ask2 = client.order(2, 1, 20005, 120)
    return [(1, bid, 'BUY', 10000, 75), (1, lower, 'BUY', 9998, 60),
            (1, ask, 'SELL', 10006, 90), (2, bid2, 'BUY', 20000, 110),
            (2, ask2, 'SELL', 20005, 120)]


def connect_client(stack, host, port, client_id):
    sock = stack.enter_context(socket.create_connection((host, port), timeout=10))
    sock.settimeout(0.2)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    client = Client(sock)
    client.login(client_id)
    return client


def partial_fill(buyer, seller):
    price = 10004
    sell_id = seller.order(1, 1, price, 10)
    buy_id = buyer.order(1, 0, price, 4)

    sell_report = struct.unpack_from('<QQiII', seller.expect(0x22), 8)
    buy_report = struct.unpack_from('<QQiII', buyer.expect(0x22), 8)
    match_id = sell_report[1]
    require(sell_report == (sell_id, match_id, price, 4, 6) and match_id != 0,
            f'unexpected seller execution: {sell_report!r}')
    require(buy_report == (buy_id, match_id, price, 4, 0),
            f'unexpected buyer execution: {buy_report!r}')
    return (1, sell_id, 'SELL', price, 6)


def hold_until_venue_stops(clients, seconds):
    deadline = time.monotonic() + seconds
    active = list(clients)
    while active and time.monotonic() < deadline:
        for client in active[:]:
            try:
                kind, _ = client.receive(min(deadline, time.monotonic() + 0.2))
            except EOFError:
                active.remove(client)
            except TimeoutError:
                continue
            else:
                raise RuntimeError(f'unexpected report during hold: {kind:#x}')
    require(not active, 'venue did not close all sessions before hold deadline')
    print('VENUE_CLOSED', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=9000)
    parser.add_argument('--client-id', type=int, default=1000)
    parser.add_argument('--two-client', action='store_true')
    parser.add_argument('--expected', type=Path, required=True)
    parser.add_argument('--hold-seconds', type=float, default=120)
    args = parser.parse_args()
    require(args.hold_seconds > 0, 'hold duration must be positive')
    require(not args.expected.exists(), 'expected CSV already exists')
    with ExitStack() as stack:
        client = connect_client(stack, args.host, args.port, args.client_id)
        clients = [client]
        rows = workload(client)
        if args.two_client:
            require(0 <= args.client_id < 2**32 - 1, 'second client ID out of range')
            seller = connect_client(stack, args.host, args.port, args.client_id + 1)
            clients.append(seller)
            rows.append(partial_fill(client, seller))
        with args.expected.open('x', newline='', encoding='ascii') as output:
            writer = csv.writer(output, lineterminator='\n')
            writer.writerow(['instrument_id', 'order_id', 'side', 'price_ticks',
                             'remaining_quantity'])
            writer.writerows(sorted(rows))
        accepted = sum(client.client_order for client in clients)
        print(f'WORKLOAD_READY resting={len(rows)} accepted={accepted}', flush=True)
        hold_until_venue_stops(clients, args.hold_seconds)


if __name__ == '__main__':
    main()

