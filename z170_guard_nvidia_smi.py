#!/usr/bin/python3
"""Constrain nvidia-idle-clock nvidia-smi calls to verified physical V100s."""
import os
import subprocess
import sys

REAL = '/usr/bin/nvidia-smi'
ALLOWED = {
    'GPU-95283591-83a0-dfef-b9ff-e9e601e3d593': ('Tesla V100-PCIE-32GB', '0x1DB610DE'),
    'GPU-450167d4-8564-727d-8a97-232f720b0d23': ('Tesla PG500-216', '0x1DF010DE'),
}
FORMAT = '--format=csv,noheader,nounits'
IDENTITY = '--query-gpu=index,uuid,name,pci.device_id'
ENUMERATION = '--query-gpu=index,uuid,name,pci.device_id,pci.bus_id'


def _fields(line):
    return [v.strip() for v in line.split(',')]


def confirm_identity(gpu, query):
    """Return (index, selector, degraded) for the approved card, or raise.

    The normal path asks nvidia-smi about exactly this UUID. When another GPU
    has fallen off the bus (Xid 79), that UUID-scoped lookup fails for the
    healthy card too (observed on z170: exit status 2), which used to block
    releasing its clamp. Only then the full enumeration is consulted: it must
    contain exactly one row with this UUID, the approved model and PCI device
    ID. Such an identity is "degraded" and selects the card by its PCI bus ID,
    which nvidia-smi resolves without walking the other GPUs.
    """
    if gpu not in ALLOWED:
        raise ValueError('GPU is not an approved V100 UUID')
    try:
        result = query([REAL, '-i', gpu, IDENTITY, FORMAT], capture_output=True, text=True,
                       timeout=5, check=True)
    except subprocess.CalledProcessError:
        pass
    else:
        rows = result.stdout.splitlines()
        fields = _fields(rows[0]) if len(rows) == 1 else []
        if len(fields) != 4 or not fields[0].isdigit() or fields[1] != gpu \
                or tuple(fields[2:]) != ALLOWED[gpu]:
            # An answer that names another card is never second-guessed.
            raise ValueError('GPU identity or model mismatch')
        return fields[0], gpu, False
    # The enumeration may report a lost GPU and exit non-zero; its rows for
    # the other cards are still read, and nothing short of an exact match on
    # every field is accepted.
    result = query([REAL, ENUMERATION, FORMAT], capture_output=True, text=True, timeout=5)
    matches = [f for f in (_fields(line) for line in result.stdout.splitlines())
               if len(f) == 5 and f[1] == gpu]
    if len(matches) != 1:
        raise ValueError('GPU identity could not be confirmed')
    index, _, name, device_id, bus_id = matches[0]
    if not index.isdigit() or (name, device_id) != ALLOWED[gpu] or not bus_id:
        raise ValueError('GPU identity or model mismatch')
    return index, bus_id, True


def releases_or_reads(args):
    """True for the calls that are safe on a degraded identity: a release
    (-rgc) or a query. A new clamp (-lgc) or any other change is not."""
    if '-rgc' in args:
        return all(a in ('-i', '--id', '-rgc') or not a.startswith('-') for a in args)
    return any(a.startswith('--query-gpu=') for a in args) and \
        not any(a in ('-lgc', '-rgc', '-pl', '-pm', '-r') for a in args)


def guarded_args(args, gpu, query):
    """Fail closed; rewrite exactly one selector to the confirmed card."""
    index, selector, degraded = confirm_identity(gpu, query)
    out = list(args)
    selectors = [i for i, arg in enumerate(out) if arg in ('-i', '--id')]
    if any(arg.startswith(('--id=', '-i=')) for arg in out):
        raise ValueError('unsupported selector form')
    if len(selectors) > 1:
        raise ValueError('multiple selectors refused')
    if degraded and not releases_or_reads(out):
        raise ValueError('another GPU is lost: only releases and queries are allowed')
    if not selectors:
        if out != ['--query-gpu=index,uuid', FORMAT]:
            raise ValueError('unscoped command refused')
    else:
        i = selectors[0]
        if i + 1 >= len(out) or out[i + 1] not in (index, gpu):
            raise ValueError('GPU selector no longer matches confirmed identity')
        out[i + 1] = selector
    return out


def main():
    try:
        args = guarded_args(sys.argv[1:], os.environ.get('GPU', ''), subprocess.run)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print('z170 V100 guard: refused nvidia-smi operation: ' + str(exc), file=sys.stderr)
        return 1
    os.execv(REAL, [REAL] + args)


if __name__ == '__main__':
    sys.exit(main())
