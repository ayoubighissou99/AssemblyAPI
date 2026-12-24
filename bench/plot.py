"""Draw the benchmark results as SVG charts, using only the standard library.

Usage: python3 bench/plot.py

Reads the table that bench/run.sh prints, saved in bench/results.md, and writes
bench/results-light.svg and bench/results-dark.svg. Each bar is the mean of a
server's three endpoints, which differ little; the table has every number.
"""

from pathlib import Path

BENCH = Path(__file__).resolve().parent
SERVERS = ["Python", "Rust", "Assembly"]

THEMES = {
    "light": {
        "surface": "#fcfcfb",
        "text": "#0b0b0b",
        "text_secondary": "#52514e",
        "text_muted": "#898781",
        "grid": "#e1e0d9",
        "baseline": "#c3c2b7",
        "series": {"Python": "#2a78d6", "Rust": "#eb6834", "Assembly": "#1baf7a"},
    },
    "dark": {
        "surface": "#1a1a19",
        "text": "#f0efec",
        "text_secondary": "#c3c2b7",
        "text_muted": "#898781",
        "grid": "#2c2c2a",
        "baseline": "#383835",
        "series": {"Python": "#3987e5", "Rust": "#d95926", "Assembly": "#199e70"},
    },
}

WIDTH, HEIGHT = 780, 318
MARGIN = 24
PANEL_GAP = 28
AXIS_WIDTH = 34  # room for the y-axis tick labels
PLOT_TOP, PLOT_BOTTOM = 84, 252
BAR_WIDTH = 24
BAR_RADIUS = 4


def read_results():
    """Return {server: [requests/sec, user µs, system µs]}, averaged over endpoints."""
    rows = {server: [] for server in SERVERS}
    for line in (BENCH / "results.md").read_text().splitlines():
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if len(cells) == 6 and cells[1] in rows:
            rows[cells[1]].append([float(cells[2]), float(cells[4]), float(cells[5])])
    assert all(rows.values()), "no results found in bench/results.md"
    return {
        server: [sum(column) / len(column) for column in zip(*measurements)]
        for server, measurements in rows.items()
    }


def panel(x, title, subtitle, values, axis_max, ticks, tick_label, value_label, theme):
    """One bar chart: a bar per server, sharing a y-axis from 0 to axis_max."""
    plot_left = x + AXIS_WIDTH
    plot_right = x + PANEL_WIDTH
    plot_height = PLOT_BOTTOM - PLOT_TOP
    out = [
        f'<text x="{x}" y="36" class="title">{title}</text>',
        f'<text x="{x}" y="54" class="subtitle">{subtitle}</text>',
    ]

    for tick in ticks:
        y = PLOT_BOTTOM - tick / axis_max * plot_height
        color = theme["baseline"] if tick == 0 else theme["grid"]
        out.append(
            f'<line x1="{plot_left}" x2="{plot_right}" y1="{y:.1f}" y2="{y:.1f}" stroke="{color}"/>'
        )
        out.append(
            f'<text x="{plot_left - 8}" y="{y + 4:.1f}" class="tick" text-anchor="end">{tick_label(tick)}</text>'
        )

    band = (plot_right - plot_left) / len(SERVERS)
    for i, server in enumerate(SERVERS):
        center = plot_left + band * (i + 0.5)
        left = center - BAR_WIDTH / 2
        right = center + BAR_WIDTH / 2
        height = values[server] / axis_max * plot_height
        top = PLOT_BOTTOM - height
        r = min(BAR_RADIUS, height)
        # Rounded at the top, square at the baseline.
        out.append(
            f'<path d="M{left:.1f},{PLOT_BOTTOM} V{top + r:.1f} Q{left:.1f},{top:.1f} {left + r:.1f},{top:.1f} '
            f'H{right - r:.1f} Q{right:.1f},{top:.1f} {right:.1f},{top + r:.1f} V{PLOT_BOTTOM} Z" '
            f'fill="{theme["series"][server]}"/>'
        )
        out.append(
            f'<text x="{center:.1f}" y="{top - 7:.1f}" class="value" text-anchor="middle">{value_label(values[server])}</text>'
        )
        out.append(
            f'<text x="{center:.1f}" y="{PLOT_BOTTOM + 19}" class="label" text-anchor="middle">{server}</text>'
        )
    return out


PANEL_WIDTH = (WIDTH - 2 * MARGIN - 2 * PANEL_GAP) / 3


def chart(results, theme):
    column = lambda i: {server: results[server][i] for server in SERVERS}
    microseconds = dict(
        axis_max=60,
        ticks=[0, 20, 40, 60],
        tick_label=str,
        value_label=lambda v: f"{v:.1f}",
        theme=theme,
    )
    step = PANEL_WIDTH + PANEL_GAP
    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {WIDTH} {HEIGHT}" width="{WIDTH}" height="{HEIGHT}" '
        'role="img" aria-label="Benchmark results for the Python, Rust and assembly servers">',
        "<style>"
        'text { font-family: system-ui, -apple-system, "Segoe UI", sans-serif; }'
        f'.title {{ font-size: 14px; font-weight: 600; fill: {theme["text"]}; }}'
        f'.subtitle {{ font-size: 12px; fill: {theme["text_secondary"]}; }}'
        f'.value {{ font-size: 12px; font-weight: 600; fill: {theme["text"]}; }}'
        f'.label {{ font-size: 12px; fill: {theme["text_secondary"]}; }}'
        f'.tick {{ font-size: 11px; fill: {theme["text_muted"]}; }}'
        f'.note {{ font-size: 11px; fill: {theme["text_muted"]}; }}'
        "</style>",
        f'<rect width="{WIDTH}" height="{HEIGHT}" rx="8" fill="{theme["surface"]}"/>',
        *panel(
            MARGIN,
            "Requests per second",
            "Higher is better",
            column(0),
            axis_max=30000,
            ticks=[0, 10000, 20000, 30000],
            tick_label=lambda t: f"{t // 1000}K" if t else "0",
            value_label=lambda v: f"{v:,.0f}",
            theme=theme,
        ),
        *panel(
            MARGIN + step,
            "CPU in the server’s own code",
            "Microseconds per request, lower is better",
            column(1),
            **microseconds,
        ),
        *panel(
            MARGIN + 2 * step,
            "CPU in the kernel",
            "Microseconds per request, lower is better",
            column(2),
            **microseconds,
        ),
        f'<text x="{MARGIN}" y="{HEIGHT - 16}" class="note">'
        "Each bar is the mean of the three endpoints. Rust and assembly are both capped near "
        "27,000 requests per second by loopback networking.</text>",
        "</svg>",
    ]
    return "\n".join(parts) + "\n"


if __name__ == "__main__":
    results = read_results()
    for name, theme in THEMES.items():
        (BENCH / f"results-{name}.svg").write_text(chart(results, theme))
        print(f"wrote bench/results-{name}.svg")
