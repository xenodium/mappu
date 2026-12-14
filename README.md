# mappu

👉 [Support this work via GitHub Sponsors](https://github.com/sponsors/xenodium) by [@xenodium](https://github.com/xenodium) (check out my [blog](https://xenodium.com))

Search Apple Maps from the command line on macOS. Results are printed as
JSON (name, address, phone, website, Apple Maps link, coordinates, and more),
which makes them easy to consume from scripts, editors, or agents.

Requires macOS 15 or later.

## Install

```sh
make install   # build and copy mappu into /opt/homebrew/bin
make link      # or build and symlink it instead, so rebuilds are live
```

Use `PREFIX=...` to install elsewhere (e.g. `make install PREFIX=~/.local`).
`make uninstall` / `make unlink` remove it.

## Usage

```sh
mappu "roti king"                  # searches near your timezone's city
mappu --near "Tokyo" "ramen"       # search near a specific location
mappu --limit 5 --radius 2 "cafe"  # up to 5 results within 2km
mappu --preview "sushi"            # include a website preview image per result
mappu --map "bakery"               # also render a map snapshot of the results
```

Preview images and map snapshots are cached under `~/Library/Caches/mappu`. Pass
`--no-cache` to refetch them.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
