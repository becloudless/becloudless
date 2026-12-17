#!/usr/bin/env python3
# Writes the configuration file of Frigate (init container `config`, see the header of the values of the chart app-frigate):
#   merge-config.py <output> <file>...
# The files are merged in order: the maps key by key, any other value of a later file replaces the earlier one.
import sys

import yaml


def merge(base, extra):
    for key, value in extra.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            merge(base[key], value)
        else:
            base[key] = value


output, *sources = sys.argv[1:]
config = {}
for source in sources:
    with open(source) as f:
        merge(config, yaml.safe_load(f) or {})

with open(output, "w") as f:
    yaml.safe_dump(config, f, sort_keys=False)
