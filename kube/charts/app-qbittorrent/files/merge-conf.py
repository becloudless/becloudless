#!/usr/bin/env python3
# Merges the configuration of the chart into the file of qBittorrent (init container `config`, see the header of values.yaml):
#   merge-conf.py <template> <conf>
# The keys of the template are set in the file (the chart wins), the other keys of the file (the settings changed in the web UI, what
# qBittorrent adds itself) are kept as they are. The file is made from the template when it does not exist yet.
import os
import re
import sys

SECTION = re.compile(r"^\[(.+)\]\s*$")


def parse(text):
    # the sections in order: [name, [lines]] (the lines before the first section are the section "")
    sections = [["", []]]
    for line in text.splitlines():
        m = SECTION.match(line)
        if m:
            sections.append([m.group(1), []])
        else:
            sections[-1][1].append(line)
    return sections


def key_of(line):
    return line.split("=", 1)[0] if "=" in line and not line.startswith((";", "#")) else None


def merge(template, existing):
    result = parse(existing)
    for name, lines in parse(template):
        wanted = {key_of(line): line for line in lines if key_of(line)}
        if not wanted:
            continue
        section = next((s for s in result if s[0] == name), None)
        if section is None:
            section = [name, []]
            result.append(section)
        kept = []
        for line in section[1]:
            key = key_of(line)
            if key in wanted:
                if wanted[key] is not None:  # the first one gets the new value, a duplicate is dropped
                    kept.append(wanted[key])
                    wanted[key] = None
            else:
                kept.append(line)
        while kept and kept[-1] == "":  # the new keys go before the blank lines that end the section
            kept.pop()
        kept += [line for line in wanted.values() if line is not None]
        section[1] = kept + [""]
    out = []
    for name, lines in result:
        if name:
            out.append(f"[{name}]")
        out += lines
    return "\n".join(out).strip("\n") + "\n"


if __name__ == "__main__":
    template, conf = sys.argv[1:3]
    with open(template) as f:
        wanted = f.read()
    existing = ""
    if os.path.exists(conf):
        with open(conf) as f:
            existing = f.read()
    os.makedirs(os.path.dirname(conf), exist_ok=True)
    with open(conf + ".new", "w") as f:
        f.write(merge(wanted, existing))
    os.replace(conf + ".new", conf)
