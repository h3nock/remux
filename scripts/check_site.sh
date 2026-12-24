#!/usr/bin/env bash
set -euo pipefail

# Checks the static site in remux-site: scripts parse and the pages have their assets.

site_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../remux-site" && pwd)"

node --check "${site_dir}/script.js"
node --check "${site_dir}/assets/demo/demo.js"

for page in index.html demo.html; do
  test -f "${site_dir}/${page}" || {
    printf 'Missing site page: %s\n' "${page}" >&2
    exit 1
  }

  # Both pages name assets, so finding none means the search itself failed.
  assets="$(grep -oE 'assets/[^"?, ]+' "${site_dir}/${page}" | sort -u)" || {
    printf 'Found no asset references in %s\n' "${page}" >&2
    exit 1
  }

  while IFS= read -r asset; do
    test -f "${site_dir}/${asset}" || {
      printf 'Missing site asset: %s\n' "${asset}" >&2
      exit 1
    }
  done <<< "${assets}"
done
