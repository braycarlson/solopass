from __future__ import annotations

import base64
import math
import re
import shutil
import subprocess
import tempfile
import xml.dom.minidom
import zipfile

from dataclasses import asdict, dataclass, replace
from pathlib import Path


ASSETS = Path(__file__).resolve().parent.parent / 'assets'
BRIDGE_ALPHA_MAX = 0.25
BROWSERS = ('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser')
CANVAS_CENTER = 128
CANVAS_SIZE = 256
COLOR_PATTERN = re.compile(r'#[0-9A-F]{6}')
COMPACT_SIZE = 16
EDGE_TOLERANCE_PIXELS = 1
GOLDEN_RATIO = (1 + math.sqrt(5)) / 2
GRADIENT_ID = 'solopass'
GROUNDS = (('dark', '#FFFFFF'), ('light', '#0A0A0A'))
HALF_TURN = f'rotate(180 {CANVAS_CENTER} {CANVAS_CENTER})'
ICON_SCALE = 0.85
INK_PATTERN = re.compile(r'#[0-9A-F]{6}|currentColor')
LABEL = 'solopass'

LADDER = (
    (16, 'compact', 2, 4, 1),
    (24, 'compact', 3, 6, 2),
    (32, 'compact', 4, 8, 2),
    (48, 'regular', 5, 10, 3),
    (64, 'regular', 7, 13, 4),
    (128, 'regular', 14, 25, 8),
    (256, 'regular', 27, 49, 17),
    (512, 'regular', 54, 98, 34),
)

LADDER_SIZES = frozenset(size for size, *_ in LADDER)
LOCKUP_GAP = 240
LOCKUP_MARK_HEIGHT = 1240
MAGICK = ('magick',)
MONO_GAP = 12
NOMINAL_SCALE = 0.1
PACK = ASSETS / 'solopass-asset-pack.zip'
PACK_DATE = (1980, 1, 1, 0, 0, 0)
PANEL_SIZES = (16, 22, 32)
PROBE_TOLERANCE = 3
PROGRAM_TIMEOUT_SECONDS = 120
RAMP_LOWER = ('#FFD9B8', '#FF9068', '#FF4F62', '#CE2268')
RAMP_OFFSETS = (0, 0.3, 0.68, 1)
RAMP_UPPER = ('#C6CBFF', '#7C86FF', '#4B45EE', '#3427C4')
RASTER_SCALE = 0.5
REFERENCE_INK = '#FFFFFF'
REFERENCE_MASK = '#000000'
REFERENCE_RMSE_MAX = 0.006
REFERENCE_SIZE = 512
SHADE_COLOR = '#14062E'
SHADE_SIZE_MIN = 48
SHADE_STOPS = ((0, 0.78), (0.35, 0.42), (0.7, 0.12), (1, 0))
STACK_GAP = 320
STACK_MARK_HEIGHT = 1900
SVG_NAMESPACE = 'http://www.w3.org/2000/svg'
TILE_COLOR_BOTTOM = '#0A0C12'
TILE_COLOR_TOP = '#171B26'
TILE_RADIUS = 56.25

TRAY = (
    ('busy', '#E9B04A', '#E9B04A'),
    ('connected', '#4CC38A', '#2B9A68'),
    ('disconnected', '#797B80', '#797B80'),
)

TRAY_SIZE = 32
WORDMARK_BASELINE_Y = 710
WORDMARK_MEANLINE_Y = 178
WORDMARK_SOURCE = ASSETS / 'solopass-wordmark-mono-outline.svg'
LEVELS_ICON = frozenset(f'icon-{size}' for size in LADDER_SIZES)
LEVELS = frozenset(['mark', 'mono', 'tray', *LEVELS_ICON])


@dataclass(frozen=True)
class Glyph:
    arm_height: float
    arm_overhang: float
    arm_rise: float
    bend_radius_inner: float
    bend_radius_outer: float
    gap_height: float
    leg_reach: float
    leg_width: float
    slope: float
    tip_radius: float

    def __post_init__(self) -> None:
        lengths = asdict(self)
        gap_height = lengths.pop('gap_height')

        for name, length in lengths.items():
            if length <= 0:
                message = f'A glyph needs a positive {name}, not {length}.'
                raise ValueError(message)

        if gap_height < 0:
            message = f'The gap between the leaves is zero or more, not {gap_height}.'
            raise ValueError(message)

        if self.leg_reach <= self.leg_width:
            message = f'A {self.leg_width} wide leg closes an opening of reach {self.leg_reach}.'
            raise ValueError(message)

        if self.arm_rise <= self.arm_height:
            message = f'A {self.arm_height} high arm closes an opening of rise {self.arm_rise}.'
            raise ValueError(message)

        lift = math.hypot(1, self.slope)
        blunt = lift - self.slope
        sharp = lift + self.slope
        arm_length = (2 * self.leg_reach + self.arm_overhang) * lift
        leg_height = 2 * self.arm_rise - self.arm_height - gap_height
        bend_inner = self.bend_radius_inner * blunt
        bend_outer = self.bend_radius_outer * blunt

        edges = (
            ('arm tip', self.arm_height, 2 * self.tip_radius * lift),
            ('inner side of a leg', leg_height - self.arm_height, bend_inner),
            ('outer side of a leg', leg_height, bend_outer),
            ('top of an arm', arm_length, bend_outer + self.tip_radius * sharp),
        )

        for name, length, taken in edges:
            if taken > length:
                message = f'The corners take {taken:.2f} of the {name}, which is {length:.2f} long.'
                raise ValueError(message)

        extent = max(glyph_extent(self))

        if extent > CANVAS_SIZE / 2:
            message = f'The glyph reaches {extent:.2f} from the center, past the canvas.'
            raise ValueError(message)


@dataclass(frozen=True)
class Layout:
    height: float
    mark_height: float
    mark_width: float
    mark_x: float
    mark_y: float
    text_height: float
    text_width: float
    text_x: float
    text_y: float
    width: float

    def __post_init__(self) -> None:
        if self.mark_height <= 0:
            message = f'A mark height must be positive, not {self.mark_height}.'
            raise ValueError(message)

        boxes = (
            ('mark', self.mark_x, self.mark_y, self.mark_width, self.mark_height),
            ('wordmark', self.text_x, self.text_y, self.text_width, self.text_height),
        )

        for name, left, top, width, height in boxes:
            right = left + width
            bottom = top + height

            if left < 0:
                message = f'The {name} starts at x {left}, left of the layout.'
                raise ValueError(message)

            if top < 0:
                message = f'The {name} starts at y {top}, above the layout.'
                raise ValueError(message)

            if right > self.width:
                message = f'The {name} reaches x {right}, past the {self.width} wide layout.'
                raise ValueError(message)

            if bottom > self.height:
                message = f'The {name} reaches y {bottom}, past the {self.height} tall layout.'
                raise ValueError(message)

        gap_x = self.text_x - self.mark_x - self.mark_width
        gap_y = self.text_y - self.mark_y - self.mark_height

        if max(gap_x, gap_y) < 0:
            message = 'The mark overlaps the wordmark.'
            raise ValueError(message)


@dataclass(frozen=True)
class Paint:
    lower: tuple[str, ...]
    shaded: bool
    upper: tuple[str, ...]

    def __post_init__(self) -> None:
        for ramp in (self.lower, self.upper):
            if len(ramp) not in {1, len(RAMP_OFFSETS)}:
                message = f'A leaf takes one color or {len(RAMP_OFFSETS)}, not {len(ramp)}.'
                raise ValueError(message)

            for color in ramp:
                if not COLOR_PATTERN.fullmatch(color):
                    message = f'A leaf is painted in uppercase hex colors, not {color!r}.'
                    raise ValueError(message)


@dataclass(frozen=True)
class Raster:
    height: int
    markup: str
    target: Path
    width: int

    def __post_init__(self) -> None:
        if self.width <= 0:
            message = f'{self.target.name} needs a positive width, not {self.width}.'
            raise ValueError(message)

        if self.height <= 0:
            message = f'{self.target.name} needs a positive height, not {self.height}.'
            raise ValueError(message)

        if self.target.suffix not in {'.png', '.rgba'}:
            message = f'{self.target.name} is neither a PNG nor raw RGBA.'
            raise ValueError(message)


@dataclass(frozen=True)
class Wordmark:
    height: float
    path: str
    width: float

    def __post_init__(self) -> None:
        if self.width <= 0:
            message = f'A wordmark width must be positive, not {self.width}.'
            raise ValueError(message)

        if self.height <= 0:
            message = f'A wordmark height must be positive, not {self.height}.'
            raise ValueError(message)

        if not self.path.startswith('M'):
            message = f'A wordmark outline opens with a moveto, not {self.path[:16]!r}.'
            raise ValueError(message)


def main() -> None:
    magick = program_path(MAGICK)
    glyphs = glyph_levels()
    wordmark = wordmark_read()
    vectors = vector_plan(glyphs, wordmark)
    rasters = raster_plan(glyphs, vectors)

    with tempfile.TemporaryDirectory() as directory:
        browser = program_path(BROWSERS)
        scratch = Path(directory)
        assets = scratch / 'assets'
        references = scratch / 'references'

        assets.mkdir()
        references.mkdir()
        reference_check(glyphs, browser=browser, magick=magick, scratch=references)
        raster_render(rasters, browser=browser, magick=magick, scratch=assets)

    for path, markup in vectors.items():
        path.write_text(markup, encoding='utf-8')

    ladder_validate(glyphs, magick=magick)

    colors = ASSETS / 'solopass-colors.md'
    colors_text = colors_markdown()

    colors.write_text(colors_text, encoding='utf-8')

    pictures = [raster.target for raster in rasters if raster.target.suffix == '.png']
    members = [*vectors, WORDMARK_SOURCE, *pictures]

    pack_write(members)


def arc_command(*, end: tuple[float, float], radius: float, sweep: int) -> str:
    if not all(math.isfinite(coordinate) for coordinate in end):
        message = f'An arc ends at a finite point, not {end}.'
        raise ValueError(message)

    if radius <= 0:
        message = f'An arc radius must be positive, not {radius}.'
        raise ValueError(message)

    if sweep not in {0, 1}:
        message = f'An arc sweep flag is 0 or 1, not {sweep}.'
        raise ValueError(message)

    size = number_text(radius)

    return f'A{size} {size} 0 0 {sweep} {point_text(end)}'


def colors_markdown() -> str:
    leaf = (
        'The mark is two identical leaves that hook together into one gate. The gradient on '
        'each leaf runs from the tip of its arm to the end of its leg, and each stop is listed '
        'with its offset.'
    )

    shade = (
        'The leg of each leaf darkens where it passes behind the other leaf. The shade is '
        f'`{SHADE_COLOR}` at an opacity of {number_text(SHADE_STOPS[0][1])}, and it fades out '
        f'before it reaches the arm. Icons smaller than {SHADE_SIZE_MIN} pixels have no shade.'
    )

    tray = (
        'The tray icon is the same mark in flat colors, without the tile. The colors show the '
        'state of the tunnel. A gap keeps the leaves apart, because two similar colors run '
        'together at the size of a tray icon.'
    )

    mono = (
        'A mono file without a ground fills each shape with `currentColor`, so an inline copy '
        'takes the color of the text around it. The mono mark leaves a gap between the leaves, '
        'because one color cannot show which leaf is in front.'
    )

    leaves = [
        ('Leaf', 'Stops'),
        ('Upper', ramp_text(RAMP_UPPER)),
        ('Lower', ramp_text(RAMP_LOWER)),
    ]

    uses = [
        ('Use', 'Color'),
        ('Top of the tile', f'`{TILE_COLOR_TOP}`'),
        ('Bottom of the tile', f'`{TILE_COLOR_BOTTOM}`'),
        *((f'Wordmark on {ground}', f'`{ink}`') for ground, ink in GROUNDS),
    ]

    states = [
        ('State', 'Upper leaf', 'Lower leaf'),
        *((state.capitalize(), f'`{upper}`', f'`{lower}`') for state, upper, lower in TRAY),
    ]

    blocks = [
        f'# {LABEL} colors',
        leaf,
        table_markdown(leaves),
        shade,
        table_markdown(uses),
        '## Tray',
        tray,
        table_markdown(states),
        '## Mono',
        mono,
    ]

    return '\n\n'.join(blocks) + '\n'


def color_channels(color: str) -> tuple[int, ...]:
    if not COLOR_PATTERN.fullmatch(color):
        message = f'A color is uppercase hex, not {color!r}.'
        raise ValueError(message)

    return tuple(int(color[index:index + 2], 16) for index in range(1, 7, 2))


def composition_markup(
    layout: Layout,
    *,
    glyph: Glyph,
    ink: str,
    mark: list[str],
    wordmark: Wordmark,
) -> str:
    if not INK_PATTERN.fullmatch(ink):
        message = f'A wordmark ink is an uppercase hex color or currentColor, not {ink!r}.'
        raise ValueError(message)

    if not mark:
        message = 'A composition needs a mark with at least one element.'
        raise ValueError(message)

    _, half_height = glyph_extent(glyph)
    scale = layout.mark_height / (2 * half_height)
    shift_x = layout.mark_x + layout.mark_width / 2 - CANVAS_CENTER * scale
    shift_y = layout.mark_y + layout.mark_height / 2 - CANVAS_CENTER * scale
    placement = f'translate({number_text(shift_x)} {number_text(shift_y)})'
    transform = f'{placement} scale({number_text(scale, places=4)})'
    text = f'translate({number_text(layout.text_x)} {number_text(layout.text_y)})'
    view_box = f'0 0 {number_text(layout.width)} {number_text(layout.height)}'

    body = [
        f'<g transform="{transform}">',
        *(f'    {element}' for element in mark),
        '</g>',
        f'<path transform="{text}" fill="{ink}" d="{wordmark.path}"/>',
    ]

    return svg_markup(
        body=body,
        height=layout.height * NOMINAL_SCALE,
        view_box=view_box,
        width=layout.width * NOMINAL_SCALE,
    )


def glyph_extent(glyph: Glyph) -> tuple[float, float]:
    half_width = glyph.leg_reach + glyph.arm_overhang
    rounding = glyph.tip_radius * (glyph.slope + math.hypot(1, glyph.slope) - 1)
    half_height = glyph.arm_rise + glyph.slope * half_width - rounding

    return half_width, half_height


def glyph_levels() -> dict[str, Glyph]:
    compact = {
        'arm_height': 40,
        'arm_rise': 64,
        'bend_radius_inner': 9.6,
        'bend_radius_outer': 41.6,
        'tip_radius': 7.2,
    }

    regular = {
        'arm_height': 32 * math.hypot(1, 1 / GOLDEN_RATIO),
        'arm_rise': 52.5,
        'bend_radius_inner': 14.4,
        'bend_radius_outer': 46.4,
        'tip_radius': 5.7,
    }

    tray = Glyph(
        arm_height=43.2,
        arm_overhang=16,
        arm_rise=76,
        bend_radius_inner=8,
        bend_radius_outer=41.6,
        gap_height=28,
        leg_reach=96,
        leg_width=48,
        slope=0.5,
        tip_radius=8,
    )

    mark = Glyph(
        **regular,
        arm_overhang=20,
        gap_height=0,
        leg_reach=58,
        leg_width=32,
        slope=1 / GOLDEN_RATIO,
    )

    drawings = {'compact': (compact, 0.5), 'regular': (regular, 1 / GOLDEN_RATIO)}
    levels = {'mark': mark, 'mono': replace(mark, gap_height=MONO_GAP), 'tray': tray}

    for size, drawing, leg_width, leg_reach, arm_overhang in LADDER:
        lengths, slope = drawings[drawing]
        pixel = CANVAS_SIZE / size

        levels[f'icon-{size}'] = Glyph(
            **{name: length * ICON_SCALE for name, length in lengths.items()},
            arm_overhang=arm_overhang * pixel,
            gap_height=0,
            leg_reach=leg_reach * pixel,
            leg_width=leg_width * pixel,
            slope=slope,
        )

    if levels.keys() != LEVELS:
        message = f'The glyph levels {sorted(levels)} differ from the plan {sorted(LEVELS)}.'
        raise ValueError(message)

    return levels


def gradient_elements(
    identifier: str,
    *,
    end: tuple[float, float],
    start: tuple[float, float],
    stops: list[str],
) -> list[str]:
    if not identifier:
        message = 'A gradient needs an id to be painted with.'
        raise ValueError(message)

    if len(stops) < 2:
        message = f'The gradient {identifier} needs two stops or more, not {len(stops)}.'
        raise ValueError(message)

    if start == end:
        message = f'The gradient {identifier} starts and ends at {start}.'
        raise ValueError(message)

    near = f'x1="{number_text(start[0])}" y1="{number_text(start[1])}"'
    far = f'x2="{number_text(end[0])}" y2="{number_text(end[1])}"'
    opening = f'<linearGradient id="{identifier}" gradientUnits="userSpaceOnUse" {near} {far}>'

    return [opening, *(f'    {stop}' for stop in stops), '</linearGradient>']


def icon_markup(glyph: Glyph, *, paint: Paint) -> str:
    body = [*tile_elements(), *mark_elements(glyph, paint=paint)]
    canvas = f'0 0 {CANVAS_SIZE} {CANVAS_SIZE}'

    return svg_markup(body=body, height=CANVAS_SIZE, view_box=canvas, width=CANVAS_SIZE)


def icon_validate(path: Path, *, glyph: Glyph, magick: str, paint: Paint, size: int) -> None:
    if not path.is_file():
        message = f'There is no icon at {path} to check.'
        raise FileNotFoundError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if size not in LADDER_SIZES:
        message = f'The ladder draws the sizes {sorted(LADDER_SIZES)}, not {size}.'
        raise ValueError(message)

    if path.suffix == '.png':
        extent = (CANVAS_SIZE / 2, CANVAS_SIZE / 2)
        opening_alpha = 1
        source = [str(path)]
    else:
        extent = glyph_extent(glyph)
        opening_alpha = 0
        source = ['-size', f'{size}x{size}', '-depth', '8', f'rgba:{path}']

    middle = size // 2
    probe = f'%[fx:p{{0,0}}.a] %[fx:p{{{middle},{middle}}}.a]'
    command = [magick, *source, '-format', probe, 'info:']
    fields = program_read(command).split()

    if len(fields) != 2:
        message = f'magick described {path.name} as {fields}, not two alphas.'
        raise ValueError(message)

    corner, center = (float(field) for field in fields)

    if corner > PROBE_TOLERANCE / 255:
        message = f'{path.name} has corner alpha {corner}, so its ground is not transparent.'
        raise ValueError(message)

    if abs(center - opening_alpha) > PROBE_TOLERANCE / 255:
        message = f'{path.name} has alpha {center} in its opening, not {opening_alpha}.'
        raise ValueError(message)

    name = path.name

    icon_validate_edges(source, extent=extent, magick=magick, name=name, size=size)
    icon_validate_leaves(source, glyph=glyph, magick=magick, name=name, paint=paint, size=size)


def icon_validate_edges(
    source: list[str],
    *,
    extent: tuple[float, float],
    magick: str,
    name: str,
    size: int,
) -> None:
    if not source:
        message = 'An edge check needs an image to read.'
        raise ValueError(message)

    if min(extent) <= 0:
        message = f'An edge check needs a drawing that covers an area, not {extent}.'
        raise ValueError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not name:
        message = 'An edge check names the image it reads.'
        raise ValueError(message)

    if size not in LADDER_SIZES:
        message = f'The ladder draws the sizes {sorted(LADDER_SIZES)}, not {size}.'
        raise ValueError(message)

    command = [magick, *source, '-alpha', 'extract', '-threshold', '50%', '-format', '%@', 'info:']
    output = program_read(command).strip()
    fields = output.split('+')

    if len(fields) != 3:
        message = f'magick trimmed {name} to {output!r}, not to a WxH+X+Y box.'
        raise ValueError(message)

    box, left, top = fields
    width, height = box.split('x')
    half_width, half_height = extent
    scale = size / CANVAS_SIZE

    edges = {
        'left': (int(left), (CANVAS_CENTER - half_width) * scale),
        'top': (int(top), (CANVAS_CENTER - half_height) * scale),
        'right': (int(left) + int(width), (CANVAS_CENTER + half_width) * scale),
        'bottom': (int(top) + int(height), (CANVAS_CENTER + half_height) * scale),
    }

    for edge, (measured, expected) in edges.items():
        if abs(measured - expected) > EDGE_TOLERANCE_PIXELS:
            message = f'{name} has its {edge} edge at {measured} px, not {expected:.2f} px.'
            raise ValueError(message)


def icon_validate_leaves(
    source: list[str],
    *,
    glyph: Glyph,
    magick: str,
    name: str,
    paint: Paint,
    size: int,
) -> None:
    if not source:
        message = 'A color check needs an image to read.'
        raise ValueError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not name:
        message = 'A color check names the image it reads.'
        raise ValueError(message)

    if size not in LADDER_SIZES:
        message = f'The ladder draws the sizes {sorted(LADDER_SIZES)}, not {size}.'
        raise ValueError(message)

    left, top = probe_pixel(glyph, size=size)
    right = size - 1 - left
    bottom = size - 1 - top
    probe = f'%[hex:p{{{left},{top}}}] %[hex:p{{{right},{bottom}}}]'
    command = [magick, *source, '-format', probe, 'info:']
    fields = program_read(command).split()

    if len(fields) != 2:
        message = f'magick described {name} as {fields}, not two colors.'
        raise ValueError(message)

    scale = CANVAS_SIZE / size
    start, end = leaf_axis(glyph)
    run_x = end[0] - start[0]
    run_y = end[1] - start[1]
    walk_x = (left + 0.5) * scale - start[0]
    walk_y = (top + 0.5) * scale - start[1]
    amount = (walk_x * run_x + walk_y * run_y) / (run_x**2 + run_y**2)
    ramps = (paint.upper, paint.lower)

    for pixel, ramp in zip(fields, ramps, strict=True):
        expected = ramp_color(ramp, amount=amount)

        if not pixel_matches(pixel, expected=expected):
            message = f'{name} paints a leaf {pixel} where its paint gives {expected}.'
            raise ValueError(message)


def ladder_validate(glyphs: dict[str, Glyph], *, magick: str) -> None:
    if glyphs.keys() != LEVELS:
        message = f'The glyph levels {sorted(glyphs)} differ from the plan {sorted(LEVELS)}.'
        raise ValueError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    for size, *_ in LADDER:
        glyph = glyphs[f'icon-{size}']
        icon = ASSETS / f'solopass-icon-on-dark-{size}.png'
        paint = paint_icon(size)

        icon_validate(icon, glyph=glyph, magick=magick, paint=paint, size=size)

    for state, upper, lower in TRAY:
        pixmap = ASSETS / f'{state}.rgba'
        paint = Paint(lower=(lower,), shaded=False, upper=(upper,))

        icon_validate(pixmap, glyph=glyphs['tray'], magick=magick, paint=paint, size=TRAY_SIZE)
        tray_validate_gap(pixmap, magick=magick)


def layout_lockup(glyph: Glyph, wordmark: Wordmark) -> Layout:
    if not 0 < WORDMARK_MEANLINE_Y < WORDMARK_BASELINE_Y < wordmark.height:
        message = (
            f'The wordmark lines at y {WORDMARK_MEANLINE_Y} and {WORDMARK_BASELINE_Y} '
            f'fall outside its {wordmark.height} tall box.'
        )

        raise ValueError(message)

    axis = (WORDMARK_MEANLINE_Y + WORDMARK_BASELINE_Y) / 2
    half_width, half_height = glyph_extent(glyph)
    mark_width = LOCKUP_MARK_HEIGHT * half_width / half_height
    mark_top = axis - LOCKUP_MARK_HEIGHT / 2
    top = min(0, mark_top)
    bottom = max(wordmark.height, mark_top + LOCKUP_MARK_HEIGHT)

    return Layout(
        height=bottom - top,
        mark_height=LOCKUP_MARK_HEIGHT,
        mark_width=mark_width,
        mark_x=0,
        mark_y=mark_top - top,
        text_height=wordmark.height,
        text_width=wordmark.width,
        text_x=mark_width + LOCKUP_GAP,
        text_y=-top,
        width=mark_width + LOCKUP_GAP + wordmark.width,
    )


def layout_stack(glyph: Glyph, wordmark: Wordmark) -> Layout:
    half_width, half_height = glyph_extent(glyph)
    mark_width = STACK_MARK_HEIGHT * half_width / half_height
    width = max(wordmark.width, mark_width)

    return Layout(
        height=STACK_MARK_HEIGHT + STACK_GAP + wordmark.height,
        mark_height=STACK_MARK_HEIGHT,
        mark_width=mark_width,
        mark_x=(width - mark_width) / 2,
        mark_y=0,
        text_height=wordmark.height,
        text_width=wordmark.width,
        text_x=(width - wordmark.width) / 2,
        text_y=STACK_MARK_HEIGHT + STACK_GAP,
        width=width,
    )


def leaf_axis(glyph: Glyph) -> tuple[tuple[float, float], tuple[float, float]]:
    far = glyph.leg_reach + glyph.arm_overhang
    leg_end = glyph.arm_rise - glyph.arm_height - glyph.gap_height
    middle = glyph.leg_width / 2 - glyph.leg_reach
    start = leaf_point(glyph, offset=-glyph.arm_rise, x=far)
    end = leaf_point(glyph, offset=leg_end + glyph.slope * glyph.leg_width / 2, x=middle)

    return start, end


def leaf_outline(glyph: Glyph) -> str:
    far = glyph.leg_reach + glyph.arm_overhang
    inner = glyph.leg_width - glyph.leg_reach
    outer = -glyph.leg_reach
    arm_top = -glyph.arm_rise
    arm_end = arm_top + glyph.arm_height
    leg_end = -arm_end - glyph.gap_height
    lift = math.hypot(1, glyph.slope)
    blunt = lift - glyph.slope
    bend_inner = glyph.bend_radius_inner * blunt
    bend_outer = glyph.bend_radius_outer * blunt
    tip_blunt = glyph.tip_radius * blunt
    tip_sharp = glyph.tip_radius * (lift + glyph.slope)
    start = leaf_point(glyph, offset=leg_end, x=outer)
    commands = [f'M{point_text(start)}']

    steps = (
        (0, 0, outer, arm_top + bend_outer),
        (glyph.bend_radius_outer, 1, outer + bend_outer / lift, arm_top),
        (0, 0, far - tip_sharp / lift, arm_top),
        (glyph.tip_radius, 1, far, arm_top + tip_sharp),
        (0, 0, far, arm_end - tip_blunt),
        (glyph.tip_radius, 1, far - tip_blunt / lift, arm_end),
        (0, 0, inner + bend_inner / lift, arm_end),
        (glyph.bend_radius_inner, 0, inner, arm_end + bend_inner),
        (0, 0, inner, leg_end),
    )

    for radius, sweep, x, offset in steps:
        end = leaf_point(glyph, offset=offset, x=x)

        if radius == 0:
            command = f'L{point_text(end)}'
        else:
            command = arc_command(end=end, radius=radius, sweep=sweep)

        commands.append(command)

    return ''.join(commands) + 'Z'


def leaf_point(glyph: Glyph, *, offset: float, x: float) -> tuple[float, float]:
    if not math.isfinite(offset):
        message = f'A leaf point lies a finite distance below the slant, not {offset}.'
        raise ValueError(message)

    if not math.isfinite(x):
        message = f'A leaf point lies at a finite x, not {x}.'
        raise ValueError(message)

    return CANVAS_CENTER + x, CANVAS_CENTER + offset - glyph.slope * x


def mark_elements(glyph: Glyph, *, paint: Paint) -> list[str]:
    outline = leaf_outline(glyph)
    start, end = leaf_axis(glyph)
    leaves = (('upper', paint.upper, ''), ('lower', paint.lower, f' transform="{HALF_TURN}"'))
    shade = f'{GRADIENT_ID}-shade'
    gradients = []
    shapes = []

    for name, ramp, transform in leaves:
        if len(ramp) == 1:
            fill = ramp[0]
        else:
            identifier = f'{GRADIENT_ID}-{name}'
            fill = f'url(#{identifier})'
            pairs = zip(RAMP_OFFSETS, ramp, strict=True)
            stops = [stop_element(color, offset=offset) for offset, color in pairs]
            gradient = gradient_elements(identifier, end=end, start=start, stops=stops)

            gradients.extend(gradient)

        shapes.append(f'<path{transform} fill="{fill}" d="{outline}"/>')

        if paint.shaded:
            shapes.append(f'<path{transform} fill="url(#{shade})" d="{outline}"/>')

    if paint.shaded:
        start, end = shade_axis(glyph)
        stops = [stop_element(SHADE_COLOR, offset=at, opacity=by) for at, by in SHADE_STOPS]
        gradient = gradient_elements(shade, end=end, start=start, stops=stops)

        gradients.extend(gradient)

    if not gradients:
        return shapes

    return ['<defs>', *(f'    {line}' for line in gradients), '</defs>', *shapes]


def mark_mono_elements(glyph: Glyph) -> list[str]:
    if glyph.gap_height == 0:
        message = 'A mono mark needs a gap, or its two leaves run together.'
        raise ValueError(message)

    leaf = f'fill="currentColor" d="{leaf_outline(glyph)}"'

    return [f'<path {leaf}/>', f'<path transform="{HALF_TURN}" {leaf}/>']


def number_text(value: float, *, places: int = 2) -> str:
    if not math.isfinite(value):
        message = f'SVG markup carries finite numbers, not {value}.'
        raise ValueError(message)

    if places < 1:
        message = f'A number keeps at least one decimal place before trimming, not {places}.'
        raise ValueError(message)

    text = f'{value:.{places}f}'.rstrip('0').rstrip('.')

    return '0' if text == '-0' else text


def pack_validate(ordered: list[Path]) -> None:
    if not ordered:
        message = 'A pack holds at least one file.'
        raise ValueError(message)

    with zipfile.ZipFile(PACK) as archive:
        broken = archive.testzip()
        names = archive.namelist()
        contents = {name: archive.read(name) for name in names}

    expected = [path.name for path in ordered]

    if broken is not None:
        message = f'{PACK.name} fails its CRC check at {broken}.'
        raise ValueError(message)

    if names != expected:
        message = f'{PACK.name} holds {names}, not {expected}.'
        raise ValueError(message)

    for path in ordered:
        if contents[path.name] != path.read_bytes():
            message = f'{PACK.name} carries a {path.name} that differs from the file on disk.'
            raise ValueError(message)


def pack_write(members: list[Path]) -> None:
    if not members:
        message = 'A pack holds at least one file.'
        raise ValueError(message)

    pictures = sorted(path for path in members if path.suffix == '.png')
    vectors = sorted(path for path in members if path.suffix == '.svg')
    ordered = [*vectors, *pictures]
    names = {path.name for path in ordered}

    if len(ordered) != len(members):
        message = f'The pack carries only SVG and PNG files, not {sorted(members)}.'
        raise ValueError(message)

    if len(names) != len(ordered):
        message = f'The pack names a file more than once: {sorted(path.name for path in ordered)}.'
        raise ValueError(message)

    with zipfile.ZipFile(PACK, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for path in ordered:
            data = path.read_bytes()
            member = zipfile.ZipInfo(path.name, date_time=PACK_DATE)
            member.compress_type = zipfile.ZIP_DEFLATED
            member.external_attr = 0o644 << 16

            archive.writestr(member, data)

    pack_validate(ordered)


def paint_icon(size: int) -> Paint:
    if size not in LADDER_SIZES:
        message = f'The ladder draws the sizes {sorted(LADDER_SIZES)}, not {size}.'
        raise ValueError(message)

    return Paint(lower=RAMP_LOWER, shaded=size >= SHADE_SIZE_MIN, upper=RAMP_UPPER)


def pixel_matches(pixel: str, *, expected: tuple[int, ...]) -> bool:
    if len(pixel) != 8:
        message = f'A pixel reads as eight hex digits of RGBA, not {pixel!r}.'
        raise ValueError(message)

    if len(expected) != 3:
        message = f'A paint gives three channels, not {expected}.'
        raise ValueError(message)

    channels = [int(pixel[index:index + 2], 16) for index in range(0, 8, 2)]
    pairs = zip(channels[:3], expected, strict=True)
    close = all(abs(seen - wanted) <= PROBE_TOLERANCE for seen, wanted in pairs)
    opaque = channels[3] == 255

    return opaque and close


def point_text(point: tuple[float, float]) -> str:
    if not all(math.isfinite(coordinate) for coordinate in point):
        message = f'SVG markup carries finite points, not {point}.'
        raise ValueError(message)

    return f'{number_text(point[0])} {number_text(point[1])}'


def probe_pixel(glyph: Glyph, *, size: int) -> tuple[int, int]:
    if size not in LADDER_SIZES:
        message = f'The ladder draws the sizes {sorted(LADDER_SIZES)}, not {size}.'
        raise ValueError(message)

    scale = CANVAS_SIZE / size
    pixels = []

    for left in range(size * 3 // 8, size * 5 // 8):
        x = (left + 0.5) * scale - CANVAS_CENTER
        _, middle = leaf_point(glyph, offset=glyph.arm_height / 2 - glyph.arm_rise, x=x)
        top = int(middle / scale)
        distance = abs((top + 0.5) * scale - middle)
        pixel = (distance, left, top)

        pixels.append(pixel)

    _, left, top = min(pixels)

    return left, top


def program_check(result: subprocess.CompletedProcess[str]) -> None:
    if result.returncode != 0:
        message = (
            f'{result.args[0]} exited with status {result.returncode}: '
            f'{result.stderr.strip()}'
        )

        raise RuntimeError(message)


def program_path(names: tuple[str, ...]) -> str:
    if not names:
        message = 'A program search needs at least one name.'
        raise ValueError(message)

    for name in names:
        path = shutil.which(name)

        if path is not None:
            return path

    message = f'None of {", ".join(names)} is on PATH.'
    raise FileNotFoundError(message)


def program_read(command: list[str]) -> str:
    if not command:
        message = 'A program command needs at least the program path.'
        raise ValueError(message)

    result = subprocess.run(
        command,
        capture_output=True,
        check=False,
        errors='replace',
        text=True,
        timeout=PROGRAM_TIMEOUT_SECONDS,
    )

    program_check(result)

    return result.stdout


def program_run(command: list[str]) -> None:
    if not command:
        message = 'A program command needs at least the program path.'
        raise ValueError(message)

    result = subprocess.run(
        command,
        check=False,
        errors='replace',
        stderr=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        text=True,
        timeout=PROGRAM_TIMEOUT_SECONDS,
    )

    program_check(result)


def ramp_color(ramp: tuple[str, ...], *, amount: float) -> tuple[int, ...]:
    if len(ramp) not in {1, len(RAMP_OFFSETS)}:
        message = f'A leaf takes one color or {len(RAMP_OFFSETS)}, not {len(ramp)}.'
        raise ValueError(message)

    if not 0 <= amount <= 1:
        message = f'A gradient runs from 0 to 1, so it has no color at {amount}.'
        raise ValueError(message)

    if len(ramp) == 1:
        return color_channels(ramp[0])

    index = max(place for place, offset in enumerate(RAMP_OFFSETS[:-1]) if offset <= amount)
    near, far = RAMP_OFFSETS[index:index + 2]
    share = (amount - near) / (far - near)
    low, high = (color_channels(color) for color in ramp[index:index + 2])

    return tuple(round(a + (b - a) * share) for a, b in zip(low, high, strict=True))


def ramp_text(ramp: tuple[str, ...]) -> str:
    if len(ramp) != len(RAMP_OFFSETS):
        message = f'A gradient takes {len(RAMP_OFFSETS)} colors, not {len(ramp)}.'
        raise ValueError(message)

    pairs = zip(RAMP_OFFSETS, ramp, strict=True)

    return ', '.join(f'`{color}` at {number_text(offset)}' for offset, color in pairs)


def raster_crop(raster: Raster, *, magick: str, offset: int, screenshot: Path) -> None:
    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if offset < 0:
        message = f'A crop starts at a row of zero or more, not {offset}.'
        raise ValueError(message)

    if not screenshot.is_file():
        message = f'There is no screenshot at {screenshot} to crop.'
        raise FileNotFoundError(message)

    if raster.target.suffix == '.png':
        output = f'PNG32:{raster.target}'
    else:
        output = f'rgba:{raster.target}'

    command = [
        magick,
        str(screenshot),
        '-crop',
        f'{raster.width}x{raster.height}+0+{offset}',
        '+repage',
        '-strip',
        '-depth',
        '8',
        '-define',
        'png:exclude-chunks=date,time',
        output,
    ]

    program_run(command)


def raster_page(rasters: list[Raster]) -> str:
    if not rasters:
        message = 'A page needs at least one raster.'
        raise ValueError(message)

    images = []
    offset = 0

    for raster in rasters:
        encoded = base64.b64encode(raster.markup.encode()).decode()
        size = f'width: {raster.width}px; height: {raster.height}px'
        style = f'position: absolute; left: 0; top: {offset}px; {size}'
        image = f'<img src="data:image/svg+xml;base64,{encoded}" style="{style}">'

        images.append(image)
        offset += raster.height

    body = ''.join(images)
    head = '<head><style>body { margin: 0; }</style></head>'

    return f'<!doctype html><html>{head}<body>{body}</body></html>\n'


def raster_plan(glyphs: dict[str, Glyph], vectors: dict[Path, str]) -> list[Raster]:
    if glyphs.keys() != LEVELS:
        message = f'The glyph levels {sorted(glyphs)} differ from the plan {sorted(LEVELS)}.'
        raise ValueError(message)

    if not vectors:
        message = 'A raster plan needs the vector files it draws from.'
        raise ValueError(message)

    canvas = f'0 0 {CANVAS_SIZE} {CANVAS_SIZE}'
    rasters = []

    for size, *_ in LADDER:
        paint = paint_icon(size)
        markup = icon_markup(glyphs[f'icon-{size}'], paint=paint)
        target = ASSETS / f'solopass-icon-on-dark-{size}.png'
        raster = Raster(height=size, markup=markup, target=target, width=size)

        rasters.append(raster)

    for state, upper, lower in TRAY:
        paint = Paint(lower=(lower,), shaded=False, upper=(upper,))
        body = mark_elements(glyphs['tray'], paint=paint)
        markup = svg_markup(body=body, height=CANVAS_SIZE, view_box=canvas, width=CANVAS_SIZE)
        target = ASSETS / f'{state}.rgba'
        raster = Raster(height=TRAY_SIZE, markup=markup, target=target, width=TRAY_SIZE)

        rasters.append(raster)

    for form in ('lockup', 'stack'):
        for ground, _ in GROUNDS:
            markup = vectors[ASSETS / f'solopass-{form}-outline-on-{ground}.svg']
            target = ASSETS / f'solopass-{form}-on-{ground}.png'
            _, _, width, height = view_box_read(markup)

            raster = Raster(
                height=round(height * RASTER_SCALE),
                markup=markup,
                target=target,
                width=round(width * RASTER_SCALE),
            )

            rasters.append(raster)

    return rasters


def raster_render(rasters: list[Raster], *, browser: str, magick: str, scratch: Path) -> None:
    if not rasters:
        message = 'A render needs at least one raster.'
        raise ValueError(message)

    if shutil.which(browser) is None:
        message = f'{browser} is not an executable program.'
        raise FileNotFoundError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not scratch.is_dir():
        message = f'There is no scratch directory at {scratch} to render in.'
        raise FileNotFoundError(message)

    page = scratch / 'page.html'
    profile = scratch / 'profile'
    screenshot = scratch / 'page.png'
    width = max(raster.width for raster in rasters)
    height = sum(raster.height for raster in rasters)
    html = raster_page(rasters)

    page.write_text(html, encoding='utf-8')

    command = [
        browser,
        '--headless=new',
        '--disable-gpu',
        '--hide-scrollbars',
        '--force-device-scale-factor=1',
        '--default-background-color=00000000',
        f'--user-data-dir={profile}',
        f'--window-size={width},{height}',
        f'--screenshot={screenshot}',
        page.as_uri(),
    ]

    program_run(command)

    if not screenshot.is_file():
        message = f'{browser} exited cleanly but wrote no screenshot to {screenshot}.'
        raise RuntimeError(message)

    offset = 0

    for raster in rasters:
        raster_crop(raster, magick=magick, offset=offset, screenshot=screenshot)
        raster_validate(raster, magick=magick)
        offset += raster.height


def raster_validate(raster: Raster, *, magick: str) -> None:
    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not raster.target.is_file():
        message = f'There is no rendered image at {raster.target} to check.'
        raise FileNotFoundError(message)

    if raster.target.suffix == '.rgba':
        expected = raster.width * raster.height * 4
        actual = raster.target.stat().st_size

        if actual != expected:
            message = f'{raster.target.name} holds {actual} bytes, not {expected}.'
            raise ValueError(message)

        return

    command = [magick, str(raster.target), '-format', '%w %h', 'info:']
    fields = program_read(command).split()
    expected_fields = [str(raster.width), str(raster.height)]

    if fields != expected_fields:
        measured = ' x '.join(fields)
        message = f'{raster.target.name} measures {measured}, not {raster.width} x {raster.height}.'
        raise ValueError(message)


def reference_box(
    glyph: Glyph,
    *,
    bottom: float = CANVAS_SIZE,
    color: str = REFERENCE_INK,
    left: float = -CANVAS_SIZE,
    radius: float = 0,
    right: float = CANVAS_SIZE,
    top: float = -CANVAS_SIZE,
) -> str:
    if color not in {REFERENCE_INK, REFERENCE_MASK}:
        message = f'A reference is drawn in {REFERENCE_INK} or {REFERENCE_MASK}, not {color!r}.'
        raise ValueError(message)

    if radius < 0:
        message = f'A corner radius is zero or more, not {radius}.'
        raise ValueError(message)

    inset = radius * math.hypot(1, glyph.slope)

    if left + radius >= right - radius:
        message = f'A box from x {left} to {right} has no room for corners of {radius}.'
        raise ValueError(message)

    if top + inset >= bottom - inset:
        message = f'A box from offset {top} to {bottom} has no room for corners of {radius}.'
        raise ValueError(message)

    corners = (
        (left + radius, top + inset),
        (right - radius, top + inset),
        (right - radius, bottom - inset),
        (left + radius, bottom - inset),
    )

    points = [leaf_point(glyph, offset=offset, x=x) for x, offset in corners]
    path = 'L'.join(point_text(point) for point in points)
    stroke = f'stroke="{color}" stroke-width="{number_text(2 * radius)}" stroke-linejoin="round"'

    return f'<path fill="{color}" {stroke} d="M{path}Z"/>'


def reference_check(
    glyphs: dict[str, Glyph],
    *,
    browser: str,
    magick: str,
    scratch: Path,
) -> None:
    if glyphs.keys() != LEVELS:
        message = f'The glyph levels {sorted(glyphs)} differ from the plan {sorted(LEVELS)}.'
        raise ValueError(message)

    if shutil.which(browser) is None:
        message = f'{browser} is not an executable program.'
        raise FileNotFoundError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not scratch.is_dir():
        message = f'There is no scratch directory at {scratch} to render in.'
        raise FileNotFoundError(message)

    canvas = f'0 0 {CANVAS_SIZE} {CANVAS_SIZE}'
    ink = Paint(lower=(REFERENCE_INK,), shaded=False, upper=(REFERENCE_INK,))
    size = REFERENCE_SIZE
    jobs = []
    pairs = []

    for name, glyph in glyphs.items():
        outlined = scratch / f'{name}-outlined.png'
        stroked = scratch / f'{name}-stroked.png'
        body = mark_elements(glyph, paint=ink)
        outlined_markup = svg_markup(body=body, height=size, view_box=canvas, width=size)
        stroked_markup = reference_markup(glyph)
        outlined_raster = Raster(height=size, markup=outlined_markup, target=outlined, width=size)
        stroked_raster = Raster(height=size, markup=stroked_markup, target=stroked, width=size)
        pair = (outlined, stroked)

        jobs.append(outlined_raster)
        jobs.append(stroked_raster)
        pairs.append(pair)

    raster_render(jobs, browser=browser, magick=magick, scratch=scratch)

    for outlined, stroked in pairs:
        reference_compare(magick=magick, outlined=outlined, stroked=stroked)


def reference_compare(*, magick: str, outlined: Path, stroked: Path) -> None:
    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    if not outlined.is_file():
        message = f'There is no outlined render at {outlined} to compare.'
        raise FileNotFoundError(message)

    if not stroked.is_file():
        message = f'There is no stroked render at {stroked} to compare.'
        raise FileNotFoundError(message)

    command = [magick, 'compare', '-metric', 'RMSE', str(stroked), str(outlined), 'null:']

    result = subprocess.run(
        command,
        capture_output=True,
        check=False,
        errors='replace',
        text=True,
        timeout=PROGRAM_TIMEOUT_SECONDS,
    )

    report = result.stderr.strip()

    if result.returncode not in {0, 1}:
        message = f'magick compare exited with status {result.returncode}: {report}'
        raise RuntimeError(message)

    opening = report.find('(')
    closing = report.find(')')

    if opening < 0:
        message = f'magick compare reported {report!r}, not an RMSE with its normalized value.'
        raise ValueError(message)

    if closing < opening:
        message = f'magick compare reported {report!r}, not an RMSE with its normalized value.'
        raise ValueError(message)

    error = float(report[opening + 1:closing])

    if error > REFERENCE_RMSE_MAX:
        message = (
            f'{outlined.name} differs from its stroked reference by {error} RMSE, '
            f'past the {REFERENCE_RMSE_MAX} limit.'
        )

        raise ValueError(message)


def reference_markup(glyph: Glyph) -> str:
    far = glyph.leg_reach + glyph.arm_overhang
    inner = glyph.leg_width - glyph.leg_reach
    outer = -glyph.leg_reach
    arm_top = -glyph.arm_rise
    arm_end = arm_top + glyph.arm_height
    leg_end = -arm_end - glyph.gap_height
    arm = reference_box(glyph, bottom=arm_end, radius=glyph.tip_radius, right=far, top=arm_top)
    behind = reference_box(glyph, right=far - 2 * glyph.tip_radius)
    bend = reference_box(glyph, left=outer, radius=glyph.bend_radius_outer, top=arm_top)

    opening = reference_box(
        glyph,
        color=REFERENCE_MASK,
        left=inner,
        radius=glyph.bend_radius_inner,
        top=arm_end,
    )

    canvas = f'0 0 {CANVAS_SIZE} {CANVAS_SIZE}'
    frame = f'width="{CANVAS_SIZE}" height="{CANVAS_SIZE}"'
    mask = f'maskUnits="userSpaceOnUse" x="0" y="0" {frame}'

    body = [
        '<defs>',
        f'    <mask id="bend" {mask}>{bend}{opening}</mask>',
        f'    <mask id="tip" {mask}>{behind}{arm}</mask>',
        f'    <clipPath id="leg">{reference_box(glyph, bottom=leg_end)}</clipPath>',
        '</defs>',
    ]

    for transform in ('', f' transform="{HALF_TURN}"'):
        leaf = f'<rect {frame} fill="{REFERENCE_INK}" mask="url(#bend)"/>'

        body.append(f'<g{transform} clip-path="url(#leg)"><g mask="url(#tip)">{leaf}</g></g>')

    return svg_markup(body=body, height=CANVAS_SIZE, view_box=canvas, width=CANVAS_SIZE)


def shade_axis(glyph: Glyph) -> tuple[tuple[float, float], tuple[float, float]]:
    arm_end = glyph.arm_height - glyph.arm_rise
    leg_end = -arm_end - glyph.gap_height
    middle = glyph.leg_width / 2 - glyph.leg_reach
    left, top = leaf_point(glyph, offset=leg_end, x=middle)
    share = (leg_end - arm_end) / (1 + glyph.slope**2)
    start = (left, top)
    end = (left - share * glyph.slope, top - share)

    return start, end


def stop_element(color: str, *, offset: float, opacity: float = 1) -> str:
    if not color.startswith('#'):
        message = f'A gradient stop takes a hex color, not {color!r}.'
        raise ValueError(message)

    if not 0 <= offset <= 1:
        message = f'A gradient stop has an offset from 0 to 1, not {offset}.'
        raise ValueError(message)

    if not 0 <= opacity <= 1:
        message = f'A gradient stop has an opacity from 0 to 1, not {opacity}.'
        raise ValueError(message)

    stop = f'<stop offset="{number_text(offset)}" stop-color="{color}"'

    if opacity == 1:
        return f'{stop}/>'

    return f'{stop} stop-opacity="{number_text(opacity)}"/>'


def svg_markup(*, body: list[str], height: float, view_box: str, width: float) -> str:
    if not body:
        message = 'An SVG document needs at least one element.'
        raise ValueError(message)

    if height <= 0:
        message = f'An SVG document has a positive height, not {height}.'
        raise ValueError(message)

    if len(view_box.split()) != 4:
        message = f'An SVG viewBox carries four numbers, not {view_box!r}.'
        raise ValueError(message)

    if width <= 0:
        message = f'An SVG document has a positive width, not {width}.'
        raise ValueError(message)

    size = f'width="{number_text(width)}" height="{number_text(height)}"'
    label = f'role="img" aria-label="{LABEL}"'
    root = f'<svg xmlns="{SVG_NAMESPACE}" {size} viewBox="{view_box}" {label}>'
    children = [f'    {line}' for line in body]
    lines = [root, f'    <title>{LABEL}</title>', *children, '</svg>']
    markup = '\n'.join(lines) + '\n'

    svg_validate(markup)

    return markup


def svg_validate(markup: str) -> None:
    if not markup.startswith('<svg '):
        message = f'An SVG document opens with an svg element, not {markup[:16]!r}.'
        raise ValueError(message)

    document = xml.dom.minidom.parseString(markup)
    root = document.documentElement
    namespace = root.getAttribute('xmlns')
    elements = document.getElementsByTagName('*')
    named = [element for element in elements if element.hasAttribute('id')]
    identifiers = [element.getAttribute('id') for element in named]
    references = set(re.findall(r'url\(#([^)]+)\)', markup))
    missing = references - set(identifiers)

    if root.tagName != 'svg':
        message = f'An SVG document opens with <{root.tagName}>, not <svg>.'
        raise ValueError(message)

    if namespace != SVG_NAMESPACE:
        message = f'An SVG document declares the namespace {namespace!r}, not {SVG_NAMESPACE}.'
        raise ValueError(message)

    if len(identifiers) != len(set(identifiers)):
        message = f'An SVG document defines an id more than once: {sorted(identifiers)}.'
        raise ValueError(message)

    if missing:
        message = f'An SVG document paints with ids it never defines: {sorted(missing)}.'
        raise ValueError(message)

    _ = view_box_read(markup)


def table_markdown(rows: list[tuple[str, ...]]) -> str:
    if len(rows) < 2:
        message = f'A table needs a header and at least one row, not {rows}.'
        raise ValueError(message)

    for row in rows:
        if len(row) != len(rows[0]):
            message = f'The table row {row} does not fill the columns {rows[0]}.'
            raise ValueError(message)

    header, *body = (f'| {" | ".join(row)} |' for row in rows)
    rule = '|' + '---|' * len(rows[0])

    return '\n'.join([header, rule, *body])


def tile_elements() -> list[str]:
    identifier = f'{GRADIENT_ID}-tile'
    colors = (TILE_COLOR_TOP, TILE_COLOR_BOTTOM)
    stops = [stop_element(color, offset=offset) for offset, color in enumerate(colors)]
    start = (0, 0)
    end = (0, CANVAS_SIZE)
    gradient = gradient_elements(identifier, end=end, start=start, stops=stops)
    size = f'width="{CANVAS_SIZE}" height="{CANVAS_SIZE}" rx="{number_text(TILE_RADIUS)}"'

    return [
        '<defs>',
        *(f'    {line}' for line in gradient),
        '</defs>',
        f'<rect {size} fill="url(#{identifier})"/>',
    ]


def tray_validate_gap(path: Path, *, magick: str) -> None:
    if not path.is_file():
        message = f'There is no tray pixmap at {path} to check.'
        raise FileNotFoundError(message)

    if shutil.which(magick) is None:
        message = f'{magick} is not an executable program.'
        raise FileNotFoundError(message)

    for size in PANEL_SIZES:
        command = [
            magick,
            '-size',
            f'{TRAY_SIZE}x{TRAY_SIZE}',
            '-depth',
            '8',
            f'rgba:{path}',
            '-alpha',
            'extract',
            '-scale',
            f'{size}x{size}',
            '-threshold',
            f'{BRIDGE_ALPHA_MAX:.0%}',
            '-define',
            'connected-components:verbose=true',
            '-connected-components',
            '8',
            'null:',
        ]

        shapes = program_read(command).count('(255')

        if shapes != 2:
            message = f'{path.name} shows {shapes} shapes at {size} pixels, not two leaves.'
            raise ValueError(message)


def vector_plan(glyphs: dict[str, Glyph], wordmark: Wordmark) -> dict[Path, str]:
    if glyphs.keys() != LEVELS:
        message = f'The glyph levels {sorted(glyphs)} differ from the plan {sorted(LEVELS)}.'
        raise ValueError(message)

    compact = glyphs[f'icon-{COMPACT_SIZE}']
    mark = glyphs['mark']
    regular = glyphs[f'icon-{CANVAS_SIZE}']
    paint = paint_icon(CANVAS_SIZE)
    paint_compact = paint_icon(COMPACT_SIZE)
    half_width, half_height = glyph_extent(mark)
    corner = (CANVAS_CENTER - half_width, CANVAS_CENTER - half_height)
    size = (2 * half_width, 2 * half_height)
    tight = f'{point_text(corner)} {point_text(size)}'
    mark_leaves = mark_elements(mark, paint=paint)
    mono = mark_mono_elements(glyphs['mono'])
    icon = icon_markup(regular, paint=paint)
    icon_compact = icon_markup(compact, paint=paint_compact)
    mark_color = svg_markup(body=mark_leaves, height=size[1], view_box=tight, width=size[0])
    mark_mono = svg_markup(body=mono, height=size[1], view_box=tight, width=size[0])
    lockup = layout_lockup(mark, wordmark)
    stack = layout_stack(mark, wordmark)
    compositions = (('lockup', lockup), ('stack', stack))

    inks = [
        ('mono-outline', 'currentColor', mono),
        *((f'outline-on-{ground}', ink, mark_leaves) for ground, ink in GROUNDS),
    ]

    plan = {
        ASSETS / 'solopass-icon-compact-on-dark.svg': icon_compact,
        ASSETS / 'solopass-icon-on-dark.svg': icon,
        ASSETS / 'solopass-mark-mono.svg': mark_mono,
        ASSETS / 'solopass-mark.svg': mark_color,
    }

    for form, layout in compositions:
        for suffix, ink, elements in inks:
            target = ASSETS / f'solopass-{form}-{suffix}.svg'

            plan[target] = composition_markup(
                layout,
                glyph=mark,
                ink=ink,
                mark=elements,
                wordmark=wordmark,
            )

    for ground, ink in GROUNDS:
        target = ASSETS / f'solopass-wordmark-mono-outline-on-{ground}.svg'
        plan[target] = wordmark_markup(wordmark, ink=ink)

    return plan


def view_box_read(markup: str) -> tuple[float, float, float, float]:
    if not markup.startswith('<svg '):
        message = f'An SVG document opens with an svg element, not {markup[:16]!r}.'
        raise ValueError(message)

    root = xml.dom.minidom.parseString(markup).documentElement
    fields = root.getAttribute('viewBox').split()

    if len(fields) != 4:
        message = f'An SVG viewBox carries four numbers, not {fields}.'
        raise ValueError(message)

    left, top, width, height = (float(field) for field in fields)

    if width <= 0:
        message = f'An SVG viewBox has a positive width, not {width}.'
        raise ValueError(message)

    if height <= 0:
        message = f'An SVG viewBox has a positive height, not {height}.'
        raise ValueError(message)

    return left, top, width, height


def wordmark_markup(wordmark: Wordmark, *, ink: str) -> str:
    if not INK_PATTERN.fullmatch(ink):
        message = f'A wordmark ink is an uppercase hex color or currentColor, not {ink!r}.'
        raise ValueError(message)

    body = [f'<path fill="{ink}" d="{wordmark.path}"/>']
    view_box = f'0 0 {number_text(wordmark.width)} {number_text(wordmark.height)}'

    return svg_markup(
        body=body,
        height=wordmark.height * NOMINAL_SCALE,
        view_box=view_box,
        width=wordmark.width * NOMINAL_SCALE,
    )


def wordmark_read() -> Wordmark:
    if not WORDMARK_SOURCE.is_file():
        message = f'There is no wordmark at {WORDMARK_SOURCE} to compose with.'
        raise FileNotFoundError(message)

    markup = WORDMARK_SOURCE.read_text(encoding='utf-8')
    paths = xml.dom.minidom.parseString(markup).getElementsByTagName('path')
    left, top, width, height = view_box_read(markup)

    if len(paths) != 1:
        message = f'{WORDMARK_SOURCE.name} carries {len(paths)} paths, not one.'
        raise ValueError(message)

    path = paths[0]
    fill = path.getAttribute('fill')

    if fill != 'currentColor':
        message = f'{WORDMARK_SOURCE.name} fills its outline with {fill!r}, not currentColor.'
        raise ValueError(message)

    if path.hasAttribute('transform'):
        message = f'{WORDMARK_SOURCE.name} moves its outline with a transform.'
        raise ValueError(message)

    if left != 0:
        message = f'{WORDMARK_SOURCE.name} starts its viewBox at x {left}, not 0.'
        raise ValueError(message)

    if top != 0:
        message = f'{WORDMARK_SOURCE.name} starts its viewBox at y {top}, not 0.'
        raise ValueError(message)

    return Wordmark(height=height, path=path.getAttribute('d'), width=width)


if __name__ == '__main__':
    main()
