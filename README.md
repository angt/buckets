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
buckets push [-j N] BUCKET [DIR/.] [PATH...]
buckets pull [-j N] BUCKET [DIR/.] [PATH...]
```

```sh
buckets push toto                  # Upload ./toto/ to your toto bucket
buckets pull toto                  # Download your toto bucket into ./toto/
buckets push toto tata             # Keep the tata/ directory inside toto
buckets push -j 4 toto-test toto/. # Upload the contents of toto/ to the bucket root
buckets pull toto-test backup/.    # Restore the bucket into ./backup/
buckets pull -j 4 hf://alice/models config.json weights
```

Use `-j N` to limit concurrent Xet requests. With `-j 1` the requests run
serially. The default is 16, or eight for a multi-file pull with
`--no-cache`. The command shares one Xet budget across files, ranges,
uploads and deduplication lookups, including after a token refresh.
Local hashing and Hub metadata operations run independently.

The progress bar measures work including local scans. In wider terminals
`↑` and `↓` show Xet payload bytes sent or received, and `req` shows
active Xet requests. Xet reports deduplicated upload bytes and reused
download bytes as files finish. Compression and retries can also make
the payload differ from the size of changed files.

Start with `.` or `DIR/.` to set the local root for either command.
`DIR` can be absolute or start with `../`. Omit the paths to sync the whole
directory, or select paths relative to that root.
For example, both commands below map `../backup/weights/` to `weights/` in the bucket.

```sh
buckets push toto ../backup/. config.json weights
buckets pull toto ../backup/. config.json weights
```

Push accepts regular files and directories. It rejects explicitly named symlinks
and special files and skips them when walking a directory.

Push creates missing buckets as private. Both commands keep destination-only files.
For files on both sides, the source wins even if the destination is newer.
By default, matching sizes and modification times less than 1 ms apart count
as unchanged. Use `--checksum` if different contents can share those values.

When files are missing or changed, pull also looks for regular files
under the destination root, including paths outside a partial selection.
It skips symlinks and hashes candidates on demand by size. A renamed file
can satisfy a whole download. A local file matching a complete Xorb can
supply part of a larger file. Pull verifies reconstructed contents before
replacing the destination. Use a dedicated root to limit the search.

- `--dry-run` previews changes.
- `--checksum` compares file contents instead of size and modification time.
- `--no-cache` disables the file index and decoded cache. Local reuse still works.
- `--` ends option parsing so you can pass names starting with `-`.
