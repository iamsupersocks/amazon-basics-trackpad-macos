import sys


def mirror(report):
    if len(report) != 30 or report[0] != 4 or report[28] > 5:
        raise ValueError('Expected a 30-byte ID 4 test vector with at most five contacts')
    for slot in range(report[28]):
        start = 2 + slot * 5
        position = int.from_bytes(report[start:start + 2], 'little')
        report[start:start + 2] = (1973 - position).to_bytes(2, 'little')
    return report


if __name__ == '__main__':
    for line in sys.stdin:
        if line.strip() and not line.lstrip().startswith('#'):
            print(mirror(bytearray.fromhex(line)).hex())
