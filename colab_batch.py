"""Bounded local request framing. Only a node ID and its data cross the writer socket."""
import struct


HEADER = struct.Struct('!4sH')
ENTRY = struct.Struct('!64sQ')
MAGIC = b'MFA1'
MAX_COUNT = 64
MAX_DATA = 64 * 1024 * 1024
MAX_REQUEST = HEADER.size + ENTRY.size * MAX_COUNT + MAX_DATA


def groups(files):
    batch = []
    size = 0
    for item in files:
        amount = item[1]['size']
        if batch and (len(batch) == MAX_COUNT or size + amount > MAX_DATA):
            yield batch
            batch = []
            size = 0
        if amount > MAX_DATA:
            yield [item]
        else:
            batch.append(item)
            size += amount
    if batch:
        yield batch
