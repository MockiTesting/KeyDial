#!/usr/bin/env bash
# Symlink the built keydial-helper into ~/.local/bin as `keydial`. No sudo needed.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="${repo_dir}/build/keydial-helper"
bin_dir="${HOME}/.local/bin"
link="${bin_dir}/keydial"

if [[ ! -x "${helper}" ]]; then
  echo "error: ${helper} is missing or not executable." >&2
  echo "  Build it first: ./build.sh (the single source of the build command)." >&2
  exit 1
fi

mkdir -p "${bin_dir}"
ln -sfn "${helper}" "${link}"
echo "linked ${link} -> ${helper}"

case ":${PATH}:" in
  *":${bin_dir}:"*) ;;
  *)
    echo "note: ${bin_dir} is not on your PATH. Add this line to your shell profile:"
    echo '  export PATH="$HOME/.local/bin:$PATH"'
    ;;
esac
