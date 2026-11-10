"""Apply router settings to a placed nextpnr checkpoint before resuming it.

Checkpoint settings override command-line options on import. Integers use
nextpnr's 32-bit bit-vector encoding; decimal weights remain strings.
"""

import json
import sys


def apply_settings(checkpoint, settings):
    modules = checkpoint["modules"]
    if len(modules) != 1:
        raise ValueError("expected one placed top module")
    encoded = {}
    for key, value in settings.items():
        if not key.startswith("router2/"):
            raise ValueError(f"not a router2 setting: {key}")
        if type(value) is int and 0 <= value < 2**32:
            encoded[key] = format(value, "032b")
        elif isinstance(value, str):
            encoded[key] = value
        else:
            raise ValueError(f"invalid router setting: {key}={value!r}")
    next(iter(modules.values()))["settings"].update(encoded)
    return checkpoint


if __name__ == "__main__":
    source, settings, destination = sys.argv[1:]
    with open(source) as handle:
        checkpoint = json.load(handle)
    with open(settings) as handle:
        values = json.load(handle)
    with open(destination, "w") as handle:
        json.dump(apply_settings(checkpoint, values), handle)
        handle.write("\n")
