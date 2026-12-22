# buckets

Sync files and directories with
[Hugging Face buckets](https://huggingface.co/docs/hub/storage-buckets).

## Build

Use Zig 0.17.1 on the machine where you'll run `buckets`.
This builds for your CPU and installs the binary in `~/.local/bin`.

    zig build -Doptimize=fast -p ~/.local

## Usage

Set `HF_TOKEN` or run `hf auth login`. You can pull a public bucket
without signing in by using `hf://owner/name`.

```text
buckets [OPTIONS] push BUCKET [PATH...]
buckets [OPTIONS] pull BUCKET [PATH...]
```

If the first path is `.` or ends in `/.`, it sets the local root. This
can be an absolute path or start with `../`. Omit further paths to sync
the whole directory, or select paths relative to that root.

```sh
buckets push models                  # Upload the contents of ./models/
buckets push models backup           # Keep backup/ in the bucket
buckets push models backup/.         # Upload the contents of backup/
buckets pull models backup/.         # Restore the bucket into backup/
buckets -j 4 pull hf://alice/models config.json weights
```

Both commands below map `../backup/weights/` to `weights/` in the bucket.

```sh
buckets --dry-run push models ../backup/. config.json weights
buckets pull models ../backup/. config.json weights
```

Use `-j N` to limit concurrent Xet requests. With `-j 1` the requests
run serially. The default is 16. Multi-file pulls use eight requests
with `--no-cache` or 12 for larger groups of new small files with the
cache enabled. The command shares one Xet budget across files, ranges,
uploads and deduplication lookups, including after a token refresh.
Local hashing and Hub metadata operations run independently.

The progress bar measures work including local scans. In wider terminals
`↑` and `↓` show Xet payload bytes sent or received, and `req` shows
active Xet requests. Xet reports deduplicated upload bytes and reused
download bytes as files finish. Compression and retries can also make
the payload differ from the size of changed files.

Push accepts regular files and directories. It rejects explicitly named
symlinks and special files and skips them when walking a directory.

Push creates missing buckets as private. Both commands keep
destination-only files. For files on both sides, the source wins even if
the destination is newer. By default, matching sizes and modification
times less than 1 ms apart count as unchanged. Use `--checksum` if
different contents can share those values.

When files are missing or changed, pull also looks for regular files
under the destination root, including paths outside a partial selection.
It skips symlinks and hashes candidates on demand by size. A renamed
file can satisfy a whole download. A local file matching a complete Xorb
can supply part of a larger file. Pull verifies reconstructed contents
before replacing the destination. Use a dedicated root to limit the
search.

- `--dry-run` previews changes.
- `--checksum` compares file contents instead of size and modification time.
- `--no-cache` disables the file index and decoded cache. Local reuse still works.
- `--` ends option parsing so you can pass names starting with `-`.
