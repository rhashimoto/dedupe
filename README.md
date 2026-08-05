# dedupe
This is a macOS command-line utility written in Swift to deduplicate files
specified on stdin (e.g. with `find`).

`dedupe` minimizes changes to the filesystem, so it will not re-clone a
file that is already a clone (unless there are disjoint sets of clones,
in which case it will extend the largest set).
This requires holding metadata for all input files in memory, so there
is some large but finite upper bound on the number of input files.

## Motivation
The motivating use case is to minimize [yarn PnP](https://yarnpkg.com/features/pnp)
disk usage when multiple copies of the same package are installed in different
projects.

Example:
```sh
find . -type f -path "*/.yarn/cache/*.zip" | dedupe
```

## Usage
```
Usage: dedupe [options]

Deduplicate files using APFS cloning. Reads file paths from stdin, one per line.

Options:
  -n, --dry-run  Do everything except actually converting files to clones.
  -v, --verbose  Log already cloned files that do not need conversion. Log conversion
                 source and destination paths to stdout before performing conversion.
  -h, --help     Print usage information and exit.
```
