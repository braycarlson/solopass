import hashlib
import io
import itertools
import urllib.request

import uharfbuzz

from pathlib import Path

from fontTools.ttLib import TTFont, newTable
from fontTools.ttLib.tables._k_e_r_n import KernTable_format_0, table__k_e_r_n


ASSETS = Path(__file__).resolve().parent.parent / 'assets'
COMMIT = '7925f50f649b3813257faf2f4c0b381011f434f1'
DIGEST_LENGTH = 64
SOURCE_URL = f'https://raw.githubusercontent.com/googlefonts/atkinson-hyperlegible-next/{COMMIT}'

CODEPOINTS = (
    *range(0x20, 0x7F),
    0xB7,
    *range(0xDF, 0xF7),
    *range(0xF8, 0x100),
    0x2018,
    0x2019,
    0x2026,
)

FEATURES = (('calt', False), ('clig', False), ('dlig', False), ('kern', True), ('liga', False))

FONTS = (
    (
        'fonts/ttf/AtkinsonHyperlegibleNext-Medium.ttf',
        'dd50b08b3c560846097d23baaaf6a97ffa20dd077115d23c59df68083b9ea05e',
        'atkinson-hyperlegible-next-medium.ttf',
    ),
    (
        'fonts/ttf/AtkinsonHyperlegibleNext-Regular.ttf',
        '88ed5c31a71584c7772963b02d04bef1eb7e3d2e9c8b9cb204339b1f82cf432c',
        'atkinson-hyperlegible-next-regular.ttf',
    ),
    (
        'fonts/ttf/AtkinsonHyperlegibleNext-SemiBold.ttf',
        '8e2fff779f35ac25239656bb0f3b2bd35959a2009e3dd21a12141c3b9030362b',
        'atkinson-hyperlegible-next-semibold.ttf',
    ),
)

LAYOUT_TABLES = ('GDEF', 'GPOS', 'GSUB')

LICENSE = (
    'OFL.txt',
    'aca6a428580965d2297d1b718042dd427c2a9443ece3b0d02d758e161e0c4030',
    'atkinson-hyperlegible-next-license.txt',
)

PAIR_COUNT_MAX = (0xFFFF - 14) // 6
TRUETYPE_SIGNATURE = b'\x00\x01\x00\x00'


def main() -> None:
    for member, digest, name in FONTS:
        source = source_download(digest=digest, member=member)
        rebuilt = font_rebuild(source)
        target = ASSETS / name

        target.write_bytes(rebuilt)

    member, digest, name = LICENSE
    license_text = source_download(digest=digest, member=member)
    license_target = ASSETS / name

    license_target.write_bytes(license_text)


def source_download(*, digest: str, member: str) -> bytes:
    if len(digest) != DIGEST_LENGTH:
        message = f'A SHA-256 digest is {DIGEST_LENGTH} hex characters, not {digest!r}.'
        raise ValueError(message)

    if not member:
        message = 'A source member needs a path inside the repository.'
        raise ValueError(message)

    if member.startswith('/'):
        message = f'A source member is a path inside the repository, not {member!r}.'
        raise ValueError(message)

    url = f'{SOURCE_URL}/{member}'

    with urllib.request.urlopen(url, timeout=120) as response:
        data = response.read()

    found = hashlib.sha256(data).hexdigest()

    if found != digest:
        message = f'{member} hashed to {found}, not the pinned {digest}.'
        raise ValueError(message)

    return data


def font_kerning(data: bytes) -> dict[str, int]:
    if not data.startswith(TRUETYPE_SIGNATURE):
        message = f'The font data opens with {data[:4]!r}, not the TrueType version tag.'
        raise ValueError(message)

    blob = uharfbuzz.Blob(data)
    face = uharfbuzz.Face(blob)
    font = uharfbuzz.Font(face)

    present = [
        chr(codepoint)
        for codepoint in CODEPOINTS
        if font.get_nominal_glyph(codepoint) is not None
    ]

    return {
        left + right: font_kerning_pair(font, left + right)
        for left, right in itertools.product(present, repeat=2)
    }


def font_kerning_pair(font: uharfbuzz.Font, pair: str) -> int:
    if len(pair) != 2:
        message = f'A kerning pair is two characters, not {pair!r}.'
        raise ValueError(message)

    if any(font.get_nominal_glyph(ord(character)) is None for character in pair):
        message = f'The font maps no glyph to a character of {pair!r}.'
        raise ValueError(message)

    buffer = uharfbuzz.Buffer()
    buffer.direction = 'ltr'
    buffer.language = 'en'
    buffer.script = 'Latn'
    features = dict(FEATURES)

    buffer.add_str(pair)
    uharfbuzz.shape(font, buffer, features)

    expected = [font.get_nominal_glyph(ord(character)) for character in pair]
    shaped = [information.codepoint for information in buffer.glyph_infos]

    if shaped != expected:
        message = f'The pair {pair!r} shaped to the glyphs {shaped}, not {expected}.'
        raise ValueError(message)

    first, second = buffer.glyph_positions
    advance_first = font.get_glyph_h_advance(shaped[0])
    advance_second = font.get_glyph_h_advance(shaped[1])
    placement = first.x_advance + second.x_offset - advance_first
    total = first.x_advance + second.x_advance - advance_first - advance_second

    if placement != total:
        message = (
            f'The pair {pair!r} moves its second glyph {placement} units '
            f'but advances {total}.'
        )

        raise ValueError(message)

    return total


def font_rebuild(data: bytes) -> bytes:
    if not data.startswith(TRUETYPE_SIGNATURE):
        message = f'The font data opens with {data[:4]!r}, not the TrueType version tag.'
        raise ValueError(message)

    kerning = font_kerning(data)
    stream = io.BytesIO(data)
    font = TTFont(stream, recalcTimestamp=False)
    glyph_names = font.getBestCmap()

    pairs = {
        (glyph_names[ord(left)], glyph_names[ord(right)]): value
        for (left, right), value in kerning.items()
        if value != 0
    }

    if len(pairs) > PAIR_COUNT_MAX:
        message = f'The font kerns {len(pairs)} pairs and one subtable holds {PAIR_COUNT_MAX}.'
        raise ValueError(message)

    for tag in LAYOUT_TABLES:
        del font[tag]

    font['kern'] = kern_table(pairs)
    output = io.BytesIO()

    font.save(output)
    rebuilt = output.getvalue()

    if font_kerning(rebuilt) != kerning:
        message = 'The kern table does not reproduce the kerning HarfBuzz reads from GPOS.'
        raise ValueError(message)

    return rebuilt


def kern_table(pairs: dict[tuple[str, str], int]) -> table__k_e_r_n:
    if not pairs:
        message = 'A kern table needs at least one kerned pair.'
        raise ValueError(message)

    if len(pairs) > PAIR_COUNT_MAX:
        message = f'A format 0 kern subtable holds {PAIR_COUNT_MAX} pairs, not {len(pairs)}.'
        raise ValueError(message)

    subtable = KernTable_format_0()
    subtable.coverage = 1
    subtable.kernTable = pairs
    table = newTable('kern')
    table.kernTables = [subtable]
    table.version = 0

    return table


if __name__ == '__main__':
    main()
