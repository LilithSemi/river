"""Preserve Harbor's addClock constraints with a Python-free nextpnr build."""

import contextlib
import math
import runpy
import sys


class ClockConstraints:
    def __init__(self):
        self.clocks = {}

    def addClock(self, net, mhz):
        self.clocks[net] = float(mhz)


constraints = ClockConstraints()
# Harbor's generated hook prints diagnostics as well as calling addClock.
# Keep those diagnostics out of the SDC output.
with contextlib.redirect_stdout(sys.stderr):
    runpy.run_path(sys.argv[1], init_globals={"ctx": constraints})
if not constraints.clocks:
    raise ValueError("clock hook supplied no clock constraints")
for net, mhz in constraints.clocks.items():
    if not math.isfinite(mhz) or mhz <= 0 or any(c in net for c in "{}\n\r"):
        raise ValueError(f"invalid clock constraint: {net!r} at {mhz!r} MHz")
    print(f"create_clock -period {1000 / mhz:.9f} [get_nets {{{net}}}]")
