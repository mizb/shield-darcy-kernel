"""Recover the module ABI from the public, digest-pinned 7.3.8 Shield FIT."""
import gzip
import hashlib
import io
from pathlib import Path
import re
import struct
import sys


def properties(blob):
    magic, total, start, strings, _, version, _, _, strings_size, nodes_size = struct.unpack_from('>10I', blob)
    stop = start + nodes_size
    assert magic == 0xd00dfeed and version >= 17 and 40 <= start <= stop <= total <= len(blob)
    assert 40 <= strings <= strings + strings_size <= total
    result, stack, pos = {}, [], start
    view = memoryview(blob)
    while pos + 4 <= stop:
        token, = struct.unpack_from('>I', blob, pos)
        pos += 4
        if token == 1:
            end = blob.index(b'\0', pos, stop)
            stack.append(blob[pos:end].decode('ascii'))
            pos = (end + 4) & ~3
            assert tuple(stack[1:]) not in result
            result[tuple(stack[1:])] = {}
        elif token == 2:
            stack.pop()
        elif token == 3:
            size, offset = struct.unpack_from('>II', blob, pos)
            pos += 8
            end = blob.index(b'\0', strings + offset, strings + strings_size)
            assert pos + size <= stop
            key = blob[strings + offset:end].decode('ascii')
            props = result[tuple(stack[1:])]
            assert key not in props
            props[key] = view[pos:pos + size]
            pos = (pos + size + 3) & ~3
        elif token == 4:
            continue
        elif token == 9:
            assert not stack
            return result
        else:
            raise ValueError(f'Unexpected FDT token {token}')
    raise ValueError('Incomplete FIT')


def load_inputs(fit):
    assert hashlib.sha256(fit).hexdigest() == '2414537af4bce4a197e463f3e2c98837526497e965d11435139e6095010cbbb9'
    nodes = properties(fit)
    default = bytes(nodes[('configurations',)]['default']).rstrip(b'\0').decode('ascii')
    choice = bytes(nodes[('configurations', default)]['kernel']).rstrip(b'\0').decode('ascii')
    props = nodes[('images', choice)]
    assert bytes(props['compression']).rstrip(b'\0') == b'gzip'
    with gzip.GzipFile(fileobj=io.BytesIO(props['data'])) as packed:
        image = packed.read(128 * 1024 * 1024 + 1)
    assert image[56:60] == b'ARM\x64' and len(image) <= 128 * 1024 * 1024
    start = image.index(b'IKCFG_ST\x1f\x8b') + 8
    end = image.index(b'IKCFG_ED', start)
    cfg = gzip.decompress(image[start:end])
    assert hashlib.sha256(cfg).hexdigest() == 'f5566a88c4953c8f0374cb3b1190ab28077f8308a4019817b5e917dbbf9a2c70'
    assert b'# CONFIG_MODVERSIONS is not set\n' in cfg

    # These are file offsets in the published Image, with no runtime addresses.
    ks, ke, fs, fe = 21617488, 21782236, 21782236, 21795965
    assert 0 < ks < ke == fs < fe <= len(image) and ke - ks == 12 * (fe - fs)

    def cstr(pos):
        assert 0 < pos < len(image)
        return image[pos:image.index(b'\0', pos, pos + 256)].decode('ascii')

    symvers = []
    for i, row in enumerate(range(ks, ke, 12)):
        _, n_relative, ns_relative = struct.unpack_from('<3i', image, row)
        name, ns = cstr(row + 4 + n_relative), cstr(row + 8 + ns_relative)
        assert re.fullmatch(r'[A-Za-z_][A-Za-z0-9_.]*', name)
        assert image[fs+i] in (0, 1) and all(32 < ord(ch) < 127 for ch in ns)
        kind = 'EXPORT_SYMBOL_GPL' if image[fs+i] else 'EXPORT_SYMBOL'
        symvers.append(f'0x00000000\t{name}\tvmlinux\t{kind}\t{ns}\n')
    symbols = ''.join(symvers).encode('ascii')
    assert hashlib.sha256(symbols).hexdigest() == '6d6f0a67c7051570854833caa40ae7a397586b8825cfd69df5b504d655094c4e'
    return cfg, symbols


if __name__ == '__main__':
    fit, dest = map(Path, sys.argv[1:])
    config, symvers = load_inputs(fit.read_bytes())
    dest.mkdir(parents=True, exist_ok=True)
    (dest / 'release.config').write_bytes(config)
    (dest / 'release.symvers').write_bytes(symvers)
    print('Verified public FIT configuration and all 13729 module exports')
